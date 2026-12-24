#pragma once

//Experts that stay in the model's file and are read into memory just before they are needed
//Nothing is ever written: the memory is the file's own pages, which macOS can let go of without saving them

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

struct ggml_moe_disk_tensor;

#ifdef GGML_DISK_PROFILE
extern int64_t ggml_moe_disk_counted; //Time of the current node that thread 0 already counted
#endif

//How many times a waiting thread looks before its core rests, 0 for never
int ggml_cpu_rest_rounds(void);

//The tensor these weights belong to, or NULL when they are not read from the file
struct ggml_moe_disk_tensor * ggml_moe_disk_find(const void * data);

//One thread says which experts the coming product needs: rows[i] is how many rows expert i gets
void ggml_moe_disk_want(struct ggml_moe_disk_tensor * tensor, const int64_t * rows, int64_t n_rows);

//The experts of that product in the order to work on them, with the ones that are still being read last. -1 after the last
int32_t ggml_moe_disk_turn(const struct ggml_moe_disk_tensor * tensor, int32_t i);

//Comes back once the expert is in memory, and helps to read until then.
void ggml_moe_disk_wait(struct ggml_moe_disk_tensor * tensor, int32_t expert, int ith, int nth);

//Where the expert is, once it is in memory
const char * ggml_moe_disk_data(const struct ggml_moe_disk_tensor * tensor, int32_t expert);

#ifdef __cplusplus
}
#endif
