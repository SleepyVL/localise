//Kernels for cards without simdgroup matrix products (AMD in Intel Macs): when to use them, and the calls
#include "ggml-metal-amd.h"

#include "ggml-backend-impl.h"
#include "ggml-impl.h"
#include "ggml-metal-ops.h"

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>

//Must match kernels/amd.metal
struct amd_args {
    uint32_t n_in;
    uint32_t n_out;
    uint32_t lanes;
    uint32_t teams;
    uint32_t row_bytes;
    uint32_t x_stride;
    uint32_t per_x;
    uint32_t pad;
    uint64_t mat_bytes;
};

static constexpr int AMD_TEAM  = 32; //Threads that share the rows they work on
static constexpr int AMD_TEAMS = 2;  //Teams in a threadgroup: at least 2, for SIMD-groups of 64

static struct {
    int on = -1;
    int rows;
    int lanes;
} amd_forced;

void ggml_metal_amd_force(int on, int rows, int lanes) {
    amd_forced.on    = on;
    amd_forced.rows  = rows;
    amd_forced.lanes = lanes;
}

static int amd_lanes(int64_t n_in, int unit, int most = 0) {
    if (amd_forced.lanes) {
        most = amd_forced.lanes;
    }
    int lanes = AMD_TEAM;
    while (lanes > 1 && (n_in/unit < lanes || (most && lanes > most))) {
        lanes /= 2;
    }
    return lanes;
}

//The best on a 5500M, or fewer rows if they do not divide n_out
static int amd_rows(int best, int64_t n_out) {
    while (best > 1 && n_out % best != 0) {
        best /= 2;
    }
    return best;
}

//GGML_METAL_AMD: 0 leaves everything to the stock kernels, 1 uses these on any card
static bool amd_enabled(ggml_metal_device_t dev) {
    if (amd_forced.on >= 0) {
        return amd_forced.on != 0;
    }
    static const char * env = getenv("GGML_METAL_AMD");
    if (env) {
        return atoi(env) != 0;
    }
    const struct ggml_metal_device_props * props = ggml_metal_device_get_props(dev);
    //The kernels need a SIMD-group width of 32 or 64, which Intel's cards do not promise
    return !props->has_simdgroup_mm && (strstr(props->name, "AMD") || strstr(props->desc, "AMD"));
}

static ggml_metal_buffer_id amd_buffer_id(const ggml_tensor * t) {
    ggml_backend_buffer_t buffer = t->view_src ? t->view_src->buffer : t->buffer;
    return ggml_metal_buffer_get_id((ggml_metal_buffer_t) buffer->context, t);
}

//Must match kernels/amd.metal
struct amd_indexer_args {
    int32_t  n_embd;
    int32_t  n_head;
    int32_t  n_kv;
    int32_t  mask_ne3;
    uint64_t nb1;
    uint64_t nb3;
    uint64_t nbq1;
    uint64_t nbq2;
    uint64_t nbq3;
    uint64_t nbk2;
    uint64_t nbk3;
    uint64_t nbw1;
    uint64_t nbw3;
    uint64_t nbm1;
    uint64_t nbm3;
};

static const char * amd_indexer_kernel(ggml_metal_device_t dev, const struct ggml_tensor * op) {
    const ggml_tensor * q = op->src[0];
    const ggml_tensor * k = op->src[1];
    const ggml_tensor * w = op->src[2];
    const ggml_tensor * m = op->src[3];
    if (q->type != GGML_TYPE_F32 || w->type != GGML_TYPE_F32 || m->type != GGML_TYPE_F16 || op->type != GGML_TYPE_F32 ||
        q->ne[0] % 16 != 0 || q->ne[0] % ggml_blck_size(k->type) != 0 ||
        !ggml_is_contiguous_rows(q) || !ggml_is_contiguous_rows(k) || !ggml_is_contiguous_rows(w) || !ggml_is_contiguous_rows(m)) {
        return nullptr;
    }
    switch (k->type) {
        case GGML_TYPE_F32:  return "kernel_amd_lightning_indexer_f32";
        case GGML_TYPE_F16:  return "kernel_amd_lightning_indexer_f16";
        case GGML_TYPE_BF16: return ggml_metal_device_get_props(dev)->has_bfloat ? "kernel_amd_lightning_indexer_bf16" : nullptr;
        case GGML_TYPE_Q4_0: return "kernel_amd_lightning_indexer_q4_0";
        case GGML_TYPE_Q4_1: return "kernel_amd_lightning_indexer_q4_1";
        case GGML_TYPE_Q5_0: return "kernel_amd_lightning_indexer_q5_0";
        case GGML_TYPE_Q5_1: return "kernel_amd_lightning_indexer_q5_1";
        case GGML_TYPE_Q8_0: return "kernel_amd_lightning_indexer_q8_0";
        default:             return nullptr;
    }
}

