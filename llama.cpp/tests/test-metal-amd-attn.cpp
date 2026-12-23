//Checks flash attention over row lists against sums in double and the older path

#include "ggml.h"
#include "ggml-alloc.h"
#include "ggml-backend.h"
#include "ggml-cpu.h"
#include "ggml-metal.h"
#include "ggml-metal-amd.h"
#include "ggml-metal-device.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <random>
#include <thread>
#include <vector>

enum Kind
{
    BLOCKS,   //Runs of 4 cells in any order, as the model makes them
    HOLES,    //-1 and masked entries all over the list
    DEAD,
    MIXED,    //Every third token has no live entry
    ONE,
    FAR,      //Some chunks are nearly 60,000 below the others
};
static const char * const kindNames[] = { "blocks", "holes", "dead", "mixed", "one", "far" };

struct Shape
{
    int nEmbd;
    int nKvHead;
    int gqa;
    int nKv;
    int nList;
    int nTok;
    Kind kind;
    float sharp;       //Size of the queries, a large one spreads the scores
    ggml_type type;
};

struct Data
{
    std::vector<float> q;
    std::vector<uint8_t> k, v, vt;   //vt is v as [nKv, nEmbd, nKvHead]
    std::vector<ggml_fp16_t> mask;
    std::vector<int32_t> rows;
};

static float half(ggml_fp16_t h) { return ggml_fp16_to_fp32(h); }

static float cell(const Shape & s, const std::vector<uint8_t> & d, size_t i)
{
    return s.type == GGML_TYPE_F16 ? half(((const ggml_fp16_t *) d.data())[i]) : ((const float *) d.data())[i];
}

//With poison, cells that no token may read are NaN, so that one read shows
static void make(const Shape & s, bool turned, bool poison, Data & d)
{
    std::mt19937 rng(11);
    std::normal_distribution<float> normal(0.0f, 1.0f);
    const int nHead = s.nKvHead * s.gqa;
    d.q.resize((size_t) s.nEmbd * nHead * s.nTok);
    for (float & x : d.q) { x = normal(rng) * s.sharp; }

    //A large cache repeats these numbers at a shift
    std::vector<float> pool(1000003);
    for (float & x : pool) { x = normal(rng); }
    const size_t n = (size_t) s.nEmbd * s.nKvHead * s.nKv, size = ggml_type_size(s.type);

    d.rows.assign((size_t) s.nList * s.nTok, -1);
    d.mask.assign((size_t) s.nList * s.nTok, ggml_fp32_to_fp16(-INFINITY));
    std::vector<char> used(s.nKv, 0);
    std::vector<int> order(s.nKv / 4);
    for (size_t i = 0; i < order.size(); i++) { order[i] = (int) i; }
    for (int t = 0; t < s.nTok; t++)
    {
        if (s.kind == DEAD || (s.kind == MIXED && t % 3 == 0)) { continue; }
        for (int i = 0; i < std::min((int) order.size(), s.nList / 4 + 1); i++)
        {
            std::swap(order[i], order[i + rng() % (order.size() - i)]);
        }
        if (s.kind == ONE)
        {
            const size_t at = (size_t) t * s.nList + (size_t) t * 331 % s.nList;
            d.rows[at] = order[0] * 4 + t % 4;
            d.mask[at] = ggml_fp32_to_fp16(-(float) (t % 3));
            used[d.rows[at]] = 1;
            continue;
        }
        const int live = std::min(s.nList - (s.kind == BLOCKS && s.nList > 256 ? 253 : 0), s.nKv / 4 * 4);
        for (int i = 0, at = 0; i < s.nList && at < live; i++)
        {
            int32_t * row = &d.rows[(size_t) t * s.nList + i];
            ggml_fp16_t * m = &d.mask[(size_t) t * s.nList + i];
            if (s.kind != BLOCKS && s.kind != FAR && rng() % 5 == 0)
            {
                *m = ggml_fp32_to_fp16(0.0f); //-1 alone has to be enough
                continue;
            }
            *row = order[at / 4] * 4 + at % 4;
            at++;
            if (s.kind == FAR)
            {
                *m = ggml_fp32_to_fp16((i / 128 + t) % 3 == 0 ? 0.0f : -59968.0f);
                used[*row] = 1;
                continue;
            }
            if (s.kind != BLOCKS && rng() % 5 == 0) { continue; } //-inf alone too
            *m = ggml_fp32_to_fp16(s.kind == BLOCKS ? 0.0f : -(float) (rng() % 3));
            used[*row] = 1;
        }
    }

    d.k.resize(n * size);
    d.v.resize(n * size);
    std::vector<ggml_fp16_t> pool16(pool.size());
    ggml_fp32_to_fp16_row(pool.data(), pool16.data(), pool.size());
    const size_t line = (size_t) s.nEmbd * s.nKvHead;
    for (int c = 0; c < s.nKv; c++)
    {
        for (size_t i = 0; i < line; i++)
        {
            const size_t a = (c * line + i) % pool.size(), b = (c * line + i + 500009) % pool.size();
            const bool bad = poison && !used[c];
            if (s.type == GGML_TYPE_F16)
            {
                ((ggml_fp16_t *) d.k.data())[c * line + i] = bad ? 0x7E00 : pool16[a];
                ((ggml_fp16_t *) d.v.data())[c * line + i] = bad ? 0x7E00 : pool16[b];
            }
            else
            {
                ((float *) d.k.data())[c * line + i] = bad ? NAN : pool[a];
                ((float *) d.v.data())[c * line + i] = bad ? NAN : pool[b];
            }
        }
    }
    d.vt.clear();
    if (turned)
    {
        d.vt.resize(n * size);
        for (int c = 0; c < s.nKv; c++)
        {
            for (int h = 0; h < s.nKvHead; h++)
            {
                for (int i = 0; i < s.nEmbd; i++)
                {
                    memcpy(&d.vt[(((size_t) h * s.nEmbd + i) * s.nKv + c) * size], &d.v[(c * line + (size_t) h * s.nEmbd + i) * size], size);
                }
            }
        }
    }
}

