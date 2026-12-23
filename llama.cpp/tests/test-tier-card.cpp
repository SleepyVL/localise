//Checks the card's side of the expert tier against plain arithmetic, on random experts

#include "../ggml/src/ggml-impl.h"

#include "ggml-alloc.h"
#include "ggml-backend.h"
#include "ggml-cpp.h"
#include "ggml-tier.h"
#include "ggml.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <random>
#include <string>
#include <vector>

#ifndef _WIN32
#include <unistd.h>
#endif

struct shape
{
    int n_embd = 64;
    int n_ff = 32;
    int n_expert = 24;
    int n_used = 8;
    int n_layer = 5;
    int n_graphs = 60;
};

static const float NORM_EPS = 1e-6f;

enum layout { MERGED, SEPARATE, MIXED };
//With DURING, copies go beside the next graph and the one after uses them
enum filling { CHANGING, ALL_HIT, NONE_HIT, DURING };

struct expert_layer
{
    ggml_tier_layer t = {};
    void * memory = nullptr;
    size_t size = 0;
    std::vector<int32_t> slot_of;
    std::vector<float> gate, up, down;  //The same weights as floats
    std::vector<int> expert_in;
    int n_calls = 0;
    int n_done = 0;
    int n_wrong_picks = 0;
    std::vector<int32_t> expected_ids;
};

//In double, so that only the card's rounding is left
static void expert_out(const expert_layer & l, int e, const float * x, double w, double * out)
{
    const int n_embd = l.t.n_embd;
    const int n_ff = l.t.n_ff;
    std::vector<double> mid(n_ff);
    for (int r = 0; r < n_ff; r++)
    {
        double g = 0;
        double u = 0;
        const float * gate = &l.gate[((size_t) e*n_ff + r)*n_embd];
        const float * up = &l.up[((size_t) e*n_ff + r)*n_embd];
        for (int c = 0; c < n_embd; c++)
        {
            g += (double) gate[c]*x[c];
            u += (double) up[c]*x[c];
        }
        mid[r] = g/(1 + exp(-g))*u;
    }
    for (int r = 0; r < n_embd; r++)
    {
        double d = 0;
        const float * down = &l.down[((size_t) e*n_embd + r)*n_ff];
        for (int c = 0; c < n_ff; c++)
        {
            d += down[c]*mid[c];
        }
        out[r] += w*d;
    }
}

static int misses(const ggml_tier_layer * t, const float * x, const int32_t * ids, const float * weights, int n_used, int n_tokens, bool all, float * out)
{
    expert_layer & l = *(expert_layer *) t->host;
    l.n_calls++;
    if (memcmp(ids, l.expected_ids.data(), sizeof(int32_t)*n_used*n_tokens) != 0)
    {
        l.n_wrong_picks++;
    }
    int n = 0;
    for (int k = 0; k < n_tokens; k++)
    {
        std::vector<double> sum(t->n_embd, 0.0);
        for (int i = 0; i < n_used; i++)
        {
            const int id = ids[k*n_used + i];
            if (id < 0 || id >= t->n_expert || (!all && t->slot_of[id] >= 0))
            {
                continue;
            }
            expert_out(l, id, x + (size_t) k*t->n_embd, weights[k*n_used + i], sum.data());
            n++;
        }
        for (int r = 0; r < t->n_embd; r++)
        {
            out[(size_t) k*t->n_embd + r] = sum[r];
        }
    }
    l.n_done += n;
    return n;
}

static void make_rows(ggml_type type, int n_in, int n_out, char * dst, float * plain, std::mt19937 & rng)
{
    std::normal_distribution<float> normal(0.0f, 1.0f/sqrtf(n_in));
    std::vector<float> row((size_t) n_in*n_out);
    for (float & v : row)
    {
        v = normal(rng);
    }
    if (type == GGML_TYPE_F32)
    {
        memcpy(dst, row.data(), row.size()*sizeof(float));
        memcpy(plain, row.data(), row.size()*sizeof(float));
        return;
    }
    ggml_quantize_chunk(type, row.data(), dst, 0, n_out, n_in, nullptr);
    const size_t row_size = ggml_row_size(type, n_in);
    for (int r = 0; r < n_out; r++)
    {
        ggml_get_type_traits(type)->to_float(dst + r*row_size, plain + (size_t) r*n_in, n_in);
    }
}

