//Tests the expert tier's policy, thread pool and bookkeeping, with no model or card

#include "../src/llama-model.h"
#include "../src/llama-moe-tier.h"
#include "../src/llama-moe-tier-host.h"
#include "../src/llama-moe-tier-policy.h"

#include "../ggml/src/ggml-backend-impl.h"

#include "ggml-cpp.h"
#include "ggml-cpu.h"
#include "ggml-tier.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <map>
#include <random>
#include <set>
#include <sstream>
#include <string>
#include <vector>

static int n_bad = 0;

static void check(bool ok, const char * what)
{
    if (!ok)
    {
        printf("FAILED: %s\n", what);
        n_bad++;
    }
}

//Repeats the moves as the tier does and checks them
struct slots_mirror
{
    std::vector<std::vector<int32_t>> slot_of;
    std::vector<std::vector<int32_t>> expert_in;
    std::vector<std::set<int32_t>>    last_graph; //Experts picked in the graph that just ended
    bool ok = true;

    slots_mirror(const std::vector<int32_t> & n_slots, int32_t n_expert)
    {
        for (const int32_t n : n_slots)
        {
            slot_of.emplace_back(n_expert, -1);
            expert_in.emplace_back(n, -1);
        }
        last_graph.resize(n_slots.size());
    }

    void apply(const std::vector<llama_moe_tier_move> & moves)
    {
        for (const auto & m : moves)
        {
            auto & slots = slot_of[m.layer];
            auto & in    = expert_in[m.layer];
            ok = ok && m.slot >= 0 && m.slot < (int32_t) in.size() && slots[m.expert] == -1;
            ok = ok && in[m.slot] == m.evicted;
            ok = ok && (m.evicted < 0 || last_graph[m.layer].count(m.evicted) == 0);
            if (!ok)
            {
                return;
            }
            if (m.evicted >= 0)
            {
                slots[m.evicted] = -1;
            }
            in[m.slot]      = m.expert;
            slots[m.expert] = m.slot;
        }
        for (size_t il = 0; il < slot_of.size(); ++il)
        {
            std::set<int32_t> used;
            for (const int32_t s : slot_of[il])
            {
                ok = ok && (s < 0 || used.insert(s).second);
            }
            last_graph[il].clear();
        }
    }
};

static void test_random_graphs(const llama_moe_tier_rule & rule)
{
    std::mt19937 rng(1);
    const std::vector<int32_t> n_slots = { 5, 0, 17, 64 };
    llama_moe_tier_policy policy(n_slots, 64, rule);
    slots_mirror mirror(n_slots, 64);
    size_t n_moves = 0;
    for (int graph = 0; graph < 20000 && mirror.ok; ++graph)
    {
        for (size_t il = 0; il < n_slots.size(); ++il)
        {
            int32_t ids[16];
            for (int32_t & id : ids)
            {
                id = std::min(rng()%64, rng()%64);
                mirror.last_graph[il].insert(id);
            }
            policy.seen(il, ids, 16);
        }
        const int32_t most = rng()%12;
        const auto moves = policy.plan(most);
        check((int32_t) moves.size() <= most, "never more than max_moves");
        n_moves += moves.size();
        mirror.apply(moves);
    }
    check(mirror.ok && n_moves > 1000, "20,000 random graphs: every move makes sense and no slot is held twice");
}