//Only for 4 heads of 128 with F32 keys. Returns false, with nothing encoded, for any other shape
static bool amd_encode_indexer_many(ggml_metal_library_t lib, ggml_metal_encoder_t enc, const struct ggml_tensor * op, amd_indexer_args & args) {
    const ggml_tensor * q = op->src[0];
    const ggml_tensor * k = op->src[1];
    const ggml_tensor * w = op->src[2];
    const ggml_tensor * m = op->src[3];
    if (k->type != GGML_TYPE_F32 || q->ne[0] != 128 || q->ne[1] != 4) {
        return false;
    }
    //The kernels read q and k by whole float4
    for (const ggml_tensor * t : { q, k }) {
        if (amd_buffer_id(t).offs % 16 != 0 || t->nb[1] % 16 != 0 || t->nb[2] % 16 != 0 || t->nb[3] % 16 != 0) {
            return false;
        }
    }

    //All pipelines are fetched first, so that nothing is left half done
    struct {
        int64_t first;
        int64_t groups;
        ggml_metal_pipeline_with_params pipeline;
    } parts[3];
    int n_parts = 0;
    int64_t done = 0;
    for (int tokens : { 8, 4, 1 }) {
        const int64_t groups = (q->ne[2] - done)/tokens;
        if (groups > 0) {
            char name[64];
            snprintf(name, sizeof(name), "kernel_amd_lightning_indexer_many_t%d", tokens);
            parts[n_parts] = { done, groups, ggml_metal_library_compile_pipeline(lib, name, name, nullptr) };
            if (!parts[n_parts++].pipeline.pipeline) {
                return false;
            }
            done += groups*tokens;
        }
    }

    const int nth = 64;
    for (int i = 0; i < n_parts; i++) {
        ggml_metal_buffer_id id_q = amd_buffer_id(q);
        ggml_metal_buffer_id id_w = amd_buffer_id(w);
        ggml_metal_buffer_id id_m = amd_buffer_id(m);
        ggml_metal_buffer_id id_d = amd_buffer_id(op);
        id_q.offs += parts[i].first*q->nb[2];
        id_w.offs += parts[i].first*w->nb[1];
        id_m.offs += parts[i].first*m->nb[1];
        id_d.offs += parts[i].first*op->nb[1];

        ggml_metal_encoder_set_pipeline(enc, parts[i].pipeline);
        ggml_metal_encoder_set_bytes (enc, &args, sizeof(args), 0);
        ggml_metal_encoder_set_buffer(enc, id_q, 1);
        ggml_metal_encoder_set_buffer(enc, amd_buffer_id(k), 2);
        ggml_metal_encoder_set_buffer(enc, id_w, 3);
        ggml_metal_encoder_set_buffer(enc, id_m, 4);
        ggml_metal_encoder_set_buffer(enc, id_d, 5);
        ggml_metal_encoder_dispatch_threadgroups(enc, (k->ne[2] + nth - 1)/nth, parts[i].groups, q->ne[3], nth, 1, 1);
    }
    return true;
}

