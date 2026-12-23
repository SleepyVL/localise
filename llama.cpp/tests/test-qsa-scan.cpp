//Times each step of a QSA layer on the card, and checks its results against the processor's

#include "../ggml/src/ggml-impl.h"

#include "ggml-alloc.h"
#include "ggml-backend.h"
#include "ggml-cpp.h"
#include "ggml.h"
#include "llama.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <random>
#include <string>
#include <vector>

//The shapes of Qwen4-35B-A3B
static const int N_HEAD = 16;
static const int N_HEAD_KV = 2;
static const int HEAD_DIM = 256;
static const int IDX_HEADS = 4;
static const int IDX_DIM = 128;
static const int KPOOL = 4;
static const int N_TOP = 512;

//Most bytes one step may use, so that the card stays free for the screen
static const double MAX_BYTES = 1.6e9;

typedef std::vector<std::pair<ggml_tensor *, std::function<void(ggml_tensor *)>>> fillers;

static void fill_random(ggml_tensor * t)
{
    //Repeated, since gigabytes of random numbers take long
    static std::vector<float> f;
    static std::vector<ggml_fp16_t> h;
    if (f.empty())
    {
        std::mt19937 rng(7);
        std::normal_distribution<float> normal(0.0f, 0.1f);
        f.resize(1000003);
        h.resize(f.size());
        for (float & v : f) { v = normal(rng); }
        ggml_fp32_to_fp16_row(f.data(), h.data(), f.size());
    }
    const size_t bytes = ggml_nbytes(t);
    const char * from = t->type == GGML_TYPE_F16 ? (const char *) h.data() : (const char *) f.data();
    const size_t block = t->type == GGML_TYPE_F16 ? h.size()*2 : f.size()*4;
    for (size_t at = 0; at < bytes; at += block)
    {
        ggml_backend_tensor_set(t, from, at, std::min(block, bytes - at));
    }
}

static void fill_zero(ggml_tensor * t)
{
    std::vector<char> zero(ggml_nbytes(t), 0);
    ggml_backend_tensor_set(t, zero.data(), 0, zero.size());
}

static void fill_ints(ggml_tensor * t, const std::function<int64_t(int64_t)> & at)
{
    if (t->type == GGML_TYPE_I64)
    {
        std::vector<int64_t> v(ggml_nelements(t));
        for (size_t i = 0; i < v.size(); i++) { v[i] = at(i); }
        ggml_backend_tensor_set(t, v.data(), 0, ggml_nbytes(t));
        return;
    }
    std::vector<int32_t> v(ggml_nelements(t));
    for (size_t i = 0; i < v.size(); i++) { v[i] = at(i); }
    ggml_backend_tensor_set(t, v.data(), 0, ggml_nbytes(t));
}

typedef std::function<ggml_tensor * (ggml_context *, fillers &)> builder;

static std::vector<float> floats_of(ggml_tensor * t)
{
    std::vector<float> v(ggml_nelements(t));
    if (t->type == GGML_TYPE_I32)
    {
        std::vector<int32_t> ints(v.size());
        ggml_backend_tensor_get(t, ints.data(), 0, ggml_nbytes(t));
        std::copy(ints.begin(), ints.end(), v.begin()); //Exact, cells and blocks are far below 2^24
        return v;
    }
    GGML_ASSERT(t->type == GGML_TYPE_F32);
    ggml_backend_tensor_get(t, v.data(), 0, ggml_nbytes(t));
    return v;
}

//Compares numbers up to rounding, and picks as sets
static bool same_on_cpu(const builder & build, ggml_tensor * out)
{
    static ggml_backend_ptr cpu(ggml_backend_init_by_type(GGML_BACKEND_DEVICE_TYPE_CPU, nullptr));
    ggml_context_ptr ctx(ggml_init({ ggml_tensor_overhead()*128 + ggml_graph_overhead(), nullptr, true }));
    fillers fill;
    ggml_tensor * ref = build(ctx.get(), fill);
    ggml_cgraph * graph = ggml_new_graph(ctx.get());
    ggml_build_forward_expand(graph, ref);
    ggml_backend_buffer_ptr buffer(ggml_backend_alloc_ctx_tensors(ctx.get(), cpu.get()));
    if (!buffer) { return false; }
    for (auto & f : fill) { f.second(f.first); }
    if (ggml_backend_graph_compute(cpu.get(), graph) != GGML_STATUS_SUCCESS) { return false; }
    std::vector<float> want = floats_of(ref);
    std::vector<float> have = floats_of(out);
    if (out->type == GGML_TYPE_I32)
    {
        for (size_t r = 0; r < want.size(); r += out->ne[0])
        {
            std::sort(want.begin() + r, want.begin() + r + out->ne[0]);
            std::sort(have.begin() + r, have.begin() + r + out->ne[0]);
        }
        return want == have;
    }
    float size = 0;
    for (float v : want) { size = std::isfinite(v) ? std::max(size, fabsf(v)) : size; }
    for (size_t i = 0; i < want.size(); i++)
    {
        if (std::isfinite(want[i]) ? !(fabsf(want[i] - have[i]) <= 1e-5f*size) : want[i] != have[i]) { return false; }
    }
    return size > 0;
}

