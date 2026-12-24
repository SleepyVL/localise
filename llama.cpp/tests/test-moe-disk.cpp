//Tests the experts that are read from the file: the answers must be the same bits as with every expert in memory

#include "ggml.h"
#include "ggml-alloc.h"
#include "ggml-backend.h"
#include "ggml-cpp.h"
#include "ggml-cpu.h"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <random>
#include <string>
#include <vector>

#if defined(__APPLE__)

#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

static const int N_EMBD   = 256;
static const int N_FF     = 512;
static const int N_EXPERT = 64;
static const int N_USED   = 4;
static const int N_LAYER  = 6;

static int n_bad = 0;

static void check(bool ok, const char * what)
{
    if (!ok)
    {
        printf("FAILED: %s\n", what);
        n_bad++;
    }
}

struct weights
{
    ggml_context_ptr        ctx;
    ggml_backend_buffer_ptr buffer;
    std::vector<ggml_tensor *> up, gate, down;

    weights(ggml_type type)
    {
        ctx.reset(ggml_init({ ggml_tensor_overhead()*N_LAYER*3, nullptr, true }));
        for (int il = 0; il < N_LAYER; il++)
        {
            up.push_back  (ggml_new_tensor_3d(ctx.get(), type, N_EMBD, N_FF, N_EXPERT));
            gate.push_back(ggml_new_tensor_3d(ctx.get(), type, N_EMBD, N_FF, N_EXPERT));
            down.push_back(ggml_new_tensor_3d(ctx.get(), type, N_FF, N_EMBD, N_EXPERT));
        }
    }
};

//Two layers of what an expert model does for one step, with the experts picked by the test
static std::vector<float> run(ggml_backend_t backend, const weights & w, int il, const std::vector<float> & input, const std::vector<int32_t> & picks, int n_tokens)
{
    ggml_context_ptr ctx(ggml_init({ ggml_tensor_overhead()*32 + ggml_graph_overhead(), nullptr, true }));
    ggml_tensor * x   = ggml_new_tensor_3d(ctx.get(), GGML_TYPE_F32, N_EMBD, 1, n_tokens);
    ggml_tensor * ids = ggml_new_tensor_2d(ctx.get(), GGML_TYPE_I32, N_USED, n_tokens);
    ggml_tensor * cur = x;
    for (int k = 0; k < 2; k++)
    {
        const int layer = (il + k) % N_LAYER;
        ggml_tensor * up   = ggml_mul_mat_id(ctx.get(), w.up[layer], cur, ids);
        ggml_tensor * gate = ggml_silu(ctx.get(), ggml_mul_mat_id(ctx.get(), w.gate[layer], cur, ids));
        ggml_tensor * down = ggml_mul_mat_id(ctx.get(), w.down[layer], ggml_mul(ctx.get(), up, gate), ids);
        cur = ggml_view_3d(ctx.get(), down, N_EMBD, 1, n_tokens, down->nb[2], down->nb[2], 0);
        cur = ggml_cont(ctx.get(), cur);
    }
    ggml_cgraph * graph = ggml_new_graph(ctx.get());
    ggml_build_forward_expand(graph, cur);
    ggml_backend_buffer_ptr buffer(ggml_backend_alloc_ctx_tensors(ctx.get(), backend));
    ggml_backend_tensor_set(x,   input.data(), 0, ggml_nbytes(x));
    ggml_backend_tensor_set(ids, picks.data(), 0, ggml_nbytes(ids));
    ggml_backend_graph_compute(backend, graph);
    std::vector<float> out(N_EMBD*n_tokens);
    ggml_backend_tensor_get(cur, out.data(), 0, ggml_nbytes(cur));
    return out;
}