static int amd_encode_indexer(ggml_metal_device_t dev, ggml_metal_library_t lib, ggml_metal_encoder_t enc, const struct ggml_tensor * op) {
    const char * name = amd_indexer_kernel(dev, op);
    if (!name) {
        return 0;
    }
    ggml_metal_pipeline_with_params pipeline = ggml_metal_library_compile_pipeline(lib, name, name, nullptr);
    if (!pipeline.pipeline) {
        return 0;
    }

    const ggml_tensor * q = op->src[0];
    const ggml_tensor * k = op->src[1];
    const ggml_tensor * w = op->src[2];
    const ggml_tensor * m = op->src[3];

    amd_indexer_args args = {
        /*.n_embd   =*/ (int32_t) q->ne[0],
        /*.n_head   =*/ (int32_t) q->ne[1],
        /*.n_kv     =*/ (int32_t) k->ne[2],
        /*.mask_ne3 =*/ (int32_t) m->ne[3],
        /*.nb1      =*/ op->nb[1],
        /*.nb3      =*/ op->nb[3],
        /*.nbq1     =*/ q->nb[1],
        /*.nbq2     =*/ q->nb[2],
        /*.nbq3     =*/ q->nb[3],
        /*.nbk2     =*/ k->nb[2],
        /*.nbk3     =*/ k->nb[3],
        /*.nbw1     =*/ w->nb[1],
        /*.nbw3     =*/ w->nb[3],
        /*.nbm1     =*/ m->nb[1],
        /*.nbm3     =*/ m->nb[3],
    };

    if (amd_encode_indexer_many(lib, enc, op, args)) {
        return 1;
    }

    const int nth = 64;

    ggml_metal_encoder_set_pipeline(enc, pipeline);
    ggml_metal_encoder_set_bytes (enc, &args, sizeof(args), 0);
    ggml_metal_encoder_set_buffer(enc, amd_buffer_id(q),  1);
    ggml_metal_encoder_set_buffer(enc, amd_buffer_id(k),  2);
    ggml_metal_encoder_set_buffer(enc, amd_buffer_id(w),  3);
    ggml_metal_encoder_set_buffer(enc, amd_buffer_id(m),  4);
    ggml_metal_encoder_set_buffer(enc, amd_buffer_id(op), 5);
    ggml_metal_encoder_dispatch_threadgroups(enc, (k->ne[2] + nth - 1)/nth, q->ne[2], q->ne[3], nth, 1, 1);

    return 1;
}

//Must match kernels/amd.metal
struct amd_rows_args {
    int32_t  n_top;
    int32_t  n_pick;
    int32_t  n_blk;
    int32_t  n_extra;
    int32_t  n_res;
    int32_t  n_kv;
    int32_t  has_score;
    int32_t  has_blocks;
    uint64_t nb1;
    uint64_t nb2;
    uint64_t nb3;
    uint64_t nbt1;
    uint64_t nbt2;
    uint64_t nbt3;
    uint64_t nbs1;
    uint64_t nbs2;
    uint64_t nbs3;
    uint64_t nbb1;
    uint64_t nbe1;
    uint64_t nbe2;
    uint64_t nbe3;
};

static constexpr int64_t AMD_ROWS_TOP  = 2048; //Most picks of a row, as each is compared with all the others
static constexpr int64_t AMD_ROWS_STEP = 16;   //Must match kernels/amd.metal

static const char * amd_rows_kernel(const struct ggml_tensor * op) {
    const char * id = ggml_internal_op_id(op);
    if (!id || strcmp(id, "ggml_internal_top_k_rows") != 0) {
        return nullptr;
    }
    const ggml_tensor * top_k  = op->src[0];
    const ggml_tensor * score  = op->src[1];
    const ggml_tensor * blocks = op->src[2];
    const ggml_tensor * extra  = op->src[3];
    if (ggml_get_op_params_i32(op, GGML_INTERNAL_OP_PARAMS + 1) > 1 || !top_k || top_k->type != GGML_TYPE_I32 ||
        top_k->ne[0] < 1 || top_k->ne[0] > AMD_ROWS_TOP ||
        (score && score->type != GGML_TYPE_F32) || (blocks && blocks->type != GGML_TYPE_I32) || (extra && extra->type != GGML_TYPE_I32)) {
        return nullptr;
    }
    for (const ggml_tensor * t : { op, top_k, score, blocks, extra }) {
        if (t && (!ggml_is_contiguous_rows(t) || t->ne[0] > INT32_MAX)) {
            return nullptr;
        }
    }
    //Every row of the result has a row of its own in the others
    for (int i = 1; i < GGML_MAX_DIMS; i++) {
        for (const ggml_tensor * t : { top_k, score, extra }) {
            if (t && t->ne[i] != op->ne[i]) {
                return nullptr;
            }
        }
    }
    //A pick is only checked against one of the two
    if (blocks && (blocks->ne[1] > INT32_MAX || blocks->ne[2] != 1 || blocks->ne[3] != 1 || (score && score->ne[0] < blocks->ne[1]))) {
        return nullptr;
    }
    if (op->ne[0] < top_k->ne[0]*(blocks ? blocks->ne[0] : 1) + (extra ? extra->ne[0] : 0)) {
        return nullptr;
    }
    switch (op->type) {
        case GGML_TYPE_I32: return "kernel_amd_top_k_rows_i32";
        case GGML_TYPE_F16: return "kernel_amd_top_k_rows_f16";
        case GGML_TYPE_F32: return "kernel_amd_top_k_rows_f32";
        default:            return nullptr;
    }
}