static void make_layer(expert_layer & l, int il, ggml_type type, ggml_type down_type, layout how, const shape & s, std::mt19937 & rng)
{
    const ggml_type up_type = how == MIXED ? GGML_TYPE_F32 : type;
    const size_t gate_row = ggml_row_size(type, s.n_embd);
    const size_t up_row = ggml_row_size(up_type, s.n_embd);
    const size_t down_row = ggml_row_size(down_type, s.n_ff);
    const size_t gate_bytes = gate_row*s.n_ff;
    const size_t up_bytes = up_row*s.n_ff;
    const size_t down_bytes = down_row*s.n_embd;

    //32 in front, so that the matrices do not start on a page
    l.size = 32 + (gate_bytes + up_bytes + down_bytes)*s.n_expert;
    l.memory = ggml_aligned_malloc(l.size);
    char * gate = (char *) l.memory + 32;
    char * up = how == MERGED ? gate + gate_bytes : gate + gate_bytes*s.n_expert;
    char * down = gate + (gate_bytes + up_bytes)*s.n_expert;
    const size_t gate_next = how == MERGED ? 2*gate_bytes : gate_bytes;
    const size_t up_next = how == MERGED ? 2*gate_bytes : up_bytes;

    l.gate.resize((size_t) s.n_embd*s.n_ff*s.n_expert);
    l.up.resize(l.gate.size());
    l.down.resize(l.gate.size());
    for (int e = 0; e < s.n_expert; e++)
    {
        const size_t first = (size_t) e*s.n_embd*s.n_ff;
        make_rows(type, s.n_embd, s.n_ff, gate + e*gate_next, &l.gate[first], rng);
        make_rows(up_type, s.n_embd, s.n_ff, up + e*up_next, &l.up[first], rng);
        make_rows(down_type, s.n_ff, s.n_embd, down + e*down_bytes, &l.down[first], rng);
    }

    l.slot_of.assign(s.n_expert, -1);
    l.t.il = il;
    l.t.n_expert = s.n_expert;
    l.t.n_embd = s.n_embd;
    l.t.n_ff = s.n_ff;
    l.t.gate = { type, s.n_embd, s.n_ff, gate, gate_row, gate_next };
    l.t.up = { up_type, s.n_embd, s.n_ff, up, up_row, up_next };
    l.t.down = { down_type, s.n_ff, s.n_embd, down, down_row, down_bytes };
    l.t.slot_of = l.slot_of.data();
    l.t.misses = misses;
    l.t.host = &l;
}

//shared does not need the block, and the norm stops long chains from overflowing
struct chain
{
    ggml_context_ptr ctx;
    ggml_backend_buffer_ptr buffer;
    ggml_cgraph * graph;
    ggml_tensor * in;
    ggml_tensor * scale;
    std::vector<ggml_tensor *> curs; //The value before each block, and the last one
    std::vector<ggml_tensor *> ids;
    std::vector<ggml_tensor *> weights;
};

static chain make_chain(ggml_backend_t backend, std::vector<expert_layer> & layers, const shape & s, int n_tokens)
{
    chain c;
    c.ctx.reset(ggml_init({ ggml_tensor_overhead()*(32*layers.size() + 64) + ggml_graph_overhead(), nullptr, true }));
    ggml_context * ctx = c.ctx.get();
    c.graph = ggml_new_graph(ctx);
    c.in = ggml_new_tensor_2d(ctx, GGML_TYPE_F32, s.n_embd, n_tokens);
    c.scale = ggml_new_tensor_1d(ctx, GGML_TYPE_F32, s.n_embd);
    ggml_tensor * cur = c.in;
    c.curs.push_back(cur);
    for (auto & l : layers)
    {
        ggml_tensor * ids = ggml_new_tensor_2d(ctx, GGML_TYPE_I32, s.n_used, n_tokens);
        ggml_tensor * weights = ggml_new_tensor_3d(ctx, GGML_TYPE_F32, 1, s.n_used, n_tokens);
        ggml_tensor * x = ggml_rms_norm(ctx, cur, NORM_EPS);
        ggml_tensor * args[] = { x, ids, weights };
        ggml_tensor * block = ggml_custom_4d(ctx, GGML_TYPE_F32, s.n_embd, n_tokens, 1, 1, args, 3, nullptr, GGML_N_TASKS_MAX, const_cast<char *>(GGML_TIER_OP));
        ggml_tier_op_set_layer(block, &l.t);
        ggml_build_forward_expand(c.graph, block);
        ggml_tensor * shared = ggml_mul(ctx, x, c.scale);
        ggml_build_forward_expand(c.graph, shared);
        cur = ggml_add(ctx, ggml_add(ctx, block, shared), x);
        ggml_build_forward_expand(c.graph, cur);
        c.ids.push_back(ids);
        c.weights.push_back(weights);
        c.curs.push_back(cur);
    }
    c.buffer.reset(ggml_backend_alloc_ctx_tensors(ctx, backend));
    GGML_ASSERT(c.buffer);
    return c;
}