static void truth(const Shape & s, const Data & d, int t, std::vector<double> & out)
{
    const int nHead = s.nKvHead * s.gqa;
    const size_t line = (size_t) s.nEmbd * s.nKvHead;
    const double scale = (double) (1.0f / sqrtf((float) s.nEmbd));
    out.assign((size_t) nHead * s.nEmbd, 0.0);
    std::vector<double> score(s.nList);
    for (int h = 0; h < nHead; h++)
    {
        const size_t kv = (size_t) (h / s.gqa) * s.nEmbd;
        double top = -INFINITY, total = 0;
        for (int i = 0; i < s.nList; i++)
        {
            const int row = d.rows[(size_t) t * s.nList + i];
            const float m = half(d.mask[(size_t) t * s.nList + i]);
            score[i] = -INFINITY;
            if (row < 0 || m == -INFINITY) { continue; }
            double sum = 0;
            for (int j = 0; j < s.nEmbd; j++)
            {
                sum += (double) d.q[((size_t) t * nHead + h) * s.nEmbd + j] * cell(s, d.k, row * line + kv + j);
            }
            score[i] = sum * scale + m;
            top = std::max(top, score[i]);
        }
        for (int i = 0; i < s.nList; i++)
        {
            if (score[i] == -INFINITY) { continue; }
            const double w = exp(score[i] - top);
            const int row = d.rows[(size_t) t * s.nList + i];
            total += w;
            for (int j = 0; j < s.nEmbd; j++) { out[(size_t) h * s.nEmbd + j] += w * cell(s, d.v, row * line + kv + j); }
        }
        for (int j = 0; j < s.nEmbd; j++) { out[(size_t) h * s.nEmbd + j] /= total == 0 ? 1 : total; }
    }
}

