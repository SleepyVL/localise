#pragma once

//Quicker ways for the sums of a word on Apple chips. Each gives the same bits as the plain way
//GGML_CPU_PLAIN=split,alone,state,mix,pair,turn turns the named ones off, for tests

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum ggml_sums_way
{
    GGML_SUMS_SPLIT, //Threads take less and less of a product, so that none waits long for a slow core
    GGML_SUMS_ALONE, //Small steps are done by one thread, without waiting for the others in between
    GGML_SUMS_STATE, //The recurrent state is changed where it is kept
    GGML_SUMS_MIX,   //The streams of hyper-connections are mixed a row at a time
    GGML_SUMS_PAIR,  //One row of weights with two or three rows of values
    GGML_SUMS_TURN,  //A few long rows are turned into many short ones without working out each place
};

#if defined(__APPLE__) && defined(__aarch64__)
bool ggml_sums_on(enum ggml_sums_way way);
#else
static inline bool ggml_sums_on(enum ggml_sums_way way) { (void) way; return false; }
#endif

//These two are only there, and only called, where the ways can be on
#if defined(__APPLE__) && defined(__aarch64__)
#define GGML_SUMS 1
#else
#define GGML_SUMS 0
#endif

//One row of weights times 1 to 3 rows of values, the same bits as ggml_vec_dot_q8_0_q8_0
void ggml_sums_q8_0(int64_t n, const void * weights, const void * values, size_t values_size, int n_values, float * out, size_t out_step);

//One token more on a row of the recurrent state, and what the row then says of q (unless it is null). n is a multiple of 16.
//The same bits as ggml_vec_scale_f32, ggml_vec_dot_f32 and ggml_vec_mad_f32
float ggml_sums_state(int64_t n, float * row, const float * k, const float * q, float v, float gate, float beta);

#ifdef __cplusplus
}
#endif