static double error_of(const std::vector<double> & want, const std::vector<float> & have)
{
    double diff = 0;
    double sum = 0;
    for (size_t i = 0; i < want.size(); i++)
    {
        diff += (want[i] - have[i])*(want[i] - have[i]);
        sum += want[i]*want[i];
    }
    return std::isfinite(diff) && sum > 0 ? diff/sum : INFINITY;
}

//A fault made on purpose in the next run
struct planted
{
    bool on = false;
    int pick_at = -1;       //This graph picks an expert that does not exist
    int failed_at = -1;
    int wrong_at = -1;
    double seconds = 0;     //Until the caller has the failed graph back
};
static planted fault;

static bool run(ggml_backend_t backend, const ggml_tier_card_i * card_i, ggml_type type, ggml_type down_type, layout how, filling fill, bool pieces,
        const shape & s, unsigned seed)
{
    std::mt19937 rng(seed);
    std::normal_distribution<float> normal(0.0f, 1.0f);
    auto below = [&](int n) { return (int) (rng() % n); };

    std::vector<expert_layer> layers(s.n_layer);
    std::vector<ggml_tier_layer *> list;
    size_t expert_bytes = 0;
    for (int il = 0; il < s.n_layer; il++)
    {
        make_layer(layers[il], il, type, down_type, how, s, rng);
        list.push_back(&layers[il].t);
        expert_bytes = layers[il].size/s.n_expert + 1;
    }
    const int n_room = fill == ALL_HIT ? s.n_expert : s.n_expert*2/3;
    std::vector<int32_t> n_slots(s.n_layer);
    //Sends copies out behind every layer, unless there are as many as in the real model
    const char * words = getenv("GGML_METAL_TIER_TEST");
    const std::string before = words ? words : "";
    if (fill == DURING && s.n_layer < 40) { setenv("GGML_METAL_TIER_TEST", (before + ",all").c_str(), 1); }
    void * tier = card_i->init(ggml_backend_get_device(backend), list.data(), s.n_layer, expert_bytes*s.n_layer*n_room, n_slots.data());
    if (words) { setenv("GGML_METAL_TIER_TEST", before.c_str(), 1); } else { unsetenv("GGML_METAL_TIER_TEST"); }
    if (!tier)
    {
        printf("no tier\n");
        return false;
    }
    for (int il = 0; il < s.n_layer; il++)
    {
        expert_layer & l = layers[il];
        n_slots[il] = std::max(n_slots[il], 0); //-1 without a kernel
        l.expert_in.assign(n_slots[il], -1);
        for (int e = 0; fill == ALL_HIT && n_slots[il] > 0 && e < s.n_expert; e++)
        {
            GGML_ASSERT(n_slots[il] == s.n_expert);
            const int slot = s.n_expert - 1 - e;
            card_i->promote(tier, &l.t, e, slot);
            l.slot_of[e] = slot;
            l.expert_in[slot] = e;
        }
    }
    card_i->flush(tier);

    //Two sets, so that the next graph's inputs are in place before the copies start
    std::vector<chain> chains;
    for (int i = 0; i < 2*GGML_TIER_MAX_TOKENS; i++)
    {
        chains.push_back(make_chain(backend, layers, s, 1 + i%GGML_TIER_MAX_TOKENS));
    }

    //Made first, so that each graph starts right behind the copies
    struct job
    {
        int n_tokens;
        std::vector<float> in, scale;
        std::vector<std::vector<int32_t>> ids;
        std::vector<std::vector<float>> weights;
    };
    std::vector<job> jobs(s.n_graphs);
    for (job & j : jobs)
    {
        j.n_tokens = 1 + below(GGML_TIER_MAX_TOKENS);
        j.in.resize((size_t) s.n_embd*j.n_tokens);
        j.scale.resize(s.n_embd);
        for (float & v : j.in) { v = normal(rng); }
        for (float & v : j.scale) { v = normal(rng); }
        for (int il = 0; il < s.n_layer; il++)
        {
            std::vector<int32_t> ids;
            std::vector<float> weights;
            for (int t = 0; t < j.n_tokens; t++)
            {
                std::vector<int32_t> all(s.n_expert);
                for (int e = 0; e < s.n_expert; e++) { all[e] = e; }
                std::shuffle(all.begin(), all.end(), rng);
                for (int k = 0; k < s.n_used; k++)
                {
                    ids.push_back(all[k]);
                    weights.push_back(fabsf(normal(rng)));
                }
            }
            j.ids.push_back(ids);
            j.weights.push_back(weights);
        }
    }

    double worst = 0;
    int n_bad = 0;
    int n_moves = 0;
    int n_picks = 0;
    int n_shared_layers = 0; //Blocks with both hits and misses
    const auto chain_of = [&](int g) -> chain & { return chains[g%2*GGML_TIER_MAX_TOKENS + jobs[g].n_tokens - 1]; };
    const auto set_inputs = [&](int g)
    {
        const job & j = jobs[g];
        chain & c = chain_of(g);
        ggml_backend_tensor_set(c.in, j.in.data(), 0, ggml_nbytes(c.in));
        ggml_backend_tensor_set(c.scale, j.scale.data(), 0, ggml_nbytes(c.scale));
        for (int il = 0; il < s.n_layer; il++)
        {
            ggml_backend_tensor_set(c.ids[il], j.ids[il].data(), 0, ggml_nbytes(c.ids[il]));
            ggml_backend_tensor_set(c.weights[il], j.weights[il].data(), 0, ggml_nbytes(c.weights[il]));
        }
    };
    //Each block is checked from its own input, since rounding grows through 41 blocks
    const auto check = [&](int g)
    {
        const job & j = jobs[g];
        chain & c = chain_of(g);
        std::vector<float> before((size_t) s.n_embd*j.n_tokens);
        std::vector<float> after(before.size());
        ggml_backend_synchronize(backend);
        ggml_backend_tensor_get(c.in, before.data(), 0, ggml_nbytes(c.in));
        if (before != j.in && n_bad++ < 3)
        {
            printf("graph %d: another graph's input\n", g);
        }
        for (int il = 0; il < s.n_layer; il++)
        {
            ggml_backend_tensor_get(c.curs[il + 1], after.data(), 0, ggml_nbytes(c.curs[il + 1]));
            std::vector<double> want(before.size());
            for (int t = 0; t < j.n_tokens; t++)
            {
                const float * cur = &before[(size_t) t*s.n_embd];
                std::vector<float> x(s.n_embd);
                double square = 0;
                for (int r = 0; r < s.n_embd; r++) { square += (double) cur[r]*cur[r]; }
                const double scale = 1/sqrt(square/s.n_embd + NORM_EPS);
                for (int r = 0; r < s.n_embd; r++) { x[r] = scale*cur[r]; }
                double * out = &want[(size_t) t*s.n_embd];
                for (int k = 0; k < s.n_used; k++) { expert_out(layers[il], j.ids[il][t*s.n_used + k], x.data(), j.weights[il][t*s.n_used + k], out); }
                for (int r = 0; r < s.n_embd; r++) { out[r] += (double) x[r]*j.scale[r] + x[r]; }
            }
            const double err = error_of(want, after);
            worst = std::max(worst, err);
            if (!(err < 1e-9) && fault.wrong_at < 0) { fault.wrong_at = g; }
            if (!(err < 1e-9) && n_bad++ < 3)
            {
                printf("graph %d with %d tokens, block %d: error %.3g\n", g, j.n_tokens, il, err);
            }
            before = after;
        }
    };
    //Breaks it on purpose: the old expert keeps its slot while it is overwritten
    const bool late_eviction = getenv("TEST_LATE_EVICTION") != nullptr;
    //The same: an expert evicted while its copy waited still gets its slot
    const bool late_loss = getenv("TEST_LATE_LOSS") != nullptr;
    int n_twice = 0;
    struct move { int il; int e; int old; int slot; };
    std::vector<move> on_the_way;
    bool sent_as_meant = true;
    //Reads and writes wait for the card, so in pairs the copies meet the end of a graph
    const bool pairs = fill == DURING;
    if (fault.pick_at >= 0) { jobs[fault.pick_at].ids[s.n_layer/2][1] = s.n_expert + 5; }
    set_inputs(0);
    if (pairs && s.n_graphs > 1) { set_inputs(1); }
    for (int g = 0; g < s.n_graphs; g++)
    {
        const job & j = jobs[g];
        chain & c = chain_of(g);
        for (int il = 0; il < s.n_layer; il++)
        {
            int n_hits = 0;
            for (int32_t id : j.ids[il]) { n_hits += id < s.n_expert && layers[il].slot_of[id] >= 0; }
            n_picks += j.ids[il].size();
            n_shared_layers += n_hits > 0 && n_hits < (int) j.ids[il].size();
            layers[il].expected_ids = j.ids[il];
        }

        const int n_nodes = ggml_graph_n_nodes(c.graph);
        const int64_t t_start = ggml_time_us();
        bool failed = false;
        for (int i0 = 0; i0 < n_nodes; )
        {
            const int i1 = pieces ? std::min(n_nodes, i0 + 1 + below(5)) : n_nodes;
            ggml_cgraph part = ggml_graph_view(c.graph, i0, i1);
            if (ggml_backend_graph_compute_async(backend, &part) != GGML_STATUS_SUCCESS)
            {
                failed = true;
                if (fault.on) { break; }
                printf("a graph failed\n");
                return false;
            }
            if (pieces) { ggml_backend_synchronize(backend); }
            i0 = i1;
        }
        if (failed)
        {
            ggml_backend_synchronize(backend);
            fault.failed_at = g;
            fault.seconds = (ggml_time_us() - t_start)/1e6;
            break;
        }
        //The next inputs go in while the end of this graph runs
        if (!pairs)
        {
            if (g > 0) { check(g - 1); }
            if (g + 1 < s.n_graphs) { set_inputs(g + 1); }
        }

        //The first layer comes last, so that the next graph wants the newest copies first
        for (int il = s.n_layer - 1; il >= 0 && fill == CHANGING; il--)
        {
            expert_layer & l = layers[il];
            //An expert just used must stay, the graph may still be running
            const auto used = [&](int e) { return std::find(j.ids[il].begin(), j.ids[il].end(), e) != j.ids[il].end(); };
            for (int m = 0; m < 6 && n_slots[il] > 0; m++)
            {
                const int e = below(s.n_expert);
                const int slot = below(n_slots[il]);
                const int old = l.expert_in[slot];
                if (l.slot_of[e] >= 0 || (old >= 0 && used(old)))
                {
                    continue;
                }
                if (old >= 0) { l.slot_of[old] = -1; }
                card_i->promote(tier, &l.t, e, slot);
                l.slot_of[e] = slot;
                l.expert_in[slot] = e;
                n_moves++;
            }
        }
        if (fill == DURING)
        {
            const int n_sent = (int) on_the_way.size() - card_i->waiting(tier);
            sent_as_meant = sent_as_meant && n_sent >= 0 && (g == 0 || n_sent > 0);
            for (int i = 0; i < n_sent; i++)
            {
                const move & m = on_the_way[i];
                if (late_eviction && m.old >= 0) { layers[m.il].slot_of[m.old] = -1; }
                //Evicted while it waited, the slot is that of a later copy
                const bool lost = !late_loss && std::any_of(on_the_way.begin() + i + 1, on_the_way.end(), [&](const move & o) { return o.il == m.il && o.slot == m.slot; });
                if (!lost) { layers[m.il].slot_of[m.e] = m.slot; }
            }
            on_the_way.erase(on_the_way.begin(), on_the_way.begin() + n_sent);
            //Any expert may go, even one the running graph uses
            for (int il = 0; il < s.n_layer; il++)
            {
                expert_layer & l = layers[il];
                for (int m = 0; m < 4 && n_slots[il] > 0; m++)
                {
                    const int e = below(s.n_expert);
                    const int slot = below(n_slots[il]);
                    const int old = l.expert_in[slot];
                    const bool twice = std::any_of(on_the_way.begin(), on_the_way.end(), [&](const move & o) { return o.il == il && o.slot == slot; });
                    //In or on its way already, or too long a queue
                    if (std::find(l.expert_in.begin(), l.expert_in.end(), e) != l.expert_in.end() || on_the_way.size() > 60)
                    {
                        continue;
                    }
                    n_twice += twice;
                    if (old >= 0 && !late_eviction) { l.slot_of[old] = -1; }
                    card_i->promote(tier, &l.t, e, slot);
                    l.expert_in[slot] = e;
                    on_the_way.push_back({ il, e, old, slot });
                    n_moves++;
                }
            }
            card_i->flush_later(tier);
            if (g%2 == 1)
            {
                for (int k = g - 1; k <= g; k++) { check(k); }
                for (int k = g + 1; k <= g + 2 && k < s.n_graphs; k++) { set_inputs(k); }
            }
            continue;
        }
        card_i->flush(tier);
    }
    if (!fault.on && (!pairs || s.n_graphs%2 == 1)) { check(s.n_graphs - 1); }

    if (fault.on)
    {
        chains.clear();
        card_i->free(tier); //The experts stay, the card may still read them
        return false;
    }

    int n_done = 0;
    int n_wrong = 0;
    bool calls_ok = true;
    for (auto & l : layers)
    {
        n_done += l.n_done;
        n_wrong += l.n_wrong_picks;
        calls_ok = calls_ok && l.n_calls == s.n_graphs;
    }
    const char * hows[] = { "merged", "separate", "two types" };
    const char * fills[] = { "changing slots", "all hit", "none hit", "copies beside" };
    //The test has to have tested what it says
    const bool as_meant = n_slots[0] == 0 || (fill == ALL_HIT ? n_done == 0 : fill == NONE_HIT ? n_done == n_picks : n_moves > 0 && n_shared_layers > 0 && (fill != DURING || n_twice > 0));
    const bool ok = n_bad == 0 && n_wrong == 0 && calls_ok && as_meant && sent_as_meant;
    printf("%-8s %-9s %-14s %-9s %3d slots, %5d moves, %5.1f%% hits, %4d of %d blocks shared, worst error %.2g: %s\n", ggml_type_name(type), hows[how], fills[fill],
        pieces ? "in pieces" : "whole", n_slots[0], n_moves, 100.0*(n_picks - n_done)/n_picks, n_shared_layers, s.n_layer*s.n_graphs, worst,
        !ok ? "FAIL" : n_slots[0] == 0 ? "ok, no kernel" : "ok");
    if (fill == DURING) { printf("         %d times a slot was queued again while its copy waited\n", n_twice); }
    if (n_wrong || !calls_ok) { printf("misses() saw wrong picks %d times, calls %s\n", n_wrong, calls_ok ? "right" : "wrong"); }

    chains.clear();
    card_i->free(tier);
    for (auto & l : layers)
    {
        ggml_aligned_free(l.memory, l.size);
    }
    return ok;
}

