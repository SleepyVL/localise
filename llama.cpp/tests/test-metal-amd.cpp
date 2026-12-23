//Checks the matrix kernels of ggml-metal-amd.h against a plain dot product

#include "ggml.h"
#include "ggml-alloc.h"
#include "ggml-backend.h"
#include "ggml-backend-impl.h"
#include "ggml-impl.h"
#include "ggml-metal.h"
#include "ggml-metal-amd.h"
#include "ggml-metal-device.h"

#include <objc/message.h>
#include <objc/runtime.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <random>
#include <thread>
#include <vector>

template<typename R>
static R send(void * obj, const char * name)
{
    return ((R (*)(void *, SEL)) objc_msgSend)(obj, sel_registerName(name));
}

static ggml_metal_buffer_id bufferId(const ggml_tensor * t)
{
    return ggml_metal_buffer_get_id((ggml_metal_buffer_t) t->buffer->context, t);
}

struct Form
{
    int on;
    int rows;
    int lanes;
};

static void force(const Form & f)
{
    ggml_metal_amd_force(f.on, f.rows, f.lanes);
}

struct Case
{
    ggml_type type;
    int nIn;
    int nOut;
    int nSlots;
    int perX;
    std::vector<int32_t> slots;
};

//Returns the worst relative error of any form, or a negative number for a failure
static double run(ggml_backend_t backend, const Case & c, const std::vector<Form> & forms, int reps, std::vector<double> & ms)
{
    static ggml_metal_device_t dev = ggml_metal_device_get(0, 1); //Each call makes a new one
    ggml_metal_library_t lib = ggml_metal_device_get_library(dev);
    const int nPicks = (int) c.slots.size();
    const int nX = (nPicks + c.perX - 1) / c.perX;
    const size_t rowBytes = ggml_row_size(c.type, c.nIn);

    ggml_init_params params = { ggml_tensor_overhead() * 8, nullptr, true };
    ggml_context * ctx = ggml_init(params);
    ggml_tensor * w = ggml_new_tensor_3d(ctx, c.type, c.nIn, c.nOut, c.nSlots);
    ggml_tensor * x = ggml_new_tensor_2d(ctx, GGML_TYPE_F32, c.nIn, nX);
    ggml_tensor * xs = ggml_new_tensor_1d(ctx, GGML_TYPE_F32, nPicks * c.nIn / 16 + 1);
    ggml_tensor * s = ggml_new_tensor_1d(ctx, GGML_TYPE_I32, nPicks);
    ggml_tensor * dst = ggml_new_tensor_2d(ctx, GGML_TYPE_F32, c.nOut, nPicks + 1); //One more, to see writes past the end
    ggml_backend_buffer_t buffer = ggml_backend_alloc_ctx_tensors(ctx, backend);

    std::mt19937 rng(7);
    std::normal_distribution<float> normal(0.1f, 1.0f);
    //A timing repeats one matrix, since quantising takes long
    const int nMade = reps == 1 ? c.nSlots : 1;
    static Case last;
    static std::vector<uint8_t> wq;
    if (wq.empty() || last.type != c.type || last.nIn != c.nIn || last.nOut != c.nOut || last.nSlots != c.nSlots)
    {
        std::vector<float> wf((size_t) c.nIn * c.nOut * nMade);
        for (float & v : wf) { v = normal(rng) * 0.02f; }
        wq.resize(rowBytes * c.nOut * nMade);
        if (c.type == GGML_TYPE_F32)
        {
            memcpy(wq.data(), wf.data(), wq.size());
        }
        else
        {
            ggml_quantize_init(c.type);
            std::vector<std::thread> threads;
            for (int m = 0; m < nMade; m++)
            {
                threads.emplace_back([&, m]()
                {
                    ggml_quantize_chunk(c.type, wf.data(), wq.data(), (int64_t) m * c.nOut * c.nIn, c.nOut, c.nIn, nullptr);
                });
            }
            for (std::thread & t : threads) { t.join(); }
        }
        last = c;
    }
    for (int i = 0; i < c.nSlots; i += nMade)
    {
        ggml_backend_tensor_set(w, wq.data(), wq.size() * i, wq.size());
    }
    std::vector<float> xf((size_t) c.nIn * nX);
    for (float & v : xf) { v = normal(rng); }
    ggml_backend_tensor_set(x, xf.data(), 0, ggml_nbytes(x));
    ggml_backend_tensor_set(s, c.slots.data(), 0, ggml_nbytes(s));
    ggml_metal_amd_picks picks = {};
    picks.type = c.type;
    picks.n_in = c.nIn;
    picks.n_out = c.nOut;
    picks.n_picks = nPicks;
    picks.per_x = c.perX;
    picks.w = bufferId(w);
    picks.x = bufferId(x);
    picks.xs = bufferId(xs);
    picks.slots = bufferId(s);
    picks.dst = bufferId(dst);

    const int turns = reps == 1 ? 1 : 9;
    std::vector<std::vector<double>> times(forms.size());
    std::vector<float> row(c.nIn);
    double worst = 0;
    for (int turn = 0; turn < turns && worst >= 0; turn++)
    {
        for (size_t f = 0; f < forms.size() && worst >= 0; f++)
        {
            std::vector<float> out((size_t) c.nOut * (nPicks + 1), 12345.0f);
            ggml_backend_tensor_set(dst, out.data(), 0, ggml_nbytes(dst));
            force(forms[f]);
            bool ok = true;
            void * pool = send<void *>((void *) objc_getClass("NSAutoreleasePool"), "new");
            void * job = send<void *>(ggml_metal_device_get_queue(dev), "commandBuffer");
            ggml_metal_encoder_t enc = ggml_metal_encoder_init(job, false);
            for (int r = 0; r < reps && ok; r++)
            {
                ok = ggml_metal_amd_encode_picks(lib, enc, &picks);
            }
            ggml_metal_encoder_end_encoding(enc);
            ggml_metal_encoder_free(enc);
            send<void>(job, "commit");
            send<void>(job, "waitUntilCompleted");
            ok = ok && send<unsigned long>(job, "status") == 4;
            times[f].push_back((send<double>(job, "GPUEndTime") - send<double>(job, "GPUStartTime")) * 1e3 / reps);
            send<void>(pool, "drain");
            if (!ok) { worst = -1; }
            if (turn > 0 || !ok) { continue; }

            ggml_backend_tensor_get(dst, out.data(), 0, ggml_nbytes(dst));
            for (int p = 0; p < nPicks && worst >= 0; p++)
            {
                for (int r = 0; r < c.nOut; r++)
                {
                    const float got = out[(size_t) p * c.nOut + r];
                    if (c.slots[p] < 0)
                    {
                        if (got != 0) { worst = -2; }
                        continue;
                    }
                    const uint8_t * rq = wq.data() + ((size_t) (c.slots[p] % nMade) * c.nOut + r) * rowBytes;
                    if (c.type == GGML_TYPE_F32) { memcpy(row.data(), rq, rowBytes); }
                    else { ggml_get_type_traits(c.type)->to_float(rq, row.data(), c.nIn); }
                    const float * xp = xf.data() + (size_t) (p / c.perX) * c.nIn;
                    double want = 0, size = 1e-30;
                    for (int i = 0; i < c.nIn; i++)
                    {
                        want += (double) row[i] * xp[i];
                        size += fabs((double) row[i] * xp[i]);
                    }
                    const double err = fabs(got - want) / size;
                    worst = std::isfinite(err) ? std::max(worst, err) : -3;
                    if (worst < 0) { break; }
                }
            }
            for (int r = 0; r < c.nOut; r++)
            {
                if (out[(size_t) nPicks * c.nOut + r] != 12345.0f) { worst = -4; }
            }
        }
    }
    ms.clear();
    for (auto & t : times)
    {
        std::sort(t.begin(), t.end());
        ms.push_back(t.empty() ? 0 : t[t.size() / 2]);
    }
    ggml_backend_buffer_free(buffer);
    ggml_free(ctx);
    return worst;
}