//Returns the median in milliseconds, or a negative number if it was not run
static double time_step(ggml_backend_t backend, const builder & build, bool check)
{
    ggml_context_ptr ctx(ggml_init({ ggml_tensor_overhead()*128 + ggml_graph_overhead(), nullptr, true }));
    fillers fill;
    ggml_tensor * out = build(ctx.get(), fill);
    ggml_cgraph * once = ggml_new_graph(ctx.get());
    ggml_build_forward_expand(once, out);
    ggml_backend_buffer_type_t buft = ggml_backend_get_default_buffer_type(backend);
    double bytes = 0;
    for (ggml_tensor * t = ggml_get_first_tensor(ctx.get()); t; t = ggml_get_next_tensor(ctx.get(), t))
    {
        bytes += t->view_src ? 0 : ggml_backend_buft_get_alloc_size(buft, t);
    }
    if (bytes > MAX_BYTES)
    {
        return -1;
    }
    for (int i = 0; i < ggml_graph_n_nodes(once); i++)
    {
        if (!ggml_backend_supports_op(backend, ggml_graph_node(once, i)))
        {
            return -2;
        }
    }
    ggml_backend_buffer_ptr buffer(ggml_backend_alloc_ctx_tensors(ctx.get(), backend));
    if (!buffer)
    {
        return -3;
    }
    for (auto & f : fill) { f.second(f.first); }

    //The first run also makes the kernels
    double one = 0;
    for (int i = 0; i < 2; i++)
    {
        const int64_t t0 = ggml_time_us();
        if (ggml_backend_graph_compute(backend, once) != GGML_STATUS_SUCCESS) { return -4; }
        one = (ggml_time_us() - t0)/1e3;
    }
    if (check && !same_on_cpu(build, out))
    {
        return -5;
    }
    const int reps = std::max(1, std::min(100, (int) (40/one)));
    const int nodes = ggml_graph_n_nodes(once);
    ggml_context_ptr more(ggml_init({ ggml_tensor_overhead()*(nodes*reps + 8) + ggml_graph_overhead_custom(nodes*reps + 8, false), nullptr, true }));
    ggml_cgraph * graph = ggml_new_graph_custom(more.get(), nodes*reps + 8, false);
    for (int r = 0; r < reps; r++)
    {
        for (int i = 0; i < nodes; i++)
        {
            ggml_tensor * from = ggml_graph_node(once, i);
            ggml_tensor * t = ggml_new_tensor_1d(more.get(), GGML_TYPE_F32, 1);
            *t = *from;
            ggml_graph_add_node(graph, t);
        }
    }
    std::vector<double> ms;
    for (int turn = 0; turn < 5; turn++)
    {
        const int64_t t0 = ggml_time_us();
        if (ggml_backend_graph_compute(backend, graph) != GGML_STATUS_SUCCESS) { return -4; }
        ms.push_back((ggml_time_us() - t0)/1e3/reps);
    }
    std::sort(ms.begin(), ms.end());
    return ms[ms.size()/2];
}

struct shapes
{
    int64_t n_kv;
    int64_t n_tok;
    int64_t size;   //Cells of the whole cache
    int64_t n_pool;
    int64_t n_top;
    int64_t n_sel;
};

static ggml_tensor * scores(ggml_context * ctx, fillers & fill, const shapes & s)
{
    ggml_tensor * t = ggml_new_tensor_2d(ctx, GGML_TYPE_F32, s.n_pool, s.n_tok);
    //The padded last blocks are masked
    fill.push_back({ t, [s](ggml_tensor * x)
    {
        std::mt19937 rng(3);
        std::uniform_real_distribution<float> u(0.0f, 9.0f);
        std::vector<float> v(ggml_nelements(x));
        for (size_t i = 0; i < v.size(); i++) { v[i] = (int64_t) (i%s.n_pool) >= s.n_kv/KPOOL ? -INFINITY : std::max(0.0f, u(rng) - 1.0f); }
        ggml_backend_tensor_set(x, v.data(), 0, ggml_nbytes(x));
    } });
    return t;
}

