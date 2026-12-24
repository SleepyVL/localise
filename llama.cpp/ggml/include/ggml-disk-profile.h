#pragma once

//Where the time of each word goes when experts are read from the file. Only built with -DGGML_DISK_PROFILE=ON

#include "ggml.h"

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum ggml_disk_profile_part
{
    GGML_DISK_PROFILE_WAIT,    //For experts to be read
    GGML_DISK_PROFILE_ASK,     //Working out what to read, and choosing what to let go of
    GGML_DISK_PROFILE_PRODUCT, //The expert products themselves
    GGML_DISK_PROFILE_OTHER,   //Everything else on the processor
    GGML_DISK_PROFILE_SPLIT,   //Waiting for another device and copying between them
    GGML_DISK_PROFILE_COMMIT,  //Handing work to another device
    GGML_DISK_PROFILE_BUILD,   //Making or reusing the graph and filling its inputs
    GGML_DISK_PROFILE_OUTSIDE, //Between two graphs: sampling, the server
    GGML_DISK_PROFILE_BUSY,    //Not part of the sum: how long the graphics chip was working
    GGML_DISK_PROFILE_READING, //Not part of the sum: how long at least one read was under way
    GGML_DISK_PROFILE_DROPPING, //Not part of the sum: letting go of experts, on the helper
    GGML_DISK_PROFILE_ASKING,  //Not part of the sum: starting reads, on the helper
    GGML_DISK_PROFILE_PARTS,
};

GGML_API void ggml_disk_profile_add(enum ggml_disk_profile_part part, int64_t us);
GGML_API void ggml_disk_profile_count(int64_t picked, int64_t missed, int64_t guessed, int64_t right, int64_t bytes);

//Thread 0 calls this after each node, with what of it was already counted as something else
GGML_API void ggml_disk_profile_node(const struct ggml_tensor * node, bool expert, int64_t us, int64_t us_counted);

//Every graph of the model (0), of the draft block (1) and of prompt reading (2) is counted apart
GGML_API void ggml_disk_profile_begin(int kind);
GGML_API void ggml_disk_profile_built(void);
GGML_API void ggml_disk_profile_end(int64_t n_tokens);

//Prints everything since the last time and starts again
GGML_API void ggml_disk_profile_print(int64_t n_written);

#ifdef __cplusplus
}
#endif
