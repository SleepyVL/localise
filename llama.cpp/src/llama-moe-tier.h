#pragma once

//Tiered expert blocks: the card computes the experts it holds while the processor does the others

#include "ggml-backend.h"

#include <memory>
#include <vector>

struct llama_model;
struct llm_graph_context;

struct llama_moe_tier_block {
    int                 il;
    const ggml_tensor * gate;
    const ggml_tensor * up;
    const ggml_tensor * gate_up; //Both in one, or nullptr
    const ggml_tensor * down;
    const char *        unsuited; //Why the op cannot compute it, nullptr if it can
};

class llama_moe_tier {
public:
    //Made on first use and shared by the model's contexts
    static std::shared_ptr<llama_moe_tier> get(const llama_model & model, const std::vector<ggml_backend_t> & backends, size_t size, int n_threads);

    ~llama_moe_tier();

    //Returns nullptr if this batch or layer takes the ordinary graph
    ggml_tensor * build(const llm_graph_context & g, const llama_moe_tier_block & block, ggml_tensor * cur, ggml_tensor * selected_experts,
            ggml_tensor * weights) const;

    //Only valid once the first graphs were built, nullptr if a block suits the op
    const char * unsuited() const;

    //Call after each graph, as experts must not move while one is being computed
    void between_graphs();

private:
    llama_moe_tier();

    struct impl;
    std::unique_ptr<impl> pimpl;
};

using llama_moe_tier_ptr = std::shared_ptr<llama_moe_tier>;
