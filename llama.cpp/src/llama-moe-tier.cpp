//Builds the op for a model's expert blocks and moves experts to the card between graphs
#include "llama-moe-tier.h"

#include "llama-graph.h"
#include "llama-impl.h"
#include "llama-model.h"
#include "llama-moe-tier-host.h"
#include "llama-moe-tier-policy.h"

#include "ggml-cpu.h"
#include "ggml-tier.h"

#include <algorithm>
#include <cstdlib>
#include <map>
#include <mutex>

//LLAMA_MOE_TIER_MOVES: most promotions for each graph of the whole model (40)
//LLAMA_MOE_TIER_MISSES: misses before an expert is promoted (8)
//LLAMA_MOE_TIER_FIRST: the same while a layer has empty slots, 0 for no difference
//LLAMA_MOE_TIER_LEAD: above 0, how many more fading uses a newcomer needs than the expert it evicts
//LLAMA_MOE_TIER_FADE: graphs until a use counts half, for the lead (8)
//LLAMA_MOE_TIER_LATE=0: copies promotions between graphs, not during the next ones
//LLAMA_MOE_TIER_WARM: folder for a small file of the experts with slots, which the next start loads
//LLAMA_MOE_TIER_TOUCH=0: does not map the experts' memory for the card at the start
//LLAMA_MOE_TIER_SPIN_US: microseconds that a thread watches for the next layer before it sleeps (0)
//LLAMA_MOE_TIER_TRACE: file that gets the picks of every block, in the format of LLAMA_MOE_CACHE_TRACE
//LLAMA_MOE_TIER_TEST_EXACT=1: very slow test aid, the processor does not round its inputs
static int32_t env_int(const char * name, int32_t otherwise) {
    const char * value = getenv(name);
    return value != nullptr && *value != '\0' ? atoi(value) : otherwise;
}

static float env_float(const char * name, float otherwise) {
    const char * value = getenv(name);
    return value != nullptr && *value != '\0' ? strtof(value, nullptr) : otherwise;
}

static constexpr int64_t GRAPHS_PER_REPORT = 500;
static constexpr int64_t GRAPHS_PER_SAVE   = 4000; //A server is often killed and not closed
static constexpr int32_t MOVES_PER_FLUSH   = 64;   //Only at the start

struct llama_moe_tier::impl {
    struct layer {
        ggml_tier_layer      t = {};
        std::vector<int32_t> slot_of;
        int32_t              index = 0; //Position in layers
    };

    std::vector<std::unique_ptr<layer>> layers;
    std::map<int, layer *>              by_il;

    std::unique_ptr<llama_moe_tier_host>   host;
    std::unique_ptr<llama_moe_tier_policy> policy;

    const ggml_tier_card_i * card_i = nullptr;
    void *                   card   = nullptr;

    int32_t moves_per_graph = 40;
    bool    late            = true;
    int32_t n_blocks        = 0; //Tiered blocks since the last graph ended

    bool         suits    = false; //Also true if the block fits but the batch was too large
    const char * unsuited = "it does not build its expert blocks in the usual way";

    //Being copied during the next graphs. Evicted experts leave slot_of at once, new ones only enter after the graph that sent them
    std::vector<llama_moe_tier_move> waiting;
    bool    test_exact      = false;

    struct counters {
        int64_t graphs   = 0;
        int64_t picks    = 0;
        int64_t misses   = 0;
        int64_t promoted = 0;
        int64_t us       = 0; //In misses()
    };
    counters total;
    counters reported;

    static std::string describe(const counters & a, const counters & b) {
        const int64_t picks    = a.picks  - b.picks;
        const int64_t misses   = a.misses - b.misses;
        const int64_t graphs   = a.graphs - b.graphs;
        const int64_t promoted = a.promoted - b.promoted;
        return format("%lld graphs, %lld picks, %lld on the processor (%.1f%% on the card), %lld promoted, %.2f ms a graph on the processor",
                (long long) graphs, (long long) picks, (long long) misses, picks > 0 ? 100.0*(picks - misses)/picks : 0.0,
                (long long) promoted, graphs > 0 ? (a.us - b.us)/1000.0/graphs : 0.0);
    }

    std::string warm_path;
    uint64_t    warm_key = 0;

    FILE * trace = nullptr;