//Returns the milliseconds of one op, or a negative number if it did not run
static double run(ggml_backend_t backend, const Shape & s, const Data & d, bool old, int reps, int turns, std::vector<float> * out)
{
    const int nHead = s.nKvHead * s.gqa;
    const float scale = 1.0f / sqrtf((float) s.nEmbd);
    ggml_init_params params = { ggml_tensor_overhead() * (reps * 8 + 16) + ggml_graph_overhead_custom(reps * 8 + 16, false), nullptr, true };
    ggml_context * ctx = ggml_init(params);
    ggml_context * inputs = ggml_init(params);
    ggml_tensor * q0 = ggml_new_tensor_3d(inputs, GGML_TYPE_F32, s.nEmbd, nHead, s.nTok);
    ggml_tensor * k0 = ggml_new_tensor_3d(inputs, s.type, s.nEmbd, s.nKvHead, s.nKv);
    ggml_tensor * v0 = old ? ggml_new_tensor_3d(inputs, s.type, s.nKv, s.nEmbd, s.nKvHead) : ggml_new_tensor_3d(inputs, s.type, s.nEmbd, s.nKvHead, s.nKv);
    ggml_tensor * mask = old ? ggml_new_tensor_2d(inputs, GGML_TYPE_F32, s.nKv, s.nTok) : ggml_new_tensor_4d(inputs, GGML_TYPE_F16, s.nList, 1, 1, s.nTok);
    ggml_tensor * rows = ggml_new_tensor_2d(inputs, GGML_TYPE_I32, s.nList, s.nTok);
    ggml_backend_buffer_t buffer = ggml_backend_alloc_ctx_tensors(inputs, backend);

    ggml_cgraph * graph = ggml_new_graph_custom(ctx, reps * 8 + 16, false);
    ggml_tensor * k = ggml_permute(ctx, k0, 0, 2, 1, 3);
    ggml_tensor * res = nullptr;
    bool can = buffer != nullptr;
    for (int i = 0; i < reps; i++)
    {
        if (old)
        {
            ggml_tensor * kq = ggml_mul_mat(ctx, k, ggml_permute(ctx, q0, 0, 2, 1, 3));
            ggml_prec_set_acc(kq, GGML_PREC_F32);
            kq = ggml_soft_max_ext_inplace(ctx, kq, mask, scale, 0.0f);
            res = ggml_mul_mat(ctx, v0, kq); //[nEmbd, nTok, nHead]
        }
        else
        {
            ggml_tensor * q = ggml_view_4d(ctx, q0, s.nEmbd, 1, nHead, s.nTok, q0->nb[2], q0->nb[1], q0->nb[2], 0);
            res = ggml_flash_attn_ext_rows(ctx, q, k, ggml_permute(ctx, v0, 0, 2, 1, 3), mask, rows, scale, 0.0f, 0.0f);
            ggml_prec_set_acc(res, GGML_PREC_F32);
            can = can && ggml_backend_supports_op(backend, res);
        }
        ggml_build_forward_expand(graph, res);
    }
    ggml_gallocr_t alloc = ggml_gallocr_new(ggml_backend_get_default_buffer_type(backend));
    can = can && ggml_gallocr_alloc_graph(alloc, graph);
    double ms = -1;
    if (can)
    {
        ggml_backend_tensor_set(q0, d.q.data(), 0, ggml_nbytes(q0));
        ggml_backend_tensor_set(k0, d.k.data(), 0, ggml_nbytes(k0));
        ggml_backend_tensor_set(v0, old ? d.vt.data() : d.v.data(), 0, ggml_nbytes(v0));
        ggml_backend_tensor_set(rows, d.rows.data(), 0, ggml_nbytes(rows));
        if (old)
        {
            std::vector<float> wide((size_t) s.nKv * s.nTok, -INFINITY);
            for (int t = 0; t < s.nTok; t++)
            {
                for (int i = 0; i < s.nList; i++)
                {
                    const int row = d.rows[(size_t) t * s.nList + i];
                    if (row >= 0) { wide[(size_t) t * s.nKv + row] = half(d.mask[(size_t) t * s.nList + i]); }
                }
            }
            ggml_backend_tensor_set(mask, wide.data(), 0, ggml_nbytes(mask));
        }
        else { ggml_backend_tensor_set(mask, d.mask.data(), 0, ggml_nbytes(mask)); }

        std::vector<double> times;
        for (int turn = 0; turn < turns; turn++)
        {
            const int64_t t0 = ggml_time_us();
            if (ggml_backend_graph_compute(backend, graph) != GGML_STATUS_SUCCESS) { break; }
            times.push_back((ggml_time_us() - t0) / 1e3 / reps);
        }
        if ((int) times.size() == turns)
        {
            std::sort(times.begin(), times.end());
            ms = times[turns / 2];
        }
        if (out)
        {
            std::vector<float> got(ggml_nelements(res));
            ggml_backend_tensor_get(res, got.data(), 0, ggml_nbytes(res));
            if (old)
            {
                out->resize(got.size());
                for (int h = 0; h < nHead; h++)
                {
                    for (int t = 0; t < s.nTok; t++)
                    {
                        memcpy(out->data() + ((size_t) t * nHead + h) * s.nEmbd, got.data() + ((size_t) h * s.nTok + t) * s.nEmbd, s.nEmbd * sizeof(float));
                    }
                }
            }
            else { *out = got; }
        }
    }
    ggml_gallocr_free(alloc);
    if (buffer) { ggml_backend_buffer_free(buffer); }
    ggml_free(ctx);
    ggml_free(inputs);
    return ms;
}

