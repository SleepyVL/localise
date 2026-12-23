#pragma once

//The card's side of the tiered expert block, see ggml-tier.h

#include "ggml-metal-device.h"
#include "ggml-tier.h"

#ifdef __cplusplus
extern "C" {
#endif

struct ggml_metal_fusion_info;

//What ggml_metal_graph_compute lends to a tiered graph
struct ggml_metal_tier_run {
    ggml_metal_device_t dev;
    struct ggml_metal_fusion_info * finfo;
    bool use_concurrency;
    int  debug_graph;

    //NSMutableArray of retained command buffers that ggml_metal_synchronize checks and releases
    void * cmd_bufs_ext;
    //The last id<MTLCommandBuffer> committed, set by the run
    void * cmd_buf_last;
    //Set by the run when a job does not end: nobody may wait for the card then
    bool stuck;
};

bool ggml_metal_tier_supports_op(ggml_metal_device_t dev, const struct ggml_tensor * op);

bool ggml_metal_tier_has_op(const struct ggml_cgraph * gf);

//Returns after the last block, with only the tail of the graph still on the card
enum ggml_status ggml_metal_tier_graph_compute(struct ggml_metal_tier_run * run, struct ggml_cgraph * gf);

const struct ggml_tier_card_i * ggml_metal_tier_card(void);

#ifdef __cplusplus
}
#endif