    //The header needs the picks of a token, so it goes before the first record
    void write_trace(int32_t il, const int32_t * ids, int32_t n_used, int32_t n_tokens) {
        const auto u32 = [&](uint32_t v) { fwrite(&v, sizeof(v), 1, trace); };
        const auto u64 = [&](uint64_t v) { fwrite(&v, sizeof(v), 1, trace); };
        if (ftell(trace) == 0) {
            const auto & t = layers.back()->t;
            fwrite("MCT1", 1, 4, trace);
            for (const uint32_t v : { (uint32_t) t.il + 1, (uint32_t) n_used, 1u, 0u, (uint32_t) t.n_expert, (uint32_t) layers.size() }) {
                u32(v);
            }
            for (const auto & l : layers) {
                u32(l->t.il);
            }
            for (int i = 0; i < 5; ++i) { //Shares and sizes that only the cache has
                u64(0);
            }
            u32(3);
            for (const ggml_tier_mat * m : { &t.gate, &t.up, &t.down }) {
                u64(m->n_out*m->nb_row);
            }
        }
        for (const int32_t v : { il, n_used, n_used*n_tokens }) {
            u32(v);
        }
        fwrite(ids, sizeof(int32_t), n_used*n_tokens, trace);
    }

    void save_warm() const {
        if (policy && !warm_path.empty() && total.promoted > 0 && !policy->save(warm_path, warm_key)) {
            LLAMA_LOG_WARN("moe tier: cannot write %s\n", warm_path.c_str());
        }
    }

    //From the shapes and a few weights, so that the file's name does not matter
    uint64_t model_key() const {
        uint64_t h = 0xcbf29ce484222325ULL;
        const auto add = [&](const void * data, size_t size) {
            for (size_t i = 0; i < size; ++i) {
                h = (h ^ ((const uint8_t *) data)[i])*0x100000001b3ULL;
            }
        };
        for (const auto & l : layers) {
            const int32_t shape[] = { l->t.il, l->t.n_expert, l->t.n_embd, l->t.n_ff };
            add(shape, sizeof(shape));
            for (const ggml_tier_mat * m : { &l->t.gate, &l->t.up, &l->t.down }) {
                const int32_t type = m->type;
                add(&type, sizeof(type));
                for (const int32_t e : { 0, l->t.n_expert/2, l->t.n_expert - 1 }) {
                    add(m->data + e*m->nb_expert, std::min<size_t>(m->nb_row, 256));
                }
            }
        }
        return h;
    }

    int32_t promote(int32_t max_moves, bool later) {
        const auto moves = policy->plan(max_moves);
        for (const auto & m : moves) {
            auto & layer = *layers[m.layer];
            if (m.evicted >= 0) {
                layer.slot_of[m.evicted] = -1;
            }
            card_i->promote(card, &layer.t, m.expert, m.slot);
            if (!later) {
                layer.slot_of[m.expert] = m.slot;
            }
        }
        if (!moves.empty() && later) {
            card_i->flush_later(card);
            waiting.insert(waiting.end(), moves.begin(), moves.end());
        } else if (!moves.empty()) {
            card_i->flush(card);
        }
        total.promoted += moves.size();
        return moves.size();
    }

    void finish_waiting(bool whole_model) {
        size_t n_sent = waiting.size() - card_i->waiting(card);
        if (whole_model && n_sent == 0 && !waiting.empty()) {
            card_i->flush(card); //Only happens in tests, which run a graph in pieces
            n_sent = waiting.size();
        }
        for (size_t i = 0; i < n_sent; ++i) {
            //Evicted again while it waited, so its slot belongs to a later copy
            const auto & m = waiting[i];
            const bool lost = std::any_of(waiting.begin() + i + 1, waiting.end(), [&](const llama_moe_tier_move & o) {
                return o.layer == m.layer && o.slot == m.slot;
            });
            if (!lost) {
                layers[m.layer]->slot_of[m.expert] = m.slot;
            }
        }
        waiting.erase(waiting.begin(), waiting.begin() + n_sent);
    }

    //The card needs over a second to map this memory, so it is done while loading. The slots still count as empty
    void touch_experts(const std::vector<int32_t> & n_slots) {
        for (size_t i = 0; i < layers.size(); ++i) {
            if (n_slots[i] > 0) {
                card_i->promote(card, &layers[i]->t, 0, 0);
            }
        }
        card_i->flush(card);
    }