//Worst error as a share of the largest true value, INFINITY if a result is not finite
static double worst(const Shape & s, const std::vector<std::vector<double>> & want, const std::vector<int> & toks, const std::vector<float> & got, double * mean)
{
    const int nHead = s.nKvHead * s.gqa;
    double most = 0, sum = 0;
    for (size_t i = 0; i < toks.size(); i++)
    {
        for (int h = 0; h < nHead; h++)
        {
            const double * w = &want[i][(size_t) h * s.nEmbd];
            const float * g = &got[((size_t) toks[i] * nHead + h) * s.nEmbd];
            double size = 0;
            for (int j = 0; j < s.nEmbd; j++) { size = std::max(size, fabs(w[j])); }
            for (int j = 0; j < s.nEmbd; j++)
            {
                const double err = fabs(g[j] - w[j]) / (size == 0 ? 1 : size);
                if (!std::isfinite(err)) { *mean = INFINITY; return INFINITY; }
                most = std::max(most, err);
                sum += err * err;
            }
        }
    }
    *mean = sqrt(sum / ((double) toks.size() * nHead * s.nEmbd));
    return most;
}

static double apart(const std::vector<float> & a, const std::vector<float> & b)
{
    double most = 0;
    for (size_t i = 0; i < a.size(); i++) { most = std::max(most, std::isfinite(a[i] - b[i]) ? (double) fabsf(a[i] - b[i]) : INFINITY); }
    return most;
}

static bool check(ggml_backend_t metal, ggml_backend_t cpu, const Shape & s)
{
    //The old path reads the whole cache, so its cells cannot be poisoned
    const bool withOld = (double) s.nKv * s.nTok <= 16384.0 * 64 && s.kind == BLOCKS && s.type == GGML_TYPE_F16;
    Data d;
    make(s, withOld, !withOld, d);
    std::vector<int> toks;
    for (int t = 0; t < s.nTok; t += std::max(1, s.nTok / 15)) { toks.push_back(t); }
    std::vector<std::vector<double>> want(toks.size());
    std::vector<std::thread> threads;
    for (size_t i = 0; i < toks.size(); i++) { threads.emplace_back([&, i]() { truth(s, d, toks[i], want[i]); }); }
    for (std::thread & t : threads) { t.join(); }

    std::vector<float> card, host, oldCard, oldHost;
    double mean = 0, hostMean = 0, oldMean = 0, oldHostMean = 0;
    printf("%3dx%dx%-2d kv %6d list %4d tokens %3d %-6s q x%-4g %s: ", s.nEmbd, s.nKvHead, s.gqa, s.nKv, s.nList, s.nTok, kindNames[s.kind], s.sharp, ggml_type_name(s.type));
    if (run(metal, s, d, false, 1, 1, &card) < 0)
    {
        printf("NOT RUN\n");
        return false;
    }
    const double err = worst(s, want, toks, card, &mean);
    run(cpu, s, d, false, 1, 1, &host);
    const double hostErr = worst(s, want, toks, host, &hostMean);
    printf("card %.1e (mean %.1e) cpu %.1e (%.1e) apart %.1e", err, mean, hostErr, hostMean, apart(card, host));
    //With equal weights, about 1e-6 means the compiler removed the rounding correction
    bool ok = err < (s.sharp == 0 ? 3e-7 : 2e-6 * std::max(1.0f, s.sharp));
    if (withOld)
    {
        run(metal, s, d, true, 1, 1, &oldCard);
        run(cpu, s, d, true, 1, 1, &oldHost);
        const double oldErr = worst(s, want, toks, oldCard, &oldMean);
        const double oldHostErr = worst(s, want, toks, oldHost, &oldHostMean);
        printf(" | old path card %.1e (%.1e) cpu %.1e (%.1e) apart %.1e", oldErr, oldMean, oldHostErr, oldHostMean, apart(oldCard, oldHost));
        ok = ok && (s.sharp > 30 || mean <= std::max(oldMean, oldHostMean) * 1.5); //Chance decides when a few rows have all the weight
    }
    printf("%s\n", ok ? "" : "  WRONG");
    return ok;
}