//Only a copy that says it is done and then fails may spoil one graph
//One case for each process, macOS ignores what a process sends after an error
static bool run_failure(ggml_backend_dev_t dev, const ggml_tier_card_i * card_i, int n_case)
{
    const struct { const char * name; const char * test; int pick_at; filling fill; double most_s; int late; } cases[] =
    {
        { "copies fail",                                "badcopy=6",       -1, CHANGING, 60, 0 },
        { "copies fail beside a graph",                 "badcopy=6",       -1, DURING,   60, 0 },
        { "copies fail after they said they were done", "badcopy=6,early", -1, CHANGING, 60, 1 },
        { "the same beside a graph",                    "badcopy=6,early", -1, DURING,   60, 1 },
        { "a pick is no expert",                        nullptr,            6, CHANGING, 2,  0 },
        { "a job never ends",                           "stuck=6",         -1, CHANGING, 2,  0 },
    };
    const auto & c = cases[n_case];
    shape s;
    s.n_graphs = 30;
    ggml_backend_ptr backend(ggml_backend_dev_init(dev, nullptr));
#ifndef _WIN32
    if (c.test) { setenv("GGML_METAL_TIER_TEST", c.test, 1); }
#endif
    fault.on = true;
    fault.pick_at = c.pick_at;
    run(backend.get(), card_i, GGML_TYPE_F32, GGML_TYPE_F32, MERGED, c.fill, false, s, 900 + n_case);
    //Batch 6 of the copies goes out by graph 7
    const bool ok = fault.failed_at >= 1 && fault.failed_at <= 8 && fault.seconds < c.most_s && (fault.wrong_at < 0 || fault.failed_at - fault.wrong_at <= c.late);
    printf("%-44s graph %2d failed, first wrong result %2d, told after %5.2f s: %s\n", c.name, fault.failed_at, fault.wrong_at, fault.seconds, ok ? "ok" : "FAIL");
    return ok;
}

