#pragma once

//Quicker ways for the sums of a word on Apple chips. Each gives the same bits as the plain way
//GGML_CPU_PLAIN=split,alone,state,exp,pair turns the named ones off, for tests

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum ggml_sums_way
{
    GGML_SUMS_SPLIT, //Threads take less and less of a product, so that none waits long for a slow core
    GGML_SUMS_ALONE, //Small steps are done by one thread, without waiting for the others in between
    GGML_SUMS_STATE, //The recurrent state is changed where it is kept
    GGML_SUMS_EXP,   //Four exponentials at a time
    GGML_SUMS_PAIR,  //One row of weights with two rows of values
};

#if defined(__APPLE__) && defined(__aarch64__)
bool ggml_sums_on(enum ggml_sums_way way);
#else
static inline bool ggml_sums_on(enum ggml_sums_way way) { (void) way; return false; }
#endif

#ifdef __cplusplus
}
#endif
