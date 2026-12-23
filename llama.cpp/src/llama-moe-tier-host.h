#pragma once

//The processor's share of a tiered expert block, worked out by a small pool of threads

#include "ggml-tier.h"

#include <memory>

class llama_moe_tier_host {
public:
    //Threads watch spin_us microseconds for the next layer before they sleep
    explicit llama_moe_tier_host(int n_threads, int spin_us = 0);
    ~llama_moe_tier_host();

    //See ggml_tier_layer::misses. Never call it from two threads at once
    int misses(const ggml_tier_layer & layer, const float * x, const int32_t * ids, const float * weights,
            int n_used, int n_tokens, bool all, float * out);

    //One thread, for the tests to compare with
    static int misses_plain(const ggml_tier_layer & layer, const float * x, const int32_t * ids, const float * weights,
            int n_used, int n_tokens, bool all, float * out);

    //Very slow test aid: does not round the inputs to 8 bits, which would hide small faults of the card
    static int misses_exact(const ggml_tier_layer & layer, const float * x, const int32_t * ids, const float * weights,
            int n_used, int n_tokens, bool all, float * out);

private:
    struct impl;
    std::unique_ptr<impl> pimpl;
};