static int amd_encode_rows(ggml_metal_library_t lib, ggml_metal_encoder_t enc, const struct ggml_tensor * op) {
    const char * name = amd_rows_kernel(op);
    if (!name) {
        return 0;
    }
    ggml_metal_pipeline_with_params pipeline = ggml_metal_library_compile_pipeline(lib, name, name, nullptr);
    if (!pipeline.pipeline) {
        return 0;
    }

    const ggml_tensor * top_k  = op->src[0];
    const ggml_tensor * score  = op->src[1];
    const ggml_tensor * blocks = op->src[2];
    const ggml_tensor * extra  = op->src[3];

    const int32_t n_kv = ggml_get_op_params_i32(op, GGML_INTERNAL_OP_PARAMS + 0);

    amd_rows_args args = {};
    args.n_top      = top_k->ne[0];
    args.n_pick     = blocks ? blocks->ne[1] : score ? score->ne[0] : n_kv;
    args.n_blk      = blocks ? blocks->ne[0] : 1;
    args.n_extra    = extra ? extra->ne[0] : 0;
    args.n_res      = op->ne[0];
    args.n_kv       = n_kv;
    args.has_score  = score != nullptr;
    args.has_blocks = blocks != nullptr;
    args.nb1        = op->nb[1];
    args.nb2        = op->nb[2];
    args.nb3        = op->nb[3];
    args.nbt1       = top_k->nb[1];
    args.nbt2       = top_k->nb[2];
    args.nbt3       = top_k->nb[3];
    if (score) {
        args.nbs1 = score->nb[1];
        args.nbs2 = score->nb[2];
        args.nbs3 = score->nb[3];
    }
    if (blocks) {
        args.nbb1 = blocks->nb[1];
    }
    if (extra) {
        args.nbe1 = extra->nb[1];
        args.nbe2 = extra->nb[2];
        args.nbe3 = extra->nb[3];
    }

    const int nth = std::min(256, ggml_metal_pipeline_max_theads_per_threadgroup(pipeline));

    //What is missing is not read, but every place needs a buffer
    ggml_metal_encoder_set_pipeline(enc, pipeline);
    ggml_metal_encoder_set_bytes (enc, &args, sizeof(args), 0);
    ggml_metal_encoder_set_buffer(enc, amd_buffer_id(top_k), 1);
    ggml_metal_encoder_set_buffer(enc, amd_buffer_id(score  ? score  : top_k), 2);
    ggml_metal_encoder_set_buffer(enc, amd_buffer_id(blocks ? blocks : top_k), 3);
    ggml_metal_encoder_set_buffer(enc, amd_buffer_id(extra  ? extra  : top_k), 4);
    ggml_metal_encoder_set_buffer(enc, amd_buffer_id(op), 5);
    ggml_metal_encoder_set_threadgroup_memory_size(enc, GGML_PAD(top_k->ne[0], AMD_ROWS_STEP)*sizeof(int32_t), 0);
    ggml_metal_encoder_dispatch_threadgroups(enc, op->ne[1], op->ne[2], op->ne[3], nth, 1, 1);

    return 1;
}

//The shapes where these beat the stock Q8_0 kernels on a 5500M
static bool amd_mul_mat_wins(int64_t n_in, int64_t n_out, int64_t n_vec, int * rows, int * lanes) {
    *rows  = 4;
    *lanes = 0; //As many as the row has work for
    if (n_vec > 8) {
        //The stock kernels go through the weights once for each vector
        *lanes = n_in <= 256 ? 8 : 0;
        return true;
    }
    if (n_in >= 8192) {
        *rows = 2;
        return n_vec == 4;
    }
    return n_vec == 4 && n_in >= 2048 && n_in*n_out >= 16*1024*1024;
}