    void start_warm(const char * folder) {
        char name[64];
        warm_key = model_key();
        snprintf(name, sizeof(name), "/moe-tier-%016llx.txt", (unsigned long long) warm_key);
        warm_path = std::string(folder) + name;
        if (!policy->load(warm_path, warm_key)) {
            LLAMA_LOG_INFO("moe tier: starts empty, nothing usable in %s\n", warm_path.c_str());
            return;
        }
        while (promote(MOVES_PER_FLUSH, false) > 0) {
        }
        LLAMA_LOG_INFO("moe tier: starts with %lld experts from %s\n", (long long) total.promoted, warm_path.c_str());
    }

    ~impl() {
        save_warm();
        if (suits) {
            LLAMA_LOG_INFO("moe tier: %s\n", describe(total, {}).c_str());
        }
        if (card != nullptr) {
            card_i->free(card);
        }
        if (trace != nullptr) {
            fclose(trace);
        }
    }

    static int misses(const ggml_tier_layer * t, const float * x, const int32_t * ids, const float * weights,
            int n_used, int n_tokens, bool all, float * out) {
        impl * self = (impl *) t->host;
        const int64_t t0 = ggml_time_us();
        const int n = self->test_exact ?
            llama_moe_tier_host::misses_exact(*t, x, ids, weights, n_used, n_tokens, all, out) :
            self->host->misses(*t, x, ids, weights, n_used, n_tokens, all, out);
        if (n < 0) {
            LLAMA_LOG_ERROR("%s: layer %d picked an expert that it does not have\n", __func__, t->il);
            return n;
        }
        if (self->trace != nullptr) {
            self->write_trace(t->il, ids, n_used, n_tokens);
        }
        if (self->policy) {
            self->policy->seen(self->by_il.at(t->il)->index, ids, n_used*n_tokens);
        }
        self->total.picks  += n_used*n_tokens;
        self->total.misses += n;
        self->n_blocks++;
        self->total.us     += ggml_time_us() - t0;
        return n;
    }
};

llama_moe_tier::llama_moe_tier() : pimpl(new impl) {}

llama_moe_tier::~llama_moe_tier() = default;

static bool plain_experts(const ggml_tensor * gate, const ggml_tensor * up, const ggml_tensor * down, bool merged) {
    const int64_t n_ff = down->ne[0];
    for (const ggml_tensor * t : { gate, up, down }) {
        if (t->ne[2] != down->ne[2] || t->ne[3] != 1 || ggml_get_type_traits_cpu(t->type)->vec_dot == nullptr) {
            return false;
        }
    }
    return gate->ne[0] == down->ne[1] && up->ne[0] == down->ne[1] && gate->ne[1] == (merged ? 2*n_ff : n_ff) && up->ne[1] == gate->ne[1];
}

static bool in_plain_host_memory(const ggml_tensor * t) {
    return t != nullptr && t->buffer != nullptr && t->data != nullptr && ggml_backend_buffer_is_host(t->buffer);
}

static ggml_tier_mat mat_of(const ggml_tensor * t, int32_t n_out, int32_t first) {
    return { t->type, (int32_t) t->ne[0], n_out, (const char *) t->data + first*t->nb[1], t->nb[1], t->nb[2] };
}