static ggml_tensor * picks(ggml_context * ctx, fillers & fill, const shapes & s)
{
    ggml_tensor * t = ggml_new_tensor_2d(ctx, GGML_TYPE_I32, s.n_top, s.n_tok);
    const int64_t step = std::max<int64_t>(1, s.n_kv/KPOOL/s.n_top);
    fill.push_back({ t, [s, step](ggml_tensor * x) { fill_ints(x, [&](int64_t i) { return i%s.n_top*step; }); } });
    return t;
}

//The mask of the path without row lists, as build_qsa_mask makes it
static ggml_tensor * fallback_mask(ggml_context * ctx, fillers & fill, const shapes & s)
{
    ggml_tensor * score = scores(ctx, fill, s);
    ggml_tensor * top_k = picks(ctx, fill, s);
    ggml_tensor * pool_idxs = ggml_new_tensor_2d(ctx, GGML_TYPE_I32, KPOOL, s.n_pool);
    fill.push_back({ pool_idxs, [s](ggml_tensor * x) { fill_ints(x, [&](int64_t i) { return std::min(i, s.n_kv); }); } });
    ggml_tensor * tail_idxs = ggml_new_tensor_2d(ctx, GGML_TYPE_I32, KPOOL - 1, s.n_tok);
    fill.push_back({ tail_idxs, [s](ggml_tensor * x) { fill_ints(x, [&](int64_t) { return s.n_kv; }); } });

    ggml_tensor * sel_idx = ggml_get_rows(ctx, pool_idxs, ggml_reshape_1d(ctx, top_k, s.n_top*s.n_tok));
    sel_idx = ggml_reshape_2d(ctx, sel_idx, KPOOL*s.n_top, s.n_tok);
    sel_idx = ggml_concat(ctx, sel_idx, tail_idxs, 0);
    ggml_tensor * mask_all = ggml_new_tensor_4d(ctx, GGML_TYPE_F32, s.n_kv + s.n_sel, 1, 1, 1);
    mask_all = ggml_fill(ctx, mask_all, -INFINITY);
    mask_all = ggml_repeat_4d(ctx, mask_all, s.n_kv + s.n_sel, s.n_tok, 1, 1);
    mask_all = ggml_reshape_3d(ctx, mask_all, 1, s.n_kv + s.n_sel, s.n_tok);
    ggml_tensor * zeros = ggml_new_tensor_4d(ctx, GGML_TYPE_F32, s.n_sel, 1, 1, 1);
    zeros = ggml_fill(ctx, zeros, 0.0f);
    zeros = ggml_repeat_4d(ctx, zeros, s.n_sel, s.n_tok, 1, 1);
    zeros = ggml_reshape_3d(ctx, zeros, 1, s.n_sel, s.n_tok);
    ggml_tensor * top_score = ggml_get_rows(ctx, ggml_reshape_3d(ctx, score, 1, s.n_pool, s.n_tok), top_k);
    ggml_tensor * live_pool = ggml_clamp(ctx, ggml_scale_bias(ctx, top_score, 1.0f, 1.0f), 0.0f, 1.0f);
    live_pool = ggml_reshape_2d(ctx, ggml_repeat_4d(ctx, live_pool, KPOOL, s.n_top, s.n_tok, 1), KPOOL*s.n_top, s.n_tok);
    ggml_tensor * live_tail = ggml_cast(ctx, tail_idxs, GGML_TYPE_F32);
    live_tail = ggml_clamp(ctx, ggml_scale_bias(ctx, live_tail, -1.0f, (float) s.n_kv), 0.0f, 1.0f);
    ggml_tensor * live = ggml_concat(ctx, live_pool, live_tail, 0);
    ggml_tensor * dump = ggml_scale_bias(ctx, ggml_cumsum(ctx, ggml_fill(ctx, live, 1.0f)), 1.0f, (float) (s.n_kv - 1));
    ggml_tensor * idx_f = ggml_cast(ctx, sel_idx, GGML_TYPE_F32);
    idx_f = ggml_add(ctx, ggml_mul(ctx, ggml_sub(ctx, idx_f, dump), live), dump);
    sel_idx = ggml_cast(ctx, idx_f, GGML_TYPE_I32);
    ggml_tensor * sel = ggml_set_rows(ctx, mask_all, zeros, ggml_reshape_3d(ctx, sel_idx, s.n_sel, s.n_tok, 1));
    sel = ggml_view_2d(ctx, sel, s.n_kv, s.n_tok, sel->nb[2], 0);
    return ggml_cont(ctx, sel);
}

