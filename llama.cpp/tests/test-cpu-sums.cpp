//The quicker ways of ggml-cpu/sums.h give the same bits as the plain ones, on layers in the shapes of a 35B hybrid model, with made-up weights
//Usage: test-cpu-sums                                     compares them, small
//       test-cpu-sums <layers> <tokens> <threads> <times>  how long a layer takes (50 MB of weights each)

#include "ggml.h"
#include "ggml-alloc.h"
#include "ggml-backend.h"
#include "ggml-cpp.h"
#include "ggml-cpu.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <random>
#include <string>
#include <vector>

static const int N_EMBD = 2048, HC = 4, N_LOW = 256, HEAD = 128, N_HEAD_V = 32, N_HEAD_K = 16, N_CONV = 4, N_PEND = 3;
static const int N_CHANNEL = HEAD*N_HEAD_K*2 + HEAD*N_HEAD_V;

struct layer
{
    ggml_tensor * gamma[2], * down[2], * up[2], * qkvz, * ba, * dt, * a, * kernel, * norm, * out, * shexp[3], * router;
    ggml_tensor * state, * conv, * pend_k, * pend_v, * pend_gb;
};

static std::mt19937 rng(7);

static void fill(ggml_tensor * t, float scale)
{
    const int64_t n = ggml_nelements(t);
    std::uniform_real_distribution<float> u(-scale, scale);
    std::vector<float> f(std::min<int64_t>(n, 1 << 18));
    for (float & x : f) { x = u(rng); }
    std::vector<char> q(ggml_row_size(t->type, f.size()));
    ggml_quantize_chunk(t->type, f.data(), q.data(), 0, 1, f.size(), nullptr);
    //Large ones repeat the same piece
    for (size_t at = 0; at < ggml_nbytes(t); at += q.size())
    {
        ggml_backend_tensor_set(t, q.data(), at, std::min(q.size(), ggml_nbytes(t) - at));
    }
}

struct graph
{
    ggml_context * ctx;
    ggml_cgraph  * gf;
    int64_t nt;

    ggml_tensor * mix(ggml_tensor * res, ggml_tensor * gamma, ggml_tensor * down, ggml_tensor * up, ggml_tensor ** inject)
    {
        ggml_tensor * x = ggml_mul(ctx, ggml_rms_norm(ctx, res, 1e-6f), gamma);
        x = ggml_reshape_2d(ctx, x, N_EMBD*HC, nt);
        ggml_tensor * lo = ggml_scale(ctx, ggml_mul_mat(ctx, down, x), 0.25f);
        *inject = ggml_view_2d(ctx, lo, HC, nt, lo->nb[1], N_LOW*4);
        ggml_tensor * gate = ggml_mul_mat(ctx, up, ggml_silu(ctx, ggml_view_2d(ctx, lo, N_LOW, nt, lo->nb[1], 0)));
        return ggml_dsv4_hc_pre_gated(ctx, ggml_reshape_3d(ctx, x, N_EMBD, HC, nt), ggml_reshape_3d(ctx, gate, N_EMBD, HC, nt), 0.25f);
    }

    ggml_tensor * combine(ggml_tensor * res, ggml_tensor * cur, ggml_tensor * inject)
    {
        return ggml_dsv4_hc_post(ctx, cur, res, ggml_scale(ctx, ggml_sigmoid(ctx, inject), 2.0f), nullptr);
    }