static double runDense(ggml_backend_t backend, ggml_type type, int nIn, int nOut, int nVec, const std::vector<Form> & forms, int reps, std::vector<double> & ms)
{
    ggml_init_params params = { ggml_tensor_overhead() * (reps + 8) + ggml_graph_overhead_custom(reps + 8, false), nullptr, true };
    ggml_context * ctx = ggml_init(params);
    ggml_tensor * w = ggml_new_tensor_2d(ctx, type, nIn, nOut);
    ggml_tensor * x = ggml_new_tensor_2d(ctx, GGML_TYPE_F32, nIn, nVec);
    ggml_cgraph * graph = ggml_new_graph_custom(ctx, reps + 8, false);
    ggml_tensor * out = nullptr;
    for (int i = 0; i < reps; i++)
    {
        out = ggml_mul_mat(ctx, w, x);
        ggml_build_forward_expand(graph, out);
    }
    ggml_backend_buffer_t buffer = ggml_backend_alloc_ctx_tensors(ctx, backend);

    static ggml_type lastType = GGML_TYPE_COUNT;
    static int lastIn, lastOut;
    static std::vector<uint8_t> wq;
    std::mt19937 rng(nVec);
    std::normal_distribution<float> normal(0.1f, 1.0f);
    const size_t rowBytes = ggml_row_size(type, nIn);
    if (lastType != type || lastIn != nIn || lastOut != nOut)
    {
        //A large matrix repeats its first rows
        const int made = std::min(nOut, 997);
        std::vector<float> wf((size_t) nIn * made);
        for (float & v : wf) { v = normal(rng) * 0.02f; }
        wq.resize(rowBytes * nOut);
        if (type == GGML_TYPE_F32) { memcpy(wq.data(), wf.data(), rowBytes * made); }
        else { ggml_quantize_chunk(type, wf.data(), wq.data(), 0, made, nIn, nullptr); }
        for (int r = made; r < nOut; r++) { memcpy(wq.data() + r * rowBytes, wq.data() + (r % made) * rowBytes, rowBytes); }
        lastType = type;
        lastIn = nIn;
        lastOut = nOut;
    }
    ggml_backend_tensor_set(w, wq.data(), 0, wq.size());
    std::vector<float> xf((size_t) nIn * nVec);
    for (float & v : xf) { v = normal(rng); }
    ggml_backend_tensor_set(x, xf.data(), 0, ggml_nbytes(x));

    const int turns = reps == 1 ? 1 : 9;
    std::vector<std::vector<double>> times(forms.size());
    std::vector<float> of((size_t) nOut * nVec), row(nIn);
    const int step = nOut > 256 && reps > 1 ? nOut / 61 : 1;
    double worst = 0;
    for (int turn = 0; turn < turns && worst >= 0; turn++)
    {
        for (size_t f = 0; f < forms.size() && worst >= 0; f++)
        {
            force(forms[f]);
            const int64_t t0 = ggml_time_us();
            const bool ok = ggml_backend_graph_compute(backend, graph) == GGML_STATUS_SUCCESS;
            times[f].push_back((ggml_time_us() - t0) / 1e3 / reps);
            if (!ok) { worst = -1; }
            if (turn > 0 || !ok) { continue; }

            ggml_backend_tensor_get(out, of.data(), 0, ggml_nbytes(out));
            for (int r = 0; r < nOut && worst >= 0; r += step)
            {
                const uint8_t * rq = wq.data() + r * rowBytes;
                if (type == GGML_TYPE_F32) { memcpy(row.data(), rq, rowBytes); }
                else { ggml_get_type_traits(type)->to_float(rq, row.data(), nIn); }
                for (int v = 0; v < nVec; v++)
                {
                    double want = 0, size = 1e-30;
                    for (int i = 0; i < nIn; i++)
                    {
                        want += (double) row[i] * xf[(size_t) v * nIn + i];
                        size += fabs((double) row[i] * xf[(size_t) v * nIn + i]);
                    }
                    const double err = fabs(of[(size_t) v * nOut + r] - want) / size;
                    if (!std::isfinite(err)) { worst = -3; break; }
                    worst = std::max(worst, err);
                }
            }
        }
    }
    ms.clear();
    for (auto & t : times)
    {
        std::sort(t.begin(), t.end());
        ms.push_back(t.empty() ? 0 : t[t.size() / 2]);
    }
    ggml_backend_buffer_free(buffer);
    ggml_free(ctx);
    return worst;
}