static std::vector<float> run_on(ggml_backend_t backend, ggml_type type_k, int64_t n_key, int64_t n_tok, bool in_place, const std::vector<std::vector<char>> & data, int64_t n_head = IDX_HEADS)
{
    ggml_context_ptr ctx(ggml_init({ ggml_tensor_overhead()*16 + ggml_graph_overhead(), nullptr, true }));
    ggml_context * c = ctx.get();
    ggml_tensor * q = ggml_new_tensor_3d(c, GGML_TYPE_F32, IDX_DIM, n_head, n_tok);
    ggml_tensor * k = in_place ? ggml_new_tensor_2d(c, type_k, 2*IDX_DIM, n_key*KPOOL) : ggml_new_tensor_3d(c, type_k, IDX_DIM, 1, n_key);
    ggml_tensor * w = ggml_new_tensor_2d(c, GGML_TYPE_F32, n_head, n_tok);
    ggml_tensor * m = ggml_new_tensor_2d(c, GGML_TYPE_F16, n_key, n_tok);
    ggml_tensor * kv = in_place ? ggml_view_3d(c, k, IDX_DIM, 1, n_key, k->nb[1], k->nb[1]*KPOOL, k->nb[1]*(KPOOL - 1) + k->nb[1]/2) : k;
    ggml_tensor * out = ggml_lightning_indexer(c, q, kv, w, m);
    ggml_cgraph * graph = ggml_new_graph(c);
    ggml_build_forward_expand(graph, out);
    ggml_backend_buffer_ptr buffer(ggml_backend_alloc_ctx_tensors(c, backend));
    int i = 0;
    for (ggml_tensor * t : { q, k, w, m })
    {
        GGML_ASSERT(data[i].size() >= ggml_nbytes(t));
        ggml_backend_tensor_set(t, data[i++].data(), 0, ggml_nbytes(t));
    }
    std::vector<float> res(n_key*n_tok);
    GGML_ASSERT(ggml_backend_graph_compute(backend, graph) == GGML_STATUS_SUCCESS);
    ggml_backend_tensor_get(out, res.data(), 0, ggml_nbytes(out));
    return res;
}