    //rep is how many pending tokens go first, or null when there is no drafting
    ggml_tensor * recurrent(const layer & l, ggml_tensor * cur, ggml_tensor * rep, bool keep)
    {
        ggml_tensor * qkvz = ggml_mul_mat(ctx, l.qkvz, cur);
        ggml_tensor * z    = ggml_view_3d(ctx, qkvz, HEAD, N_HEAD_V, nt, HEAD*4, qkvz->nb[1], N_CHANNEL*4);
        ggml_tensor * ba   = ggml_mul_mat(ctx, l.ba, cur);
        ggml_tensor * beta = ggml_sigmoid(ctx, ggml_view_4d(ctx, ba, 1, N_HEAD_V, nt, 1, 4, ba->nb[1], ba->nb[1]*nt, 0));
        ggml_tensor * gate = ggml_mul(ctx, ggml_softplus(ctx, ggml_add(ctx, ggml_view_2d(ctx, ba, N_HEAD_V, nt, ba->nb[1], N_HEAD_V*4), l.dt)), l.a);
        gate = ggml_reshape_4d(ctx, gate, 1, N_HEAD_V, nt, 1);

        ggml_tensor * qkv  = ggml_view_2d(ctx, qkvz, N_CHANNEL, nt, qkvz->nb[1], 0);
        ggml_tensor * cols = ggml_concat(ctx, l.conv, qkv, 1);
        ggml_build_forward_expand(gf, ggml_cpy(ctx, ggml_view_2d(ctx, cols, N_CHANNEL, N_CONV - 1, cols->nb[1], nt*cols->nb[1]), l.conv));
        ggml_tensor * c = ggml_silu(ctx, ggml_ssm_conv(ctx, ggml_cont(ctx, ggml_transpose(ctx, cols)), l.kernel));
        ggml_tensor * q = ggml_l2_norm(ctx, ggml_view_4d(ctx, c, HEAD, N_HEAD_K, nt, 1, HEAD*4, c->nb[1], c->nb[1]*nt, 0), 1e-6f);
        ggml_tensor * k = ggml_l2_norm(ctx, ggml_view_4d(ctx, c, HEAD, N_HEAD_K, nt, 1, HEAD*4, c->nb[1], c->nb[1]*nt, HEAD*N_HEAD_K*4), 1e-6f);
        ggml_tensor * v = ggml_view_4d(ctx, c, HEAD, N_HEAD_V, nt, 1, HEAD*4, c->nb[1], c->nb[1]*nt, 2*HEAD*N_HEAD_K*4);

        ggml_tensor * r = ggml_gated_delta_net_ext(ctx, q, k, v, gate, beta, ggml_view_tensor(ctx, l.state),
            rep ? l.pend_k : nullptr, rep ? l.pend_v : nullptr, rep ? l.pend_gb : nullptr, rep, rep && keep);
        ggml_tensor * o = ggml_view_3d(ctx, r, HEAD, N_HEAD_V, nt, HEAD*4, HEAD*N_HEAD_V*4, 0);
        ggml_tensor * s = ggml_view_2d(ctx, r, HEAD*HEAD*N_HEAD_V, 1, HEAD*HEAD*N_HEAD_V*4, HEAD*N_HEAD_V*nt*4);
        ggml_build_forward_expand(gf, ggml_cpy(ctx, s, ggml_view_2d(ctx, l.state, HEAD*HEAD*N_HEAD_V, 1, HEAD*HEAD*N_HEAD_V*4, 0)));

        o = ggml_mul(ctx, ggml_mul(ctx, ggml_rms_norm(ctx, o, 1e-6f), l.norm), ggml_sigmoid(ctx, z));
        return ggml_mul_mat(ctx, l.out, ggml_reshape_2d(ctx, o, HEAD*N_HEAD_V, nt));
    }

    ggml_tensor * shared(const layer & l, ggml_tensor * cur)
    {
        ggml_tensor * x = ggml_mul(ctx, ggml_silu(ctx, ggml_mul_mat(ctx, l.shexp[0], cur)), ggml_mul_mat(ctx, l.shexp[1], cur));
        x = ggml_mul_mat(ctx, l.shexp[2], x);
        ggml_tensor * p = ggml_soft_max(ctx, ggml_mul_mat(ctx, l.router, cur));
        return ggml_mul(ctx, x, ggml_sum_rows(ctx, ggml_sqr(ctx, p)));
    }
};

