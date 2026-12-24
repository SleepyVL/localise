#include "sums.h"

#if defined(__APPLE__) && defined(__aarch64__)

#include "ggml-impl.h"
#include "ggml-quants.h"
#include "simd-mappings.h"

#include <arm_neon.h>

#include <cstdlib>
#include <cstring>

static uint32_t read_ways()
{
    static const char * names[] = { "split", "alone", "state", "mix", "pair", "turn" };
    const char * plain = getenv("GGML_CPU_PLAIN");
    uint32_t on = 0;
    for (int i = 0; i < 6; i++)
    {
        if (!plain || !strstr(plain, names[i]))
        {
            on |= 1u << i;
        }
    }
    return on;
}

bool ggml_sums_on(enum ggml_sums_way way)
{
    static const uint32_t on = read_ways();
    return on >> way & 1;
}

template <int N>
static inline void q8_0_rows(int64_t n_blocks, const block_q8_0 * w, const char * values, size_t values_size, float * out, size_t out_step)
{
    float32x4_t sum[N][2];
    const block_q8_0 * v[N];
    for (int k = 0; k < N; k++)
    {
        sum[k][0] = sum[k][1] = vdupq_n_f32(0.0f);
        v[k] = (const block_q8_0 *) (values + k*values_size);
    }
    for (int64_t i = 0; i + 1 < n_blocks; i += 2)
    {
        for (int j = 0; j < 2; j++)
        {
            const int8x16_t w0 = vld1q_s8(w[i + j].qs);
            const int8x16_t w1 = vld1q_s8(w[i + j].qs + 16);
            const float scale = GGML_CPU_FP16_TO_FP32(w[i + j].d);
            for (int k = 0; k < N; k++)
            {
                const block_q8_0 & b = v[k][i + j];
                const int32x4_t dot = vdotq_s32(vdotq_s32(vdupq_n_s32(0), w0, vld1q_s8(b.qs)), w1, vld1q_s8(b.qs + 16));
                sum[k][j] = vmlaq_n_f32(sum[k][j], vcvtq_f32_s32(dot), scale*GGML_CPU_FP16_TO_FP32(b.d));
            }
        }
    }
    for (int k = 0; k < N; k++)
    {
        out[k*out_step] = vaddvq_f32(sum[k][0]) + vaddvq_f32(sum[k][1]);
    }
}

//n is a multiple of two blocks
void ggml_sums_q8_0(int64_t n, const void * weights, const void * values, size_t values_size, int n_values, float * out, size_t out_step)
{
    const block_q8_0 * w = (const block_q8_0 *) weights;
    const char       * v = (const char *) values;
    for (; n_values >= 3; n_values -= 3, v += 3*values_size, out += 3*out_step)
    {
        q8_0_rows<3>(n/QK8_0, w, v, values_size, out, out_step);
    }
    if (n_values == 2)
    {
        q8_0_rows<2>(n/QK8_0, w, v, values_size, out, out_step);
    }
    else if (n_values == 1)
    {
        q8_0_rows<1>(n/QK8_0, w, v, values_size, out, out_step);
    }
}

static inline float sum_of(const float32x4_t * s)
{
    return vaddvq_f32(vaddq_f32(vaddq_f32(s[0], s[2]), vaddq_f32(s[1], s[3])));
}

float ggml_sums_state(int64_t n, float * row, const float * k, const float * q, float v, float gate, float beta)
{
    float32x4_t s[4] = { vdupq_n_f32(0.0f), vdupq_n_f32(0.0f), vdupq_n_f32(0.0f), vdupq_n_f32(0.0f) };
    const float32x4_t g = vdupq_n_f32(gate);
    for (int64_t i = 0; i < n; i += 16)
    {
        for (int j = 0; j < 4; j++)
        {
            const float32x4_t r = vmulq_f32(vld1q_f32(row + i + 4*j), g);
            vst1q_f32(row + i + 4*j, r);
            s[j] = vfmaq_f32(s[j], r, vld1q_f32(k + i + 4*j));
        }
    }
    const float32x4_t d = vdupq_n_f32((v - sum_of(s))*beta);
    if (!q)
    {
        for (int64_t i = 0; i < n; i += 4)
        {
            vst1q_f32(row + i, vfmaq_f32(vld1q_f32(row + i), vld1q_f32(k + i), d));
        }
        return 0.0f;
    }
    s[0] = s[1] = s[2] = s[3] = vdupq_n_f32(0.0f);
    for (int64_t i = 0; i < n; i += 16)
    {
        for (int j = 0; j < 4; j++)
        {
            const float32x4_t r = vfmaq_f32(vld1q_f32(row + i + 4*j), vld1q_f32(k + i + 4*j), d);
            vst1q_f32(row + i + 4*j, r);
            s[j] = vfmaq_f32(s[j], r, vld1q_f32(q + i + 4*j));
        }
    }
    return sum_of(s);
}

#endif