static bool check_indexer(ggml_backend_t backend)
{
    ggml_backend_ptr cpu(ggml_backend_init_by_type(GGML_BACKEND_DEVICE_TYPE_CPU, nullptr));
    std::mt19937 rng(11);
    std::normal_distribution<float> normal(0.0f, 1.0f);
    int bad = 0;
    int count = 0;
    double worst = 0;
    int64_t n_other_bits = 0;
    int64_t n_moved = 0;
    for (ggml_type type : { GGML_TYPE_F32, GGML_TYPE_F16 })
    {
        for (bool in_place : { false, true })
        {
            for (int64_t n_key : { 1, 5, 64, 100, 576, 4160 })
            {
                for (int64_t n_tok : { 1, 2, 3, 4, 7, 8, 9, 15, 64, 71 })
                {
                    if (n_key*n_tok > 100000 && n_tok != 71) { continue; }
                    std::vector<std::vector<char>> data;
                    const auto floats = [&](int64_t n, ggml_type t)
                    {
                        std::vector<float> v(n);
                        for (float & x : v) { x = normal(rng); }
                        std::vector<char> bytes(n*ggml_type_size(t));
                        if (t == GGML_TYPE_F16) { ggml_fp32_to_fp16_row(v.data(), (ggml_fp16_t *) bytes.data(), n); }
                        else { memcpy(bytes.data(), v.data(), bytes.size()); }
                        data.push_back(bytes);
                    };
                    floats(IDX_DIM*IDX_HEADS*n_tok, GGML_TYPE_F32);
                    floats(IDX_DIM*n_key*(in_place ? 2*KPOOL : 1), type);
                    floats(IDX_HEADS*n_tok, GGML_TYPE_F32);
                    std::vector<char> mask(n_key*n_tok*2, 0);
                    for (int64_t i = 0; i < n_key*n_tok; i++) { ((ggml_fp16_t *) mask.data())[i] = ggml_fp32_to_fp16(rng()%5 == 0 ? -INFINITY : 0.0f); }
                    data.push_back(mask);

                    const std::vector<float> want = run_on(cpu.get(), type, n_key, n_tok, in_place, data);
                    const std::vector<float> have = run_on(backend, type, n_key, n_tok, in_place, data);
                    count++;
                    int64_t wrong = 0;
                    int64_t first = -1;
                    for (size_t i = 0; i < want.size(); i++)
                    {
                        //Sums of 4 products of 128 numbers near 1, so 1e-4 is far more than rounding
                        const bool same = std::isinf(want[i]) ? have[i] == want[i] : fabsf(have[i] - want[i]) < 1e-4f;
                        if (!same && first < 0) { first = i; }
                        wrong += !same;
                        if (std::isfinite(want[i]) && std::isfinite(have[i])) { worst = std::max(worst, (double) fabsf(have[i] - want[i])); }
                    }
                    if (wrong && bad++ < 12)
                    {
                        printf("WRONG %s%s, %d keys, %d tokens: %d of %d, first at token %d key %d: %g, should be %g\n", ggml_type_name(type), in_place ? " in place" : "",
                            (int) n_key, (int) n_tok, (int) wrong, (int) want.size(), (int) (first/n_key), (int) (first%n_key), have[first], want[first]);
                    }
                    //A fifth head of zero weight picks the general kernel, which must give the same bits
                    std::vector<std::vector<char>> five = data;
                    five[0].clear();
                    five[2].clear();
                    for (int64_t t = 0; t < n_tok; t++)
                    {
                        const size_t n_q = IDX_DIM*IDX_HEADS*4;
                        const size_t n_w = IDX_HEADS*4;
                        five[0].insert(five[0].end(), data[0].begin() + t*n_q, data[0].begin() + (t + 1)*n_q);
                        five[0].insert(five[0].end(), IDX_DIM*4, 0);
                        five[2].insert(five[2].end(), data[2].begin() + t*n_w, data[2].begin() + (t + 1)*n_w);
                        five[2].insert(five[2].end(), 4, 0);
                    }
                    const std::vector<float> general = run_on(backend, type, n_key, n_tok, in_place, five, IDX_HEADS + 1);
                    for (size_t i = 0; i < have.size(); i++) { n_moved += general[i] != have[i]; }
                    for (int64_t t = 0; t < std::min<int64_t>(n_tok, 9); t++)
                    {
                        std::vector<std::vector<char>> one = data;
                        one[0].assign(data[0].begin() + t*IDX_DIM*IDX_HEADS*4, data[0].begin() + (t + 1)*IDX_DIM*IDX_HEADS*4);
                        one[2].assign(data[2].begin() + t*IDX_HEADS*4, data[2].begin() + (t + 1)*IDX_HEADS*4);
                        one[3].assign(data[3].begin() + t*n_key*2, data[3].begin() + (t + 1)*n_key*2);
                        const std::vector<float> alone = run_on(backend, type, n_key, 1, in_place, one);
                        for (int64_t i = 0; i < n_key; i++) { n_other_bits += alone[i] != have[t*n_key + i]; }
                    }
                }
            }
        }
    }
    printf("indexer: %d of %d cases right, largest difference %.2g, %d numbers other alone than in a batch, %d other than with the kernel for any shape\n",
        count - bad, count, worst, (int) n_other_bits, (int) n_moved);
    //Apple's compiler fuses the products of the two kernels in different ways
    const bool amd = strstr(ggml_backend_dev_description(ggml_backend_get_device(backend)), "AMD") != nullptr;
    return bad == 0 && n_other_bits == 0 && (n_moved == 0 || !amd);
}

