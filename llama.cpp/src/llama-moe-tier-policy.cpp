//Picks the experts that get a slot, by their misses or their fading uses
#include "llama-moe-tier-policy.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <sstream>

static constexpr int32_t FREE_MISSES = 6; //Up to here the processor is done before the card is, so a hit saves nothing
static constexpr float   BUSY_KEEP   = 0.95f; //Share of a layer's busy average that is left after a graph

struct llama_moe_tier_policy::impl {
    struct expert {
        int64_t last   = 0;
        int64_t graph  = -1; //Of the last pick or promotion
        int32_t slot   = -1;
        int32_t misses = 0;  //0 when it is not remembered
        float   uses   = 0;  //Fading, as of graph uses_at
        int64_t uses_at = 0;
    };

    struct layer {
        std::vector<expert>  experts;
        std::vector<int32_t> free_slots; //The next one last
        int32_t              n_slots      = 0;
        int32_t              n_remembered = 0;
        int32_t              n_missed     = 0; //Since the last plan()
        float                busy         = 0; //Share of the recent graphs with more than FREE_MISSES misses
    };

    struct candidate {
        int32_t layer;
        int32_t expert;
        float   worth;
        int64_t last;
    };

    std::vector<layer>     layers;
    std::vector<candidate> candidates;
    llama_moe_tier_rule    rule;
    int64_t                time              = 0;
    int64_t                graph             = 0;

    std::vector<float> fade; //What is left of a use after so many graphs

    float uses(const expert & e) const {
        const size_t age = graph - e.uses_at;
        return age < fade.size() ? e.uses*fade[age] : 0.0f;
    }

    template <typename F>
    static int32_t oldest(const layer & l, F fit) {
        int32_t best = -1;
        for (size_t e = 0; e < l.experts.size(); ++e) {
            if (fit(l.experts[e]) && (best < 0 || l.experts[e].last < l.experts[best].last)) {
                best = e;
            }
        }
        return best;
    }

    template <typename F>
    int32_t least_used(const layer & l, F fit) const {
        int32_t best      = -1;
        float   best_uses = 0;
        for (size_t e = 0; e < l.experts.size(); ++e) {
            const auto & x = l.experts[e];
            if (!fit(x)) {
                continue;
            }
            const float n = uses(x);
            if (best < 0 || n < best_uses || (n == best_uses && x.last < l.experts[best].last)) {
                best      = e;
                best_uses = n;
            }
        }
        return best;
    }

    //Forgets the oldest missed expert when there are more of them than slots
    void missed(layer & l, expert & e, int32_t n) {
        const bool is_new = e.misses == 0;
        e.misses += n;
        if (is_new && ++l.n_remembered > l.n_slots) {
            l.experts[oldest(l, [](const expert & o) { return o.misses > 0; })].misses = 0;
            l.n_remembered--;
        }
    }
};

static llama_moe_tier_rule rule_of(int32_t misses) {
    llama_moe_tier_rule rule;
    rule.misses = misses;
    return rule;
}

llama_moe_tier_policy::llama_moe_tier_policy(const std::vector<int32_t> & n_slots, int32_t n_expert, int32_t misses_to_promote) :
    llama_moe_tier_policy(n_slots, n_expert, rule_of(misses_to_promote)) {}

llama_moe_tier_policy::llama_moe_tier_policy(const std::vector<int32_t> & n_slots, int32_t n_expert, const llama_moe_tier_rule & rule) : pimpl(new impl) {
    pimpl->rule = rule;
    pimpl->rule.misses       = std::max(rule.misses, 1);
    pimpl->rule.misses_first = rule.misses_first > 0 ? rule.misses_first : pimpl->rule.misses;
    if (rule.lead > 0) {
        const float half_life = std::max(rule.half_life, 0.1f);
        for (float left = 1; left > 1e-4f && pimpl->fade.size() < 4096; left = std::exp2(-(float) pimpl->fade.size()/half_life)) {
            pimpl->fade.push_back(left);
        }
    }
    for (const int32_t n : n_slots) {
        impl::layer l;
        l.experts.resize(n_expert);
        l.n_slots = std::min(std::max(n, 0), n_expert);
        for (int32_t slot = l.n_slots - 1; slot >= 0; --slot) {
            l.free_slots.push_back(slot);
        }
        pimpl->layers.push_back(std::move(l));
    }
}

llama_moe_tier_policy::~llama_moe_tier_policy() = default;

void llama_moe_tier_policy::seen(int32_t layer, const int32_t * ids, int32_t n_ids) {
    auto & l = pimpl->layers[layer];
    for (int32_t i = 0; i < n_ids; ++i) {
        if (ids[i] < 0 || ids[i] >= (int32_t) l.experts.size()) {
            continue;
        }
        auto & e = l.experts[ids[i]];
        e.last  = ++pimpl->time;
        e.graph = pimpl->graph;
        if (pimpl->rule.lead > 0) {
            e.uses    = pimpl->uses(e) + 1;
            e.uses_at = pimpl->graph;
        }
        if (e.slot >= 0 || l.n_slots == 0) {
            continue;
        }
        l.n_missed++;
        pimpl->missed(l, e, 1);
    }
}

