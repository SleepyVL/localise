#pragma once

//Decides which experts get a slot in card memory, knows nothing of cards or models

#include <cstdint>
#include <memory>
#include <string>
#include <vector>

struct llama_moe_tier_move {
    int32_t layer;  //Index into n_slots, not the block number
    int32_t expert;
    int32_t slot;
    int32_t evicted; //-1 if the slot was empty
};

struct llama_moe_tier_rule {
    int32_t misses       = 8; //Before an expert is promoted, as a copy costs about four misses
    int32_t misses_first = 0; //The same while its layer has empty slots, 0 for no difference
    //Above 0: how many more fading uses a newcomer needs than the expert it evicts
    float   lead         = 0.0f;
    float   half_life    = 8.0f; //Graphs until a use counts half
};

class llama_moe_tier_policy {
public:
    llama_moe_tier_policy(const std::vector<int32_t> & n_slots, int32_t n_expert, int32_t misses_to_promote);
    llama_moe_tier_policy(const std::vector<int32_t> & n_slots, int32_t n_expert, const llama_moe_tier_rule & rule);
    ~llama_moe_tier_policy();

    //Called from inside a graph, so it must be quick
    void seen(int32_t layer, const int32_t * ids, int32_t n_ids);

    //Ends a graph and returns the promotions to make, most missed first. They count as done
    std::vector<llama_moe_tier_move> plan(int32_t max_moves);

    //For a new process to start with the same experts, key names the model
    bool save(const std::string & path, uint64_t key) const;

    //Changes nothing and returns false if the file is missing, damaged or of another model
    bool load(const std::string & path, uint64_t key);

private:
    struct impl;
    std::unique_ptr<impl> pimpl;
};