static void printForms(const char * name, ggml_type type, int nIn, int nOut, int count, double bytes, const std::vector<Form> & forms, const std::vector<double> & ms, double err)
{
    for (size_t f = 0; f < forms.size(); f++)
    {
        char form[32] = "stock";
        if (forms[f].on == 1) { snprintf(form, sizeof(form), "rows %d", forms[f].rows); }
        if (forms[f].on == 1 && forms[f].lanes) { snprintf(form + strlen(form), sizeof(form) - strlen(form), " lanes %d", forms[f].lanes); }
        if (forms[f].on < 0) { snprintf(form, sizeof(form), "as shipped"); }
        printf("%-14s %-6s %4dx%-6d x%-2d %-22s %8.4f ms %6.1f GB/s%s\n", name, ggml_type_name(type), nIn, nOut, count, form, ms[f], bytes / ms[f] / 1e6,
            err < 0 || err > 1e-6 ? "  WRONG" : "");
    }
}

static void benchDense(ggml_backend_t backend)
{
    struct { const char * name; int nIn, nOut; } mats[] =
    {
        { "attn_qkv_gate",  2048, 12288 },
        { "hc_down_inject", 8192, 260 },
        { "hc_up",          256,  8192 },
        { "ssm_out",        4096, 2048 },
        { "attn_q",         2048, 8192 },
        { "ffn_gate_shexp", 2048, 512 },
        { "ffn_down_shexp", 512,  2048 },
        { "output",         2048, 248320 },
    };
    for (const auto & m : mats)
    {
        const double bytes = (double) ggml_row_size(GGML_TYPE_Q8_0, m.nIn) * m.nOut;
        for (int nVec : { 3, 4, 32 })
        {
            const int reps = std::max(1, std::min(200, (int) (1.0e9 / bytes) / (nVec > 4 ? 8 : 1))) + 1;
            std::vector<Form> forms = { { 0, 0, 0 }, { -1, 0, 0 }, { 0, 0, 0 } }; //Stock twice, the gap between them is the noise
            for (int lanes : { 0, 16, 8 })
            {
                if (lanes && m.nIn > 512) { continue; }
                for (int rows : { 2, 4, 8 }) { forms.push_back({ 1, rows, lanes }); }
            }
            std::vector<double> ms;
            const double err = runDense(backend, GGML_TYPE_Q8_0, m.nIn, m.nOut, nVec, forms, reps, ms);
            printForms(m.name, GGML_TYPE_Q8_0, m.nIn, m.nOut, nVec, bytes, forms, ms, err);
        }
    }
}