static void test(ggml_type type, size_t skew)
{
    std::mt19937 random(7);
    std::normal_distribution<float> normal;

    weights memory(type);
    weights disk(type);
    ggml_backend_ptr backend(ggml_backend_cpu_init());
    memory.buffer.reset(ggml_backend_alloc_ctx_tensors(memory.ctx.get(), backend.get()));

    char path[] = "/tmp/test-moe-disk-XXXXXX";
    const int made = mkstemp(path);
    std::vector<size_t> offsets;
    size_t size = skew;
    check(ftruncate(made, size) == 0, "making the file");
    for (ggml_tensor * t = ggml_get_first_tensor(memory.ctx.get()); t; t = ggml_get_next_tensor(memory.ctx.get(), t))
    {
        std::vector<float> numbers(ggml_nelements(t));
        for (float & n : numbers)
        {
            n = normal(random);
        }
        std::vector<char> data(ggml_nbytes(t));
        ggml_quantize_chunk(type, numbers.data(), data.data(), 0, t->ne[1]*t->ne[2], t->ne[0], nullptr);
        ggml_backend_tensor_set(t, data.data(), 0, data.size());
        offsets.push_back(size);
        check(pwrite(made, data.data(), data.size(), size) == (ssize_t) data.size(), "writing the file");
        size += data.size();
    }
    close(made);
    chmod(path, 0400);

    struct stat before, after;
    const int file = open(path, O_RDONLY);
    fstat(file, &before);
    char * map = (char *) mmap(nullptr, size, PROT_READ, MAP_SHARED, file, 0);

    const size_t expert = memory.up[0]->nb[2]*2 + memory.down[0]->nb[2];
    const size_t budget = expert*N_EXPERT; //A sixth of them all
    ggml_moe_disk_t experts = ggml_moe_disk_new(budget);
    ggml_backend_buffer_ptr buffer(ggml_backend_cpu_buffer_from_ptr(map, size));
    int i = 0;
    for (ggml_tensor * t = ggml_get_first_tensor(disk.ctx.get()); t; t = ggml_get_next_tensor(disk.ctx.get(), t), i++)
    {
        t->buffer = buffer.get();
        t->data   = map + offsets[i];
        check(ggml_moe_disk_add(experts, i/3, t, path, offsets[i]), "adding a tensor");
    }

    const char * most = getenv("TEST_THREADS"); //To leave a Mac in use alone
    const int n_threads = most ? atoi(most) : 7;

    const int n_steps = most ? 100 : 400;

    int n_wrong = 0;
    for (int step = 0; step < n_steps; step++)
    {
        const int n_tokens = step % 20 == 0 ? 96 : 1 + (int) (random() % 5);
        ggml_backend_cpu_set_n_threads(backend.get(), 1 + step % n_threads);
        std::vector<float> input(N_EMBD*n_tokens);
        for (float & n : input)
        {
            n = normal(random);
        }
        std::vector<int32_t> picks;
        for (int t = 0; t < n_tokens; t++)
        {
            const int first = random() % N_EXPERT;
            for (int k = 0; k < N_USED; k++)
            {
                picks.push_back((first + k*k*3) % N_EXPERT);
            }
        }
        const int il = random() % N_LAYER;
        const std::vector<float> want = run(backend.get(), memory, il, input, picks, n_tokens);
        std::vector<int32_t> guesses(picks.begin(), picks.begin() + 2); //Two right and the others mostly wrong
        while (guesses.size() < 16)
        {
            guesses.push_back(random() % N_EXPERT);
        }
        ggml_moe_disk_guess(disk.down[step % 3 == 0 ? random() % N_LAYER : il]->data, guesses.data(), guesses.size());
        for (int32_t & g : guesses)
        {
            g = random() % N_EXPERT;
        }
        ggml_moe_disk_guess_next(disk.down[(il + 1 + step % 2) % N_LAYER]->data, guesses.data(), 4);
        const std::vector<float> got  = run(backend.get(), disk,   il, input, picks, n_tokens);
        n_wrong += memcmp(want.data(), got.data(), want.size()*sizeof(float)) != 0;
    }
    check(n_wrong == 0, "the same bits as in memory");

    ggml_moe_disk_stats stats;
    ggml_moe_disk_get_stats(experts, &stats);
    check(stats.missed > 0 && stats.missed < stats.picked, "some experts read and some kept");
    check(stats.held <= budget + expert*N_EXPERT, "no more kept than asked for");
    printf("%s, %zu bytes in: %llu of %llu experts read, %.0f MB\n", ggml_type_name(type), skew,
        (unsigned long long) stats.missed, (unsigned long long) stats.picked, stats.bytes/1e6);

    ggml_moe_disk_free(experts);
    fstat(file, &after);
    check(before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec && before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec, "the file was not written to");
    munmap(map, size);
    close(file);
    unlink(path);
}

int main()
{
    //Through the file cache, and past it with threads that only read
    for (const char * readers : { "0", "1", "5" })
    {
        setenv("LLAMA_MOE_DISK_READERS", readers, 1);
        setenv("LLAMA_MOE_DISK_COMPUTE_READS", readers[0] == '5' ? "1" : "0", 1);
        printf("%s readers\n", readers);
        test(GGML_TYPE_Q4_K, 0);
        test(GGML_TYPE_Q5_K, 4096 + 32);
        if (!getenv("TEST_THREADS"))
        {
            test(GGML_TYPE_F32, 16384*3 + 64);
        }
    }
    printf(n_bad ? "%d checks failed\n" : "every check passed\n", n_bad);
    return n_bad ? 1 : 0;
}

#else

int main()
{
    return 0;
}

#endif