//Equal scores must go to the first blocks, the processor may settle them in another way
static bool check_top_k(ggml_backend_t backend)
{
    ggml_backend_ptr cpu(ggml_backend_init_by_type(GGML_BACKEND_DEVICE_TYPE_CPU, nullptr));
    enum { DISTINCT, TIES, EQUAL, FEW_LIVE, NONE_LIVE, N_KINDS };
    const char * names[] = { "distinct", "ties", "all equal", "100 live", "none live" };
    std::mt19937 rng(5);
    int bad = 0;
    int count = 0;
    int n_cpu = 0;
    for (int kind = 0; kind < N_KINDS; kind++)
    {
        for (int64_t n_pool : { 64, 128, 192, 576, 1088, 4160, 25664, 32768 })
        {
            for (int64_t n_tok : { 1, 4, 64, 512 })
            {
                const int64_t k = std::min<int64_t>(N_TOP, n_pool);
                std::vector<float> score(n_pool*n_tok);
                for (int64_t t = 0; t < n_tok; t++)
                {
                    float * row = &score[t*n_pool];
                    for (int64_t i = 0; i < n_pool; i++)
                    {
                        row[i] = kind == DISTINCT ? i*0.001f : kind == TIES ? (float) (rng()%20) : kind == EQUAL ? 0.0f : kind == FEW_LIVE && i < 100 ? i*0.5f : -INFINITY;
                    }
                    if (kind == DISTINCT || kind == FEW_LIVE) { std::shuffle(row, row + n_pool, rng); }
                }
                std::vector<int32_t> picks[2];
                for (int side = 0; side < 2; side++)
                {
                    ggml_backend_t b = side ? cpu.get() : backend;
                    ggml_context_ptr ctx(ggml_init({ ggml_tensor_overhead()*4 + ggml_graph_overhead(), nullptr, true }));
                    ggml_tensor * in = ggml_new_tensor_2d(ctx.get(), GGML_TYPE_F32, n_pool, n_tok);
                    ggml_tensor * out = ggml_top_k(ctx.get(), in, k);
                    ggml_cgraph * graph = ggml_new_graph(ctx.get());
                    ggml_build_forward_expand(graph, out);
                    if (!ggml_backend_supports_op(b, out)) { printf("top_k: not on this card\n"); return false; }
                    ggml_backend_buffer_ptr buffer(ggml_backend_alloc_ctx_tensors(ctx.get(), b));
                    ggml_backend_tensor_set(in, score.data(), 0, ggml_nbytes(in));
                    GGML_ASSERT(ggml_backend_graph_compute(b, graph) == GGML_STATUS_SUCCESS);
                    picks[side].resize(k*n_tok);
                    ggml_backend_tensor_get(out, picks[side].data(), 0, ggml_nbytes(out));
                }
                bool right = true;
                bool same = true;
                std::vector<int32_t> want(n_pool);
                for (int64_t t = 0; t < n_tok; t++)
                {
                    const float * row = &score[t*n_pool];
                    for (int64_t i = 0; i < n_pool; i++) { want[i] = i; }
                    std::partial_sort(want.begin(), want.begin() + k, want.end(), [&](int32_t a, int32_t b) { return row[a] != row[b] ? row[a] > row[b] : a < b; });
                    std::sort(want.begin(), want.begin() + k);
                    for (int side = 0; side < 2; side++) { std::sort(picks[side].begin() + t*k, picks[side].begin() + (t + 1)*k); }
                    right &= std::equal(want.begin(), want.begin() + k, picks[0].begin() + t*k);
                    same &= std::equal(want.begin(), want.begin() + k, picks[1].begin() + t*k);
                }
                count++;
                n_cpu += !same;
                if (!right && bad++ < 12) { printf("WRONG top_k, %s, %d blocks, %d tokens\n", names[kind], (int) n_pool, (int) n_tok); }
            }
        }
    }
    printf("top_k: %d of %d cases right (the processor settles equal scores in another way in %d)\n", count - bad, count, n_cpu);
    return bad == 0;
}

static double time_upload(ggml_backend_t backend, ggml_type type, int64_t n)
{
    ggml_context_ptr ctx(ggml_init({ ggml_tensor_overhead()*2, nullptr, true }));
    ggml_tensor * t = ggml_new_tensor_1d(ctx.get(), type, n);
    ggml_backend_buffer_ptr buffer(ggml_backend_alloc_ctx_tensors(ctx.get(), backend));
    if (!buffer) { return -3; }
    std::vector<char> data(ggml_nbytes(t), 1);
    std::vector<double> ms;
    for (int turn = 0; turn < 7; turn++)
    {
        const int64_t t0 = ggml_time_us();
        ggml_backend_tensor_set(t, data.data(), 0, data.size());
        ggml_backend_synchronize(backend);
        ms.push_back((ggml_time_us() - t0)/1e3);
    }
    std::sort(ms.begin(), ms.end());
    return ms[ms.size()/2];
}

