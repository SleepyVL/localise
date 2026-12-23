#include "moe-disk.h"

#include "ggml-cpu.h"
#include "ggml-impl.h"

#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <list>
#include <memory>
#include <mutex>
#include <thread>
#include <unordered_map>
#include <vector>

#if defined(__APPLE__)

#include <fcntl.h>
#include <mach/mach.h>
#include <sys/mman.h>
#include <sys/sysctl.h>
#include <unistd.h>

#include <cerrno>
#include <cstdlib>
#include <cstring>

static const int     N_READERS     = 8;    //An SSD is faster when asked for several things at once
static const int64_t MANY_ROWS     = 32;   //From here on a batch is prompt reading, which uses nearly every expert once
static const int64_t LOOK_EVERY_US = 250000;
static const int64_t CALM_US       = 20000000;
static const int64_t REPORT_US     = 10000000;

struct disk_layer;

struct ggml_moe_disk_tensor
{
    disk_layer * layer;
    int          index; //Which of the layer's tensors this is
    char       * data;
    size_t       size;  //Of one expert
    int          file;
    size_t       offset;
};

enum piece_state : uint8_t
{
    PIECE_LOOK, //Should be in memory, so only look whether macOS has taken it back
    PIECE_READ,
    PIECE_BUSY,
    PIECE_READY,
};

struct disk_piece
{
    const ggml_moe_disk_tensor * tensor;
    int32_t expert;
};

struct disk_layer
{
    ggml_moe_disk * disk;
    std::vector<std::unique_ptr<ggml_moe_disk_tensor>> tensors;
    size_t   size  = 0; //Of one expert in all of the layer's tensors
    uint32_t ready = 0; //Tensors whose experts were already asked for along with another tensor's

    std::vector<std::atomic<uint8_t>> state; //Of each piece, by tensor and then expert
    std::vector<int32_t>              turn;  //The experts of this product, the ones in memory first

    std::vector<int> held;
    std::vector<std::list<std::pair<disk_layer *, int32_t>>::iterator> place;
};

struct ggml_moe_disk
{
    size_t asked  = 0; //Bytes of experts to keep, as asked for
    size_t budget = 0; //The same, less what was given up because the Mac ran short of memory
    size_t least  = 0;
    size_t total  = 0;

    std::vector<std::unique_ptr<disk_layer>> layers;
    std::list<std::pair<disk_layer *, int32_t>> order; //Next to go is last

    std::vector<disk_piece> pieces; //To read, in the order they are used
    std::atomic<size_t>     next{0};

    std::vector<std::thread> readers;
    std::mutex               lock;
    std::condition_variable  work;
    uint64_t                 round   = 0;
    int                      reading = 0; //Readers that are still on this round
    bool                     stop    = false;

    int64_t  looked   = 0;
    int64_t  reported = 0;
    int64_t  short_at = 0;
    uint64_t swapouts = 0;

    std::atomic<bool> failed{false};
    std::atomic<uint64_t> n_read{0}, n_bytes{0}, n_lost{0};
    std::atomic<uint64_t> us_waited{0};
    uint64_t n_picked = 0, n_missed = 0;
};

static std::mutex                                                       registry_lock;
static std::unordered_map<const void *, ggml_moe_disk_tensor *>         registry;
static std::atomic<int>                                                 n_registered{0};

static size_t page_size(void)
{
    static const size_t size = (size_t) sysconf(_SC_PAGESIZE);
    return size;
}

ggml_moe_disk_tensor * ggml_moe_disk_find(const void * data)
{
    if (n_registered.load(std::memory_order_relaxed) == 0)
    {
        return nullptr;
    }
    std::lock_guard<std::mutex> hold(registry_lock);
    const auto it = registry.find(data);
    return it == registry.end() ? nullptr : it->second;
}

static uint64_t count_swapouts(void)
{
    vm_statistics64_data_t info;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    return host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t) &info, &count) == KERN_SUCCESS ? info.swapouts : 0;
}

//1 is normal, 2 is short, 4 is very short
static int memory_pressure(void)
{
    int level = 1;
    size_t size = sizeof(level);
    return sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nullptr, 0) == 0 ? level : 1;
}