static void test_policy()
{
    {
        llama_moe_tier_policy policy({ 2 }, 8, 3);
        const int32_t a[] = { 1, 2 };
        policy.seen(0, a, 2);
        check(policy.plan(8).empty(), "nothing is promoted on its first miss");
        policy.seen(0, a, 2);
        check(policy.plan(8).empty(), "nothing is promoted on its second miss");
        policy.seen(0, a, 2);
        const auto one = policy.plan(1);
        check(one.size() == 1 && one[0].evicted == -1, "the third miss promotes, and max_moves holds");
        const auto two = policy.plan(8);
        check(two.size() == 1 && two[0].expert != one[0].expert && two[0].slot != one[0].slot, "what did not fit comes next");

        const int32_t b[] = { 1, 3, 3, 3 };
        policy.seen(0, b, 4);
        const auto three = policy.plan(8);
        check(three.size() == 1 && three[0].expert == 3 && three[0].evicted == 2, "the least recently used makes way");

        const int32_t c[] = { 1, 3, 4, 4, 4 };
        policy.seen(0, c, 5);
        check(policy.plan(8).empty(), "no expert of the last graph makes way");
    }
    {
        llama_moe_tier_policy policy({ 0, 1 }, 4, 3);
        const int32_t a[] = { 0, 0, 0, 0 };
        policy.seen(0, a, 4);
        check(policy.plan(8).empty(), "a layer without slots is left alone");
        const int32_t b[] = { 2, 2, 2 };
        policy.seen(1, b, 3);
        const auto moves = policy.plan(8);
        check(moves.size() == 1 && moves[0].layer == 1 && moves[0].expert == 2, "its neighbour with a slot is not");
    }
    {
        //A card without kernels for any of the types
        llama_moe_tier_policy policy(std::vector<int32_t>(41, 0), 256, 3);
        bool none = true;
        for (int graph = 0; graph < 100; ++graph)
        {
            for (int32_t il = 0; il < 41; ++il)
            {
                const int32_t ids[] = { graph%3, 7, 255, 7 };
                policy.seen(il, ids, 4);
            }
            none = none && policy.plan(1 << 30).empty();
        }
        check(none, "without any slots nothing is ever promoted");
    }
    {
        llama_moe_tier_rule rule;
        rule.misses       = 3;
        rule.misses_first = 1;
        llama_moe_tier_policy policy({ 1 }, 8, rule);
        const int32_t a[] = { 5 };
        policy.seen(0, a, 1);
        check(policy.plan(8).size() == 1, "an empty slot takes the first miss when told to");
        const int32_t b[] = { 6, 6 };
        policy.seen(0, b, 2);
        check(policy.plan(8).empty(), "a full layer waits for the third miss");
        policy.seen(0, b, 1);
        const auto moves = policy.plan(8);
        check(moves.size() == 1 && moves[0].expert == 6 && moves[0].evicted == 5, "and then promotes");
    }
    {
        llama_moe_tier_rule rule;
        rule.misses       = 3;
        rule.misses_first = 1;
        llama_moe_tier_policy policy({ 4 }, 32, rule);
        const int32_t a[] = { 0, 1, 2 };
        policy.seen(0, a, 3);
        check(policy.plan(8).size() == 3, "three of four slots are filled");
        const int32_t b[] = { 10, 11, 12, 13 };
        policy.seen(0, b, 4);
        const auto moves = policy.plan(8);
        check(moves.size() == 1 && moves[0].evicted == -1, "the last empty slot takes one first miss, and the others evict nothing");
    }
    {
        //Expert 1 has the slot, then 2 takes turns with it while 10 and up keep the layer busy
        const auto promoted = [](int picks)
        {
            llama_moe_tier_rule rule;
            rule.misses    = 3;
            rule.lead      = 3;
            rule.half_life = 8;
            llama_moe_tier_policy policy({ 1 }, 256, rule);
            int32_t other = 10;
            for (int graph = 0; graph < 200; ++graph)
            {
                std::vector<int32_t> ids;
                for (int i = 0; i < 8; ++i)
                {
                    ids.push_back(other = other == 255 ? 10 : other + 1);
                }
                const bool second = graph >= 100 && graph%2 == 1;
                ids.insert(ids.end(), second ? picks : 4, second ? 2 : 1);
                policy.seen(0, ids.data(), ids.size());
                for (const auto & move : policy.plan(8))
                {
                    if (move.expert == 2)
                    {
                        return true;
                    }
                }
            }
            return false;
        };
        check(!promoted(4), "with a lead, an expert used as often as the one in the slot stays out");
        check(promoted(8), "one used twice as often takes the slot");
    }
    test_random_graphs(llama_moe_tier_rule());
    llama_moe_tier_rule rule;
    rule.misses = 3;
    test_random_graphs(rule);
    rule.misses       = 8;
    rule.misses_first = 1;
    test_random_graphs(rule);
    rule.misses = 2;
    rule.lead   = 1.5f;
    test_random_graphs(rule);
    rule.half_life = 30;
    test_random_graphs(rule);
}