static int amd_encode_mul_mat(ggml_metal_library_t lib, ggml_metal_encoder_t enc, const struct ggml_tensor * op) {
    const ggml_tensor * w = op->src[0];
    const ggml_tensor * x = op->src[1];

    if (w->type != GGML_TYPE_Q8_0 || x->type != GGML_TYPE_F32 || op->type != GGML_TYPE_F32 ||
        ggml_get_src_scale(op, 0) || ggml_get_src_scale(op, 1) || w->ne[2] != 1 || w->ne[3] != 1 ||
        !ggml_is_contiguous_rows(w) || w->nb[1] < ggml_row_size(w->type, w->ne[0]) || w->ne[0] >= INT32_MAX || w->ne[1] >= INT32_MAX) {
        return 0;
    }
    //Vectors of further dimensions have to lie one after another
    const int64_t n_vec = x->ne[1]*x->ne[2]*x->ne[3];
    if (!ggml_is_contiguous_rows(x) || !ggml_is_contiguous(op) || (n_vec != x->ne[1] && !ggml_is_contiguous(x))) {
        return 0;
    }

    //The kernels read x by whole float4
    if (amd_buffer_id(x).offs % 16 != 0 || x->nb[1] % 16 != 0) {
        return 0;
    }

    int rows, most;
    if (!amd_mul_mat_wins(w->ne[0], w->ne[1], n_vec, &rows, &most) && amd_forced.on != 1) {
        return 0;
    }
    rows = amd_rows(amd_forced.rows ? amd_forced.rows : rows, w->ne[1]);
    const int lanes = amd_lanes(w->ne[0], 8, most);
    const int64_t rows_tg = rows*AMD_TEAMS*(AMD_TEAM/lanes);

    amd_args args = {};
    args.n_in      = w->ne[0];
    args.n_out     = w->ne[1];
    args.lanes     = lanes;
    args.teams     = AMD_TEAMS;
    args.row_bytes = w->nb[1];
    args.x_stride  = n_vec != x->ne[1] ? x->ne[0] : x->nb[1]/sizeof(float); //The value of nb[1] says nothing when ne[1] is 1

    //Vectors go 8 or 4 to a pass over the weights, then the rest in one more
    struct {
        int64_t first;
        int     per_pass;
        int64_t passes;
        ggml_metal_pipeline_with_params pipeline;
    } parts[3];
    int n_parts = 0;
    int64_t done = 0;
    for (int per_pass : { 8, 4 }) {
        if (n_vec - done >= per_pass) {
            parts[n_parts] = { done, per_pass, (n_vec - done)/per_pass, {} };
            done += per_pass*parts[n_parts++].passes;
        }
    }
    if (done < n_vec) {
        parts[n_parts++] = { done, (int) (n_vec - done), 1, {} };
    }
    //All pipelines are fetched first, so that nothing is left half done
    for (int i = 0; i < n_parts; i++) {
        char name[64];
        snprintf(name, sizeof(name), "kernel_amd_mat_q8_0_v%d_r%d", parts[i].per_pass, rows);
        parts[i].pipeline = ggml_metal_library_compile_pipeline(lib, name, name, nullptr);
        if (!parts[i].pipeline.pipeline) {
            return 0;
        }
    }

    for (int i = 0; i < n_parts; i++) {
        ggml_metal_buffer_id id_x = amd_buffer_id(x);
        ggml_metal_buffer_id id_d = amd_buffer_id(op);
        id_x.offs += parts[i].first*args.x_stride*sizeof(float);
        id_d.offs += parts[i].first*args.n_out*sizeof(float);

        ggml_metal_encoder_set_pipeline(enc, parts[i].pipeline);
        ggml_metal_encoder_set_bytes (enc, &args, sizeof(args), 0);
        ggml_metal_encoder_set_buffer(enc, amd_buffer_id(w), 1);
        ggml_metal_encoder_set_buffer(enc, id_x, 2);
        ggml_metal_encoder_set_buffer(enc, id_d, 3);
        ggml_metal_encoder_dispatch_threadgroups(enc, (w->ne[1] + rows_tg - 1)/rows_tg, parts[i].passes, 1, AMD_TEAM, AMD_TEAMS, 1);
    }

    return 1;
}

//Must match kernels/amd.metal
struct amd_attn_args {
    int32_t  n_embd;
    int32_t  n_rows;
    int32_t  n_kv;
    int32_t  n_head;
    int32_t  n_gqa;
    int32_t  n_split;
    int32_t  split_rows;
    float    scale;
    float    one;
    int32_t  pad;
    uint64_t nbq2;
    uint64_t nbq3;
    uint64_t nbk1;
    uint64_t nbk2;
    uint64_t nbv1;
    uint64_t nbv2;
};

//Must match kernels/amd.metal, except the last
static constexpr int AMD_ATTN_NTH   = 64;
static constexpr int AMD_ATTN_HEADS = 8;
static constexpr int AMD_ATTN_ROWS  = 128;
static constexpr int AMD_ATTN_NSG   = 8;
static constexpr int AMD_ATTN_LIST  = 16384; //Longest list, so that no threadgroup runs for long

