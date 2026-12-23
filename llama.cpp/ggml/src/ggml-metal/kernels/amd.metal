//Matrix products, the indexer, row lists and attention over them, for AMD cards in Intel Macs
#include "common.h"
#include "dequantize.h"

//A team of 32 threads works along a few rows, striped, so that each step reads one run of memory
//The compiler picks SIMD-groups of 32 or 64, so threads are counted in the threadgroup and sums stay inside a team

//Must match ggml-metal-amd.cpp
struct amd_args {
    uint n_in;
    uint n_out;
    uint lanes;       //Threads sharing a row: 32, or fewer when the row is short
    uint teams;
    uint row_bytes;
    uint x_stride;    //Floats from one input vector to the next
    uint per_x;       //Picks that share one input vector
    uint pad;
    ulong mat_bytes;
};

#define AMD_TEAM 32

//Leaves the sum of a row in its first thread. Values from past the end of a team only reach unused results
template<typename T>
static inline T amd_add_lanes(T v, uint lanes) {
    for (uint s = lanes >> 1; s > 0; s >>= 1) {
        v += simd_shuffle_down(v, (ushort) s);
    }
    return v;
}

static inline uint amd_header_byte(uint4 hdr, uint j) {
    return (hdr[1 + (j >> 2)] >> (8 * (j & 3))) & 0xFF;
}

//Scale and offset of run s from the header of a Q4_K or Q5_K block, multiplied out
static inline float2 amd_scale_min(uint4 hdr, uint s) {
    const float d    = (float) as_type<half>((ushort) (hdr.x & 0xFFFF));
    const float dmin = (float) as_type<half>((ushort) (hdr.x >> 16));
    const uint  hi   = amd_header_byte(hdr, s + 4);
    uint sc, mn;
    if (s < 4) {
        sc = amd_header_byte(hdr, s) & 63;
        mn = hi & 63;
    } else {
        sc = (hi & 0xF) | ((amd_header_byte(hdr, s - 4) >> 6) << 4);
        mn = (hi >> 4)  | ((amd_header_byte(hdr, s)     >> 6) << 4);
    }
    return float2(d * (float) sc, dmin * (float) mn);
}

//Each run() sums weight times input over run s of 32 weights. xs: the sums of its first and second 16 inputs

//The bytes of a word as floats, one instruction each on this card
#define AMD_BYTES(u) float4(as_type<uchar4>((uint) (u)))

struct amd_q4_K {
    enum { block_bytes = 144 };

    static inline float run(device const uchar * bp, uint s, thread const float4 * xv, float2 xs, threadgroup const float2 *) {
        const float2 sm = amd_scale_min(uint4(*(device const packed_uint4 *) bp), s);
        device const packed_uint4 * q = (device const packed_uint4 *) (bp + 16 + 32 * (s >> 1));
        const uint sh = (s & 1) * 4;
        float sum = 0;
        FOR_UNROLL (uint h = 0; h < 2; h++) {
            const uint4 w = (uint4(q[h]) >> sh) & 0x0F0F0F0F;
            FOR_UNROLL (uint c = 0; c < 4; c++) {
                sum += dot(AMD_BYTES(w[c]), xv[h * 4 + c]);
            }
        }
        return sm.x * sum - sm.y * (xs.x + xs.y);
    }
};

struct amd_q5_K {
    enum { block_bytes = 176 };

    static inline float run(device const uchar * bp, uint s, thread const float4 * xv, float2 xs, threadgroup const float2 *) {
        const float2 sm = amd_scale_min(uint4(*(device const packed_uint4 *) bp), s);
        device const packed_uint4 * qh = (device const packed_uint4 *) (bp + 16);
        device const packed_uint4 * q  = (device const packed_uint4 *) (bp + 48 + 32 * (s >> 1));
        const uint sh = (s & 1) * 4;
        float sum = 0;
        FOR_UNROLL (uint h = 0; h < 2; h++) {
            const uint4 w = ((uint4(q[h]) >> sh) & 0x0F0F0F0F) | (((uint4(qh[h]) >> s) & 0x01010101) << 4);
            FOR_UNROLL (uint c = 0; c < 4; c++) {
                sum += dot(AMD_BYTES(w[c]), xv[h * 4 + c]);
            }
        }
        return sm.x * sum - sm.y * (xs.x + xs.y);
    }
};

//Q6_K blocks are only on 2-byte boundaries, so it loads 16-bit values
struct amd_q6_K {
    enum { block_bytes = 210 };

    static inline float run(device const uchar * bp, uint s, thread const float4 * xv, float2 xs, threadgroup const float2 *) {
        const uint n = s >> 2;
        const uint v = s & 3;
        device const packed_ushort4 * ql = (device const packed_ushort4 *) (bp + 64 * n + (v & 1) * 32);
        device const packed_ushort4 * qh = (device const packed_ushort4 *) (bp + 128 + 32 * n);
        const uint scales = *(device const ushort *) (bp + 192 + 8 * n + 2 * v);
        const uint nib = (v >> 1) * 4;
        const uint qsh = 2 * v;
        float2 sum = 0;
        FOR_UNROLL (uint k = 0; k < 4; k++) {
            const uint4 lw = uint4(ushort4(ql[k]));
            const uint4 hw = uint4(ushort4(qh[k]));
            const uint4 even = ((lw >> nib)       & 0xF) | (((hw >> qsh)       & 3) << 4);
            const uint4 odd  = ((lw >> (8 + nib)) & 0xF) | (((hw >> (8 + qsh)) & 3) << 4);
            sum[k >> 1] += dot(float4(even.x, odd.x, even.y, odd.y), xv[2 * k]) + dot(float4(even.z, odd.z, even.w, odd.w), xv[2 * k + 1]);
        }
        const float s0 = (float) (char) (scales & 0xFF);
        const float s1 = (float) (char) (scales >> 8);
        return (float) (*(device const half *) (bp + 208)) * (s0 * (sum.x - 32.0f * xs.x) + s1 * (sum.y - 32.0f * xs.y));
    }
};