static void test_warm_start()
{
    const std::string path = (std::filesystem::temp_directory_path()/("test-moe-tier-" + std::to_string(std::random_device()()))).string();
    const auto kept = [](const slots_mirror & m, size_t il)
    {
        std::set<int32_t> out;
        for (size_t e = 0; e < m.slot_of[il].size(); ++e)
        {
            if (m.slot_of[il][e] >= 0)
            {
                out.insert(e);
            }
        }
        return out;
    };
    const std::vector<int32_t> n_slots = { 9, 0, 30 };
    llama_moe_tier_policy first(n_slots, 64, 3);
    slots_mirror was(n_slots, 64);
    std::mt19937 rng(7);
    std::vector<int32_t> last; //Of layer 0, in the order of their last pick
    for (int graph = 0; graph < 500; ++graph)
    {
        for (int32_t il = 0; il < 3; ++il)
        {
            for (int i = 0; i < 8; ++i)
            {
                const int32_t id = std::min(rng()%64, rng()%64);
                first.seen(il, &id, 1);
                was.last_graph[il].insert(id);
                if (il == 0)
                {
                    last.erase(std::remove(last.begin(), last.end(), id), last.end());
                    last.push_back(id);
                }
            }
        }
        was.apply(first.plan(40));
    }
    check(!first.load(path, 1), "warm start: a missing file is refused");
    check(first.save(path, 1), "warm start: the file can be written");

    llama_moe_tier_policy second(n_slots, 64, 3);
    slots_mirror is(n_slots, 64);
    check(!second.load(path, 2) && second.plan(100).empty(), "warm start: the file of another model is refused");
    check(second.load(path, 1), "warm start: the file can be read");
    for (auto moves = second.plan(7); !moves.empty(); moves = second.plan(7))
    {
        is.apply(moves);
    }
    check(is.ok && was.ok && kept(is, 0) == kept(was, 0) && kept(is, 1).empty() && kept(is, 2) == kept(was, 2) && kept(is, 2).size() == 30,
        "warm start: the same experts have slots again");

    llama_moe_tier_policy third({ 4, 4, 0 }, 64, 3);
    slots_mirror small({ 4, 4, 0 }, 64);
    check(third.load(path, 1), "warm start: a smaller tier can read it");
    small.apply(third.plan(100));
    std::set<int32_t> newest;
    for (size_t i = last.size(); i-- > 0 && newest.size() < 4;)
    {
        if (was.slot_of[0][last[i]] >= 0)
        {
            newest.insert(last[i]);
        }
    }
    check(small.ok && kept(small, 0) == newest, "warm start: a smaller tier keeps the experts used last");

    std::ifstream in(path, std::ios::binary);
    const std::string text((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    in.close();
    const size_t line = text.find('\n') + 1;
    for (const std::string & bad : { std::string(), text.substr(0, text.size()/2), text.substr(0, line) + "1 64\n0\n0\n", text.substr(0, line) + "2 5 5\n0\n0\n",
        text.substr(0, line) + "1 -1\n0\n0\n", text.substr(0, line) + "99999999999999999999 1\n0\n0\n" })
    {
        std::ofstream(path, std::ios::binary | std::ios::trunc) << bad;
        llama_moe_tier_policy fourth(n_slots, 64, 3);
        check(!fourth.load(path, 1) && fourth.plan(100).empty(), "warm start: a damaged file is refused");
    }
    std::filesystem::remove(path);
}

struct trace_record
{
    int32_t layer;
    std::vector<int32_t> ids;
};

//Returns hits in per cent, with n_join graphs run as one like drafted tokens
static double replay(const char * path, int32_t n_slots, int n_join, int32_t max_moves, int32_t misses_to_promote, double * moves_per_token)
{
    FILE * f = fopen(path, "rb");
    if (f == nullptr)
    {
        printf("cannot open %s\n", path);
        exit(2);
    }
    const auto u32 = [&]()
    {
        uint32_t v = 0;
        check(fread(&v, sizeof(v), 1, f) == 1, "the trace's header can be read");
        return v;
    };
    check(u32() == 0x3154434d, "the trace starts with MCT1");
    const uint32_t n_layer = u32();
    const uint32_t n_used  = u32();
    const uint32_t n_group = u32();
    uint32_t n_expert = 0;
    for (uint32_t i = 0; i < n_group; ++i)
    {
        u32();
        n_expert = std::max(n_expert, u32());
        fseek(f, 4L*u32() + 16 + 24, SEEK_CUR);
        fseek(f, 8L*u32(), SEEK_CUR);
    }
    std::vector<std::vector<trace_record>> graphs;
    int32_t head[3];
    while (fread(head, sizeof(int32_t), 3, f) == 3)
    {
        trace_record r = { head[0], std::vector<int32_t>(head[2]) };
        if (fread(r.ids.data(), sizeof(int32_t), head[2], f) != (size_t) head[2])
        {
            break;
        }
        if (graphs.empty() || r.layer <= graphs.back().back().layer)
        {
            graphs.emplace_back();
        }
        graphs.back().push_back(std::move(r));
    }
    fclose(f);

    //The tier never sees longer batches
    graphs.erase(std::remove_if(graphs.begin(), graphs.end(), [&](const std::vector<trace_record> & g)
    {
        return std::any_of(g.begin(), g.end(), [&](const trace_record & r) { return r.ids.size() > GGML_TIER_MAX_TOKENS*n_used; });
    }), graphs.end());

    const std::vector<int32_t> per_layer(n_layer, n_slots);
    llama_moe_tier_policy policy(per_layer, n_expert, misses_to_promote);
    slots_mirror mirror(per_layer, n_expert);
    int64_t n_picks = 0;
    int64_t n_hits  = 0;
    int64_t n_moves = 0;
    int64_t n_calls = 0;
    int64_t us_seen = 0;
    int64_t us_plan = 0;
    for (size_t g = 0; g < graphs.size() && mirror.ok;)
    {
        size_t end = g + 1;
        const bool single = graphs[g][0].ids.size() == n_used;
        while (single && end < graphs.size() && end - g < (size_t) n_join && graphs[end][0].ids.size() == n_used)
        {
            end++;
        }
        std::map<int32_t, std::vector<int32_t>> layers;
        for (; g < end; ++g)
        {
            for (const auto & r : graphs[g])
            {
                auto & ids = layers[r.layer];
                ids.insert(ids.end(), r.ids.begin(), r.ids.end());
            }
        }
        for (const auto & l : layers)
        {
            for (const int32_t id : l.second)
            {
                n_hits  += single && mirror.slot_of[l.first][id] >= 0;
                n_picks += single;
                mirror.last_graph[l.first].insert(id);
            }
            const int64_t t0 = ggml_time_us();
            policy.seen(l.first, l.second.data(), l.second.size());
            us_seen += ggml_time_us() - t0;
            n_calls++;
        }
        const int64_t t0 = ggml_time_us();
        const auto moves = policy.plan(max_moves);
        us_plan += ggml_time_us() - t0;
        n_moves += single ? moves.size() : 0;
        mirror.apply(moves);
    }
    check(mirror.ok, "trace: every move makes sense and no slot is held twice");
    const double hits = 100.0*n_hits/n_picks;
    *moves_per_token = (double) n_moves*n_used*40/n_picks;
    printf("trace: %d slots a layer, %d tokens and %d moves a graph, miss %d: %.1f%% hits, %.1f promotions a token, seen %.2f us, plan %.0f us a round\n",
        n_slots, n_join, max_moves, misses_to_promote, hits, *moves_per_token, (double) us_seen/n_calls, (double) us_plan*40/n_calls);
    check((double) us_seen/n_calls < 20.0, "seen() takes less than 20 us");
    return hits;
}

static void test_trace(const char * path)
{
    //Rates from a separate replay of the same trace
    double promoted;
    check(fabs(replay(path, 53, 1, 1 << 30, 3, &promoted) - 79.0) < 1.0 && fabs(promoted - 18.4) < 1.0, "trace: 1 token a graph, no limit");
    check(fabs(replay(path, 53, 4, 80,      3, &promoted) - 76.2) < 1.0 && fabs(promoted - 16.9) < 1.0, "trace: 4 tokens a graph, 80 moves");
    check(fabs(replay(path, 53, 4, 160,     3, &promoted) - 77.6) < 1.0 && fabs(promoted - 18.1) < 1.0, "trace: 4 tokens a graph, 160 moves");
}

struct test_layer
{
    std::vector<char>    data;
    std::vector<int32_t> slot_of;
    ggml_tier_layer      t = {};

    test_layer(int n_expert, int n_embd, int n_ff, ggml_type type_in, ggml_type type_down, bool merged, int n_different, std::mt19937 & rng)
        : slot_of(n_expert, -1)
    {
        const size_t row_in   = ggml_row_size(type_in, n_embd);
        const size_t row_down = ggml_row_size(type_down, n_ff);
        const size_t half     = row_in*n_ff;
        const size_t down     = row_down*n_embd;
        data.resize((2*half + down)*n_expert);
        t.n_expert = n_expert;
        t.n_embd   = n_embd;
        t.n_ff     = n_ff;
        char * p = data.data();
        t.gate = { type_in, n_embd, n_ff, p, row_in, merged ? 2*half : half };
        t.up   = { type_in, n_embd, n_ff, p + (merged ? half : half*n_expert), row_in, merged ? 2*half : half };
        t.down = { type_down, n_ff, n_embd, p + 2*half*n_expert, row_down, down };
        t.slot_of = slot_of.data();

        std::normal_distribution<float> normal(0.0f, 0.05f);
        std::vector<float> w((size_t) n_embd*n_ff);
        for (int e = 0; e < n_expert; ++e)
        {
            for (const ggml_tier_mat * m : { &t.gate, &t.up, &t.down })
            {
                char * dst = const_cast<char *>(m->data) + e*m->nb_expert;
                if (e >= n_different)
                {
                    memcpy(dst, m->data + (e%n_different)*m->nb_expert, m->nb_row*m->n_out);
                    continue;
                }
                for (float & v : w)
                {
                    v = normal(rng);
                }
                ggml_quantize_chunk(m->type, w.data(), dst, 0, m->n_out, m->n_in, nullptr);
            }
        }
    }
};

static void test_pool(int n_threads, int spin_us, int n_rounds)
{
    std::mt19937 rng(n_threads);
    std::vector<test_layer> layers;
    for (const ggml_type type : { GGML_TYPE_Q4_K, GGML_TYPE_Q5_K, GGML_TYPE_Q6_K, GGML_TYPE_IQ4_XS, GGML_TYPE_F32 })
    {
        layers.emplace_back(12, 512, 256, type, type == GGML_TYPE_F32 ? type : GGML_TYPE_Q6_K, false, 12, rng);
        layers.emplace_back(12, 512, 256, type, type == GGML_TYPE_Q4_K ? GGML_TYPE_Q5_K : type, true, 12, rng);
    }
    layers.emplace_back(12, 30, 7, GGML_TYPE_F32, GGML_TYPE_F32, false, 12, rng);
    layers.emplace_back(12, 512, 256, GGML_TYPE_F32, GGML_TYPE_Q4_K, false, 12, rng);

    llama_moe_tier_host host(n_threads, spin_us);
    std::normal_distribution<float> normal(0.0f, 1.0f);
    double worst = 0.0;
    double worst_exact   = 0.0; //Relative and squared
    double worst_exact_f = 0.0; //For layers without rounding
    bool counts = true;
    for (int round = 0; round < n_rounds; ++round)
    {
        test_layer & l = layers[rng()%layers.size()];
        const int  n_tokens = 1 + rng()%GGML_TIER_MAX_TOKENS;
        const int  n_used   = 1 + rng()%8;
        const bool all      = rng()%4 == 0;
        const uint32_t hits = rng()%5; //Out of 4
        for (int32_t & s : l.slot_of)
        {
            s = rng()%4 < hits ? 1 : -1;
        }
        std::vector<int32_t> ids;
        std::vector<float>   weights;
        for (int t = 0; t < n_tokens; ++t)
        {
            std::vector<int32_t> experts(l.t.n_expert);
            for (int e = 0; e < l.t.n_expert; ++e)
            {
                experts[e] = e;
            }
            std::shuffle(experts.begin(), experts.end(), rng);
            ids.insert(ids.end(), experts.begin(), experts.begin() + n_used);
        }
        for (size_t i = 0; i < ids.size(); ++i)
        {
            weights.push_back((rng()%1000)/1000.0f);
        }
        std::vector<float> x((size_t) l.t.n_embd*n_tokens);
        for (float & v : x)
        {
            v = normal(rng);
        }
        std::vector<float> want(x.size(), 1.0f);
        std::vector<float> got (x.size(), 2.0f);
        const int n_want = llama_moe_tier_host::misses_plain(l.t, x.data(), ids.data(), weights.data(), n_used, n_tokens, all, want.data());
        const int n_got  = host.misses(l.t, x.data(), ids.data(), weights.data(), n_used, n_tokens, all, got.data());
        counts = counts && n_want == n_got;
        if (round%10 == 0)
        {
            //An id from a broken card must be refused
            std::vector<int32_t> bad = ids;
            const int32_t ones[] = { -1, l.t.n_expert, INT32_MIN, INT32_MAX };
            bad[rng()%bad.size()] = ones[rng()%4];
            std::vector<float> out(x.size());
            counts = counts &&
                host.misses                      (l.t, x.data(), bad.data(), weights.data(), n_used, n_tokens, all, out.data()) == -1 &&
                llama_moe_tier_host::misses_plain(l.t, x.data(), bad.data(), weights.data(), n_used, n_tokens, all, out.data()) == -1 &&
                llama_moe_tier_host::misses_exact(l.t, x.data(), bad.data(), weights.data(), n_used, n_tokens, all, out.data()) == -1;
        }
        double most = 1e-30;
        double diff = 0.0;
        for (size_t i = 0; i < want.size(); ++i)
        {
            most = std::max(most, fabs((double) want[i]));
            diff = std::max(diff, std::isfinite(got[i]) ? fabs((double) want[i] - got[i]) : 1e30);
        }
        worst = std::max(worst, diff/most);
        if (round < 100)
        {
            std::vector<float> exact(x.size(), 3.0f);
            counts = counts && n_want == llama_moe_tier_host::misses_exact(l.t, x.data(), ids.data(), weights.data(), n_used, n_tokens, all, exact.data());
            double off = 0.0;
            double sum = 0.0;
            for (size_t i = 0; i < want.size(); ++i)
            {
                off += ((double) want[i] - exact[i])*((double) want[i] - exact[i]);
                sum += (double) exact[i]*exact[i];
            }
            double & w = l.t.gate.type == GGML_TYPE_F32 && l.t.down.type == GGML_TYPE_F32 ? worst_exact_f : worst_exact;
            w = std::max(w, sum > 0.0 ? off/sum : off);
        }
    }
    printf("pool: %d threads, spin %d us, %d layers: worst difference to one thread %.1e; to exact %.1e, F32 %.1e\n",
        n_threads, spin_us, n_rounds, worst, worst_exact, worst_exact_f);
    check(worst_exact_f < 1e-10, "exact mode: the same as F32 weights without rounding");
    check(worst_exact > 0.0 && worst_exact < 5e-3, "exact mode: close to the rounded result, but not the same");
    check(counts,       "pool: the number of misses done");
    check(worst < 1e-6, "pool: the same result as one thread, to 1e-6");
}

static void bench(const std::vector<int> & threads, int spin_us, int gap_us, int n_misses, int n_reads, double gib, int seconds)
{
    const int N_LAYER = 40;
    std::mt19937 rng(1);
    const int n_expert = std::max(64, (int) (gib*1024/1.88/N_LAYER));
    n_misses = std::min(std::max(n_misses, 1), 32);
    n_reads  = std::min(std::max(n_reads, (n_misses + 3)/4), n_misses);
    std::vector<test_layer> layers;
    layers.reserve(N_LAYER);
    for (int il = 0; il < N_LAYER; ++il)
    {
        const ggml_type in   = il < 8 ? GGML_TYPE_IQ4_XS : il < 32 ? GGML_TYPE_Q4_K : GGML_TYPE_Q5_K;
        const ggml_type down = il < 32 ? GGML_TYPE_Q5_K : GGML_TYPE_Q6_K;
        layers.emplace_back(n_expert, 2048, 512, in, down, false, 1, rng);
        layers.back().t.slot_of = layers.back().slot_of.data();
    }
    std::normal_distribution<float> normal(0.0f, 1.0f);
    std::vector<float> x(2048*4);
    std::vector<float> out(2048*4);
    std::vector<float> weights(32, 0.125f);
    for (float & v : x)
    {
        v = normal(rng);
    }
    for (const int n_threads : threads)
    {
        llama_moe_tier_host host(n_threads, spin_us);
        std::vector<double> ms;
        int64_t n_done = 0;
        const int64_t end = ggml_time_us() + seconds*1000000LL;
        while (ggml_time_us() < end || ms.size() < 3)
        {
            double round = 0.0;
            for (auto & l : layers)
            {
                //The first experts are missed, the next ones are hits
                std::vector<int32_t> e(n_expert);
                for (int i = 0; i < n_expert; ++i)
                {
                    e[i] = i;
                }
                for (int i = 0; i < 64; ++i)
                {
                    std::swap(e[i], e[i + rng()%(n_expert - i)]);
                }
                std::fill(l.slot_of.begin(), l.slot_of.end(), 0);
                for (int i = 0; i < n_reads; ++i)
                {
                    l.slot_of[e[i]] = -1;
                }
                //Miss i goes to token i%4, so a shared expert is in another token
                std::vector<int32_t> ids(32);
                for (int i = 0; i < 32; ++i)
                {
                    ids[i%4*8 + i/4] = i < n_reads ? e[i] : i < n_misses ? e[(i - n_reads + (i%4 == (i - n_reads)%n_reads%4))%n_reads] : e[32 + i];
                }
                for (const int64_t until = ggml_time_us() + gap_us; ggml_time_us() < until;)
                {
                }
                const int64_t t0 = ggml_time_us();
                n_done += host.misses(l.t, x.data(), ids.data(), weights.data(), 8, 4, false, out.data());
                round += (ggml_time_us() - t0)/1000.0;
            }
            ms.push_back(round);
        }
        std::sort(ms.begin(), ms.end());
        const double median = ms[ms.size()/2];
        const double mib    = n_reads*(8*1.75 + 24*1.8125 + 8*2.1953);
        printf("bench: %d threads, spin %d us, gap %d us, %.1f GiB, %d misses of %d experts a round: median %.1f ms (p10 %.1f, p90 %.1f), %.3f ms a missed pick, %.3f ms an expert read, %.1f GB/s, %zu rounds%s\n",
            n_threads, spin_us, gap_us, n_expert*N_LAYER*1.88/1024, n_misses*N_LAYER, n_reads*N_LAYER, median, ms[ms.size()/10], ms[ms.size()*9/10],
            median/(n_misses*N_LAYER), median/(n_reads*N_LAYER), mib*1.048576/median, ms.size(),
            n_done == (int64_t) ms.size()*n_misses*N_LAYER ? "" : ", WRONG NUMBER OF MISSES");
        fflush(stdout);
    }
}

static void set_env(const char * name, const char * value)
{
#ifdef _WIN32
    _putenv_s(name, value ? value : "");
#else
    value ? setenv(name, value, 1) : unsetenv(name);
#endif
}

//Remembers what each slot holds and since which graph
struct book_card
{
    struct copy
    {
        const ggml_tier_layer * layer;
        int32_t expert;
        int32_t slot;
    };
    struct slot
    {
        int32_t expert = -1;
        int64_t since  = -1; //The graph that was running when it was filled
    };

    std::vector<int32_t>           n_slots;
    std::vector<ggml_tier_layer *> layers;
    std::vector<std::vector<slot>> slots;
    std::vector<copy>              copies;

    int64_t graph    = 0;     //Number of the running graph, or of the next one
    int64_t first_graph = 0;
    bool    running  = false;
    bool    later    = false;
    int64_t n_copied = 0;
    int64_t n_beside = 0;     //Copied while a graph ran
    int64_t n_twice  = 0;     //Queued for a slot that is in the queue already
    int64_t n_again  = 0;     //Queued while the same expert waits
    int64_t n_hits   = 0;
    int     n_freed  = 0;
    std::map<std::string, int> faults;

    void expect(bool ok, const char * what)
    {
        if (!ok)
        {
            faults[what]++;
        }
    }

    int index(const ggml_tier_layer * layer) const
    {
        return std::find(layers.begin(), layers.end(), layer) - layers.begin();
    }

    void flush(size_t n = SIZE_MAX)
    {
        n = std::min(n, copies.size());
        for (size_t i = 0; i < n; ++i)
        {
            const copy & c = copies[i];
            const int il = index(c.layer);
            bool named = false;
            for (int32_t e = 0; e < c.layer->n_expert; ++e)
            {
                named = named || (c.layer->slot_of[e] == c.slot && (running || e != c.expert));
            }
            expect(!named, "a slot is filled while the graph can read it");
            slots[il][c.slot] = { c.expert, running ? graph : graph - 1 };
            n_copied++;
            n_beside += running;
        }
        copies.erase(copies.begin(), copies.begin() + n);
        later = later && !copies.empty();
    }

    void hits(int il, const std::vector<int32_t> & ids)
    {
        for (const int32_t e : ids)
        {
            const int32_t s = layers[il]->slot_of[e];
            if (s >= 0)
            {
                expect(slots[il][s].expert == e, "a slot is read that holds another expert, or none yet");
                expect(slots[il][s].since < graph, "a slot is read in the graph that fills it");
                n_hits++;
            }
        }
    }
};

static book_card * book = nullptr;

static const ggml_tier_card_i * book_card_i()
{
    static const ggml_tier_card_i card =
    {
        /*.init        =*/ [](ggml_backend_dev_t, ggml_tier_layer ** layers, int n_layers, size_t, int32_t * n_slots) -> void *
        {
            book->layers.assign(layers, layers + n_layers);
            book->slots.clear();
            for (int i = 0; i < n_layers; ++i)
            {
                n_slots[i] = book->n_slots[i];
                book->slots.emplace_back(n_slots[i]);
            }
            return book;
        },
        /*.free        =*/ [](void *) { book->copies.clear(); book->n_freed++; },
        /*.promote     =*/ [](void *, const ggml_tier_layer * layer, int32_t expert, int32_t slot)
        {
            book->expect(!book->running, "promote() is called inside a graph");
            for (const auto & c : book->copies)
            {
                book->n_twice += c.layer == layer && c.slot == slot;
                book->n_again += c.layer == layer && c.expert == expert;
            }
            book->copies.push_back({ layer, expert, slot });
        },
        /*.flush       =*/ [](void *) { book->flush(); },
        /*.flush_later =*/ [](void *) { book->later = !book->copies.empty(); },
        /*.waiting     =*/ [](void *) { return (int32_t) book->copies.size(); },
    };
    return &card;
}

struct made_up_model : llama_model
{
    made_up_model() : llama_model(llama_model_default_params()) {}

    void load_stats  (llama_model_loader &) override {}
    void load_hparams(llama_model_loader &) override {}
    void load_vocab  (llama_model_loader &) override {}
    bool load_tensors(llama_model_loader &) override { return true; }
    void load_arch_hparams(llama_model_loader &) override {}
    void load_arch_tensors(llama_model_loader &) override {}
    std::unique_ptr<llm_graph_context> build_arch_graph(const llm_graph_params &) const override { return nullptr; }
};

//Random rounds of a main and a drafting context through the real between_graphs()
static void test_two_contexts(bool late, int n_graphs)
{
    constexpr int N_LAYER  = 5;
    constexpr int N_EXPERT = 48;
    constexpr int N_EMBD   = 4;
    constexpr int N_FF     = 8;
    constexpr int MOVES    = 24;

    ggml_context_ptr ctx(ggml_init({ 64*ggml_tensor_overhead(), nullptr, true }));
    made_up_model model;
    model.layers.resize(N_LAYER);
    for (auto & l : model.layers)
    {
        l.ffn_gate_exps = ggml_new_tensor_3d(ctx.get(), GGML_TYPE_F32, N_EMBD, N_FF, N_EXPERT);
        l.ffn_up_exps   = ggml_new_tensor_3d(ctx.get(), GGML_TYPE_F32, N_EMBD, N_FF, N_EXPERT);
        l.ffn_down_exps = ggml_new_tensor_3d(ctx.get(), GGML_TYPE_F32, N_FF, N_EMBD, N_EXPERT);
    }
    ggml_backend_buffer_ptr weights(ggml_backend_alloc_ctx_tensors_from_buft(ctx.get(), ggml_backend_cpu_buffer_type()));
    ggml_backend_buffer_clear(weights.get(), 0);

    ggml_backend_reg reg = {};
    reg.iface.get_proc_address = [](ggml_backend_reg_t, const char * name) -> void *
    {
        return strcmp(name, GGML_TIER_CARD_PROC) == 0 ? (void *) book_card_i : nullptr;
    };
    ggml_backend_device dev = {};
    dev.iface.get_type = [](ggml_backend_dev_t) { return GGML_BACKEND_DEVICE_TYPE_GPU; };
    dev.reg = &reg;
    ggml_backend backends[2] = {};
    backends[0].device = &dev;
    backends[1].device = &dev;

    const auto folder = std::filesystem::temp_directory_path()/("test-moe-tier-" + std::to_string(std::random_device()()));
    std::filesystem::create_directory(folder);
    set_env("LLAMA_MOE_TIER_LATE",  late ? "1" : "0");
    set_env("LLAMA_MOE_TIER_MOVES", std::to_string(MOVES).c_str());
    set_env("LLAMA_MOE_TIER_WARM",  folder.string().c_str());

    book_card card;
    card.n_slots = { 7, 0, 20, 3, 6 };
    book = &card;

    std::mt19937 rng(late ? 11 : 12);
    int64_t n_waited  = 0;
    int64_t n_dropped = 0;
    int64_t n_warm    = 0;
    int n_servers = 0;
    while (card.graph < n_graphs && card.faults.empty())
    {
        card.first_graph = card.graph;
        set_env("LLAMA_MOE_TIER_MISSES", rng()%2 ? "1" : "3"); //1 soon queues an evicted expert again
        auto main  = llama_moe_tier::get(model, { &backends[0] }, 1 << 20, 1);
        auto draft = llama_moe_tier::get(model, { &backends[1] }, 1 << 20, 1);
        check(main && main == draft, "both contexts share one tier");
        if (!main || main != draft)
        {
            break;
        }
        for (const auto & l : card.slots)
        {
            n_warm += std::count_if(l.begin(), l.end(), [](const book_card::slot & s) { return s.expert >= 0; });
        }

        const auto run = [&](llama_moe_tier & tier, int first, int last, int n_tokens, bool in_pieces)
        {
            std::vector<std::vector<int32_t>> before;
            for (const auto * l : card.layers)
            {
                before.emplace_back(l->slot_of, l->slot_of + N_EXPERT);
            }
            const int64_t copied = card.n_copied;
            const size_t n_queued = card.copies.size();
            card.running = true;
            for (int il = first; il < last; ++il)
            {
                //Copies go out behind any layer, at least one in every graph
                const bool none = il == last - 1 && card.copies.size() == n_queued;
                if (last - first > 1 && !in_pieces && card.later && (none || rng()%(card.graph/100%2 ? 4 : 60) == 0))
                {
                    card.flush(1 + rng()%(none ? 1 : 3));
                }
                std::vector<int32_t> ids(4*n_tokens);
                for (int32_t & id : ids)
                {
                    //The picks drift, so that experts come and go
                    id = (std::min(rng()%N_EXPERT, rng()%N_EXPERT) + card.graph/40)%N_EXPERT;
                }
                card.hits(il, ids);
                const std::vector<float> x(N_EMBD*n_tokens, 1.0f);
                const std::vector<float> w(ids.size(), 1.0f);
                std::vector<float> out(x.size());
                const auto * l = card.layers[il];
                l->misses(l, x.data(), ids.data(), w.data(), 4, n_tokens, false, out.data());
            }
            for (int il = 0; il < N_LAYER; ++il)
            {
                card.expect(std::equal(before[il].begin(), before[il].end(), card.layers[il]->slot_of), "slot_of changes inside a graph");
            }
            card.running = false;
            card.graph++;
            tier.between_graphs();

            card.expect(late || card.copies.empty(), "copies are left over with LATE=0");
            card.expect(card.n_copied - copied <= MOVES || !late, "more copies than the limit");
            card.expect(card.copies.size() <= MOVES, "more copies wait than the limit");
            n_waited += !card.copies.empty();
            //slot_of must name only filled slots, and none that will be filled again
            for (int il = 0; il < N_LAYER; ++il)
            {
                for (int32_t s = 0; s < card.n_slots[il]; ++s)
                {
                    const int32_t e = card.slots[il][s].expert;
                    const bool waits = std::any_of(card.copies.begin(), card.copies.end(),
                        [&](const book_card::copy & c) { return c.layer == card.layers[il] && c.slot == s; });
                    const bool touched = s == 0 && e == 0 && card.slots[il][s].since < card.first_graph; //The copy at the start names nobody
                    card.expect(e < 0 || waits || touched || card.layers[il]->slot_of[e] == s, "a filled slot is lost: slot_of does not name it");
                }
                for (int32_t e = 0; e < N_EXPERT; ++e)
                {
                    const int32_t s = card.layers[il]->slot_of[e];
                    card.expect(s < 0 || card.slots[il][s].expert == e, "slot_of names a slot that is not filled");
                    for (const auto & c : card.copies)
                    {
                        card.expect(s < 0 || c.layer != card.layers[il] || c.slot != s, "slot_of names a slot that is to be filled again");
                    }
                }
            }
        };

        const int n_rounds = 1 + rng()%400;
        for (int round = 0; round < n_rounds && card.faults.empty(); ++round)
        {
            if (rng()%30 == 0)
            {
                run(*main, 0, 0, 0, false); //A long prompt, without tiered blocks
            }
            run(*main, 0, N_LAYER - 1, 1 + rng()%4, rng()%50 == 0);
            const int n_drafts = rng()%5; //0 is an answer that ended or drafted nothing
            for (int i = 0; i < n_drafts; ++i)
            {
                run(*draft, N_LAYER - 1, N_LAYER, i == 0 ? 1 + rng()%4 : 1, false);
            }
        }
        n_dropped += !card.copies.empty();
        n_servers++;
        main.reset();
        check(card.n_freed == n_servers - 1, "the tier stays while one context uses it");
        draft.reset();
        check(card.n_freed == n_servers && card.copies.empty(), "the tier goes with its last context");
    }
    for (const auto & f : card.faults)
    {
        printf("  %s: %d times, first within %lld graphs\n", f.first.c_str(), f.second, (long long) card.graph);
    }
    printf("two contexts, %s: %lld graphs, %d servers, %lld hits, %lld copies (%lld beside a graph), %lld graphs ended with copies waiting, %lld servers, %lld warm experts\n",
        late ? "late copies" : "copies between graphs", (long long) card.graph, n_servers, (long long) card.n_hits, (long long) card.n_copied,
        (long long) card.n_beside, (long long) n_waited, (long long) n_dropped, (long long) n_warm);
    check(card.faults.empty(), "random graphs of two contexts: no slot is read before it is filled or filled while it can be read");
    check(card.n_hits > n_graphs && card.n_copied > n_graphs/4 && n_warm > 0, "and there was something to see");
    check(late ? card.n_beside > n_graphs/4 && n_dropped > 0 : card.n_beside == 0, "the copies go where the setting says");
    printf("  %lld times a slot was queued twice, %lld times an expert\n", (long long) card.n_twice, (long long) card.n_again);
    check(!late || (card.n_twice > 20 && card.n_again > 20), "experts are evicted while they wait, and wanted again");

    for (const char * name : { "LLAMA_MOE_TIER_LATE", "LLAMA_MOE_TIER_MOVES", "LLAMA_MOE_TIER_WARM", "LLAMA_MOE_TIER_MISSES" })
    {
        set_env(name, nullptr);
    }
    std::filesystem::remove_all(folder);
    book = nullptr;
}

int main(int argc, char ** argv)
{
    ggml_time_init();
    ggml_cpu_init();
    const auto number = [&](int i, double otherwise)
    {
        return argc > i ? atof(argv[i]) : otherwise;
    };
    if (argc > 1 && strcmp(argv[1], "bench") == 0)
    {
        std::vector<int> threads;
        std::istringstream list(argc > 2 ? argv[2] : "4");
        for (std::string n; std::getline(list, n, ',');)
        {
            threads.push_back(atoi(n.c_str()));
        }
        //bench [THREADS [SPIN_US [GAP_US [MISSES [READS [GIB [SECONDS]]]]]]]
        bench(threads, number(3, 0), number(4, 800), number(5, 7), number(6, 6), number(7, 8), number(8, 10));
        return 0;
    }
    if (argc > 2 && strcmp(argv[1], "trace") == 0)
    {
        double promoted;
        if (argc > 3)
        {
            //trace FILE [SLOTS TOKENS_PER_GRAPH MOVES_PER_GRAPH MISSES_TO_PROMOTE]
            replay(argv[2], number(3, 53), number(4, 4), number(5, 160), number(6, 3), &promoted);
        }
        else
        {
            test_trace(argv[2]);
        }
    }
    else
    {
        test_policy();
        test_warm_start();
        set_env("LLAMA_MOE_TIER_MISSES", "3");
        test_two_contexts(true,  20000);
        test_two_contexts(false, 20000);
        //A small lead, so that there are enough copies to see
        set_env("LLAMA_MOE_TIER_LEAD", "0.3");
        test_two_contexts(true,  20000);
        test_two_contexts(false, 20000);
        set_env("LLAMA_MOE_TIER_LEAD", nullptr);
        set_env("LLAMA_MOE_TIER_MISSES", nullptr);
        for (const int n_threads : { 1, 2, 4, 8 })
        {
            test_pool(n_threads, 0,   1000);
            test_pool(n_threads, 200, 1000);
        }
    }
    printf(n_bad == 0 ? "ok\n" : "%d checks failed\n", n_bad);
    return n_bad == 0 ? 0 : 1;
}