//The working memory after a result must not reach its neighbours, loose reuses every buffer as soon as it can
static int together(ggml_backend_t backend, bool loose, int rounds)
{
    const int most = 512;
    const Shape s = { 256, 2, 8, 4096, 2304, most, HOLES, 1.0f, GGML_TYPE_F16 };
    const int nHead = s.nKvHead * s.gqa;
    const float scale = 1.0f / sqrtf((float) s.nEmbd);
    Data d;
    make(s, false, true, d);
    std::vector<float> alone;
    if (run(backend, s, d, false, 1, 1, &alone) < 0) { return 1; }

    ggml_init_params params = { ggml_tensor_overhead() * 64 + ggml_graph_overhead(), nullptr, true };
    ggml_context * inputs = ggml_init(params);
    ggml_tensor * q0 = ggml_new_tensor_3d(inputs, GGML_TYPE_F32, s.nEmbd, nHead, most);
    ggml_tensor * k0 = ggml_new_tensor_3d(inputs, s.type, s.nEmbd, s.nKvHead, s.nKv);
    ggml_tensor * v0 = ggml_new_tensor_3d(inputs, s.type, s.nEmbd, s.nKvHead, s.nKv);
    ggml_tensor * mask0 = ggml_new_tensor_4d(inputs, GGML_TYPE_F16, s.nList, 1, 1, most);
    ggml_tensor * rows0 = ggml_new_tensor_2d(inputs, GGML_TYPE_I32, s.nList, most);
    ggml_backend_buffer_t buffer = ggml_backend_alloc_ctx_tensors(inputs, backend);
    ggml_backend_tensor_set(q0, d.q.data(), 0, ggml_nbytes(q0));
    ggml_backend_tensor_set(k0, d.k.data(), 0, ggml_nbytes(k0));
    ggml_backend_tensor_set(v0, d.v.data(), 0, ggml_nbytes(v0));
    ggml_backend_tensor_set(mask0, d.mask.data(), 0, ggml_nbytes(mask0));
    ggml_backend_tensor_set(rows0, d.rows.data(), 0, ggml_nbytes(rows0));

    ggml_gallocr_t alloc = ggml_gallocr_new(ggml_backend_get_default_buffer_type(backend));
    int bad = 0;
    size_t planned = 0;
    for (int round = 0; round < rounds; round++)
    {
        for (int nTok : { most, 1, 2, 3, 4, 5, 6, 7, 8, 9, 12, 13, 24, 25, 47, 48, 49, 63, 64, 65, 100, 511, most })
        {
            ggml_context * ctx = ggml_init(params);
            ggml_cgraph * graph = ggml_new_graph(ctx);
            std::vector<ggml_tensor *> copies, results;
            ggml_tensor * q1 = ggml_view_3d(ctx, q0, s.nEmbd, nHead, nTok, q0->nb[1], q0->nb[2], 0);
            ggml_tensor * mask = ggml_view_4d(ctx, mask0, s.nList, 1, 1, nTok, mask0->nb[1], mask0->nb[2], mask0->nb[3], 0);
            ggml_tensor * rows = ggml_view_2d(ctx, rows0, s.nList, nTok, rows0->nb[1], 0);
            ggml_tensor * sum = nullptr;
            for (int i = 0; i < 4; i++)
            {
                ggml_tensor * copy = ggml_scale(ctx, q1, 1.0f);
                ggml_tensor * q = ggml_view_4d(ctx, copy, s.nEmbd, 1, nHead, nTok, copy->nb[2], copy->nb[1], copy->nb[2], 0);
                ggml_tensor * res = ggml_flash_attn_ext_rows(ctx, q, ggml_permute(ctx, k0, 0, 2, 1, 3), ggml_permute(ctx, v0, 0, 2, 1, 3), mask, rows, scale, 0.0f, 0.0f);
                ggml_prec_set_acc(res, GGML_PREC_F32);
                copies.push_back(copy);
                results.push_back(res);
                if (loose) { sum = sum ? ggml_add(ctx, sum, res) : ggml_scale(ctx, res, 1.0f); }
                else
                {
                    ggml_set_output(copy);
                    ggml_set_output(res);
                    ggml_build_forward_expand(graph, res);
                }
            }
            if (loose) { ggml_build_forward_expand(graph, sum); }
            if (!ggml_gallocr_alloc_graph(alloc, graph) || ggml_backend_graph_compute(backend, graph) != GGML_STATUS_SUCCESS)
            {
                printf("together: %d tokens NOT RUN\n", nTok);
                bad++;
                ggml_free(ctx);
                break;
            }
            if (planned == 0) { planned = ggml_gallocr_get_buffer_size(alloc, 0); }
            if (ggml_gallocr_get_buffer_size(alloc, 0) != planned)
            {
                printf("together: %d tokens need more than %d\n", nTok, most);
                bad++;
            }
            std::vector<float> got((size_t) s.nEmbd * nHead * nTok);
            const auto same = [&](ggml_tensor * t, const float * want, float times, float room)
            {
                ggml_backend_tensor_get(t, got.data(), 0, got.size() * sizeof(float));
                for (size_t i = 0; i < got.size(); i++)
                {
                    if (!(fabsf(got[i] - want[i] * times) <= room)) { return false; }
                }
                return true;
            };
            bool ok = true;
            if (loose) { ok = same(sum, alone.data(), 4.0f, 2e-6f); }
            else
            {
                for (ggml_tensor * copy : copies) { ok = same(copy, d.q.data(), 1.0f, 0.0f) && ok; }
                ok = same(results[0], alone.data(), 1.0f, 5e-7f) && ok; //Not exact, the token count can change the number of parts
                const std::vector<float> one = got;
                for (ggml_tensor * res : results) { ok = same(res, one.data(), 1.0f, 0.0f) && ok; }
            }
            if (!ok) { printf("together: %d tokens %s WRONG\n", nTok, loose ? "loose" : "kept"); }
            bad += !ok;
            ggml_free(ctx);
        }
    }
    ggml_gallocr_free(alloc);
    ggml_backend_buffer_free(buffer);
    ggml_free(inputs);
    return bad;
}

