//How fast each device does everything in a layer but the experts, for one word, in one go and in short bursts
//The weights are zeros in the shapes of a 35B mixture-of-experts model, 1.6 GB in all

#include "ggml.h"
#include "ggml-alloc.h"
#include "ggml-backend.h"
#include "ggml-cpp.h"
#include "ggml-cpu.h"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

static const int N_LAYER = 40;

struct layer
{
    ggml_tensor * qkvz, * out, * down[2], * up[2], * shexp[3], * gate, * gamma[2];
};

static void wait_us(int64_t us)
{
    const int64_t end = ggml_time_us() + us;
    while (ggml_time_us() < end) {}
}

//big: the large products, small: everything else
static ggml_tensor * build(ggml_context * ctx, const layer & l, ggml_tensor * res, bool big, bool small)
{
    const int64_t nt = res->ne[2];
    ggml_tensor * cur = res;
    for (int k = 0; k < 2; k++)
    {
        ggml_tensor * x = ggml_reshape_2d(ctx, res, 8192, nt);
        if (small)
        {
            x = ggml_reshape_2d(ctx, ggml_mul(ctx, ggml_rms_norm(ctx, res, 1e-6f), l.gamma[k]), 8192, nt);
        }
        ggml_tensor * mixed = ggml_cont(ctx, ggml_view_2d(ctx, x, 2048, nt, x->nb[1], 0));
        if (big)
        {
            ggml_tensor * lo = ggml_mul_mat(ctx, l.down[k], x);
            lo = ggml_silu(ctx, ggml_cont(ctx, ggml_view_2d(ctx, lo, 256, nt, lo->nb[1], 0)));
            ggml_tensor * gate = ggml_mul_mat(ctx, l.up[k], lo);
            ggml_tensor * gated = ggml_mul(ctx, x, ggml_sigmoid(ctx, gate));
            mixed = ggml_cont(ctx, ggml_view_2d(ctx, gated, 2048, nt, gated->nb[1], 0));
        }
        if (small)
        {
            for (int c = 1; c < 4; c++)
            {
                mixed = ggml_add(ctx, mixed, ggml_view_2d(ctx, x, 2048, nt, x->nb[1], c*2048*4));
            }
            mixed = ggml_scale(ctx, mixed, 0.25f);
        }
        if (big && k == 0)
        {
            ggml_tensor * q = ggml_mul_mat(ctx, l.qkvz, mixed);
            cur = ggml_mul_mat(ctx, l.out, ggml_cont(ctx, ggml_view_2d(ctx, q, 4096, nt, q->nb[1], 0)));
        }
        else if (big)
        {
            ggml_tensor * router = ggml_mul_mat(ctx, l.gate, mixed);
            ggml_tensor * a = ggml_mul(ctx, ggml_silu(ctx, ggml_mul_mat(ctx, l.shexp[0], mixed)), ggml_mul_mat(ctx, l.shexp[1], mixed));
            cur = ggml_mul_mat(ctx, l.shexp[2], a);
            cur = ggml_add(ctx, cur, ggml_repeat(ctx, ggml_sum_rows(ctx, router), cur));
        }
        else
        {
            cur = mixed;
        }
        cur = ggml_repeat_4d(ctx, ggml_reshape_3d(ctx, cur, 2048, 1, nt), 2048, 4, nt, 1);
        res = ggml_add(ctx, res, cur);
    }
    return res;
}