//Memory that macOS has to save elsewhere is what wears an SSD, so the experts make room before it comes to that
static void watch_memory(ggml_moe_disk * disk)
{
    const int64_t now = ggml_time_us();
    if (now - disk->looked < LOOK_EVERY_US)
    {
        return;
    }
    disk->looked = now;

    const uint64_t swapouts = count_swapouts();
    const bool swapping = swapouts > disk->swapouts;
    disk->swapouts = swapouts;

    if (swapping || memory_pressure() > 1)
    {
        disk->short_at = now;
        const size_t less = std::max(disk->least, disk->budget - disk->budget/16);
        if (less < disk->budget)
        {
            disk->budget = less;
            GGML_LOG_WARN("moe disk: the Mac is short of memory, keeping %zu MiB of experts\n", disk->budget/1024/1024);
        }
    }
    else if (disk->budget < disk->asked && now - disk->short_at > CALM_US)
    {
        disk->short_at = now;
        disk->budget = std::min(disk->asked, disk->budget + disk->asked/16);
        GGML_LOG_INFO("moe disk: keeping %zu MiB of experts\n", disk->budget/1024/1024);
    }
}

//The pages an expert shares with its neighbours are left alone
static void drop(const disk_layer * layer, int32_t expert)
{
    const size_t page = page_size();
    for (const auto & t : layer->tensors)
    {
        const uintptr_t start = (uintptr_t) t->data + t->size*expert;
        const uintptr_t first = (start + page - 1) & ~(page - 1);
        const uintptr_t last  = (start + t->size)  & ~(page - 1);
        if (last > first)
        {
            msync((void *) first, last - first, MS_SYNC | MS_INVALIDATE);
        }
    }
}

static void make_room(ggml_moe_disk * disk, const disk_layer * busy, const int64_t * rows)
{
    auto it = disk->order.end();
    while (disk->total > disk->budget && it != disk->order.begin())
    {
        --it;
        disk_layer * layer = it->first;
        const int32_t expert = it->second;
        if (layer == busy && rows[expert] > 0)
        {
            continue;
        }
        drop(layer, expert);
        layer->held[expert] = 0;
        disk->total -= layer->size;
        it = disk->order.erase(it);
    }
}

static bool in_memory(uintptr_t address)
{
    char state = 0;
    return mincore((const void *) (address & ~(page_size() - 1)), 1, &state) != 0 || (state & MINCORE_INCORE);
}

static bool read_pages(ggml_moe_disk * disk, const ggml_moe_disk_tensor * t, size_t offset, size_t size)
{
    struct pages
    {
        char * data = nullptr;
        size_t size = 0;
        ~pages() { free(data); }
    };
    static thread_local pages scratch;

    const size_t page = page_size();
    const size_t first = offset & ~(page - 1);
    const size_t last  = (offset + size + page - 1) & ~(page - 1);
    if (scratch.size < last - first)
    {
        free(scratch.data);
        scratch.size = last - first;
        if (posix_memalign((void **) &scratch.data, page, scratch.size) != 0)
        {
            scratch.data = nullptr;
            scratch.size = 0;
            return false;
        }
    }
    //What is read stays in memory as the file's own pages, which is where the weights are used from
    for (size_t at = first; at < last; )
    {
        const ssize_t got = pread(t->file, scratch.data, last - at, (off_t) at);
        if (got < 0 && errno == EINTR)
        {
            continue;
        }
        if (got <= 0)
        {
            return got == 0; //The end of the file
        }
        at += (size_t) got;
        disk->n_bytes.fetch_add((uint64_t) got, std::memory_order_relaxed);
    }
    disk->n_read.fetch_add(1, std::memory_order_relaxed);
    return true;
}

static void fetch(ggml_moe_disk * disk, const ggml_moe_disk_tensor * t, int32_t expert, bool look)
{
    const uintptr_t start  = (uintptr_t) t->data + t->size*expert;
    const size_t    offset = t->offset + t->size*expert;
    bool ok = true;
    if (!look || !in_memory(start + t->size/2))
    {
        if (look)
        {
            disk->n_lost.fetch_add(1, std::memory_order_relaxed);
        }
        ok = read_pages(disk, t, offset, t->size);
    }
    else
    {
        if (!in_memory(start))
        {
            ok = read_pages(disk, t, offset, std::min(page_size(), t->size));
        }
        if (ok && !in_memory(start + t->size - 1))
        {
            ok = read_pages(disk, t, offset + t->size - 1, 1);
        }
    }
    //The weights are still found through the mapping, only more slowly
    if (!ok && !disk->failed.exchange(true))
    {
        GGML_LOG_WARN("moe disk: could not read the model's file ahead: %s\n", strerror(errno));
    }
}

//Does the piece unless another thread has it
static bool take(const ggml_moe_disk_tensor * t, int32_t expert)
{
    disk_layer * layer = t->layer;
    std::atomic<uint8_t> & state = layer->state[t->index*layer->held.size() + expert];
    uint8_t now = state.load(std::memory_order_acquire);
    if (now >= PIECE_BUSY || !state.compare_exchange_strong(now, PIECE_BUSY, std::memory_order_acq_rel))
    {
        return false;
    }
    fetch(layer->disk, t, expert, now == PIECE_LOOK);
    state.store(PIECE_READY, std::memory_order_release);
    return true;
}