//Entry b of lut holds the two weights of byte b
struct amd_iq4_xs {
    enum { block_bytes = 136 };

    static inline float run(device const uchar * bp, uint s, thread const float4 * xv, float2, threadgroup const float2 * lut) {
        const uint4 w = uint4(*(device const packed_uint4 *) (bp + 8 + 16 * s));
        const uint2 hdr = uint2(*(device const packed_uint2 *) bp);
        const uint  ls  = ((hdr.y >> (8 * (s >> 1) + 4 * (s & 1))) & 0xF) | (((hdr.x >> (16 + 2 * s)) & 3) << 4);
        float sum = 0;
        FOR_UNROLL (uint c = 0; c < 4; c++) {
            const float2 a = lut[ w[c]        & 0xFF];
            const float2 b = lut[(w[c] >> 8)  & 0xFF];
            const float2 d = lut[(w[c] >> 16) & 0xFF];
            const float2 e = lut[ w[c] >> 24];
            sum += dot(float4(a.x, b.x, d.x, e.x), xv[c]) + dot(float4(a.y, b.y, d.y, e.y), xv[c + 4]);
        }
        return (float) as_type<half>((ushort) (hdr.x & 0xFFFF)) * ((float) ls - 32.0f) * sum;
    }
};

struct amd_f32 {
    static inline float4 w4(device const uchar * rp, uint i) {
        return float4(*(device const packed_float4 *) (rp + i * 4));
    }
};

#define AMD_MAT_ARGS \
        constant amd_args     & args, \
        device const uchar    * w, \
        device const float    * xb, \
        device       float    * dst, \
        uint3  tgpig[[threadgroup_position_in_grid]], \
        ushort tiitg[[thread_index_in_threadgroup]]

struct amd_place {
    uint row0;
    uint lane;
};

static inline amd_place amd_find_place(constant amd_args & args, uint tg, uint tiitg, uint ROWS) {
    const uint team = tiitg / AMD_TEAM;
    const uint t    = tiitg % AMD_TEAM;
    amd_place p;
    p.row0 = ((tg * args.teams + team) * (AMD_TEAM / args.lanes) + t / args.lanes) * ROWS;
    p.lane = t % args.lanes;
    return p;
}

