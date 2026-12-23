#pragma once

//Interface of the tiered expert block, shared by the graph, the processor and the card
//Sources: x F32 [n_embd, n_tokens], ids I32 [n_used, n_tokens], weights F32 [1, n_used, n_tokens]. Output: F32 [n_embd, n_tokens]

#include "ggml.h"
#include "ggml-backend.h"

#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

#define GGML_TIER_OP "ggml_internal_moe_tier" //The expert matrices are not its sources, or the scheduler would copy them

#define GGML_TIER_MAX_TOKENS 4 //Longer batches take the ordinary graph
#define GGML_TIER_MAX_USED   16

//One matrix of all experts, never repacked: row r of expert e starts at data + e*nb_expert + r*nb_row
struct ggml_tier_mat {
    enum ggml_type type;
    int32_t n_in;
    int32_t n_out;
    const char * data;
    size_t nb_row;
    size_t nb_expert; //Twice n_out*nb_row when gate and up share one tensor
};

struct ggml_tier_layer {
    int32_t il;
    int32_t n_expert;
    int32_t n_embd;
    int32_t n_ff;

    struct ggml_tier_mat gate;
    struct ggml_tier_mat up;
    struct ggml_tier_mat down;

    int32_t * slot_of; //Card slot of each expert, -1 for none. Only changes between graphs

    //Overwrites out with the sum of the picks without a slot, or of all picks. Returns how many, -1 for a bad id
    int (*misses)(const struct ggml_tier_layer * layer, const float * x, const int32_t * ids, const float * weights,
                  int n_used, int n_tokens, bool all, float * out);

    void * host;
    void * card; //NULL without a card
};

//Looked up with ggml_backend_reg_get_proc_address()
#define GGML_TIER_CARD_PROC "ggml_backend_tier_card"

struct ggml_tier_card_i {
    //Sets card in each layer and fills n_slots, -1 for a layer that it cannot compute. NULL on failure
    void * (*init)(ggml_backend_dev_t dev, struct ggml_tier_layer ** layers, int n_layers, size_t size, int32_t * n_slots);
    void   (*free)(void * tier);

    //Queues a copy, only between graphs. The caller changes slot_of
    void   (*promote)(void * tier, const struct ggml_tier_layer * layer, int32_t expert, int32_t slot);

    //Does not wait, but the next graph on the card must see the copies done
    void   (*flush)(void * tier);

    //Sends the copies during the next graphs, at least one each. Keep the last waiting() experts of the queue out of slot_of
    void    (*flush_later)(void * tier);
    int32_t (*waiting)(void * tier);
};

typedef const struct ggml_tier_card_i * (*ggml_tier_card_proc_t)(void);

static inline void ggml_tier_op_set_layer(struct ggml_tensor * op, const struct ggml_tier_layer * layer) {
    memcpy(&op->op_params[GGML_INTERNAL_OP_PARAMS], &layer, sizeof(layer));
}

static inline const struct ggml_tier_layer * ggml_tier_op_layer(const struct ggml_tensor * op) {
    const struct ggml_tier_layer * layer;
    memcpy(&layer, &op->op_params[GGML_INTERNAL_OP_PARAMS], sizeof(layer));
    return layer;
}

#ifdef __cplusplus
}
#endif
