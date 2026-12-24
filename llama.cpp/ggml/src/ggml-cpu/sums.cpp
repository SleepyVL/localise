#include "sums.h"

#if defined(__APPLE__) && defined(__aarch64__)

#include <cstdlib>
#include <cstring>

static uint32_t read_ways()
{
    static const char * names[] = { "split", "alone", "state", "exp", "pair" };
    const char * plain = getenv("GGML_CPU_PLAIN");
    uint32_t on = 0;
    for (int i = 0; i < 5; i++)
    {
        if (!plain || !strstr(plain, names[i]))
        {
            on |= 1u << i;
        }
    }
    return on;
}

bool ggml_sums_on(enum ggml_sums_way way)
{
    static const uint32_t on = read_ways();
    return on >> way & 1;
}

#endif
