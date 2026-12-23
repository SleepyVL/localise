//Kernels of the tiered expert block, see ggml-metal-tier.m. Whole groups run, so each drops the threads it does not need
#include "common.h"

//The input, the picks and their weights, one behind the other
kernel void kernel_tier_send(
        constant uint * args [[buffer(0)]],
        device const uint * x [[buffer(1)]],
        device const uint * ids [[buffer(2)]],
        device const uint * weights [[buffer(3)]],
        device uint * dst [[buffer(4)]],
        uint i [[thread_position_in_grid]])
{
    const uint n_x = args[0];
    const uint n_ids = args[1];
    if (i < n_x)
    {
        dst[i] = x[i];
    }
    else if (i < n_x + n_ids)
    {
        dst[i] = ids[i - n_x];
        dst[i + n_ids] = weights[i - n_x];
    }
}

//The processor's sum on top of the hits' sum, or alone when there were no hits
kernel void kernel_tier_add(
        constant uint * args [[buffer(0)]], //Words, then whether there were hits
        device const float * sum [[buffer(1)]],
        device float * dst [[buffer(2)]],
        uint i [[thread_position_in_grid]])
{
    if (i < args[0])
    {
        dst[i] = args[1] ? dst[i] + sum[i] : sum[i];
    }
}

kernel void kernel_tier_slots(
        constant uint * args [[buffer(0)]],
        constant int * slot_of [[buffer(1)]],
        device const int * ids [[buffer(2)]],
        device int * slots [[buffer(3)]],
        uint i [[thread_position_in_grid]])
{
    if (i < args[0])
    {
        const int id = ids[i];
        slots[i] = id >= 0 && id < (int) args[1] ? slot_of[id] : -1;
    }
}

//Plain and slow, with a row for each thread. Same meaning as ggml_metal_amd_encode_picks
kernel void kernel_tier_picks_f32(
        constant uint * args [[buffer(0)]], //n_in, n_out, picks, picks for each input
        device const float * w [[buffer(1)]],
        device const float * x [[buffer(2)]],
        device const int * slots [[buffer(3)]],
        device float * dst [[buffer(4)]],
        uint i [[thread_position_in_grid]])
{
    const uint n_in = args[0];
    const uint n_out = args[1];
    if (i >= n_out*args[2])
    {
        return;
    }
    const uint pick = i/n_out;
    const uint row = i%n_out;
    const int slot = slots[pick];
    float sum = 0.0f;
    if (slot >= 0)
    {
        device const float * a = w + ((ulong) slot*n_out + row)*n_in;
        device const float * b = x + (pick/args[3])*n_in;
        for (uint c = 0; c < n_in; c++)
        {
            sum += a[c]*b[c];
        }
    }
    dst[i] = sum;
}

//The gate of a pick starts at pick*stride, its up at first_up + pick*stride
kernel void kernel_tier_swiglu(
        constant uint * args [[buffer(0)]], //n_ff, picks, stride, first_up
        device const float * src [[buffer(1)]],
        device float * dst [[buffer(2)]],
        uint i [[thread_position_in_grid]])
{
    const uint n_ff = args[0];
    if (i < n_ff*args[1])
    {
        const uint at = i/n_ff*args[2] + i%n_ff;
        const float g = src[at];
        dst[i] = g/(1.0f + exp(-g))*src[args[3] + at];
    }
}

kernel void kernel_tier_sum(
        constant uint * args [[buffer(0)]], //n_embd, tokens, picks of a token
        device const float * src [[buffer(1)]],
        device const float * weights [[buffer(2)]],
        device float * dst [[buffer(3)]],
        uint i [[thread_position_in_grid]])
{
    const uint n_embd = args[0];
    const uint n_used = args[2];
    if (i < n_embd*args[1])
    {
        const uint first = i/n_embd*n_used;
        const uint row = i%n_embd;
        float sum = 0.0f;
        for (uint k = 0; k < n_used; k++)
        {
            sum += weights[first + k]*src[(first + k)*n_embd + row];
        }
        dst[i] = sum;
    }
}