//One token to a list, and none of the extras
static bool amd_attn_rows(const struct ggml_tensor * op) {
    const ggml_tensor * q    = op->src[0];
    const ggml_tensor * k    = op->src[1];
    const ggml_tensor * v    = op->src[2];
    const ggml_tensor * mask = op->src[3];
    const ggml_tensor * rows = op->src[5];
    if (!q || !k || !v || !mask || !rows || op->src[4] || op->src[6] || op->src[7]) {
        return false;
    }
    if (ggml_get_op_params_f32(op, 1) != 0.0f || ggml_get_op_params_f32(op, 2) != 0.0f) {
        return false;
    }
    if (q->type != GGML_TYPE_F32 || op->type != GGML_TYPE_F32 || mask->type != GGML_TYPE_F16 || rows->type != GGML_TYPE_I32 ||
        (k->type != GGML_TYPE_F16 && k->type != GGML_TYPE_F32) || v->type != k->type) {
        return false;
    }
    const int64_t n_embd = q->ne[0];
    if (n_embd % 4 != 0 || n_embd > 8*AMD_ATTN_NTH || k->ne[0] != n_embd || v->ne[0] != n_embd ||
        q->ne[1] != 1 || k->ne[1] != v->ne[1] || k->ne[1] > INT32_MAX ||
        k->ne[2] != v->ne[2] || q->ne[2] % k->ne[2] != 0 || k->ne[3] != 1 || v->ne[3] != 1) {
        return false;
    }
    if (rows->ne[0] > AMD_ATTN_LIST || rows->ne[1] != q->ne[3] || rows->ne[2] != 1 || rows->ne[3] != 1 ||
        mask->ne[0] != rows->ne[0] || mask->ne[1] != 1 || mask->ne[2] != 1 || mask->ne[3] != q->ne[3] ||
        !ggml_is_contiguous(rows) || !ggml_is_contiguous(mask) || !ggml_is_contiguous(op)) {
        return false;
    }
    //K and V are read four values at a time
    const size_t unit = 4*ggml_type_size(k->type);
    for (const ggml_tensor * t : { k, v }) {
        if (t->nb[1] % unit != 0 || t->nb[2] % unit != 0 || t->view_offs % unit != 0) {
            return false;
        }
    }
    return ggml_is_contiguous_rows(q) && ggml_is_contiguous_rows(k) && ggml_is_contiguous_rows(v);
}

//One for each token and up to 8 heads of a K/V head
static int64_t amd_attn_groups(const struct ggml_tensor * op) {
    const int64_t n_head_kv = op->src[1]->ne[2];
    return op->src[0]->ne[3]*n_head_kv*((op->src[0]->ne[2]/n_head_kv + AMD_ATTN_HEADS - 1)/AMD_ATTN_HEADS);
}

//Few tokens give too few threadgroups to fill the card, so lists are split. The limits are from a 5500M
static int amd_attn_split(const struct ggml_tensor * op) {
    const int64_t groups = std::max<int64_t>(1, amd_attn_groups(op));
    const int64_t chunks = (op->src[5]->ne[0] + AMD_ATTN_ROWS - 1)/AMD_ATTN_ROWS;
    return std::max<int64_t>(1, std::min(chunks, std::max<int64_t>(96/groups, groups <= 128 ? 3 : 1)));
}

//Room for the most that any split takes, so a smaller batch never needs more than the graph was reserved for
static size_t amd_attn_extra(const struct ggml_tensor * op) {
    const int64_t most = std::max<int64_t>(96, 3*std::min<int64_t>(128, amd_attn_groups(op)));
    return most*AMD_ATTN_HEADS*(op->ne[0] + 2)*sizeof(float);
}