static void run(ggml_backend_t backend, const std::vector<layer> & layers, int nt, int per_graph, int gap_us, bool big, bool small, const char * what)
{
    ggml_backend_buffer_type_t buft = ggml_backend_get_default_buffer_type(backend);
    std::vector<ggml_context_ptr> ctxs;
    std::vector<ggml_backend_buffer_ptr> buffers;
    std::vector<ggml_cgraph *> graphs;
    int n_nodes = 0;
    for (int il = 0; il < N_LAYER; il += per_graph)
    {
        ctxs.emplace_back(ggml_init({ ggml_tensor_overhead()*200*per_graph + ggml_graph_overhead_custom(200*per_graph, false), nullptr, true }));
        ggml_context * ctx = ctxs.back().get();
        ggml_tensor * res = ggml_new_tensor_3d(ctx, GGML_TYPE_F32, 2048, 4, nt);
        ggml_tensor * cur = res;
        for (int k = 0; k < per_graph; k++)
        {
            cur = build(ctx, layers[il + k], cur, big, small);
        }
        ggml_cgraph * graph = ggml_new_graph_custom(ctx, 200*per_graph, false);
        ggml_build_forward_expand(graph, cur);
        buffers.emplace_back(ggml_backend_alloc_ctx_tensors_from_buft(ctx, buft));
        ggml_backend_buffer_clear(buffers.back().get(), 0);
        graphs.push_back(graph);
        n_nodes += ggml_graph_n_nodes(graph);
    }
    const int N = 24;
    std::vector<double> ms;
    for (int i = 0; i < N; i++)
    {
        const int64_t from = ggml_time_us();
        for (ggml_cgraph * graph : graphs)
        {
            wait_us(gap_us);
            ggml_backend_graph_compute(backend, graph);
        }
        ms.push_back((ggml_time_us() - from)/1000.0 - (double) gap_us*graphs.size()/1000);
    }
    double sum = 0;
    for (int i = N/2; i < N; i++) { sum += ms[i]; }
    printf("%-6s %2d words, %2d graphs, %4d us between them, %-11s %5d nodes: %7.2f ms for 40 layers\n",
        ggml_backend_name(backend), nt, (int) graphs.size(), gap_us, what, n_nodes, sum/(N - N/2));
    fflush(stdout);
}

int main(int argc, char ** argv)
{
    const bool cpu_too = argc < 2 || strcmp(argv[1], "gpu") != 0;
    ggml_backend_load_all();
    for (enum ggml_backend_dev_type type : { GGML_BACKEND_DEVICE_TYPE_GPU, GGML_BACKEND_DEVICE_TYPE_CPU })
    {
        if (type == GGML_BACKEND_DEVICE_TYPE_CPU && !cpu_too) { continue; }
        ggml_backend_ptr backend(ggml_backend_init_by_type(type, nullptr));
        if (!backend && type == GGML_BACKEND_DEVICE_TYPE_GPU) { backend.reset(ggml_backend_init_by_type(GGML_BACKEND_DEVICE_TYPE_IGPU, nullptr)); }
        if (!backend) { continue; }
        if (type == GGML_BACKEND_DEVICE_TYPE_CPU) { ggml_backend_cpu_set_n_threads(backend.get(), 8); }
        ggml_context_ptr ctx(ggml_init({ ggml_tensor_overhead()*N_LAYER*16, nullptr, true }));
        std::vector<layer> layers(N_LAYER);
        const auto q8 = [&](int64_t a, int64_t b) { return ggml_new_tensor_2d(ctx.get(), GGML_TYPE_Q8_0, a, b); };
        for (layer & l : layers)
        {
            l.qkvz = q8(2048, 12288); l.out = q8(4096, 2048);
            for (int k = 0; k < 2; k++) { l.down[k] = q8(8192, 260); l.up[k] = q8(256, 8192); l.gamma[k] = ggml_new_tensor_2d(ctx.get(), GGML_TYPE_F32, 2048, 4); }
            l.shexp[0] = q8(2048, 512); l.shexp[1] = q8(2048, 512); l.shexp[2] = q8(512, 2048);
            l.gate = ggml_new_tensor_2d(ctx.get(), GGML_TYPE_F32, 2048, 256);
        }
        ggml_backend_buffer_ptr weights(ggml_backend_alloc_ctx_tensors(ctx.get(), backend.get()));
        ggml_backend_buffer_clear(weights.get(), 0);
        printf("weights %.0f MB\n", ggml_backend_buffer_get_size(weights.get())/1e6);
        run(backend.get(), layers, 1, 40, 0,    true,  true,  "all");
        run(backend.get(), layers, 1, 40, 0,    true,  false, "big only");
        run(backend.get(), layers, 1, 40, 0,    false, true,  "small only");
        run(backend.get(), layers, 1, 1,  0,    true,  true,  "all");
        run(backend.get(), layers, 1, 1,  300,  true,  true,  "all");
        run(backend.get(), layers, 1, 1,  1000, true,  true,  "all");
        run(backend.get(), layers, 1, 1,  2000, true,  true,  "all");
        run(backend.get(), layers, 3, 40, 0,    true,  true,  "all");
        run(backend.get(), layers, 3, 1,  1000, true,  true,  "all");
        run(backend.get(), layers, 64, 40, 0,   true,  true,  "all");
    }
    return 0;
}