static void time_ops(ggml_backend_t backend, int64_t n_kv, int64_t n_tok, const std::string & only)
{
    shapes s;
    s.n_kv = n_kv;
    s.n_tok = n_tok;
    s.size = n_kv;
    s.n_pool = GGML_PAD(n_kv/KPOOL + 1, 64);
    s.n_top = std::min<int64_t>(N_TOP, s.n_pool);
    s.n_sel = KPOOL*s.n_top + KPOOL - 1;

    struct step { const char * name; std::function<ggml_tensor * (ggml_context *, fillers &)> build; };
    const std::vector<step> steps =
    {
        { "gather_pooled", [&](ggml_context * ctx, fillers & fill)
        {
            ggml_tensor * k = ggml_new_tensor_2d(ctx, GGML_TYPE_F16, 2*IDX_DIM, s.size);
            fill.push_back({ k, fill_random });
            ggml_tensor * cells = ggml_new_tensor_1d(ctx, GGML_TYPE_I32, s.n_pool);
            fill.push_back({ cells, [&](ggml_tensor * x) { fill_ints(x, [&](int64_t i) { return std::min(i*KPOOL + KPOOL - 1, s.size - 1); }); } });
            return ggml_get_rows(ctx, ggml_view_2d(ctx, k, IDX_DIM, s.size, k->nb[1], IDX_DIM*2), cells);
        } },
        { "indexer", [&](ggml_context * ctx, fillers & fill)
        {
            ggml_tensor * q = ggml_new_tensor_3d(ctx, GGML_TYPE_F32, IDX_DIM, IDX_HEADS, s.n_tok);
            ggml_tensor * k = ggml_new_tensor_3d(ctx, GGML_TYPE_F32, IDX_DIM, 1, s.n_pool);
            ggml_tensor * w = ggml_new_tensor_2d(ctx, GGML_TYPE_F32, IDX_HEADS, s.n_tok);
            ggml_tensor * m = ggml_new_tensor_2d(ctx, GGML_TYPE_F16, s.n_pool, s.n_tok);
            for (ggml_tensor * t : { q, k, w }) { fill.push_back({ t, fill_random }); }
            fill.push_back({ m, fill_zero });
            return ggml_lightning_indexer(ctx, q, k, w, m);
        } },
        { "top_k", [&](ggml_context * ctx, fillers & fill) { return ggml_top_k(ctx, scores(ctx, fill, s), s.n_top); } },
        { "mask (old)", [&](ggml_context * ctx, fillers & fill) { return fallback_mask(ctx, fill, s); } },
        { "K x q (old)", [&](ggml_context * ctx, fillers & fill)
        {
            ggml_tensor * k = ggml_new_tensor_3d(ctx, GGML_TYPE_F16, HEAD_DIM, N_HEAD_KV, s.n_kv);
            ggml_tensor * q = ggml_new_tensor_3d(ctx, GGML_TYPE_F32, HEAD_DIM, N_HEAD, s.n_tok);
            fill.push_back({ k, fill_random });
            fill.push_back({ q, fill_random });
            return ggml_mul_mat(ctx, ggml_permute(ctx, k, 0, 2, 1, 3), ggml_permute(ctx, q, 0, 2, 1, 3));
        } },
        { "softmax (old)", [&](ggml_context * ctx, fillers & fill)
        {
            ggml_tensor * kq = ggml_new_tensor_3d(ctx, GGML_TYPE_F32, s.n_kv, s.n_tok, N_HEAD);
            ggml_tensor * m = ggml_new_tensor_2d(ctx, GGML_TYPE_F32, s.n_kv, s.n_tok);
            fill.push_back({ kq, fill_random });
            fill.push_back({ m, fill_zero });
            return ggml_soft_max_ext(ctx, kq, m, 1.0f/sqrtf(HEAD_DIM), 0.0f);
        } },
        { "V x kq (old)", [&](ggml_context * ctx, fillers & fill)
        {
            ggml_tensor * v = ggml_new_tensor_2d(ctx, GGML_TYPE_F16, s.size, HEAD_DIM*N_HEAD_KV);
            ggml_tensor * kq = ggml_new_tensor_3d(ctx, GGML_TYPE_F32, s.n_kv, s.n_tok, N_HEAD);
            fill.push_back({ v, fill_random });
            fill.push_back({ kq, fill_random });
            return ggml_mul_mat(ctx, ggml_reshape_3d(ctx, v, s.size, HEAD_DIM, N_HEAD_KV), kq);
        } },
    };
    printf("n_kv %6d, %3d tokens, %5d blocks:", (int) n_kv, (int) n_tok, (int) s.n_pool);
    for (const step & t : steps)
    {
        if (!only.empty() && only != std::string(t.name).substr(0, only.size())) { continue; }
        const double ms = time_step(backend, t.build, !only.empty());
        if (ms < 0) { printf("  %s %s", t.name, ms == -1 ? "too big" : ms == -2 ? "not on this card" : ms == -5 ? "WRONG RESULT, no time" : "FAILED"); }
        else { printf("  %s %.3f", t.name, ms); }
        fflush(stdout);
    }
    if (!only.empty()) { printf("\n"); return; }
    printf("  | uploads: pool_mask %.3f  pool_cells %.3f  pool_idxs %.3f ms\n", time_upload(backend, GGML_TYPE_F16, s.n_pool*n_tok),
        time_upload(backend, GGML_TYPE_I32, s.n_pool), time_upload(backend, GGML_TYPE_I32, s.n_pool*KPOOL));
}