static int amd_encode_attn_rows(ggml_metal_library_t lib, ggml_metal_encoder_t enc, const struct ggml_tensor * op) {
    if (!amd_attn_rows(op)) {
        return 0;
    }
    const ggml_tensor * q = op->src[0];
    const ggml_tensor * k = op->src[1];
    const ggml_tensor * v = op->src[2];

    const int split = amd_attn_split(op);
    GGML_ASSERT(split == 1 || (size_t) split*op->ne[1]*op->ne[3]*(op->ne[0] + 2)*sizeof(float) <= amd_attn_extra(op));
    const int units = q->ne[0] > 4*AMD_ATTN_NTH ? 2 : 1;

    char name[64];
    snprintf(name, sizeof(name), "kernel_amd_attn_rows_%s_u%d", ggml_type_name(k->type), units);
    ggml_metal_pipeline_with_params pipeline = ggml_metal_library_compile_pipeline(lib, name, name, nullptr);
    ggml_metal_pipeline_with_params join = {};
    if (split > 1) {
        join = ggml_metal_library_compile_pipeline(lib, "kernel_amd_attn_rows_join", "kernel_amd_attn_rows_join", nullptr);
    }
    if (!pipeline.pipeline || (split > 1 && !join.pipeline)) {
        //The stock kernels cannot do this op here
        GGML_ABORT("no kernel for attention over row lists");
    }

    const int width = ggml_metal_pipeline_simd_width(pipeline);
    if (width*AMD_ATTN_NSG < AMD_ATTN_NTH || ggml_metal_pipeline_max_theads_per_threadgroup(pipeline) < AMD_ATTN_NTH) {
        GGML_ABORT("no room for attention over row lists on this card");
    }

    amd_attn_args args = {};
    args.n_embd     = q->ne[0];
    args.n_rows     = op->src[5]->ne[0];
    args.n_kv       = k->ne[1];
    args.n_head     = q->ne[2];
    args.n_gqa      = q->ne[2]/k->ne[2];
    args.n_split    = split;
    args.split_rows = GGML_PAD((args.n_rows + split - 1)/split, AMD_ATTN_ROWS);
    args.scale      = ggml_get_op_params_f32(op, 0);
    args.one        = 1.0f;
    args.nbq2       = q->nb[2];
    args.nbq3       = q->nb[3];
    args.nbk1       = k->nb[1];
    args.nbk2       = k->nb[2];
    args.nbv1       = v->nb[1];
    args.nbv2       = v->nb[2];

    ggml_metal_buffer_id id_d = amd_buffer_id(op);
    ggml_metal_buffer_id id_v = id_d;
    if (split > 1) {
        id_v.offs += ggml_nbytes(op);
    }
    ggml_metal_buffer_id id_s = id_v;
    if (split > 1) {
        id_s.offs += split*ggml_nbytes(op);
    }

    ggml_metal_encoder_set_pipeline(enc, pipeline);
    ggml_metal_encoder_set_bytes (enc, &args, sizeof(args), 0);
    ggml_metal_encoder_set_buffer(enc, amd_buffer_id(q), 1);
    ggml_metal_encoder_set_buffer(enc, amd_buffer_id(k), 2);
    ggml_metal_encoder_set_buffer(enc, amd_buffer_id(v), 3);
    ggml_metal_encoder_set_buffer(enc, amd_buffer_id(op->src[3]), 4);
    ggml_metal_encoder_set_buffer(enc, amd_buffer_id(op->src[5]), 5);
    ggml_metal_encoder_set_buffer(enc, id_d, 6);
    ggml_metal_encoder_set_buffer(enc, id_v, 7);
    ggml_metal_encoder_set_buffer(enc, id_s, 8);
    const int nsg = (AMD_ATTN_NTH + width - 1)/width;
    ggml_metal_encoder_set_threadgroup_memory_size(enc, nsg*AMD_ATTN_ROWS*AMD_ATTN_HEADS*sizeof(float), 0);
    ggml_metal_encoder_set_threadgroup_memory_size(enc, AMD_ATTN_ROWS*sizeof(int32_t), 1);
    ggml_metal_encoder_set_threadgroup_memory_size(enc, AMD_ATTN_ROWS*sizeof(float),   2);
    ggml_metal_encoder_set_threadgroup_memory_size(enc, AMD_ATTN_NSG*AMD_ATTN_HEADS*sizeof(float), 3);
    ggml_metal_encoder_set_threadgroup_memory_size(enc, AMD_ATTN_NSG*sizeof(int32_t), 4);
    ggml_metal_encoder_dispatch_threadgroups(enc, q->ne[3], k->ne[2]*((args.n_gqa + AMD_ATTN_HEADS - 1)/AMD_ATTN_HEADS), split, AMD_ATTN_NTH, 1, 1);

    if (split > 1) {
        ggml_metal_encoder_memory_barrier(enc);
        ggml_metal_encoder_set_pipeline(enc, join);
        ggml_metal_encoder_set_bytes (enc, &args, sizeof(args), 0);
        ggml_metal_encoder_set_buffer(enc, id_v, 1);
        ggml_metal_encoder_set_buffer(enc, id_s, 2);
        ggml_metal_encoder_set_buffer(enc, id_d, 3);
        ggml_metal_encoder_dispatch_threadgroups(enc, q->ne[2], q->ne[3], 1, AMD_ATTN_NTH, 1, 1);
    }

    return 1;
}

bool ggml_metal_amd_extra_size(ggml_metal_device_t dev, const struct ggml_tensor * op, size_t * extra) {
    if (op->op != GGML_OP_FLASH_ATTN_EXT || !amd_enabled(dev) || !amd_attn_rows(op)) {
        return false;
    }
    *extra = amd_attn_extra(op);
    return true;
}