std::shared_ptr<llama_moe_tier> llama_moe_tier::get(const llama_model & model, const std::vector<ggml_backend_t> & backends, size_t size, int n_threads) {
    static std::mutex mutex;
    static std::map<const llama_model *, std::weak_ptr<llama_moe_tier>> tiers;

    std::lock_guard<std::mutex> lock(mutex);
    if (auto tier = tiers[&model].lock()) {
        return tier;
    }

    std::shared_ptr<llama_moe_tier> tier(new llama_moe_tier);
    impl & p = *tier->pimpl;

    for (size_t il = 0; il < model.layers.size(); ++il) {
        const auto & l = model.layers[il];
        const ggml_tensor * merged = l.ffn_gate_up_exps;
        const ggml_tensor * gate   = merged ? merged : l.ffn_gate_exps;
        const ggml_tensor * up     = merged ? merged : l.ffn_up_exps;
        const ggml_tensor * down   = l.ffn_down_exps;
        if (gate == nullptr || up == nullptr || down == nullptr) {
            continue;
        }
        if (!in_plain_host_memory(gate) || !in_plain_host_memory(up) || !in_plain_host_memory(down)) {
            LLAMA_LOG_WARN("moe tier: the experts of layer %d are not in plain system memory (use --cpu-moe --no-repack)\n", (int) il);
            continue;
        }
        if (!plain_experts(gate, up, down, merged)) {
            LLAMA_LOG_WARN("moe tier: the experts of layer %d have a shape or type (%s, %s) that it cannot compute\n", (int) il,
                    ggml_type_name(gate->type), ggml_type_name(down->type));
            continue;
        }
        auto layer = std::make_unique<impl::layer>();
        layer->index      = p.layers.size();
        layer->t.il       = il;
        layer->t.n_embd   = down->ne[1];
        layer->t.n_ff     = down->ne[0];
        layer->t.n_expert = down->ne[2];
        layer->t.gate     = mat_of(gate, layer->t.n_ff, 0);
        layer->t.up       = mat_of(up,   layer->t.n_ff, merged ? layer->t.n_ff : 0);
        layer->t.down     = mat_of(down, layer->t.n_embd, 0);
        layer->t.misses   = impl::misses;
        layer->t.host     = &p;
        layer->slot_of.assign(layer->t.n_expert, -1);
        layer->t.slot_of  = layer->slot_of.data();
        p.by_il[il] = layer.get();
        p.layers.push_back(std::move(layer));
    }
    if (p.layers.empty()) {
        LLAMA_LOG_WARN("moe tier: off, the ordinary path is used: no layer has experts that it can compute\n");
        return nullptr;
    }

    p.host = std::make_unique<llama_moe_tier_host>(n_threads, env_int("LLAMA_MOE_TIER_SPIN_US", 0));
    p.test_exact = env_int("LLAMA_MOE_TIER_TEST_EXACT", 0) != 0;
    if (p.test_exact) {
        LLAMA_LOG_WARN("moe tier: LLAMA_MOE_TIER_TEST_EXACT is on. This is a test aid and very slow, never for real use\n");
    }
    if (const char * path = getenv("LLAMA_MOE_TIER_TRACE"); path != nullptr && *path != '\0') {
        p.trace = fopen(path, "wb");
        if (p.trace == nullptr) {
            LLAMA_LOG_WARN("moe tier: cannot write %s\n", path);
        }
    }
    p.moves_per_graph = env_int("LLAMA_MOE_TIER_MOVES", p.moves_per_graph);
    p.late = env_int("LLAMA_MOE_TIER_LATE", p.late) != 0;

    for (ggml_backend_t backend : backends) {
        ggml_backend_dev_t dev = ggml_backend_get_device(backend);
        if (dev == nullptr || ggml_backend_dev_type(dev) != GGML_BACKEND_DEVICE_TYPE_GPU) {
            continue;
        }
        const auto proc = (ggml_tier_card_proc_t) ggml_backend_reg_get_proc_address(ggml_backend_dev_backend_reg(dev), GGML_TIER_CARD_PROC);
        p.card_i = proc ? proc() : nullptr;
        if (p.card_i == nullptr) {
            continue;
        }
        std::vector<ggml_tier_layer *> layers;
        int32_t n_expert = 0;
        for (auto & layer : p.layers) {
            n_expert = std::max(n_expert, layer->t.n_expert);
            layers.push_back(&layer->t);
        }
        std::vector<int32_t> n_slots(layers.size(), 0);
        p.card = p.card_i->init(dev, layers.data(), layers.size(), size, n_slots.data());
        if (p.card != nullptr) {
            //-1 if the card cannot compute this layer at any size
            const size_t n_without = std::count(n_slots.begin(), n_slots.end(), -1);
            if (n_without > 0) {
                const auto & t = p.layers[std::find(n_slots.begin(), n_slots.end(), -1) - n_slots.begin()]->t;
                LLAMA_LOG_WARN("moe tier: %s, the card cannot compute the experts of %zu of %zu layers (layer %d: %d experts, %s and %s)\n",
                        n_without == n_slots.size() ? "off, the ordinary path is used" : "some layers stay on the processor",
                        n_without, n_slots.size(), t.il, t.n_expert, ggml_type_name(t.gate.type), ggml_type_name(t.down.type));
            }
            if (n_without == n_slots.size()) {
                return nullptr;
            }
            llama_moe_tier_rule rule;
            rule.misses       = env_int("LLAMA_MOE_TIER_MISSES", rule.misses);
            rule.misses_first = env_int("LLAMA_MOE_TIER_FIRST", rule.misses_first);
            rule.lead         = env_float("LLAMA_MOE_TIER_LEAD", rule.lead);
            rule.half_life    = env_float("LLAMA_MOE_TIER_FADE", rule.half_life);
            p.policy = std::make_unique<llama_moe_tier_policy>(n_slots, n_expert, rule);
            const char * folder = getenv("LLAMA_MOE_TIER_WARM");
            if (folder != nullptr && *folder != '\0') {
                p.start_warm(folder);
            }
            if (p.total.promoted == 0 && env_int("LLAMA_MOE_TIER_TOUCH", 1) != 0) {
                p.touch_experts(n_slots);
            }
            break;
        }
    }
    LLAMA_LOG_INFO("moe tier: %zu layers, %s\n", p.layers.size(), p.card ? "shared with the card" : "all on the processor");

    tiers[&model] = tier;
    return tier;
}