static bool read_next(ggml_moe_disk * disk)
{
    const size_t i = disk->next.fetch_add(1, std::memory_order_relaxed);
    if (i >= disk->pieces.size())
    {
        return false;
    }
    take(disk->pieces[i].tensor, disk->pieces[i].expert);
    return true;
}

static void reader(ggml_moe_disk * disk)
{
    uint64_t done = 0;
    std::unique_lock<std::mutex> hold(disk->lock);
    while (true)
    {
        disk->work.wait(hold, [&] { return disk->stop || disk->round != done; });
        if (disk->stop)
        {
            return;
        }
        done = disk->round;
        disk->reading++;
        hold.unlock();
        while (read_next(disk)) {}
        hold.lock();
        disk->reading--;
    }
}

//Comes back holding the lock, with every reader idle. A product that was given up half way leaves its reads behind
static std::unique_lock<std::mutex> finish_reading(ggml_moe_disk * disk)
{
    while (read_next(disk)) {}
    std::unique_lock<std::mutex> hold(disk->lock);
    while (disk->reading > 0)
    {
        hold.unlock();
        std::this_thread::yield();
        hold.lock();
    }
    disk->pieces.clear();
    return hold;
}

void ggml_moe_disk_want(ggml_moe_disk_tensor * tensor, const int64_t * rows, int64_t n_rows)
{
    disk_layer    * layer = tensor->layer;
    ggml_moe_disk * disk  = layer->disk;

    const uint32_t bit = 1u << tensor->index;
    if (layer->ready & bit)
    {
        layer->ready &= ~bit;
        return;
    }
    layer->ready = ((1u << layer->tensors.size()) - 1) & ~bit;

    watch_memory(disk);
    const std::unique_lock<std::mutex> hold = finish_reading(disk);

    const int32_t n_expert = (int32_t) layer->held.size();
    const bool    prompt   = n_rows >= MANY_ROWS;

    int64_t picks = 0;
    for (int32_t i = 0; i < n_expert; i++)
    {
        picks += rows[i];
    }

    layer->turn.clear();
    std::vector<int32_t> missing;
    for (int32_t i = 0; i < n_expert; i++)
    {
        if (rows[i] == 0)
        {
            continue;
        }
        const bool held = layer->held[i];
        disk->n_picked++;
        //A long prompt must not push out the experts that are used all the time
        const bool busy = !prompt || rows[i]*n_expert >= 2*picks;
        if (!held)
        {
            disk->n_missed++;
            disk->total += layer->size;
            layer->held[i]  = 1;
            layer->place[i] = disk->order.insert(busy ? disk->order.begin() : disk->order.end(), { layer, i });
        }
        else if (busy)
        {
            disk->order.splice(disk->order.begin(), disk->order, layer->place[i]);
        }
        (held ? layer->turn : missing).push_back(i);
        for (const auto & t : layer->tensors)
        {
            layer->state[t->index*n_expert + i].store(held ? PIECE_LOOK : PIECE_READ, std::memory_order_relaxed);
        }
    }
    make_room(disk, layer, rows);

    if (!missing.empty())
    {
        layer->turn.insert(layer->turn.end(), missing.begin(), missing.end());
        const size_t n = layer->tensors.size();
        for (size_t k = 0; k < n; k++)
        {
            for (const int32_t i : missing)
            {
                disk->pieces.push_back({ layer->tensors[(tensor->index + k) % n].get(), i });
            }
        }
        disk->next.store(0, std::memory_order_relaxed);
        disk->round++;
        disk->work.notify_all();
    }

    const int64_t now = ggml_time_us();
    if (now - disk->reported > REPORT_US)
    {
        disk->reported = now;
        GGML_LOG_INFO("moe disk: %llu of %llu experts read, %llu pieces read again, %.1f GB, waited %.1f s, keeping %zu of %zu MiB\n",
            (unsigned long long) disk->n_missed, (unsigned long long) disk->n_picked, (unsigned long long) disk->n_lost.load(),
            disk->n_bytes.load()/1e9, disk->us_waited.load()/1e6, disk->total/1024/1024, disk->budget/1024/1024);
    }
}

int32_t ggml_moe_disk_turn(const ggml_moe_disk_tensor * tensor, int32_t i)
{
    const disk_layer * layer = tensor->layer;
    return i < (int32_t) layer->turn.size() ? layer->turn[i] : -1;
}

