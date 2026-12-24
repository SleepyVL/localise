#pragma once

//Weights used straight from the model's file are gone when its drive is pulled out or the file is cut short,
//and macOS then stops the program at the next one it needs. Here the sums go on with zeros instead,
//and the graph they were part of fails, as does every one after it, so nothing is ever answered from them

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

void ggml_file_guard_add   (const void * data, size_t size);
void ggml_file_guard_remove(const void * data);

//Whether a part of any guarded file could not be read
bool ggml_file_guard_broken(void);

#ifdef __cplusplus
}
#endif