int main(int argc, char ** argv)
{
    setvbuf(stdout, nullptr, _IOLBF, 0);
    //bench and dense only time the kernels
    const bool bench = argc > 1 && strcmp(argv[1], "bench") == 0;
    ggml_backend_t backend = ggml_backend_metal_init();
    if (!backend)
    {
        printf("no Metal card, nothing checked\n");
        return 0;
    }
    const ggml_type types[] = { GGML_TYPE_Q4_K, GGML_TYPE_Q5_K, GGML_TYPE_Q6_K, GGML_TYPE_IQ4_XS, GGML_TYPE_F32 };
    std::vector<double> ms;
    if (argc > 1 && strcmp(argv[1], "dense") == 0)
    {
        printf("device: %s\n", ggml_metal_device_get_props(ggml_metal_device_get(0, 1))->desc);
        benchDense(backend);
        ggml_backend_free(backend);
        return 0;
    }
    if (bench)
    {
        printf("device: %s\n", ggml_metal_device_get_props(ggml_metal_device_get(0, 1))->desc);
        for (ggml_type type : types)
        {
            for (int side = 0; side < 2; side++)
            {
                for (int nPicks : { 8, 16, 32 })
                {
                    Case c = { type, side ? 512 : 2048, side ? 2048 : 512, 64, 8, {} };
                    for (int i = 0; i < nPicks; i++) { c.slots.push_back((i * 37) % 64); }
                    const double bytes = (double) ggml_row_size(type, c.nIn) * c.nOut * nPicks;
                    const std::vector<Form> forms = { { 1, 2, 0 }, { 1, 4, 0 }, { 1, 8, 0 }, { -1, 0, 0 } };
                    const double err = run(backend, c, forms, 40, ms);
                    printForms("picks", type, c.nIn, c.nOut, nPicks, bytes, forms, ms, err);
                }
            }
        }
        ggml_backend_free(backend);
        return 0;
    }

    const std::vector<std::vector<int32_t>> picks =
    {
        { 0 },
        { 3, 1, -1, 0, 5, 5, 2, 4 },
        { -1, -1, -1, 2 },
        { 5, 4, 3, 2, 1, 0, -1, 5, 1, 1, -1, 3, 0, 2, 4, 5 },
    };
    int bad = 0, count = 0;
    for (ggml_type type : types)
    {
        double worst = 0;
        std::vector<std::pair<int, int>> shapes = { { 2048, 512 }, { 512, 2048 }, { 256, 8 }, { 1024, 99 }, { 768, 130 }, { 8192, 4 } };
        if (type == GGML_TYPE_F32) { shapes.insert(shapes.end(), { { 64, 32 }, { 100, 36 }, { 4, 3 }, { 8, 1 } }); }
        for (const auto & shape : shapes)
        {
            for (const auto & slots : picks)
            {
                for (int perX : { 1, 4, 8 })
                {
                    const Case c = { type, shape.first, shape.second, 6, perX, slots };
                    const double err = run(backend, c, { { -1, 0, 0 }, { 1, 1, 0 }, { 1, 2, 0 }, { 1, 4, 0 }, { 1, 8, 0 } }, 1, ms);
                    count++;
                    worst = std::max(worst, err);
                    if (err < 0 || err > 1e-6)
                    {
                        bad++;
                        printf("WRONG %s %dx%d, %d picks, %d to an input: %g\n", ggml_type_name(type), c.nIn, c.nOut, (int) slots.size(), perX, err);
                    }
                }
            }
        }
        printf("%-7s worst error %.1e of a row's sum of magnitudes\n", ggml_type_name(type), worst);
    }
    double worstDense = 0;
    std::vector<Form> forms = { { 1, 0, 0 } }; //Not -1, that can be a stock kernel
    for (int rows : { 1, 2, 4, 8 })
    {
        for (int lanes : { 0, 8 }) { forms.push_back({ 1, rows, lanes }); }
    }
    const std::pair<int, int> dense[] = { { 2048, 520 }, { 2048, 12288 }, { 8192, 260 }, { 256, 1000 }, { 512, 99 }, { 768, 6 }, { 32, 40 }, { 96, 24 }, { 1056, 16 } };
    for (const auto & shape : dense)
    {
        for (int nVec : { 1, 2, 3, 4, 5, 8, 23 })
        {
            const double err = runDense(backend, GGML_TYPE_Q8_0, shape.first, shape.second, nVec, forms, 1, ms);
            count++;
            worstDense = std::max(worstDense, err);
            if (err < 0 || err > 1e-6)
            {
                bad++;
                printf("WRONG q8_0 %dx%d, %d vectors: %g\n", shape.first, shape.second, nVec, err);
            }
        }
    }
    printf("q8_0    product: worst error %.1e of a row's sum of magnitudes\n", worstDense);
    printf("%d of %d cases right, each with every form\n", count - bad, count);
    ggml_backend_free(backend);
    return bad ? 1 : 0;
}