static void bench(ggml_backend_t metal, const std::vector<int> & tokens)
{
    for (int nTok : tokens)
    {
        for (int nKv : { 4096, 16384, 102400 })
        {
            const Shape s = { 256, 2, 8, nKv, 2304, nTok, BLOCKS, 1.0f, GGML_TYPE_F16 };
            const bool withOld = (double) nKv * nTok <= 16384.0 * 512;
            Data d;
            make(s, withOld, false, d);
            const int reps = std::max(1, 256 / nTok);
            const double ms = run(metal, s, d, false, reps, 7, nullptr);
            printf("tokens %3d kv %6d: rows %8.3f ms", nTok, nKv, ms);
            if (withOld)
            {
                const double ratio = (double) nKv * nTok;
                printf("   whole cache %8.3f ms", run(metal, s, d, true, std::max(1, (int) (16384.0 * 16 / ratio)), 3, nullptr));
            }
            printf("\n");
        }
    }
}

int main(int argc, char ** argv)
{
    setvbuf(stdout, nullptr, _IOLBF, 0);
    ggml_backend_t metal = ggml_backend_metal_init();
    if (!metal)
    {
        printf("no Metal card, nothing checked\n");
        return 0;
    }
    if (!getenv("GGML_METAL_AMD")) { ggml_metal_amd_force(1, 0, 0); }
    printf("device: %s\n", ggml_metal_device_get_props(ggml_metal_device_get(0, 1))->desc);
    //bench [TOKENS] times the new and the old path
    if (argc > 1 && strcmp(argv[1], "bench") == 0)
    {
        std::vector<int> tokens;
        for (int i = 2; i < argc; i++) { tokens.push_back(atoi(argv[i])); }
        bench(metal, tokens.empty() ? std::vector<int>{ 1, 64, 512 } : tokens);
        ggml_backend_free(metal);
        return 0;
    }

    ggml_backend_t cpu = ggml_backend_cpu_init();
    ggml_backend_cpu_set_n_threads(cpu, std::max(1u, std::thread::hardware_concurrency() / 2));
    std::vector<Shape> shapes;
    const ggml_type f16 = GGML_TYPE_F16, f32 = GGML_TYPE_F32;
    for (int nTok : { 1, 2, 5, 64 })
    {
        for (Kind kind : { BLOCKS, HOLES, DEAD, MIXED })
        {
            shapes.push_back({ 256, 2, 8, 256, 256, nTok, kind, 1.0f, f16 });
            shapes.push_back({ 256, 2, 8, 4096, 2304, nTok, kind, 1.0f, f16 });
        }
        for (Kind kind : { ONE, FAR })
        {
            shapes.push_back({ 256, 2, 8, 4096, 2304, nTok, kind, 1.0f, f16 });
            shapes.push_back({ 256, 1, 16, 4096, 1000, nTok, kind, 1.0f, f16 });
        }
        shapes.push_back({ 256, 1, 16, 4096, 2304, nTok, BLOCKS, 1.0f, f16 });
        for (float sharp : { 0.0f, 0.1f, 4.0f, 30.0f, 3000.0f }) { shapes.push_back({ 256, 2, 8, 4096, 2304, nTok, BLOCKS, sharp, f16 }); }
        shapes.push_back({ 256, 2, 8, 16384, 2304, nTok, BLOCKS, 1.0f, f16 });
        shapes.push_back({ 256, 2, 8, 4096, 1000, nTok, HOLES, 4.0f, f16 });
        shapes.push_back({ 256, 2, 12, 4096, 768, nTok, HOLES, 1.0f, f16 });
        shapes.push_back({ 128, 4, 1, 1000, 257, nTok, HOLES, 1.0f, f16 });
        shapes.push_back({ 512, 2, 8, 4096, 1024, nTok, HOLES, 1.0f, f16 });
        shapes.push_back({ 260, 3, 3, 1000, 640, nTok, MIXED, 1.0f, f16 });
        shapes.push_back({ 256, 2, 8, 4096, 2304, nTok, HOLES, 1.0f, f32 });
        shapes.push_back({ 40, 2, 9, 700, 300, nTok, MIXED, 1.0f, f32 });
    }
    shapes.push_back({ 256, 2, 8, 32768, 16384, 1, BLOCKS, 0.0f, f32 }); //The longest list
    shapes.push_back({ 256, 2, 8, 32768, 16384, 100, BLOCKS, 0.0f, f32 });
    shapes.push_back({ 256, 2, 8, 131072, 2304, 1, BLOCKS, 1.0f, f16 });
    shapes.push_back({ 256, 2, 8, 131072, 2304, 64, HOLES, 1.0f, f16 });
    shapes.push_back({ 256, 2, 8, 16384, 2304, 512, HOLES, 1.0f, f16 });
    shapes.push_back({ 256, 2, 8, 131072, 2304, 512, BLOCKS, 1.0f, f16 });
    int bad = 0;
    for (const Shape & s : shapes) { bad += !check(metal, cpu, s); }
    printf("%d of %d wrong\n", bad, (int) shapes.size());
    const int kept = together(metal, false, 2), loose = together(metal, true, 2);
    //Two contexts at once, as a chat and its draft
    int first = 0, second = 0;
    ggml_backend_t other = ggml_backend_metal_init();
    std::thread beside([&]() { second = together(other, true, 4); });
    first = together(metal, false, 4);
    beside.join();
    ggml_backend_free(other);
    printf("planned graphs wrong: %d kept, %d loose, %d and %d side by side\n", kept, loose, first, second);
    bad += kept + loose + first + second;
    ggml_backend_free(cpu);
    ggml_backend_free(metal);
    return bad ? 1 : 0;
}