const char * llama_moe_tier::unsuited() const {
    return pimpl->suits ? nullptr : pimpl->unsuited;
}

ggml_tensor * llama_moe_tier::build(const llm_graph_context & g, const llama_moe_tier_block & block, ggml_tensor * cur, ggml_tensor * selected_experts,
        ggml_tensor * weights) const {
    impl & p = *pimpl;
    if (block.unsuited != nullptr) {
        p.unsuited = block.unsuited;
        return nullptr;
    }
    const auto it = p.by_il.find(block.il);
    if (it == p.by_il.end()) {
        return nullptr;
    }

    //Some models have a second expert block in a layer, which has no tier
    const ggml_tier_layer & t = it->second->t;
    const ggml_tensor * gate = block.gate_up ? block.gate_up : block.gate;
    const ggml_tensor * up   = block.gate_up ? block.gate_up : block.up;
    if (t.gate.data != (const char *) gate->data || t.down.data != (const char *) block.down->data ||
            t.up.data != (const char *) up->data + (block.gate_up ? t.n_ff*t.up.nb_row : 0)) {
        return nullptr;
    }
    if (cur->type != GGML_TYPE_F32 || weights->type != GGML_TYPE_F32 || cur->ne[0] != t.n_embd || cur->ne[2]*cur->ne[3] != 1) {
        p.unsuited = "the input of its experts has another shape or type";
        return nullptr;
    }
    if (selected_experts->ne[0] > GGML_TIER_MAX_USED) {
        p.unsuited = "it uses too many experts for each token";
        return nullptr;
    }
    p.suits = true;
    if (cur->ne[1] > GGML_TIER_MAX_TOKENS || !g.loras->empty()) {
        return nullptr;
    }

    //The picks are a view of the sorted list, both sides want them packed
    ggml_tensor * args[] = { ggml_is_contiguous(cur) ? cur : ggml_cont(g.ctx0, cur), ggml_cont(g.ctx0, selected_experts), weights };
    ggml_tensor * res = ggml_custom_4d(g.ctx0, GGML_TYPE_F32, cur->ne[0], cur->ne[1], 1, 1, args, 3,
            nullptr, GGML_N_TASKS_MAX, const_cast<char *>(GGML_TIER_OP));
    ggml_tier_op_set_layer(res, &t);
    ggml_build_forward_expand(g.gf, res);
    return res;
}

void llama_moe_tier::between_graphs() {
    impl & p = *pimpl;
    p.total.graphs++;
    if (p.total.graphs - p.reported.graphs >= GRAPHS_PER_REPORT) {
        LLAMA_LOG_DEBUG("moe tier: last %s\n", impl::describe(p.total, p.reported).c_str());
        p.reported = p.total;
    }
    if (p.card == nullptr) {
        return;
    }
    const bool whole_model = p.n_blocks > 1;
    p.n_blocks = 0;
    if (!p.late) {
        p.promote(p.moves_per_graph, false);
    } else {
        p.finish_waiting(whole_model);
        if (whole_model) {
            p.promote(p.moves_per_graph - (int32_t) p.waiting.size(), true);
        }
    }
    if (p.total.graphs%GRAPHS_PER_SAVE == 0) {
        p.save_warm();
    }
}