void ggml_moe_disk_wait(ggml_moe_disk_tensor * tensor, int32_t expert, bool first)
{
    disk_layer * layer = tensor->layer;
    const std::atomic<uint8_t> & state = layer->state[tensor->index*layer->held.size() + expert];
    if (state.load(std::memory_order_acquire) == PIECE_READY || take(tensor, expert))
    {
        return;
    }
    const int64_t from = ggml_time_us();
    while (state.load(std::memory_order_acquire) != PIECE_READY)
    {
        if (!read_next(layer->disk))
        {
            std::this_thread::yield();
        }
    }
    if (first)
    {
        layer->disk->us_waited.fetch_add(ggml_time_us() - from, std::memory_order_relaxed);
    }
}

ggml_moe_disk_t ggml_moe_disk_new(size_t budget)
{
    ggml_moe_disk * disk = new ggml_moe_disk;
    disk->asked    = budget;
    disk->budget   = budget;
    disk->least    = budget/4;
    disk->swapouts = count_swapouts();
    for (int i = 0; i < N_READERS; i++)
    {
        disk->readers.emplace_back(reader, disk);
    }
    return disk;
}

bool ggml_moe_disk_add(ggml_moe_disk_t disk, int layer, const struct ggml_tensor * tensor, const char * path, size_t offset)
{
    if (tensor->data == nullptr || tensor->ne[3] != 1 || layer < 0)
    {
        return false;
    }
    const int file = open(path, O_RDONLY);
    if (file < 0)
    {
        GGML_LOG_ERROR("moe disk: could not open %s: %s\n", path, strerror(errno));
        return false;
    }
    fcntl(file, F_RDAHEAD, 0);

    while ((int) disk->layers.size() <= layer)
    {
        disk->layers.emplace_back(new disk_layer);
        disk->layers.back()->disk = disk;
    }
    disk_layer * l = disk->layers[layer].get();
    const size_t n_expert = (size_t) tensor->ne[2];
    if (l->tensors.empty())
    {
        l->held.assign(n_expert, 0);
        l->place.resize(n_expert);
    }
    GGML_ASSERT(l->held.size() == n_expert && l->tensors.size() < 31);

    ggml_moe_disk_tensor * t = new ggml_moe_disk_tensor { l, (int) l->tensors.size(), (char *) tensor->data, tensor->nb[2], file, offset };
    l->tensors.emplace_back(t);
    l->size += t->size;
    l->state = std::vector<std::atomic<uint8_t>>(l->tensors.size()*n_expert);

    std::lock_guard<std::mutex> hold(registry_lock);
    registry[tensor->data] = t;
    n_registered.fetch_add(1);
    return true;
}

void ggml_moe_disk_get_stats(ggml_moe_disk_t disk, struct ggml_moe_disk_stats * stats)
{
    stats->picked = disk->n_picked;
    stats->missed = disk->n_missed;
    stats->lost   = disk->n_lost.load();
    stats->bytes  = disk->n_bytes.load();
    stats->held   = disk->total;
    stats->budget = disk->budget;
}

void ggml_moe_disk_free(ggml_moe_disk_t disk)
{
    if (disk == nullptr)
    {
        return;
    }
    {
        std::lock_guard<std::mutex> hold(disk->lock);
        disk->stop = true;
        disk->work.notify_all();
    }
    for (std::thread & t : disk->readers)
    {
        t.join();
    }
    {
        std::lock_guard<std::mutex> hold(registry_lock);
        for (const auto & l : disk->layers)
        {
            for (const auto & t : l->tensors)
            {
                registry.erase(t->data);
                n_registered.fetch_sub(1);
                close(t->file);
            }
        }
    }
    delete disk;
}

#else

ggml_moe_disk_tensor * ggml_moe_disk_find(const void *) { return nullptr; }
void ggml_moe_disk_want(ggml_moe_disk_tensor *, const int64_t *, int64_t) {}
int32_t ggml_moe_disk_turn(const ggml_moe_disk_tensor *, int32_t) { return -1; }
void ggml_moe_disk_wait(ggml_moe_disk_tensor *, int32_t, bool) {}
ggml_moe_disk_t ggml_moe_disk_new(size_t) { return nullptr; }
bool ggml_moe_disk_add(ggml_moe_disk_t, int, const struct ggml_tensor *, const char *, size_t) { return false; }
void ggml_moe_disk_get_stats(ggml_moe_disk_t, struct ggml_moe_disk_stats *) {}
void ggml_moe_disk_free(ggml_moe_disk_t) {}

#endif