static int run(int n_layer, int nt, int n_threads, int times, bool report)
{
    ggml_backend_ptr cpu(ggml_backend_cpu_init());
    ggml_backend_cpu_set_n_threads(cpu.get(), n_threads);

    ggml_init_params params = { ggml_tensor_overhead()*(n_layer*24 + 8), nullptr, true };
    ggml_context_ptr wctx(ggml_init(params));
    std::vector<layer> layers(n_layer);
    const auto make = [&](ggml_type type, int64_t a, int64_t b = 1, int64_t c = 1, int64_t d = 1) { return ggml_new_tensor_4d(wctx.get(), type, a, b, c, d); };
    std::map<ggml_tensor *, float> scales;
    int i = 0;
    for (layer & l : layers)
    {
        const ggml_type type = i++ % 8 == 7 ? GGML_TYPE_Q5_K : GGML_TYPE_Q8_0;
        for (int k = 0; k < 2; k++)
        {
            scales[l.gamma[k] = make(GGML_TYPE_F32, N_EMBD, HC)] = 1.0f;
            scales[l.down[k]  = make(type, N_EMBD*HC, N_LOW + HC)] = 0.05f;
            scales[l.up[k]    = make(type, N_LOW, N_EMBD*HC)] = 0.3f;
        }
        scales[l.qkvz     = make(type, N_EMBD, N_CHANNEL + HEAD*N_HEAD_V)] = 0.05f;
        scales[l.ba       = make(type, N_EMBD, 2*N_HEAD_V)] = 0.05f;
        scales[l.dt       = make(GGML_TYPE_F32, N_HEAD_V)] = 1.0f;
        scales[l.a        = make(GGML_TYPE_F32, N_HEAD_V)] = 0.5f;
        scales[l.kernel   = make(GGML_TYPE_F32, N_CONV, N_CHANNEL)] = 0.5f;
        scales[l.norm     = make(GGML_TYPE_F32, HEAD)] = 1.0f;
        scales[l.out      = make(type, HEAD*N_HEAD_V, N_EMBD)] = 0.05f;
        scales[l.shexp[0] = make(type, N_EMBD, 512)] = 0.05f;
        scales[l.shexp[1] = make(type, N_EMBD, 512)] = 0.05f;
        scales[l.shexp[2] = make(type, 512, N_EMBD)] = 0.05f;
        scales[l.router   = make(GGML_TYPE_F32, N_EMBD, 256)] = 0.05f;
        scales[l.state    = make(GGML_TYPE_F32, HEAD, HEAD, N_HEAD_V)] = 0.1f;
        scales[l.conv     = make(GGML_TYPE_F32, N_CHANNEL, N_CONV - 1)] = 0.5f;
        scales[l.pend_k   = make(GGML_TYPE_F32, HEAD, N_HEAD_K, N_PEND)] = 0.1f;
        scales[l.pend_v   = make(GGML_TYPE_F32, HEAD, N_HEAD_V, N_PEND)] = 0.5f;
        scales[l.pend_gb  = make(GGML_TYPE_F32, 1, N_HEAD_V, 2*N_PEND)] = 0.5f;
    }
    ggml_tensor * start = make(GGML_TYPE_F32, N_EMBD, HC, nt);
    ggml_tensor * rep   = make(GGML_TYPE_I32, 1);
    scales[start] = 1.0f;
    ggml_backend_buffer_ptr weights(ggml_backend_alloc_ctx_tensors(wctx.get(), cpu.get()));
    //In the order they were made, so that every run has the same
    for (ggml_tensor * t = ggml_get_first_tensor(wctx.get()); t; t = ggml_get_next_tensor(wctx.get(), t))
    {
        if (t != rep) { fill(t, scales[t]); }
    }
    //Gates below 0 and betas above, or the state would grow without end
    for (const layer & l : layers)
    {
        for (ggml_tensor * t : { l.a, l.pend_gb })
        {
            std::vector<float> f(ggml_nelements(t));
            ggml_backend_tensor_get(t, f.data(), 0, ggml_nbytes(t));
            for (size_t k = 0; k < f.size(); k++) { f[k] = t == l.pend_gb && k >= f.size()/2 ? std::fabs(f[k]) : -std::fabs(f[k]); }
            ggml_backend_tensor_set(t, f.data(), 0, ggml_nbytes(t));
        }
    }
    const int32_t n_rep = 2;
    ggml_backend_tensor_set(rep, &n_rep, 0, 4);

    uint64_t sum = 14695981039346656037ull;
    const auto add = [&](ggml_tensor * t)
    {
        std::vector<float> f(ggml_nelements(t));
        ggml_backend_tensor_get(t, f.data(), 0, ggml_nbytes(t));
        for (const float x : f)
        {
            GGML_ASSERT(std::isfinite(x));
            uint32_t bits;
            memcpy(&bits, &x, 4);
            sum = (sum ^ bits)*1099511628211ull;
        }
    };

    //Without drafting, with it, and as after a long draft
    for (int kind = 0; kind < 3; kind++)
    {
        ggml_init_params gparams = { ggml_tensor_overhead()*(n_layer*160 + 64) + ggml_graph_overhead_custom(n_layer*160 + 64, false), nullptr, true };
        ggml_context_ptr ctx(ggml_init(gparams));
        graph g { ctx.get(), ggml_new_graph_custom(ctx.get(), n_layer*160 + 64, false), nt };
        ggml_tensor * res = ggml_scale(ctx.get(), start, 1.0f);
        for (const layer & l : layers)
        {
            ggml_tensor * inject, * other;
            ggml_tensor * cur   = g.mix(res, l.gamma[0], l.down[0], l.up[0], &inject);
            ggml_build_forward_expand(g.gf, cur);
            //The experts are guessed before attention in the same way
            ggml_build_forward_expand(g.gf, ggml_argsort_top_k(ctx.get(), ggml_mul_mat(ctx.get(), l.router, g.mix(res, l.gamma[1], l.down[1], l.up[1], &other)), 5));
            res = g.combine(res, g.recurrent(l, cur, kind ? rep : nullptr, kind == 1), inject);
            cur = g.mix(res, l.gamma[1], l.down[1], l.up[1], &inject);
            res = g.combine(res, g.shared(l, cur), inject);
        }
        ggml_build_forward_expand(g.gf, res);
        ggml_gallocr_ptr alloc(ggml_gallocr_new(ggml_backend_get_default_buffer_type(cpu.get())));
        ggml_gallocr_alloc_graph(alloc.get(), g.gf);

        std::vector<int64_t> took;
        for (int k = 0; k < times; k++)
        {
            const int64_t t = ggml_time_us();
            ggml_backend_graph_compute(cpu.get(), g.gf);
            took.push_back(ggml_time_us() - t);
        }
        std::sort(took.begin(), took.end());
        if (report)
        {
            printf("%s: %.2f ms best, %.2f middle, %d nodes\n", kind == 0 ? "no drafting" : kind == 1 ? "drafting" : "long draft", took[0]/1000.0, took[took.size()/2]/1000.0, ggml_graph_n_nodes(g.gf));
        }
        add(res);
        for (const layer & l : layers) { add(l.state); add(l.conv); }
    }
    printf("sum %016llx\n", (unsigned long long) sum);
    return 0;
}