//Nothing is read between the graphs, so one late or missing input shows at the end
static bool run_inputs(ggml_backend_t backend, const ggml_tier_card_i * card_i, bool with_block, int n_graphs, unsigned seed)
{
    const int n_inputs = 18;
    shape s;
    s.n_layer = 1;
    std::mt19937 rng(seed);
    std::normal_distribution<float> normal(0.0f, 1.0f);

    std::vector<expert_layer> layers(1);
    expert_layer & l = layers[0];
    make_layer(l, 0, GGML_TYPE_F32, GGML_TYPE_F32, MERGED, s, rng);
    ggml_tier_layer * list[] = { &l.t };
    int32_t n_slots = 0;
    void * tier = card_i->init(ggml_backend_get_device(backend), list, 1, (l.size/s.n_expert + 1)*s.n_expert, &n_slots);
    for (int e = 0; e < std::min(n_slots, s.n_expert); e += 2)
    {
        card_i->promote(tier, &l.t, e, e);
        l.slot_of[e] = e;
    }
    card_i->flush(tier);

    ggml_backend_ptr cpu(ggml_backend_init_by_type(GGML_BACKEND_DEVICE_TYPE_CPU, nullptr));
    ggml_backend_t both[] = { backend, cpu.get() };
    ggml_backend_sched_ptr sched(ggml_backend_sched_new(both, nullptr, 2, GGML_DEFAULT_GRAPH_SIZE, false, true));

    ggml_context_ptr kept(ggml_init({ 4*ggml_tensor_overhead(), nullptr, true }));
    ggml_tensor * total = ggml_new_tensor_1d(kept.get(), GGML_TYPE_F32, s.n_embd);
    ggml_backend_buffer_ptr kept_buffer(ggml_backend_alloc_ctx_tensors(kept.get(), backend));
    std::vector<double> want(s.n_embd, 0.0);
    std::vector<float> zeros(s.n_embd, 0.0f);
    ggml_backend_tensor_set(total, zeros.data(), 0, ggml_nbytes(total));

    ggml_context_ptr ctx(ggml_init({ 256*ggml_tensor_overhead() + ggml_graph_overhead(), nullptr, true }));
    ggml_cgraph * graph = ggml_new_graph(ctx.get());
    std::vector<ggml_tensor *> in;
    ggml_tensor * sum = nullptr;
    for (int i = 0; i < n_inputs; i++)
    {
        in.push_back(ggml_new_tensor_1d(ctx.get(), GGML_TYPE_F32, s.n_embd));
        ggml_set_input(in.back());
        ggml_tensor * scaled = ggml_scale(ctx.get(), in.back(), 0.1f*(i + 1));
        sum = sum ? ggml_add(ctx.get(), sum, scaled) : scaled;
    }
    ggml_tensor * ids = ggml_new_tensor_2d(ctx.get(), GGML_TYPE_I32, s.n_used, 1);
    ggml_tensor * weights = ggml_new_tensor_3d(ctx.get(), GGML_TYPE_F32, 1, s.n_used, 1);
    if (with_block)
    {
        ggml_set_input(ids);
        ggml_set_input(weights);
        ggml_tensor * args[] = { sum, ids, weights };
        sum = ggml_custom_4d(ctx.get(), GGML_TYPE_F32, s.n_embd, 1, 1, 1, args, 3, nullptr, GGML_N_TASKS_MAX, const_cast<char *>(GGML_TIER_OP));
        ggml_tier_op_set_layer(sum, &l.t);
    }
    ggml_build_forward_expand(graph, ggml_cpy(ctx.get(), ggml_add(ctx.get(), ggml_scale(ctx.get(), total, 0.99f), sum), total));
    if (!ggml_backend_sched_alloc_graph(sched.get(), graph))
    {
        printf("inputs: no memory for the graph\n");
        return false;
    }

    std::vector<std::vector<float>> values(n_inputs, std::vector<float>(s.n_embd));
    int64_t us = 0;
    for (int g = 0; g < n_graphs; g++)
    {
        std::vector<float> x(s.n_embd, 0.0f);
        for (int i = 0; i < n_inputs; i++)
        {
            for (float & v : values[i]) { v = normal(rng); }
            for (int r = 0; r < s.n_embd; r++) { x[r] += 0.1f*(i + 1)*values[i][r]; }
        }
        std::vector<int32_t> picks(s.n_used);
        std::vector<float> scales(s.n_used);
        std::vector<double> out(s.n_embd, 0.0);
        for (int k = 0; k < s.n_used; k++)
        {
            picks[k] = (rng()%(s.n_expert/s.n_used))*s.n_used + k;
            scales[k] = fabsf(normal(rng));
            if (with_block) { expert_out(l, picks[k], x.data(), scales[k], out.data()); }
        }
        for (int r = 0; r < s.n_embd; r++) { want[r] = 0.99*want[r] + (with_block ? out[r] : x[r]); }
        l.expected_ids = picks;

        const int64_t t0 = ggml_time_us();
        for (int i = 0; i < n_inputs; i++) { ggml_backend_tensor_set(in[i], values[i].data(), 0, ggml_nbytes(in[i])); }
        if (with_block)
        {
            ggml_backend_tensor_set(ids, picks.data(), 0, ggml_nbytes(ids));
            ggml_backend_tensor_set(weights, scales.data(), 0, ggml_nbytes(weights));
        }
        if (ggml_backend_sched_graph_compute_async(sched.get(), graph) != GGML_STATUS_SUCCESS)
        {
            printf("inputs: a graph failed\n");
            return false;
        }
        for (int i = 0; i < n_inputs; i++) { memset(in[i]->data, 0xff, ggml_nbytes(in[i])); } //The call must have copied them
        us += ggml_time_us() - t0;
    }
    ggml_backend_sched_synchronize(sched.get());
    std::vector<float> have(s.n_embd);
    ggml_backend_tensor_get(total, have.data(), 0, ggml_nbytes(total));
    const double err = error_of(want, have);
    const bool ok = err < 1e-9 && l.n_wrong_picks == 0;
    printf("%d inputs a graph, %s, %d graphs, %d splits, %.3f ms a graph, error %.2g: %s\n", n_inputs + 2*with_block, with_block ? "with a block" : "no block",
        n_graphs, ggml_backend_sched_get_n_splits(sched.get()), us/1000.0/n_graphs, err, ok ? "ok" : "FAIL");

    sched.reset();
    card_i->free(tier);
    ggml_aligned_free(l.memory, l.size);
    return ok;
}