//Pick z: matrix slots[z] times input vector z/per_x. A slot below 0 gives zeros
template<typename Q, int ROWS, int LUT>
kernel void kernel_amd_picks_run(
        constant amd_args     & args,
        device const uchar    * w,
        device const float    * xb,
        device const int      * slots,
        device       float    * dst,
        uint3  tgpig[[threadgroup_position_in_grid]],
        ushort tiitg[[thread_index_in_threadgroup]]) {
    const amd_place p = amd_find_place(args, tgpig.x, tiitg, ROWS);
    const int slot  = slots[tgpig.z];
    const bool live = p.row0 < args.n_out;

    threadgroup float2 lut[LUT];
    if (LUT > 1) {
        for (uint i = tiitg; i < (uint) LUT; i += AMD_TEAM * args.teams) {
            lut[i] = float2(kvalues_iq4nl_f[i & 0xF], kvalues_iq4nl_f[i >> 4]);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    float acc[ROWS];
    FOR_UNROLL (int j = 0; j < ROWS; j++) {
        acc[j] = 0;
    }

    if (live && slot >= 0) {
        device const uchar         * rp = w + (ulong) slot * args.mat_bytes + (ulong) p.row0 * args.row_bytes;
        device const float4 * x  = (device const float4 *) (xb + (tgpig.z / args.per_x) * args.x_stride);

        for (uint r = p.lane; r < args.n_in / 32; r += args.lanes) {
            float4 xv[8];
            FOR_UNROLL (uint k = 0; k < 8; k++) {
                xv[k] = x[r * 8 + k];
            }
            const float4 one = float4(1.0f);
            const float2 xs  = float2(dot(xv[0] + xv[1] + xv[2] + xv[3], one), dot(xv[4] + xv[5] + xv[6] + xv[7], one));

            device const uchar * bp = rp + (r >> 3) * Q::block_bytes;
            FOR_UNROLL (int j = 0; j < ROWS; j++) {
                acc[j] += Q::run(bp + j * args.row_bytes, r & 7, xv, xs, lut);
            }
        }
    }

    FOR_UNROLL (int j = 0; j < ROWS; j++) {
        const float v = amd_add_lanes(acc[j], args.lanes);
        if (live && p.lane == 0) {
            dst[tgpig.z * args.n_out + p.row0 + j] = v;
        }
    }
}

template<typename Q, int ROWS>
kernel void kernel_amd_picks_chunk(
        constant amd_args     & args,
        device const uchar    * w,
        device const float    * xb,
        device const int      * slots,
        device       float    * dst,
        uint3  tgpig[[threadgroup_position_in_grid]],
        ushort tiitg[[thread_index_in_threadgroup]]) {
    const amd_place p = amd_find_place(args, tgpig.x, tiitg, ROWS);
    const int slot  = slots[tgpig.z];
    const bool live = p.row0 < args.n_out;

    float acc[ROWS];
    FOR_UNROLL (int j = 0; j < ROWS; j++) {
        acc[j] = 0;
    }

    if (live && slot >= 0) {
        device const uchar         * rp = w + (ulong) slot * args.mat_bytes + (ulong) p.row0 * args.row_bytes;
        device const float4 * x  = (device const float4 *) (xb + (tgpig.z / args.per_x) * args.x_stride);

        for (uint i = p.lane; i < args.n_in / 4; i += args.lanes) {
            const float4 xv = x[i];
            FOR_UNROLL (int j = 0; j < ROWS; j++) {
                acc[j] += dot(Q::w4(rp + j * args.row_bytes, i * 4), xv);
            }
        }
    }

    FOR_UNROLL (int j = 0; j < ROWS; j++) {
        const float v = amd_add_lanes(acc[j], args.lanes);
        if (live && p.lane == 0) {
            dst[tgpig.z * args.n_out + p.row0 + j] = v;
        }
    }
}

typedef decltype(kernel_amd_picks_run  <amd_q4_K, 1, 1>) kernel_amd_picks_run_t;
typedef decltype(kernel_amd_picks_chunk<amd_f32,  1>)    kernel_amd_picks_chunk_t;

#define AMD_PICKS(name, r, type, ...) template [[host_name("kernel_amd_picks_" name "_r" #r)]] kernel type __VA_ARGS__;

#define AMD_PICKS_RUN(name, Q, lut) \
AMD_PICKS(name, 1, kernel_amd_picks_run_t, kernel_amd_picks_run<Q, 1, lut>) \
AMD_PICKS(name, 2, kernel_amd_picks_run_t, kernel_amd_picks_run<Q, 2, lut>) \
AMD_PICKS(name, 4, kernel_amd_picks_run_t, kernel_amd_picks_run<Q, 4, lut>) \
AMD_PICKS(name, 8, kernel_amd_picks_run_t, kernel_amd_picks_run<Q, 8, lut>)

AMD_PICKS_RUN("q4_K",   amd_q4_K,   1)
AMD_PICKS_RUN("q5_K",   amd_q5_K,   1)
AMD_PICKS_RUN("q6_K",   amd_q6_K,   1)
AMD_PICKS_RUN("iq4_xs", amd_iq4_xs, 256)

AMD_PICKS("f32", 1, kernel_amd_picks_chunk_t, kernel_amd_picks_chunk<amd_f32, 1>)
AMD_PICKS("f32", 2, kernel_amd_picks_chunk_t, kernel_amd_picks_chunk<amd_f32, 2>)
AMD_PICKS("f32", 4, kernel_amd_picks_chunk_t, kernel_amd_picks_chunk<amd_f32, 4>)
AMD_PICKS("f32", 8, kernel_amd_picks_chunk_t, kernel_amd_picks_chunk<amd_f32, 8>)

//NV vectors in one pass over the weights, and as many passes as the dispatch has groups in y
template<int NV, int ROWS>
static inline void amd_store(thread float (&acc)[ROWS][NV], constant amd_args & args, device float * dst, uint group, amd_place p) {
    FOR_UNROLL (int j = 0; j < ROWS; j++) {
        FOR_UNROLL (int v = 0; v < NV; v++) {
            const float sum = amd_add_lanes(acc[j][v], args.lanes);
            if (p.lane == 0 && p.row0 < args.n_out) {
                dst[(ulong) (group * NV + v) * args.n_out + p.row0 + j] = sum;
            }
        }
    }
}

#define AMD_MAT_HEAD \
    const amd_place p = amd_find_place(args, tgpig.x, tiitg, ROWS); \
    device const uchar * rp = w + (ulong) p.row0 * args.row_bytes; \
    device const float4 * x[NV]; \
    FOR_UNROLL (int v = 0; v < NV; v++) { \
        x[v] = (device const float4 *) (xb + (ulong) (tgpig.y * NV + v) * args.x_stride); \
    } \
    float acc[ROWS][NV]; \
    FOR_UNROLL (int j = 0; j < ROWS; j++) { \
        FOR_UNROLL (int v = 0; v < NV; v++) { \
            acc[j][v] = 0; \
        } \
    } \
    const uint n_in = p.row0 < args.n_out ? args.n_in : 0;

//8 signed bytes from an even address, as two float4
#define AMD_LOAD_8(ptr, wa, wb) \
    const int4 raw = int4(as_type<short4>(ushort4(*(device const packed_ushort4 *) (ptr)))); \
    const float4 lo = float4((raw << 24) >> 24); \
    const float4 hi = float4(raw >> 8); \
    const float4 wa = float4(lo.x, hi.x, lo.y, hi.y); \
    const float4 wb = float4(lo.z, hi.z, lo.w, hi.w);

//Blocks of 32 weights in 34 bytes: a half scale, then 32 signed bytes
template<int NV, int ROWS>
kernel void kernel_amd_mat_q8_0(AMD_MAT_ARGS) {
    AMD_MAT_HEAD

    for (uint i = p.lane; i < n_in / 8; i += args.lanes) {
        float4 xa[NV], xc[NV];
        FOR_UNROLL (int v = 0; v < NV; v++) {
            xa[v] = x[v][2 * i];
            xc[v] = x[v][2 * i + 1];
        }
        FOR_UNROLL (int j = 0; j < ROWS; j++) {
            device const uchar * bp = rp + j * args.row_bytes + (i >> 2) * 34;
            const float d = (float) (*(device const half *) bp);
            AMD_LOAD_8(bp + 2 + 8 * (i & 3), wa, wb)
            FOR_UNROLL (int v = 0; v < NV; v++) {
                acc[j][v] += d * (dot(wa, xa[v]) + dot(wb, xc[v]));
            }
        }
    }

    amd_store(acc, args, dst, tgpig.y, p);
}

typedef decltype(kernel_amd_mat_q8_0<1, 1>) kernel_amd_mat_q8_0_t;

#define AMD_MAT(v, r) template [[host_name("kernel_amd_mat_q8_0_v" #v "_r" #r)]] kernel kernel_amd_mat_q8_0_t kernel_amd_mat_q8_0<v, r>;

#define AMD_MAT_ROWS(v) \
AMD_MAT(v, 1) \
AMD_MAT(v, 2) \
AMD_MAT(v, 4) \
AMD_MAT(v, 8)

AMD_MAT_ROWS(1)
AMD_MAT_ROWS(2)
AMD_MAT_ROWS(3)
AMD_MAT_ROWS(4)
AMD_MAT_ROWS(8)

//For each token and key: the sum over the heads of max(q.k, 0) times the head's weight, plus the mask

//Must match ggml-metal-amd.cpp
struct amd_indexer_args {
    int   n_embd;
    int   n_head;
    int   n_kv;
    int   mask_ne3;
    ulong nb1;
    ulong nb3;
    ulong nbq1;
    ulong nbq2;
    ulong nbq3;
    ulong nbk2;
    ulong nbk3;
    ulong nbw1;
    ulong nbw3;
    ulong nbm1;
    ulong nbm3;
};

#define AMD_INDEXER_HEADS 4

//One thread does one key, so nothing depends on the SIMD-group width. x: key, y: token, z: stream
template<typename kd4x4_t, short nl, void (*deq)(device const kd4x4_t *, short, thread float4x4 &)>
kernel void kernel_amd_lightning_indexer(
        constant amd_indexer_args & args,
        device const char * q,
        device const char * k,
        device const char * w,
        device const char * m,
        device       char * dst,
        uint3  tgpig[[threadgroup_position_in_grid]],
        ushort tiitg[[thread_index_in_threadgroup]],
        ushort3  ntg[[threads_per_threadgroup]]) {
    #pragma clang fp reassociate(off) //Must give the same bits as kernel_amd_lightning_indexer_many
    const int ik = tgpig.x * ntg.x + tiitg;
    const int it = tgpig.y;
    const int is = tgpig.z;

    if (ik >= args.n_kv) {
        return;
    }

    device const kd4x4_t * pk = (device const kd4x4_t *) (k + ik * args.nbk2 + is * args.nbk3);
    device const char    * pq = q + it * args.nbq2 + is * args.nbq3;
    device const float   * pw = (device const float *) (w   + it * args.nbw1 + is * args.nbw3);
    device const half    * pm = (device const half  *) (m   + it * args.nbm1 + (is % args.mask_ne3) * args.nbm3);
    device       float   * pd = (device       float *) (dst + it * args.nb1  + is * args.nb3);

    float score = 0.0f;

    for (int h = 0; h < args.n_head; h += AMD_INDEXER_HEADS) {
        const int nh = min(AMD_INDEXER_HEADS, args.n_head - h);

        float sum[AMD_INDEXER_HEADS] = { 0.0f, 0.0f, 0.0f, 0.0f };

        for (int i = 0; i < args.n_embd / 16; i++) {
            float4x4 kv;
            deq(pk + i / nl, i % nl, kv);

            for (int j = 0; j < nh; j++) {
                device const packed_float4 * qv = (device const packed_float4 *) (pq + (h + j) * args.nbq1) + 4 * i;

                sum[j] += dot(float4(qv[0]), kv[0]) + dot(float4(qv[1]), kv[1]) + dot(float4(qv[2]), kv[2]) + dot(float4(qv[3]), kv[3]);
            }
        }

        for (int j = 0; j < nh; j++) {
            score += max(sum[j], 0.0f) * pw[h + j];
        }
    }

    pd[ik] = score + (float) pm[ik];
}

typedef decltype(kernel_amd_lightning_indexer<float4x4, 1, dequantize_f32>) kernel_amd_lightning_indexer_t;

template [[host_name("kernel_amd_lightning_indexer_f32")]]  kernel kernel_amd_lightning_indexer_t kernel_amd_lightning_indexer<float4x4,   1, dequantize_f32>;
template [[host_name("kernel_amd_lightning_indexer_f16")]]  kernel kernel_amd_lightning_indexer_t kernel_amd_lightning_indexer<half4x4,    1, dequantize_f16>;
#if defined(GGML_METAL_HAS_BF16)
template [[host_name("kernel_amd_lightning_indexer_bf16")]] kernel kernel_amd_lightning_indexer_t kernel_amd_lightning_indexer<bfloat4x4,  1, dequantize_bf16>;
#endif
template [[host_name("kernel_amd_lightning_indexer_q4_0")]] kernel kernel_amd_lightning_indexer_t kernel_amd_lightning_indexer<block_q4_0, 2, dequantize_q4_0>;
template [[host_name("kernel_amd_lightning_indexer_q4_1")]] kernel kernel_amd_lightning_indexer_t kernel_amd_lightning_indexer<block_q4_1, 2, dequantize_q4_1>;
template [[host_name("kernel_amd_lightning_indexer_q5_0")]] kernel kernel_amd_lightning_indexer_t kernel_amd_lightning_indexer<block_q5_0, 2, dequantize_q5_0>;
template [[host_name("kernel_amd_lightning_indexer_q5_1")]] kernel kernel_amd_lightning_indexer_t kernel_amd_lightning_indexer<block_q5_1, 2, dequantize_q5_1>;
template [[host_name("kernel_amd_lightning_indexer_q8_0")]] kernel kernel_amd_lightning_indexer_t kernel_amd_lightning_indexer<block_q8_0, 2, dequantize_q8_0>;

//For 4 heads of 128. L is how many float4 of a key load at once: more is faster until the registers run out
//Sums go in the order of kernel_amd_lightning_indexer, or blocks of almost equal score would swap at the edge of top_k
template<int NT, int L>
kernel void kernel_amd_lightning_indexer_many(
        constant amd_indexer_args & args,
        device const char * q,
        device const char * k,
        device const char * w,
        device const char * m,
        device       char * dst,
        uint3  tgpig[[threadgroup_position_in_grid]],
        ushort tiitg[[thread_index_in_threadgroup]],
        ushort3  ntg[[threads_per_threadgroup]]) {
    //The AMD compiler reorders unrolled sums unless it is told not to
    #pragma clang fp reassociate(off)
    const int ik = tgpig.x * ntg.x + tiitg;
    const int it = tgpig.y * NT;
    const int is = tgpig.z;

    if (ik >= args.n_kv) {
        return;
    }

    device const float4 * pk = (device const float4 *) (k + ik * args.nbk2 + is * args.nbk3);
    device const char   * pq = q + it * args.nbq2 + is * args.nbq3;

    float sum[4 * NT];
    FOR_UNROLL (int s = 0; s < 4 * NT; s++) {
        sum[s] = 0.0f;
    }

    for (int i = 0; i < 32; i += L) {
        float4 kv[L];
        FOR_UNROLL (int c = 0; c < L; c++) {
            kv[c] = pk[i + c];
        }
        FOR_UNROLL (int s = 0; s < 4 * NT; s++) {
            device const float4 * qv = (device const float4 *) (pq + (s >> 2) * args.nbq2 + (s & 3) * args.nbq1) + i;
            FOR_UNROLL (int c = 0; c < L; c += 4) {
                sum[s] += dot(qv[c], kv[c]) + dot(qv[c + 1], kv[c + 1]) + dot(qv[c + 2], kv[c + 2]) + dot(qv[c + 3], kv[c + 3]);
            }
        }
    }

    FOR_UNROLL (int t = 0; t < NT; t++) {
        device const float * pw = (device const float *) (w   + (it + t) * args.nbw1 + is * args.nbw3);
        device const half  * pm = (device const half  *) (m   + (it + t) * args.nbm1 + (is % args.mask_ne3) * args.nbm3);
        device       float * pd = (device       float *) (dst + (it + t) * args.nb1  + is * args.nb3);

        float score = 0.0f;
        FOR_UNROLL (int j = 0; j < 4; j++) {
            score += max(sum[4 * t + j], 0.0f) * pw[j];
        }
        pd[ik] = score + (float) pm[ik];
    }
}

typedef decltype(kernel_amd_lightning_indexer_many<1, 32>) kernel_amd_lightning_indexer_many_t;

template [[host_name("kernel_amd_lightning_indexer_many_t1")]] kernel kernel_amd_lightning_indexer_many_t kernel_amd_lightning_indexer_many<1, 32>;
template [[host_name("kernel_amd_lightning_indexer_many_t4")]] kernel kernel_amd_lightning_indexer_many_t kernel_amd_lightning_indexer_many<4, 16>;
template [[host_name("kernel_amd_lightning_indexer_many_t8")]] kernel kernel_amd_lightning_indexer_many_t kernel_amd_lightning_indexer_many<8, 8>;

//The cells each row reads, as a list (I32) or as the mask over that list (F16, F32)

//Must match ggml-metal-amd.cpp
struct amd_rows_args {
    int   n_top;    //Picks of a row
    int   n_pick;   //What a pick chooses from
    int   n_blk;    //Cells of a pick
    int   n_extra;
    int   n_res;
    int   n_kv;
    int   has_score;
    int   has_blocks;
    ulong nb1;
    ulong nb2;
    ulong nb3;
    ulong nbt1;
    ulong nbt2;
    ulong nbt3;
    ulong nbs1;
    ulong nbs2;
    ulong nbs3;
    ulong nbb1;
    ulong nbe1;
    ulong nbe2;
    ulong nbe3;
};

//One threadgroup does one row. Cells go in the order of the sorted picks, so that a list and its mask agree
#define AMD_ROWS_STEP 16

template<typename T, uint LIVE, uint DEAD>
kernel void kernel_amd_top_k_rows(
        constant amd_rows_args & args,
        device const char * top_k,
        device const char * score,
        device const char * blocks,
        device const char * extra,
        device       char * dst,
        threadgroup  int4 * picks [[threadgroup(0)]],
        uint3  tgpig[[threadgroup_position_in_grid]],
        ushort tiitg[[thread_index_in_threadgroup]],
        ushort3  ntg[[threads_per_threadgroup]]) {
    device const int  * pt = (device const int  *) (top_k + tgpig.x*args.nbt1 + tgpig.y*args.nbt2 + tgpig.z*args.nbt3);
    device const uint * ps = (device const uint *) (score + tgpig.x*args.nbs1 + tgpig.y*args.nbs2 + tgpig.z*args.nbs3);
    device const int  * pe = (device const int  *) (extra + tgpig.x*args.nbe1 + tgpig.y*args.nbe2 + tgpig.z*args.nbe3);
    device       T    * pd = (device       T    *) (dst   + tgpig.x*args.nb1  + tgpig.y*args.nb2  + tgpig.z*args.nb3);

    const int n_top = args.n_top;
    const int n_pad = (n_top + AMD_ROWS_STEP - 1)/AMD_ROWS_STEP*AMD_ROWS_STEP;

    //The last step is filled up with the highest number, which is before no pick
    threadgroup int * pick = (threadgroup int *) picks;
    for (int k = tiitg; k < n_pad; k += ntg.x) {
        pick[k] = k < n_top ? pt[k] : INT_MAX;
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);

    //A pick's place is the number of lower picks, counted in steps as each read of threadgroup memory is slow
    for (int k = tiitg; k < n_top; k += ntg.x) {
        const int p = pick[k];

        int4 before = 0;
        int4 equal  = 0;
        for (int j = 0; j < n_pad/4; j += AMD_ROWS_STEP/4) {
            const int4 a = picks[j];
            const int4 b = picks[j + 1];
            const int4 c = picks[j + 2];
            const int4 d = picks[j + 3];
            before += int4(a <  p) + int4(b <  p) + int4(c <  p) + int4(d <  p);
            equal  += int4(a == p) + int4(b == p) + int4(c == p) + int4(d == p);
        }
        int place = before.x + before.y + before.z + before.w;

        //Equal picks keep their order, so that each gets a place of its own
        if (equal.x + equal.y + equal.z + equal.w > 1) {
            for (int j = 0; j < k; j++) {
                place += pick[j] == p;
            }
        }

        bool live = p >= 0 && p < args.n_pick;
        if (live && args.has_score) {
            //Tested as bits, since fast math may take it that no number is infinite
            const uint s = ps[p];
            live = s != 0xff800000u && (s & 0x7fffffffu) <= 0x7f800000u; //Neither -inf nor NaN
        }

        for (int i = 0; i < args.n_blk; i++) {
            int c = -1;
            if (live) {
                c = args.has_blocks ? ((device const int *) (blocks + p*args.nbb1))[i] : p;
            }
            if (c < 0 || c >= args.n_kv) {
                c = -1;
            }
            pd[place*args.n_blk + i] = LIVE == DEAD ? T(c) : T(c >= 0 ? LIVE : DEAD);
        }
    }

    //The extra cells, then nothing up to the end of the row
    const int first = n_top*args.n_blk;
    for (int e = first + tiitg; e < args.n_res; e += ntg.x) {
        int c = e - first < args.n_extra ? pe[e - first] : -1;
        if (c < 0 || c >= args.n_kv) {
            c = -1;
        }
        pd[e] = LIVE == DEAD ? T(c) : T(c >= 0 ? LIVE : DEAD);
    }
}

typedef decltype(kernel_amd_top_k_rows<int, 0, 0>) kernel_amd_top_k_rows_t;

//LIVE and DEAD are the bits of 0 and -inf. The list has the cells themselves
template [[host_name("kernel_amd_top_k_rows_i32")]] kernel kernel_amd_top_k_rows_t kernel_amd_top_k_rows<int,    0, 0>;
template [[host_name("kernel_amd_top_k_rows_f16")]] kernel kernel_amd_top_k_rows_t kernel_amd_top_k_rows<ushort, 0, 0xfc00u>;
template [[host_name("kernel_amd_top_k_rows_f32")]] kernel kernel_amd_top_k_rows_t kernel_amd_top_k_rows<uint,   0, 0xff800000u>;

//Every token attends to the cache rows of its own list, and nothing else is read

//Must match ggml-metal-amd.cpp
struct amd_attn_args {
    int   n_embd;     //Values in a row of one head, a multiple of 4
    int   n_rows;
    int   n_kv;
    int   n_head;
    int   n_gqa;      //Query heads that share a K/V head
    int   n_split;
    int   split_rows; //Rows of a part, a multiple of AMD_ATTN_ROWS
    float scale;
    float one;        //Always 1, which the compiler must not know: see amd_attn_add
    int   pad;
    ulong nbq2;
    ulong nbq3;
    ulong nbk1;
    ulong nbk2;
    ulong nbv1;
    ulong nbv2;
};

#define AMD_ATTN_NTH   64
#define AMD_ATTN_HEADS 8   //Query heads done with one read of K and V
#define AMD_ATTN_ROWS  128
#define AMD_ATTN_LOAD  16  //Rows asked for at once, so that the card does not wait for each
#define AMD_ATTN_SHORT 8   //Rows summed before they go into the long sum
#define AMD_ATTN_NSG   8   //Most SIMD-groups in a threadgroup, as they are at least 8 wide on every Mac

//Keeps in lo what rounding takes from hi, so the length of a list costs no accuracy
//With fma and a factor from outside, since the compiler cancels plain additions of this kind
static inline void amd_attn_add(thread float4 & hi, thread float4 & lo, float4 x, float one) {
    const float4 p = float4(one);
    const float4 t = fma(p, hi, x);
    const float4 b = fma(-p, hi, t);
    const float4 a = fma(-p, b, t);
    lo += fma(-p, a, hi) + fma(-p, b, x);
    hi = t;
}

//One token, up to 8 heads of a K/V head and one part of the list. Thread t holds values 4t to 4t + 3 of a row
//SIMD-groups may have any width: each leaves its share of a score in its own part of scores
template<typename T4, short UNITS>
kernel void kernel_amd_attn_rows(
        constant amd_attn_args & args,
        device const char  * q,
        device const char  * k,
        device const char  * v,
        device const half  * mask,
        device const int   * rows,
        device       float * dst,
        device       float * part_v,
        device       float * part_s,
        threadgroup  float4 * scores [[threadgroup(0)]], //[SIMD-groups][AMD_ATTN_ROWS][2]
        threadgroup  int    * live   [[threadgroup(1)]], //[AMD_ATTN_ROWS], -1 leaves a row out
        threadgroup  float  * bias   [[threadgroup(2)]],
        threadgroup  float4 * best   [[threadgroup(3)]], //[AMD_ATTN_NSG][2]
        threadgroup  int    * spares [[threadgroup(4)]], //[AMD_ATTN_NSG]
        uint3  tgpig[[threadgroup_position_in_grid]],
        ushort tiitg[[thread_index_in_threadgroup]],
        ushort tiisg[[thread_index_in_simdgroup]],
        ushort sgitg[[simdgroup_index_in_threadgroup]],
        ushort   nsg[[simdgroups_per_threadgroup]]) {
    const int it = tgpig.x;
    const int per_kv = (args.n_gqa + AMD_ATTN_HEADS - 1) / AMD_ATTN_HEADS;
    const int ik = tgpig.y / per_kv;
    const int h0 = (tgpig.y % per_kv) * AMD_ATTN_HEADS;
    const int nh = min(AMD_ATTN_HEADS, args.n_gqa - h0);
    const int first = tgpig.z * args.split_rows;
    const int last  = min(first + args.split_rows, args.n_rows);

    device const char * pq = q + it * args.nbq3 + (ik * args.n_gqa + h0) * args.nbq2;
    device const char * pk = k + ik * args.nbk2;
    device const char * pv = v + ik * args.nbv2;
    mask += (ulong) it * args.n_rows;
    rows += (ulong) it * args.n_rows;

    //Column h is head h, or h + 4 in the second of each pair
    float4x4 qh[UNITS][2];
    float4x4 sum[UNITS][2];
    float4x4 low[UNITS][2];
    bool mine[UNITS];
    FOR_UNROLL (short u = 0; u < UNITS; u++) {
        const int at = tiitg + u * AMD_ATTN_NTH;
        mine[u] = at < args.n_embd / 4;
        FOR_UNROLL (short g = 0; g < 2; g++) {
            FOR_UNROLL (short h = 0; h < 4; h++) {
                const int head = g * 4 + h;
                qh[u][g][h] = mine[u] && head < nh ? float4(((device const packed_float4 *) (pq + head * args.nbq2))[at]) : float4(0.0f);
            }
            sum[u][g] = float4x4(0.0f);
            low[u][g] = float4x4(0.0f);
        }
    }

    //Here -FLT_MAX means no row yet, as the compiler may assume that there are no infinities
    float4 top[2]       = { float4(-FLT_MAX), float4(-FLT_MAX) };
    float4 total[2]     = { float4(0.0f), float4(0.0f) };
    float4 total_low[2] = { float4(0.0f), float4(0.0f) };

    for (int r0 = first; r0 < last; r0 += AMD_ATTN_ROWS) {
        int spare = -1;
        for (int i = tiitg; i < AMD_ATTN_ROWS; i += AMD_ATTN_NTH) {
            const bool in  = r0 + i < last;
            const int  row = in ? rows[r0 + i] : -1;
            const half m   = in ? mask[r0 + i] : 0.0h;
            const bool ok  = row >= 0 && row < args.n_kv && as_type<ushort>(m) != 0xFC00;
            live[i] = ok ? row : -1;
            bias[i] = ok ? (float) m : 0.0f;
            spare   = max(spare, live[i]);
        }
        spares[sgitg] = simd_max(spare);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (ushort s = 0; s < nsg; s++) {
            spare = max(spare, (int) spares[s]);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (spare < 0) {
            continue;
        }

        //An entry that is left out reads a live row with weight 0 instead, so there is no branch around the loads
        for (int part = 0; part < AMD_ATTN_ROWS; part += AMD_ATTN_LOAD) {
            float4 x[AMD_ATTN_LOAD][UNITS];
            FOR_UNROLL (short j = 0; j < AMD_ATTN_LOAD; j++) {
                const int row = live[part + j] < 0 ? spare : live[part + j];
                device const T4 * kr = (device const T4 *) (pk + row * args.nbk1);
                FOR_UNROLL (short u = 0; u < UNITS; u++) {
                    x[j][u] = mine[u] ? float4(kr[tiitg + u * AMD_ATTN_NTH]) : float4(0.0f);
                }
            }
            FOR_UNROLL (short j = 0; j < AMD_ATTN_LOAD; j++) {
                FOR_UNROLL (short g = 0; g < 2; g++) {
                    float4 s = 0.0f;
                    FOR_UNROLL (short u = 0; u < UNITS; u++) {
                        s += x[j][u] * qh[u][g];
                    }
                    s = simd_sum(s);
                    if (tiisg == 0) {
                        scores[(sgitg * AMD_ATTN_ROWS + part + j) * 2 + g] = s;
                    }
                }
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        float4 most[2] = { float4(-FLT_MAX), float4(-FLT_MAX) };
        for (int i = tiitg; i < AMD_ATTN_ROWS; i += AMD_ATTN_NTH) {
            FOR_UNROLL (short g = 0; g < 2; g++) {
                float4 s = scores[i * 2 + g];
                for (ushort o = 1; o < nsg; o++) {
                    s += scores[(o * AMD_ATTN_ROWS + i) * 2 + g];
                }
                s = s * args.scale + bias[i];
                scores[i * 2 + g] = s;
                most[g] = live[i] < 0 ? most[g] : max(most[g], s);
            }
        }
        best[sgitg * 2]     = simd_max(most[0]);
        best[sgitg * 2 + 1] = simd_max(most[1]);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float4 down[2];
        FOR_UNROLL (short g = 0; g < 2; g++) {
            const float4 old = top[g];
            for (ushort s = 0; s < nsg; s++) {
                top[g] = max(top[g], best[s * 2 + g]);
            }
            down[g] = precise::exp(old - top[g]);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        float4 add[2] = { float4(0.0f), float4(0.0f) };
        for (int i = tiitg; i < AMD_ATTN_ROWS; i += AMD_ATTN_NTH) {
            FOR_UNROLL (short g = 0; g < 2; g++) {
                const float4 w = live[i] < 0 ? float4(0.0f) : precise::exp(scores[i * 2 + g] - top[g]);
                scores[i * 2 + g] = w;
                add[g] += w;
            }
        }
        best[sgitg * 2]     = simd_sum(add[0]);
        best[sgitg * 2 + 1] = simd_sum(add[1]);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        FOR_UNROLL (short g = 0; g < 2; g++) {
            total[g]     *= down[g];
            total_low[g] *= down[g];
            for (ushort s = 0; s < nsg; s++) {
                amd_attn_add(total[g], total_low[g], best[s * 2 + g], args.one);
            }
            FOR_UNROLL (short u = 0; u < UNITS; u++) {
                FOR_UNROLL (short h = 0; h < 4; h++) {
                    sum[u][g][h] *= down[g][h];
                    low[u][g][h] *= down[g][h];
                }
            }
        }

        for (int part = 0; part < AMD_ATTN_ROWS; part += AMD_ATTN_LOAD) {
            float4 x[AMD_ATTN_LOAD][UNITS];
            FOR_UNROLL (short j = 0; j < AMD_ATTN_LOAD; j++) {
                const int row = live[part + j] < 0 ? spare : live[part + j];
                device const T4 * vr = (device const T4 *) (pv + row * args.nbv1);
                FOR_UNROLL (short u = 0; u < UNITS; u++) {
                    x[j][u] = mine[u] ? float4(vr[tiitg + u * AMD_ATTN_NTH]) : float4(0.0f);
                }
            }
            FOR_UNROLL (short c = 0; c < AMD_ATTN_LOAD; c += AMD_ATTN_SHORT) {
                float4x4 y[UNITS][2];
                FOR_UNROLL (short j = 0; j < AMD_ATTN_SHORT; j++) {
                    FOR_UNROLL (short g = 0; g < 2; g++) {
                        const float4 w = scores[(part + c + j) * 2 + g];
                        FOR_UNROLL (short u = 0; u < UNITS; u++) {
                            FOR_UNROLL (short h = 0; h < 4; h++) {
                                y[u][g][h] = j == 0 ? w[h] * x[c][u] : fma(float4(w[h]), x[c + j][u], y[u][g][h]);
                            }
                        }
                    }
                }
                FOR_UNROLL (short u = 0; u < UNITS; u++) {
                    FOR_UNROLL (short g = 0; g < 2; g++) {
                        FOR_UNROLL (short h = 0; h < 4; h++) {
                            float4 hi = sum[u][g][h];
                            float4 lo = low[u][g][h];
                            amd_attn_add(hi, lo, y[u][g][h], args.one);
                            sum[u][g][h] = hi;
                            low[u][g][h] = lo;
                        }
                    }
                }
            }
        }
        //The next chunk writes over what this one reads
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    //No live row leaves zeros, as on the processor
    const bool whole = args.n_split == 1;
    const ulong out = (ulong) it * args.n_head + ik * args.n_gqa + h0;
    for (short head = 0; head < nh; head++) {
        const short g = head / 4;
        const short h = head % 4;
        const float all = total[g][h] + total_low[g][h];
        const float div = whole && all != 0.0f ? all : 1.0f;
        const ulong at  = whole ? out + head : (out + head) * args.n_split + tgpig.z;
        device packed_float4 * pd = (device packed_float4 *) ((whole ? dst : part_v) + at * args.n_embd);
        FOR_UNROLL (short u = 0; u < UNITS; u++) {
            if (mine[u]) {
                pd[tiitg + u * AMD_ATTN_NTH] = packed_float4((sum[u][g][h] + low[u][g][h]) / div);
            }
        }
        if (!whole && tiitg == 0) {
            part_s[at * 2]     = top[g][h];
            part_s[at * 2 + 1] = all;
        }
    }
}

typedef decltype(kernel_amd_attn_rows<half4, 1>) kernel_amd_attn_rows_t;

template [[host_name("kernel_amd_attn_rows_f16_u1")]] kernel kernel_amd_attn_rows_t kernel_amd_attn_rows<half4,  1>;
template [[host_name("kernel_amd_attn_rows_f16_u2")]] kernel kernel_amd_attn_rows_t kernel_amd_attn_rows<half4,  2>;
template [[host_name("kernel_amd_attn_rows_f32_u1")]] kernel kernel_amd_attn_rows_t kernel_amd_attn_rows<float4, 1>;
template [[host_name("kernel_amd_attn_rows_f32_u2")]] kernel kernel_amd_attn_rows_t kernel_amd_attn_rows<float4, 2>;

//Puts the parts of the lists together. x: head, y: token
kernel void kernel_amd_attn_rows_join(
        constant amd_attn_args & args,
        device const float * part_v,
        device const float * part_s,
        device       float * dst,
        uint2  tgpig[[threadgroup_position_in_grid]],
        ushort tiitg[[thread_index_in_threadgroup]]) {
    const ulong out = (ulong) tgpig.y * args.n_head + tgpig.x;
    device const packed_float2 * ps = (device const packed_float2 *) part_s + out * args.n_split;

    float top = -FLT_MAX;
    for (int s = 0; s < args.n_split; s++) {
        top = max(top, float2(ps[s]).x);
    }
    float4 total     = 0.0f;
    float4 total_low = 0.0f;
    for (int s = 0; s < args.n_split; s++) {
        const float2 p = float2(ps[s]);
        amd_attn_add(total, total_low, float4(p.y * precise::exp(p.x - top)), args.one);
    }
    const float all = total.x + total_low.x;
    const float div = all != 0.0f ? all : 1.0f;

    for (int at = tiitg; at < args.n_embd / 4; at += AMD_ATTN_NTH) {
        float4 sum = 0.0f;
        float4 low = 0.0f;
        for (int s = 0; s < args.n_split; s++) {
            const float4 y = float4(((device const packed_float4 *) (part_v + (out * args.n_split + s) * args.n_embd))[at]);
            amd_attn_add(sum, low, y * precise::exp(float2(ps[s]).x - top), args.one);
        }
        ((device packed_float4 *) (dst + out * args.n_embd))[at] = packed_float4((sum + low) / div);
    }
}