static std::string sum_of(const std::string & command)
{
    std::string text;
    FILE * f = popen(command.c_str(), "r");
    char line[256];
    while (f && fgets(line, sizeof(line), f)) { text += line; }
    if (!f || pclose(f) != 0) { return ""; }
    return text;
}

int main(int argc, char ** argv)
{
    if (argc >= 5)
    {
        return run(atoi(argv[1]), atoi(argv[2]), atoi(argv[3]), atoi(argv[4]), argc == 5);
    }
    int failed = 0;
    const std::string self = std::string("'") + argv[0] + "' 1 ";
    for (const char * tokens : { "1", "2", "3", "5" })
    {
        const std::string plain = sum_of("GGML_CPU_PLAIN=split,alone,state,mix,pair,turn " + self + tokens + " 1 2 quiet");
        for (const char * way : { "split", "alone", "state", "mix", "pair", "turn", "none" })
        {
            //One way on its own, then all together. "none" is not a way, so nothing is turned off
            std::string off;
            for (const char * other : { "split", "alone", "state", "mix", "pair", "turn" })
            {
                if (strcmp(way, "none") != 0 && strcmp(way, other) != 0) { off += std::string(other) + ","; }
            }
            for (const char * threads : { " 1", " 2" })
            {
                const bool same = !plain.empty() && sum_of("GGML_CPU_PLAIN=" + off + " " + self + tokens + threads + " 2 quiet") == plain;
                printf("%s tokens, %s,%s threads: %s\n", tokens, way, threads, same ? "same" : "DIFFERENT");
                failed += !same;
            }
        }
    }
    return failed ? 1 : 0;
}