int main(int argc, char ** argv)
{
    setvbuf(stdout, nullptr, _IOLBF, 0);
#ifndef _WIN32
    alarm(getenv("TEST_SECONDS") ? atoi(getenv("TEST_SECONDS")) : 600); //A hang is a failure
#endif
    ggml_backend_load_all();
    ggml_backend_dev_t dev = ggml_backend_dev_by_type(GGML_BACKEND_DEVICE_TYPE_GPU);
    const auto proc = dev ? (ggml_tier_card_proc_t) ggml_backend_reg_get_proc_address(ggml_backend_dev_backend_reg(dev), GGML_TIER_CARD_PROC) : nullptr;
    if (!proc || !proc())
    {
        printf("no card with a tier here, nothing tested\n");
        return 0;
    }
    if (argc > 1 && std::string(argv[1]) == "failures")
    {
        if (argc > 2) { return run_failure(dev, proc(), atoi(argv[2])) ? 0 : 1; }
        bool noticed = true;
        for (int i = 0; i < 6; i++)
        {
            noticed = system(("\"" + std::string(argv[0]) + "\" failures " + std::to_string(i)).c_str()) == 0 && noticed;
        }
        printf("%s\n", noticed ? "all ok" : "FAILED");
        return noticed ? 0 : 1;
    }
    ggml_backend_ptr backend(ggml_backend_dev_init(dev, nullptr));

    bool ok = true;
    if (argc < 2 || std::string(argv[1]) == "inputs")
    {
        const int n_graphs = argc > 2 ? atoi(argv[2]) : 500;
        ok = run_inputs(backend.get(), proc(), false, n_graphs, 77) && ok;
        ok = run_inputs(backend.get(), proc(), true, n_graphs, 78) && ok;
        if (argc > 1)
        {
            printf("%s\n", ok ? "all ok" : "FAILED");
            return ok ? 0 : 1;
        }
    }

    std::vector<ggml_type> types = { GGML_TYPE_F32, GGML_TYPE_Q4_K, GGML_TYPE_Q5_K, GGML_TYPE_Q6_K, GGML_TYPE_IQ4_XS };
    shape s;
    if (argc > 1)
    {
        types.clear();
        for (int t = 0; t < GGML_TYPE_COUNT; t++)
        {
            if (ggml_type_name((ggml_type) t) && std::string(ggml_type_name((ggml_type) t)) == argv[1]) { types.push_back((ggml_type) t); }
        }
    }
    int * fields[] = { &s.n_embd, &s.n_ff, &s.n_expert, &s.n_used, &s.n_layer, &s.n_graphs };
    for (int i = 2; i < argc && i < 8; i++)
    {
        *fields[i - 2] = atoi(argv[i]);
    }

    ok = ok && !types.empty();
    unsigned seed = 1;
    for (ggml_type type : types)
    {
        shape one = s;
        if (type != GGML_TYPE_F32 && argc < 3)
        {
            one.n_embd = 512;
            one.n_ff = 256;
            one.n_graphs = 12;
            one.n_layer = 3;
        }
        for (layout how : { MERGED, SEPARATE, MIXED })
        {
            ok = run(backend.get(), proc(), type, how == MIXED ? GGML_TYPE_F32 : type, how, CHANGING, false, one, seed++) && ok;
        }
        ok = run(backend.get(), proc(), type, type, MERGED, ALL_HIT, false, one, seed++) && ok;
        ok = run(backend.get(), proc(), type, type, MERGED, NONE_HIT, false, one, seed++) && ok;
        ok = run(backend.get(), proc(), type, type, MERGED, CHANGING, true, one, seed++) && ok;
        ok = run(backend.get(), proc(), type, type, MERGED, DURING, false, one, seed++) && ok;
    }
    if (argc < 2)
    {
        //Experts of 12 MiB, so that the copies still run when the next graph starts
        shape big = s;
        big.n_embd = 2048;
        big.n_ff = 512;
        big.n_expert = 12;
        big.n_used = 2;
        big.n_layer = 3;
        big.n_graphs = 30;
        ok = run(backend.get(), proc(), GGML_TYPE_F32, GGML_TYPE_F32, MERGED, CHANGING, false, big, seed++) && ok;
        ok = run(backend.get(), proc(), GGML_TYPE_F32, GGML_TYPE_F32, MERGED, DURING, false, big, seed++) && ok;
        //As many blocks as the real model, a queue with 64 unfinished jobs blocks its caller
        shape deep = s;
        deep.n_layer = 41;
        deep.n_graphs = 20;
        ok = run(backend.get(), proc(), GGML_TYPE_F32, GGML_TYPE_F32, MERGED, CHANGING, false, deep, seed++) && ok;
        ok = run(backend.get(), proc(), GGML_TYPE_F32, GGML_TYPE_F32, MERGED, DURING, false, deep, seed++) && ok;
        ok = run(backend.get(), proc(), GGML_TYPE_F32, GGML_TYPE_F32, SEPARATE, ALL_HIT, false, deep, seed++) && ok;
    }
    printf("%s\n", ok ? "all ok" : "FAILED");
    return ok ? 0 : 1;
}