bool ggml_metal_amd_supports_op(ggml_metal_device_t dev, const struct ggml_tensor * op) {
    if (!amd_enabled(dev)) {
        return false;
    }
    switch (op->op) {
        case GGML_OP_LIGHTNING_INDEXER: return amd_indexer_kernel(dev, op) != nullptr;
        case GGML_OP_CUSTOM:            return amd_rows_kernel(op) != nullptr;
        case GGML_OP_FLASH_ATTN_EXT:    return amd_attn_rows(op);
        default:                        return false;
    }
}

bool ggml_metal_amd_top_k_ok(ggml_metal_device_t dev, const struct ggml_tensor * op) {
    if (ggml_metal_device_get_props(dev)->has_simdgroup_mm || !ggml_metal_op_top_k_use_radix(op)) {
        return true;
    }
    ggml_metal_pipeline_with_params pipeline = ggml_metal_library_get_pipeline_top_k_radix(ggml_metal_device_get_library(dev), op);
    return pipeline.pipeline && ggml_metal_pipeline_simd_width(pipeline) == 32;
}

int ggml_metal_amd_encode(ggml_metal_device_t dev, ggml_metal_library_t lib, ggml_metal_encoder_t enc, const struct ggml_tensor * op) {
    if (!amd_enabled(dev)) {
        return 0;
    }
    switch (op->op) {
        case GGML_OP_LIGHTNING_INDEXER: return amd_encode_indexer(dev, lib, enc, op);
        case GGML_OP_MUL_MAT:           return amd_encode_mul_mat(lib, enc, op);
        case GGML_OP_CUSTOM:            return amd_encode_rows(lib, enc, op);
        case GGML_OP_FLASH_ATTN_EXT:    return amd_encode_attn_rows(lib, enc, op);
        default:                        return 0;
    }
}

bool ggml_metal_amd_encode_picks(ggml_metal_library_t lib, ggml_metal_encoder_t enc, const struct ggml_metal_amd_picks * picks) {
    const char * type;
    int unit = 32;
    int best = picks->n_in > 512 ? 4 : 8;
    switch (picks->type) {
        case GGML_TYPE_Q4_K:   type = "q4_K";   break;
        case GGML_TYPE_Q5_K:   type = "q5_K";   break;
        case GGML_TYPE_Q6_K:   type = "q6_K";   best = 8; break;
        case GGML_TYPE_IQ4_XS: type = "iq4_xs"; break;
        case GGML_TYPE_F32:    type = "f32";    best = 2; unit = 4; break;
        default: return false;
    }
    if (picks->n_in % 4 != 0 || picks->n_in % ggml_blck_size(picks->type) != 0 || picks->per_x < 1 || picks->x.offs % 16 != 0) {
        return false;
    }

    const int rows  = amd_rows(amd_forced.rows ? amd_forced.rows : best, picks->n_out);
    const int lanes = amd_lanes(picks->n_in, unit);

    char name[64];
    snprintf(name, sizeof(name), "kernel_amd_picks_%s_r%d", type, rows);
    ggml_metal_pipeline_with_params pipeline = ggml_metal_library_compile_pipeline(lib, name, name, nullptr);
    if (!pipeline.pipeline) {
        return false;
    }

    amd_args args = {};
    args.n_in      = picks->n_in;
    args.n_out     = picks->n_out;
    args.lanes     = lanes;
    args.teams     = AMD_TEAMS;
    args.row_bytes = ggml_row_size(picks->type, picks->n_in);
    args.x_stride  = picks->n_in;
    args.per_x     = picks->per_x;
    args.mat_bytes = (uint64_t) args.row_bytes*picks->n_out;

    const int rows_tg = rows*AMD_TEAMS*(AMD_TEAM/lanes);

    ggml_metal_encoder_set_pipeline(enc, pipeline);
    ggml_metal_encoder_set_bytes (enc, &args, sizeof(args), 0);
    ggml_metal_encoder_set_buffer(enc, picks->w,     1);
    ggml_metal_encoder_set_buffer(enc, picks->x,     2);
    ggml_metal_encoder_set_buffer(enc, picks->slots, 3);
    ggml_metal_encoder_set_buffer(enc, picks->dst,   4);
    ggml_metal_encoder_dispatch_threadgroups(enc, (picks->n_out + rows_tg - 1)/rows_tg, 1, picks->n_picks, AMD_TEAM, AMD_TEAMS, 1);

    return true;
}