std::vector<llama_moe_tier_move> llama_moe_tier_policy::plan(int32_t max_moves) {
    impl & p = *pimpl;
    const bool lead = p.rule.lead > 0;

    p.candidates.clear();
    for (size_t il = 0; il < p.layers.size(); ++il) {
        auto & l = p.layers[il];
        const int32_t misses = l.free_slots.empty() ? p.rule.misses : p.rule.misses_first;
        l.busy = l.busy*BUSY_KEEP + (l.n_missed > FREE_MISSES ? 1.0f - BUSY_KEEP : 0.0f);
        l.n_missed = 0;
        for (size_t e = 0; l.n_remembered > 0 && e < l.experts.size(); ++e) {
            const auto & x = l.experts[e];
            if (x.misses < misses) {
                continue;
            }
            const float worth = lead ? p.uses(x)*l.busy : (float) x.misses;
            if (lead && worth <= p.rule.lead && l.free_slots.empty()) {
                continue;
            }
            p.candidates.push_back({ (int32_t) il, (int32_t) e, worth, x.last });
        }
    }
    std::sort(p.candidates.begin(), p.candidates.end(), [](const impl::candidate & a, const impl::candidate & b) {
        return a.worth != b.worth ? a.worth > b.worth : a.last > b.last;
    });

    std::vector<llama_moe_tier_move> moves;
    for (const auto & c : p.candidates) {
        if ((int32_t) moves.size() >= max_moves) {
            break;
        }
        auto & l = p.layers[c.layer];
        llama_moe_tier_move move = { c.layer, c.expert, -1, -1 };
        if (!l.free_slots.empty()) {
            move.slot = l.free_slots.back();
            l.free_slots.pop_back();
        } else if (l.experts[c.expert].misses < p.rule.misses) {
            continue; //Only good enough for an empty slot, and this call used the last one
        } else {
            //Never one of this call or of the last graph, which may still be running on the card
            const auto may_go = [&](const impl::expert & o) { return o.slot >= 0 && o.graph != p.graph; };
            move.evicted = lead ? p.least_used(l, may_go) : impl::oldest(l, may_go);
            if (move.evicted < 0) {
                continue;
            }
            if (lead && (p.uses(l.experts[c.expert]) - p.uses(l.experts[move.evicted]))*l.busy <= p.rule.lead) {
                continue;
            }
            move.slot = l.experts[move.evicted].slot;
            l.experts[move.evicted].slot = -1;
        }
        auto & e = l.experts[c.expert];
        e.slot   = move.slot;
        e.misses = 0;
        e.graph  = p.graph;
        l.n_remembered--;
        moves.push_back(move);
    }
    p.graph++;
    return moves;
}

//The file has a head line and a line of experts for each layer, the least recently used first
static std::string head_line(uint64_t key) {
    char line[64];
    snprintf(line, sizeof(line), "moe-tier 1 %016llx", (unsigned long long) key);
    return line;
}

bool llama_moe_tier_policy::save(const std::string & path, uint64_t key) const {
    std::ostringstream text;
    text << head_line(key) << " " << pimpl->layers.size() << "\n";
    for (const auto & l : pimpl->layers) {
        std::vector<std::pair<int64_t, int32_t>> kept;
        for (size_t e = 0; e < l.experts.size(); ++e) {
            if (l.experts[e].slot >= 0) {
                kept.push_back({ l.experts[e].last, (int32_t) e });
            }
        }
        std::sort(kept.begin(), kept.end());
        text << kept.size();
        for (const auto & k : kept) {
            text << " " << k.second;
        }
        text << "\n";
    }
    //Renamed when complete, so that a killed process leaves no half file
    const std::string part = path + ".part";
    {
        std::ofstream file(part, std::ios::binary | std::ios::trunc);
        file << text.str();
        file.close();
        if (!file) {
            return false;
        }
    }
    std::error_code error;
    std::filesystem::rename(part, path, error);
    return !error;
}

bool llama_moe_tier_policy::load(const std::string & path, uint64_t key) {
    std::ifstream file(path, std::ios::binary);
    std::string line;
    if (!file || !std::getline(file, line) || line != head_line(key) + " " + std::to_string(pimpl->layers.size())) {
        return false;
    }
    std::vector<std::vector<int32_t>> kept;
    for (const auto & l : pimpl->layers) {
        std::istringstream words;
        size_t n = 0;
        if (!std::getline(file, line) || !(words.str(line), words >> n) || n > l.experts.size()) {
            return false;
        }
        std::vector<int32_t> experts(n);
        std::vector<bool>    taken(l.experts.size(), false);
        for (int32_t & e : experts) {
            if (!(words >> e) || e < 0 || e >= (int32_t) l.experts.size() || taken[e]) {
                return false;
            }
            taken[e] = true;
        }
        kept.push_back(std::move(experts));
    }
    for (size_t il = 0; il < kept.size(); ++il) {
        auto & l = pimpl->layers[il];
        for (const int32_t id : kept[il]) {
            auto & e = l.experts[id];
            e.last = ++pimpl->time;
            if (e.slot < 0 && l.n_slots > 0) {
                pimpl->missed(l, e, pimpl->rule.misses);
            }
        }
    }
    return true;
}
