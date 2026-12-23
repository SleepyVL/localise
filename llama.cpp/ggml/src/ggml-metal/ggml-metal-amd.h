#pragma once

//Kernels for cards without simdgroup matrix products (AMD in Intel Macs), used in place of the stock ones

#include "ggml-metal-device.h"

#ifdef __cplusplus
extern "C" {
#endif

//Whether an op that the stock kernels turn down is done here
bool ggml_metal_amd_supports_op(ggml_metal_device_t dev, const struct ggml_tensor * op);

//Returns the number of nodes done, 0 leaves the op to the stock kernels. The caller does the barrier before it
int ggml_metal_amd_encode(ggml_metal_device_t dev, ggml_metal_library_t lib, ggml_metal_encoder_t enc, const struct ggml_tensor * op);

//The stock top_k needs SIMD-groups of 32 and picks wrong places without a word otherwise: false sends it to the processor
bool ggml_metal_amd_top_k_ok(ggml_metal_device_t dev, const struct ggml_tensor * op);

//Working memory after the result, for an op that is done here. False leaves it to the stock kernels
bool ggml_metal_amd_extra_size(ggml_metal_device_t dev, const struct ggml_tensor * op, size_t * extra);

//For pick i: matrix slots[i] of w times vector i/per_x of x. A slot of -1 leaves zeros
//The caller puts a barrier between dependent products
struct ggml_metal_amd_picks {
    enum ggml_type type;
    int32_t n_in;
    int32_t n_out;
    int32_t n_picks;
    int32_t per_x;  //Picks that share one input vector
    struct ggml_metal_buffer_id w;
    struct ggml_metal_buffer_id x;
    struct ggml_metal_buffer_id xs;
    struct ggml_metal_buffer_id slots;
    struct ggml_metal_buffer_id dst;
};

//False if there is no kernel for the type
bool ggml_metal_amd_encode_picks(ggml_metal_library_t lib, ggml_metal_encoder_t enc, const struct ggml_metal_amd_picks * picks);

//For tests. on: 0 or 1 overrides the choice of kernels, -1 leaves it. rows and lanes: 0 keeps the usual ones
void ggml_metal_amd_force(int on, int rows, int lanes);

#ifdef __cplusplus
}
#endif
