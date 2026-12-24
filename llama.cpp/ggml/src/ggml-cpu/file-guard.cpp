#include "file-guard.h"

#include "ggml-impl.h"

#include <atomic>
#include <cstdint>

#if defined(__APPLE__)

#include <csignal>
#include <mutex>
#include <sys/mman.h>
#include <unistd.h>

static const int N_PLACES = 256;

struct place
{
    std::atomic<uintptr_t> start{0};
    std::atomic<uintptr_t> end{0};
    std::atomic<bool>      broken{false};
};

static place             places[N_PLACES];
static std::atomic<int>  n_broken{0};
static std::atomic<bool> told{false};
static struct sigaction  before;
static uintptr_t         page = 0;

//Runs in the middle of whatever the thread was doing, so only what is allowed there
static void unreadable(int signal, siginfo_t * info, void * context)
{
    const uintptr_t at = (uintptr_t) info->si_addr;
    for (place & p : places)
    {
        if (at < p.start.load() || at >= p.end.load())
        {
            continue;
        }
        if (!p.broken.exchange(true))
        {
            n_broken++;
        }
        if (mmap((void *) (at & ~(page - 1)), page, PROT_READ, MAP_FIXED | MAP_PRIVATE | MAP_ANON, -1, 0) != MAP_FAILED)
        {
            return;
        }
    }
    //Not ours
    if (before.sa_flags & SA_SIGINFO)
    {
        before.sa_sigaction(signal, info, context);
    }
    else if (before.sa_handler != SIG_DFL && before.sa_handler != SIG_IGN)
    {
        before.sa_handler(signal);
    }
    else
    {
        sigaction(signal, &before, nullptr); //It happens again on the way back and ends the program as usual
    }
}

void ggml_file_guard_add(const void * data, size_t size)
{
    static std::once_flag once;
    std::call_once(once, []
    {
        page = (uintptr_t) sysconf(_SC_PAGESIZE);
        struct sigaction action = {};
        action.sa_sigaction = unreadable;
        action.sa_flags     = SA_SIGINFO;
        sigemptyset(&action.sa_mask);
        sigaction(SIGBUS, &action, &before);
    });
    static std::mutex lock;
    std::lock_guard<std::mutex> hold(lock);
    for (place & p : places)
    {
        if (p.end.load() == 0)
        {
            p.start = (uintptr_t) data;
            p.end   = (uintptr_t) data + size;
            return;
        }
    }
}

void ggml_file_guard_remove(const void * data)
{
    for (place & p : places)
    {
        if (p.end.load() != 0 && p.start.load() == (uintptr_t) data)
        {
            p.end   = 0;
            p.start = 0;
            if (p.broken.exchange(false) && --n_broken == 0)
            {
                told = false;
            }
            return;
        }
    }
}

bool ggml_file_guard_broken(void)
{
    if (n_broken.load() == 0)
    {
        return false;
    }
    if (!told.exchange(true))
    {
        GGML_LOG_ERROR("moe disk: the model's file can no longer be read, load the model again\n");
    }
    return true;
}

#else

void ggml_file_guard_add(const void *, size_t) {}
void ggml_file_guard_remove(const void *) {}
bool ggml_file_guard_broken(void) { return false; }

#endif