//The times come from LLAMA_GRAPH_TIMES=N, which prints a line every N graphs
static int time_host(int argc, char ** argv)
{
    if (argc < 5) { return 2; } //host MODEL N_CTX N_UBATCH [NGL [FLASH]]
    const int n_ctx = atoi(argv[3]);
    const int n_ubatch = atoi(argv[4]);
    llama_model_params mp = llama_model_default_params();
    mp.n_gpu_layers = argc > 5 ? atoi(argv[5]) : 99;
    //The tiny test model would pick everything
    llama_model_kv_override over[2] = {};
    over[0].tag = LLAMA_KV_OVERRIDE_TYPE_INT;
    snprintf(over[0].key, sizeof(over[0].key), "qwen4exp.attention.indexer.top_k");
    over[0].val_i64 = KPOOL*N_TOP;
    mp.kv_overrides = over;
    llama_model * model = llama_model_load_from_file(argv[2], mp);
    if (!model) { return 1; }
    llama_context_params cp = llama_context_default_params();
    cp.n_ctx = n_ctx + 256;
    cp.n_batch = n_ubatch;
    cp.n_ubatch = n_ubatch;
    cp.flash_attn_type = argc > 6 && atoi(argv[6]) ? LLAMA_FLASH_ATTN_TYPE_ENABLED : LLAMA_FLASH_ATTN_TYPE_DISABLED;
    llama_context * ctx = llama_init_from_model(model, cp);
    if (!ctx) { return 1; }
    const int n_vocab = llama_vocab_n_tokens(llama_model_get_vocab(model));
    std::mt19937 rng(1);
    std::vector<llama_token> tokens(n_ubatch);
    int at = 0;
    const auto feed = [&](int n)
    {
        for (int i = 0; i < n; i++) { tokens[i] = 1 + rng()%(n_vocab - 1); }
        at += n;
        return llama_decode(ctx, llama_batch_get_one(tokens.data(), n)) == 0;
    };
    for (int stop = 2048; stop <= n_ctx; stop *= 2)
    {
        while (at + n_ubatch <= stop - 64) { if (!feed(n_ubatch)) { return 1; } }
        fprintf(stderr, "at %d cells, one token at a time:\n", at);
        for (int i = 0; i < 48; i++) { if (!feed(1)) { return 1; } }
        fprintf(stderr, "from %d cells, %d tokens at a time:\n", at, n_ubatch);
    }
    llama_free(ctx);
    llama_model_free(model);
    return 0;
}

int main(int argc, char ** argv)
{
    if (argc > 1 && strcmp(argv[1], "host") == 0) { return time_host(argc, argv); }
    ggml_backend_load_all();
    ggml_backend_ptr backend(ggml_backend_init_by_type(GGML_BACKEND_DEVICE_TYPE_GPU, nullptr));
    if (!backend)
    {
        printf("no card, nothing checked\n");
        return 0;
    }
    printf("%s, memory %s\n", ggml_backend_dev_description(ggml_backend_get_device(backend.get())),
        ggml_backend_buft_name(ggml_backend_get_default_buffer_type(backend.get())));

    const std::string mode = argc > 1 ? argv[1] : "ops";
    if (mode == "check") { return (int) !check_indexer(backend.get()) + (int) !check_top_k(backend.get()); }
    if (mode == "ops" || mode == "indexer" || mode == "gather_pooled" || mode == "top_k")
    {
        std::vector<int64_t> lengths;
        for (int i = 2; i < argc; i++) { lengths.push_back(atoll(argv[i])); }
        if (lengths.empty()) { lengths = { 2048, 16384, 102400 }; }
        for (int64_t n_kv : lengths)
        {
            for (int64_t n_tok : { 1, 4, 64, 512 }) { time_ops(backend.get(), n_kv, n_tok, mode == "ops" ? "" : mode); }
        }
        return 0;
    }
    return 2;
}
