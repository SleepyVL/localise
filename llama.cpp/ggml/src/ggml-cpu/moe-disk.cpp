#include "moe-disk.h"

#include "ggml-cpu.h"
#include "ggml-impl.h"

#ifdef GGML_DISK_PROFILE
#include "ggml-disk-profile.h"
int64_t ggml_moe_disk_counted = 0;
#define PROFILE(...) __VA_ARGS__
#else
#define PROFILE(...)
#endif

#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <deque>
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

static const int     N_CAREFUL     = 2000; //About 50 words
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
    int          direct; //The same file, but read past the file cache
};

enum piece_state : uint8_t
{
    PIECE_LOOK, //Should be in memory, so only look whether macOS has taken it back
    PIECE_READ, //macOS has been asked for it, or is about to be
    PIECE_BUSY,
    PIECE_ASKED, //On its way
    PIECE_READY,
};

struct disk_piece
{
    const ggml_moe_disk_tensor * tensor;
    int32_t expert;
};

//Places in memory for the experts of the layers whose experts are equally large
struct disk_pool
{
    size_t size = 0; //Of a place
    char * data = nullptr;
    size_t n_places = 0;
    size_t least    = 0; //Enough for a long prompt, which can need every expert of a layer at once
    size_t n_used   = 0; //Places from here on were never used, or were given back
    std::vector<int32_t> empty;
    std::list<std::pair<disk_layer *, int32_t>> order; //Next to go is last
};

struct disk_layer
{
    ggml_moe_disk * disk;
    disk_pool     * pool = nullptr;
    std::vector<size_t>  inside; //Where each tensor's piece begins in a place
    std::vector<int32_t> at;     //The place of each expert that is held
    std::vector<std::unique_ptr<ggml_moe_disk_tensor>> tensors;
    size_t   size  = 0; //Of one expert in all of the layer's tensors
    uint32_t ready = 0; //Tensors whose experts were already asked for along with another tensor's

    std::vector<std::atomic<uint8_t>> state; //Of each piece, by tensor and then expert
    std::vector<int32_t>              turn;  //The experts of this product, the ones in memory first

    //For prompts that the graphics chip reads: pieces read ahead into the file's own pages, and which experts the last batch used
    std::vector<std::atomic<uint8_t>> early;
    std::vector<uint8_t>              used;

    std::vector<int> held;
    std::vector<int> guessed; //1: read early for this product, 2: that was wrong, so it goes first after the next guess
    std::vector<std::list<std::pair<disk_layer *, int32_t>>::iterator> place;
};

//Reads the next layer's experts while the graphics chip works on this one's, likely ones first, until it is known which are needed
struct ahead_reader
{
    std::vector<std::thread> threads;
    std::mutex               lock;
    std::condition_variable  work;
    std::deque<disk_piece>   todo;
    std::deque<disk_piece>   done;   //Copied, so their pages can go
    disk_layer             * layer = nullptr;
    size_t                   n_copied = 0; //Tensors of the layer
    bool                     stop = false;
};

struct ggml_moe_disk
{
    ahead_reader ahead_reads;

    size_t asked  = 0; //Bytes of experts to keep, as asked for
    size_t budget = 0; //The same, less what was given up because the Mac ran short of memory
    size_t least  = 0;
    size_t total  = 0;

    std::vector<std::unique_ptr<disk_layer>> layers;
    std::list<std::pair<disk_layer *, int32_t>> order; //Next to go is last

    std::deque<disk_piece>   now;   //To ask for, in the order they are used
    std::deque<disk_piece>   ahead; //The same for guesses, which come second
    std::deque<std::pair<disk_layer *, int32_t>> gone; //Experts to let go of, when there is nothing else to do
    std::mutex               lock;
    std::condition_variable  work;
    std::atomic<int>         n_queued{0};
    std::thread              helper;
    bool                     asleep = false;

    //Reading into memory of our own that is never swapped, past the file cache
    int                      n_readers = 0;
    bool                     compute_reads = false;
    std::vector<std::thread> readers;
    std::list<disk_pool>     pools;
    int                      n_reading = 0;
    std::deque<disk_piece>   later; //Guesses that wait until the next product has asked for its own
    std::atomic<bool>        stop{false};

    int      careful  = 0; //Products to go in which every expert is looked for
    size_t   sample   = 0;
    int64_t  looked   = 0;
    int64_t  reported = 0;
    int64_t  short_at = 0;
    uint64_t swapouts = 0;

    std::atomic<bool> failed{false};
    std::atomic<uint64_t> n_read{0}, n_bytes{0}, n_lost{0};
    std::atomic<uint64_t> us_waited{0};
    uint64_t n_picked = 0, n_missed = 0, n_guessed = 0, n_right = 0;
};

static std::mutex                                                       registry_lock;
static std::unordered_map<const void *, ggml_moe_disk_tensor *>         registry;
static std::atomic<int>                                                 n_registered{0};
static std::atomic<uint64_t>                                            registry_version{0};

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
    //Every thread asks for every product, so each has a copy
    static thread_local std::unordered_map<const void *, ggml_moe_disk_tensor *> mine;
    static thread_local uint64_t version = 0;
    if (version != registry_version.load(std::memory_order_acquire))
    {
        std::lock_guard<std::mutex> hold(registry_lock);
        mine    = registry;
        version = registry_version.load(std::memory_order_relaxed);
    }
    const auto it = mine.find(data);
    return it == mine.end() ? nullptr : it->second;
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
static void give_back(ggml_moe_disk * disk);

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
        disk->careful  = N_CAREFUL;
        const size_t less = std::max(disk->least, disk->budget - disk->budget/16);
        if (less < disk->budget)
        {
            disk->budget = less;
            give_back(disk);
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
static void drop(const ggml_moe_disk_tensor * t, int32_t expert)
{
    const size_t page = page_size();
    const uintptr_t start = (uintptr_t) t->data + t->size*expert;
    const uintptr_t first = (start + page - 1) & ~(page - 1);
    const uintptr_t last  = (start + t->size)  & ~(page - 1);
    if (last > first)
    {
        msync((void *) first, last - first, MS_SYNC | MS_INVALIDATE);
    }
}

static void drop(const disk_layer * layer, int32_t expert)
{
    for (const auto & t : layer->tensors)
    {
        drop(t.get(), expert);
    }
}

static void make_room(ggml_moe_disk * disk, const disk_layer * busy, const int64_t * rows)
{
    std::vector<std::pair<disk_layer *, int32_t>> gone;
    auto it = disk->order.end();
    while (disk->total > disk->budget && it != disk->order.begin())
    {
        --it;
        disk_layer * layer = it->first;
        const int32_t expert = it->second;
        if ((layer == busy && rows[expert] > 0) || layer->guessed[expert] == 1)
        {
            continue;
        }
        gone.push_back({ layer, expert });
        layer->held[expert] = 0;
        disk->total -= layer->size;
        it = disk->order.erase(it);
    }
    if (!gone.empty())
    {
        std::lock_guard<std::mutex> hold(disk->lock);
        disk->gone.insert(disk->gone.end(), gone.begin(), gone.end());
        disk->n_queued += (int) gone.size();
    }
}

static bool in_memory(uintptr_t address)
{
    char state = 0;
    return mincore((const void *) (address & ~(page_size() - 1)), 1, &state) != 0 || (state & MINCORE_INCORE);
}

//Starts the read and comes back. macOS puts it straight in the file's own pages, which is where the weights are used from
static void ask_for(ggml_moe_disk * disk, const ggml_moe_disk_tensor * t, int32_t expert)
{
    PROFILE(const int64_t t_ask = ggml_time_us();)
    const size_t page  = page_size();
    const size_t start = t->offset + t->size*expert;
    const size_t first = start & ~(page - 1);
    const size_t last  = (start + t->size + page - 1) & ~(page - 1);
    radvisory range = { (off_t) first, (int) (last - first) };
    if (fcntl(t->file, F_RDADVISE, &range) != 0 && !disk->failed.exchange(true))
    {
        GGML_LOG_WARN("moe disk: could not read the model's file ahead: %s\n", strerror(errno));
    }
    disk->n_read.fetch_add(1, std::memory_order_relaxed);
    disk->n_bytes.fetch_add(last - first, std::memory_order_relaxed);
    PROFILE(ggml_disk_profile_count(0, 0, 0, 0, last - first);)
    PROFILE(ggml_disk_profile_add(GGML_DISK_PROFILE_ASKING, ggml_time_us() - t_ask);)
}

//Waits for the pages that are not there yet. Threads that start in different places share the work
static void touch(const ggml_moe_disk_tensor * t, int32_t expert, int part, int parts)
{
    const volatile char * data = t->data + t->size*expert;
    const size_t page = page_size();
    const size_t n    = (t->size + page - 1)/page;
    for (size_t i = 0; i < n; i++)
    {
        (void) data[(i + n*part/parts) % n*page];
    }
    (void) data[t->size - 1];
}

static std::atomic<uint8_t> & state_of(const ggml_moe_disk_tensor * t, int32_t expert)
{
    return t->layer->state[t->index*t->layer->held.size() + expert];
}

//Asks for the piece unless another thread did
static void ask(ggml_moe_disk * disk, const ggml_moe_disk_tensor * t, int32_t expert)
{
    std::atomic<uint8_t> & state = state_of(t, expert);
    uint8_t now = PIECE_READ;
    if (state.compare_exchange_strong(now, PIECE_BUSY, std::memory_order_acq_rel))
    {
        ask_for(disk, t, expert);
        state.store(PIECE_ASKED, std::memory_order_release);
    }
}

static bool ask_next(ggml_moe_disk * disk, bool also_ahead, disk_piece * asked = nullptr)
{
    if (disk->n_queued.load(std::memory_order_acquire) == 0)
    {
        return false;
    }
    disk_piece piece;
    {
        std::lock_guard<std::mutex> hold(disk->lock);
        std::deque<disk_piece> & from = also_ahead && disk->now.empty() ? disk->ahead : disk->now;
        if (from.empty())
        {
            return false;
        }
        piece = from.front();
        from.pop_front();
        disk->n_queued.fetch_sub(1, std::memory_order_release);
    }
    ask(disk, piece.tensor, piece.expert);
    if (asked)
    {
        *asked = piece;
    }
    return true;
}

static void arrived(const ggml_moe_disk_tensor * t, int32_t expert, int part, int parts)
{
    touch(t, expert, part, parts);
    uint8_t now = PIECE_ASKED;
    state_of(t, expert).compare_exchange_strong(now, PIECE_READY, std::memory_order_acq_rel);
}

static bool drop_next(ggml_moe_disk * disk)
{
    std::pair<disk_layer *, int32_t> next;
    {
        std::lock_guard<std::mutex> hold(disk->lock);
        if (disk->gone.empty())
        {
            return false;
        }
        next = disk->gone.front();
        disk->gone.pop_front();
        disk->n_queued--;
    }
    PROFILE(const int64_t from = ggml_time_us();)
    drop(next.first, next.second);
    PROFILE(ggml_disk_profile_add(GGML_DISK_PROFILE_DROPPING, ggml_time_us() - from);)
    return true;
}

//Asking macOS for a piece or dropping one takes a fifth of a millisecond, so this thread does it and not the ones with sums to do
static void help(ggml_moe_disk * disk)
{
    std::deque<disk_piece> coming;
    PROFILE(int64_t began = 0;)
    while (!disk->stop)
    {
        disk_piece piece;
        if (coming.size() < 4 && ask_next(disk, true, &piece))
        {
            PROFILE(if (coming.empty()) { began = ggml_time_us(); })
            coming.push_back(piece);
        }
        else if (!coming.empty())
        {
            arrived(coming.front().tensor, coming.front().expert, 0, 1);
            coming.pop_front();
            PROFILE(if (coming.empty()) { ggml_disk_profile_add(GGML_DISK_PROFILE_READING, ggml_time_us() - began); })
        }
        else if (!drop_next(disk))
        {
            std::unique_lock<std::mutex> hold(disk->lock);
            disk->asleep = true;
            disk->work.wait(hold, [&] { return disk->stop || disk->n_queued > 0; });
            disk->asleep = false;
        }
    }
}

//Reads whole pages, as only those can go straight from the SSD to where they are wanted
static bool read_piece(ggml_moe_disk * disk, const ggml_moe_disk_tensor * t, int32_t expert, char * to, int file)
{
    const size_t page  = page_size();
    const size_t start = t->offset + t->size*expert;
    const size_t first = start & ~(page - 1);
    const size_t last  = (start + t->size + page - 1) & ~(page - 1);
    size_t at = first;
    while (at < start + t->size)
    {
        const ssize_t n = pread(file, to + (at - first), last - at, (off_t) at);
        if (n < 0 && errno == EINTR)
        {
            continue;
        }
        if (n <= 0)
        {
            return false;
        }
        at += (size_t) n;
    }
    disk->n_read.fetch_add(1, std::memory_order_relaxed);
    disk->n_bytes.fetch_add(at - first, std::memory_order_relaxed);
    PROFILE(ggml_disk_profile_count(0, 0, 0, 0, at - first);)
    return true;
}

static char * place_of(const ggml_moe_disk_tensor * t, int32_t expert)
{
    const disk_layer * layer = t->layer;
    return layer->pool->data + layer->pool->size*layer->at[expert] + layer->inside[t->index];
}

//Takes the next piece and reads it. The state only changes while the lock is held, so a place is never given away during a read
static bool read_next(ggml_moe_disk * disk, std::unique_lock<std::mutex> & hold, bool also_ahead)
{
    while (!disk->now.empty() || (also_ahead && !disk->ahead.empty()))
    {
        std::deque<disk_piece> & from = disk->now.empty() ? disk->ahead : disk->now;
        const disk_piece piece = from.front();
        from.pop_front();
        disk->n_queued--;
        std::atomic<uint8_t> & state = state_of(piece.tensor, piece.expert);
        if (state.load(std::memory_order_relaxed) != PIECE_READ)
        {
            continue;
        }
        state.store(PIECE_BUSY, std::memory_order_relaxed);
        char * to = place_of(piece.tensor, piece.expert);
        PROFILE(static int64_t began;)
        PROFILE(if (disk->n_reading == 0) { began = ggml_time_us(); })
        disk->n_reading++;
        hold.unlock();
        const bool ok = read_piece(disk, piece.tensor, piece.expert, to, piece.tensor->file);
        if (!ok)
        {
            GGML_ABORT("moe disk: could not read the model's file: %s", strerror(errno));
        }
        hold.lock();
        disk->n_reading--;
        PROFILE(if (disk->n_reading == 0) { ggml_disk_profile_add(GGML_DISK_PROFILE_READING, ggml_time_us() - began); })
        state.store(PIECE_READY, std::memory_order_release);
        return true;
    }
    return false;
}

static void read_all(ggml_moe_disk * disk)
{
    std::unique_lock<std::mutex> hold(disk->lock);
    while (!disk->stop)
    {
        if (!read_next(disk, hold, true))
        {
            disk->work.wait(hold, [&] { return disk->stop || !disk->now.empty() || !disk->ahead.empty(); });
        }
    }
}

//Every layer whose experts take the same room shares a pool
static void make_pools(ggml_moe_disk * disk)
{
    const size_t page = page_size();
    size_t all = 0;
    for (auto & layer : disk->layers)
    {
        size_t size = 0;
        for (const auto & t : layer->tensors)
        {
            const size_t skew = t->offset & (page - 1);
            layer->inside.push_back(size);
            //An expert may begin anywhere in its first page when their size is not a whole number of pages
            size += (t->size + (t->size % page == 0 ? skew : page - 1) + page - 1) & ~(page - 1);
        }
        layer->at.assign(layer->held.size(), -1);
        if (size == 0)
        {
            continue;
        }
        auto it = std::find_if(disk->pools.begin(), disk->pools.end(), [&](const disk_pool & p) { return p.size == size; });
        if (it == disk->pools.end())
        {
            disk->pools.emplace_back();
            it = std::prev(disk->pools.end());
            it->size = size;
        }
        it->n_places += layer->held.size();
        it->least = std::max(it->least, layer->held.size() + 1);
        layer->pool = &*it;
        all += size*layer->held.size();
    }
    for (disk_pool & pool : disk->pools)
    {
        pool.n_places = std::min(pool.n_places, std::max(pool.least, (size_t) ((double) disk->asked/all*pool.n_places)));
        pool.data = (char *) mmap(nullptr, pool.size*pool.n_places, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
        GGML_ASSERT(pool.data != MAP_FAILED);
        GGML_LOG_INFO("moe disk: %zu places of %.2f MiB\n", pool.n_places, pool.size/1024.0/1024.0);
    }
}

static size_t places_allowed(const ggml_moe_disk * disk, const disk_pool & pool)
{
    return std::max(std::min(pool.n_places, pool.least), (size_t) ((double) disk->budget/disk->asked*pool.n_places));
}

//Whether the expert can go now. The lock is held
static bool can_go(const disk_layer * layer, int32_t expert)
{
    for (const auto & t : layer->tensors)
    {
        if (state_of(t.get(), expert).load(std::memory_order_relaxed) == PIECE_BUSY)
        {
            return false;
        }
    }
    return true;
}

static int32_t let_go(ggml_moe_disk * disk, std::list<std::pair<disk_layer *, int32_t>>::iterator it)
{
    disk_layer * layer = it->first;
    const int32_t expert = it->second;
    for (const auto & t : layer->tensors)
    {
        state_of(t.get(), expert).store(PIECE_LOOK, std::memory_order_relaxed); //So that readers pass over it in the queue
    }
    layer->held[expert] = 0;
    layer->guessed[expert] = 0;
    disk->total -= layer->size;
    layer->pool->order.erase(it);
    const int32_t at = layer->at[expert];
    layer->at[expert] = -1;
    return at;
}

//Takes a place that is empty or whose expert was not used for longest. rows are what the product under way uses. The lock is held
static int32_t take_place(ggml_moe_disk * disk, std::unique_lock<std::mutex> & hold, const disk_layer * layer, const int64_t * rows)
{
    disk_pool & pool = *layer->pool;
    for (int round = 0; ; round++)
    {
        if (!pool.empty.empty())
        {
            const int32_t at = pool.empty.back();
            pool.empty.pop_back();
            return at;
        }
        if (pool.n_used < places_allowed(disk, pool))
        {
            char * place = pool.data + pool.size*pool.n_used;
            if (mlock(place, pool.size) == 0)
            {
                return (int32_t) pool.n_used++;
            }
            GGML_LOG_WARN("moe disk: macOS does not let more than %zu experts be kept: %s\n", pool.n_used, strerror(errno));
            pool.n_places = pool.n_used;
            GGML_ASSERT(pool.n_used > 0);
        }
        for (auto it = pool.order.end(); it != pool.order.begin(); )
        {
            --it;
            const bool needed = it->first == layer && rows && rows[it->second] > 0;
            if (!needed && (it->first->guessed[it->second] != 1 || round > 0) && can_go(it->first, it->second))
            {
                return let_go(disk, it);
            }
        }
        hold.unlock();
        std::this_thread::yield();
        hold.lock();
    }
}

//The places at the end go first, so what is in them is let go of
static void give_back(ggml_moe_disk * disk)
{
    if (disk->n_readers == 0)
    {
        return;
    }
    std::unique_lock<std::mutex> hold(disk->lock);
    for (disk_pool & pool : disk->pools)
    {
        const size_t allowed = places_allowed(disk, pool);
        if (pool.n_used <= allowed)
        {
            continue;
        }
        for (auto it = pool.order.begin(); it != pool.order.end(); )
        {
            const auto next = std::next(it);
            if ((size_t) it->first->at[it->second] >= allowed)
            {
                while (!can_go(it->first, it->second))
                {
                    hold.unlock();
                    std::this_thread::yield();
                    hold.lock();
                }
                let_go(disk, it);
            }
            it = next;
        }
        pool.empty.erase(std::remove_if(pool.empty.begin(), pool.empty.end(), [&](int32_t at) { return (size_t) at >= allowed; }), pool.empty.end());
        char * from = pool.data + pool.size*allowed;
        const size_t size = pool.size*(pool.n_used - allowed);
        munlock(from, size);
        GGML_ASSERT(mmap(from, size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE | MAP_FIXED, -1, 0) == from);
        pool.n_used = allowed;
    }
}

static void hold_expert(ggml_moe_disk * disk, disk_layer * layer, int32_t expert, int32_t at, bool first)
{
    layer->at[expert]    = at;
    layer->held[expert]  = 1;
    layer->place[expert] = layer->pool->order.insert(first ? layer->pool->order.begin() : layer->pool->order.end(), { layer, expert });
    disk->total += layer->size;
    for (const auto & t : layer->tensors)
    {
        state_of(t.get(), expert).store(PIECE_READ, std::memory_order_relaxed);
    }
}

static bool started(const disk_layer * layer, int32_t expert)
{
    return std::any_of(layer->tensors.begin(), layer->tensors.end(), [&](const auto & t) { return state_of(t.get(), expert).load(std::memory_order_relaxed) != PIECE_READ; });
}

static void want_places(ggml_moe_disk_tensor * tensor, const int64_t * rows, int64_t n_rows)
{
    disk_layer    * layer = tensor->layer;
    ggml_moe_disk * disk  = layer->disk;
    const int32_t n_expert = (int32_t) layer->held.size();
    const bool    prompt   = n_rows >= MANY_ROWS;

    int64_t picks = 0;
    for (int32_t i = 0; i < n_expert; i++)
    {
        picks += rows[i];
    }
    std::unique_lock<std::mutex> hold(disk->lock);
    if (disk->pools.empty())
    {
        make_pools(disk);
    }
    layer->turn.clear();
    std::vector<int32_t> coming, missing;
    for (int32_t i = 0; i < n_expert; i++)
    {
        const bool early = layer->guessed[i] == 1;
        if (rows[i] == 0)
        {
            layer->guessed[i] = early ? 2 : layer->guessed[i];
            if (early && !started(layer, i))
            {
                layer->pool->empty.push_back(let_go(disk, layer->place[i]));
            }
            continue;
        }
        layer->guessed[i] = 0;
        disk->n_right += early;
        PROFILE(ggml_disk_profile_count(1, !layer->held[i], 0, early, 0);)
        disk->n_picked++;
        const bool busy = !prompt || rows[i]*n_expert >= 2*picks;
        if (!layer->held[i])
        {
            disk->n_missed++;
            missing.push_back(i);
            continue;
        }
        if (busy)
        {
            layer->pool->order.splice(layer->pool->order.begin(), layer->pool->order, layer->place[i]);
        }
        bool here = true;
        for (const auto & t : layer->tensors)
        {
            here = here && state_of(t.get(), i).load(std::memory_order_acquire) == PIECE_READY;
        }
        (here ? layer->turn : coming).push_back(i);
    }
    for (const int32_t i : missing)
    {
        hold_expert(disk, layer, i, take_place(disk, hold, layer, rows), !prompt || rows[i]*n_expert >= 2*picks);
    }
    const size_t n = layer->tensors.size();
    for (size_t k = 0; k < n; k++)
    {
        const ggml_moe_disk_tensor * t = layer->tensors[(tensor->index + k) % n].get();
        for (const std::vector<int32_t> * list : { &coming, &missing })
        {
            for (const int32_t i : *list)
            {
                if (state_of(t, i).load(std::memory_order_relaxed) == PIECE_READ)
                {
                    disk->now.push_back({ t, i });
                    disk->n_queued++;
                }
            }
        }
    }
    layer->turn.insert(layer->turn.end(), coming.begin(), coming.end());
    layer->turn.insert(layer->turn.end(), missing.begin(), missing.end());
    disk->ahead.insert(disk->ahead.end(), disk->later.begin(), disk->later.end());
    disk->n_queued += (int) disk->later.size();
    disk->later.clear();
    const bool work = disk->n_queued > 0;
    hold.unlock();
    if (work)
    {
        disk->work.notify_all();
    }
}

static void guess_places(disk_layer * layer, const int32_t * experts, int64_t n, bool later)
{
    ggml_moe_disk * disk = layer->disk;
    std::unique_lock<std::mutex> hold(disk->lock);
    if (disk->pools.empty())
    {
        make_pools(disk);
    }
    std::list<std::pair<disk_layer *, int32_t>> & order = layer->pool->order;
    for (size_t i = 0; i < layer->held.size(); i++)
    {
        if (layer->guessed[i] == 2)
        {
            layer->guessed[i] = 0;
            if (layer->held[i])
            {
                order.splice(order.end(), order, layer->place[i]);
            }
        }
    }
    bool work = false;
    for (int64_t k = 0; k < n; k++)
    {
        const int32_t i = experts[k];
        if (i < 0 || i >= (int32_t) layer->held.size() || layer->held[i])
        {
            continue;
        }
        const int32_t at = take_place(disk, hold, layer, nullptr);
        hold_expert(disk, layer, i, at, true);
        layer->guessed[i] = 1;
        disk->n_guessed++;
        PROFILE(ggml_disk_profile_count(0, 0, 1, 0, 0);)
        for (const auto & t : layer->tensors)
        {
            (later ? disk->later : disk->ahead).push_back({ t.get(), i });
            disk->n_queued += !later;
        }
        work = !later;
    }
    hold.unlock();
    if (work)
    {
        disk->work.notify_all();
    }
}

const char * ggml_moe_disk_data(const ggml_moe_disk_tensor * tensor, int32_t expert)
{
    return tensor->layer->disk->n_readers ? place_of(tensor, expert) + ((tensor->offset + tensor->size*expert) & (page_size() - 1)) : tensor->data + tensor->size*expert;
}

static void queue(ggml_moe_disk * disk, const std::vector<disk_piece> & pieces, bool guess)
{
    std::lock_guard<std::mutex> hold(disk->lock);
    for (auto it = disk->gone.begin(); it != disk->gone.end(); )
    {
        const bool back = std::any_of(pieces.begin(), pieces.end(), [&](const disk_piece & p) { return p.tensor->layer == it->first && p.expert == it->second; });
        it = back ? disk->gone.erase(it) : it + 1;
        disk->n_queued -= back;
    }
    std::deque<disk_piece> & to = guess ? disk->ahead : disk->now;
    to.insert(to.end(), pieces.begin(), pieces.end());
    disk->n_queued.fetch_add((int) pieces.size(), std::memory_order_release);
    if (disk->asleep)
    {
        disk->work.notify_one();
    }
}

static void report(ggml_moe_disk * disk)
{
    const int64_t now = ggml_time_us();
    if (now - disk->reported > REPORT_US)
    {
        disk->reported = now;
        GGML_LOG_INFO("moe disk: %llu of %llu experts read, %llu pieces read again, %.1f GB, waited %.1f s, keeping %zu of %zu MiB, %llu of %llu guesses right\n",
            (unsigned long long) disk->n_missed, (unsigned long long) disk->n_picked, (unsigned long long) disk->n_lost.load(),
            disk->n_bytes.load()/1e9, disk->us_waited.load()/1e6, disk->total/1024/1024, disk->budget/1024/1024, (unsigned long long) disk->n_right, (unsigned long long) disk->n_guessed);
    }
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
    PROFILE(const int64_t t_ask = ggml_time_us();)
    if (disk->n_readers > 0)
    {
        want_places(tensor, rows, n_rows);
        PROFILE(ggml_moe_disk_counted += ggml_time_us() - t_ask;)
        PROFILE(ggml_disk_profile_add(GGML_DISK_PROFILE_ASK, ggml_time_us() - t_ask);)
        report(disk);
        return;
    }

    const int32_t n_expert = (int32_t) layer->held.size();
    const bool    prompt   = n_rows >= MANY_ROWS;

    int64_t picks = 0;
    for (int32_t i = 0; i < n_expert; i++)
    {
        picks += rows[i];
    }

    layer->turn.clear();
    std::vector<int32_t> coming, missing;
    for (int32_t i = 0; i < n_expert; i++)
    {
        const bool early = layer->guessed[i] == 1;
        if (rows[i] == 0)
        {
            layer->guessed[i] = early ? 2 : layer->guessed[i];
            continue;
        }
        layer->guessed[i] = 0;
        disk->n_right += early;
        const bool held = layer->held[i];
        PROFILE(ggml_disk_profile_count(1, !held, 0, early, 0);)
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
        (early ? coming : held ? layer->turn : missing).push_back(i);
        for (const auto & t : layer->tensors)
        {
            if (!early)
            {
                state_of(t.get(), i).store(held ? PIECE_LOOK : PIECE_READ, std::memory_order_relaxed);
            }
        }
    }
    //macOS seldom takes back what is in use, so one expert stands for the rest until it does
    if (!layer->turn.empty() && disk->careful == 0)
    {
        const int32_t i = layer->turn[disk->sample++ % layer->turn.size()];
        const ggml_moe_disk_tensor * t = layer->tensors[disk->sample % layer->tensors.size()].get();
        disk->careful = in_memory((uintptr_t) t->data + t->size*i + t->size/2) ? 0 : N_CAREFUL;
    }
    if (disk->careful > 0)
    {
        disk->careful--;
    }
    else
    {
        for (const auto & t : layer->tensors)
        {
            for (const int32_t i : layer->turn)
            {
                state_of(t.get(), i).store(PIECE_READY, std::memory_order_relaxed);
            }
        }
    }
    make_room(disk, layer, rows);
    layer->turn.insert(layer->turn.end(), coming.begin(), coming.end());

    layer->turn.insert(layer->turn.end(), missing.begin(), missing.end());

    //A piece that was guessed and is still in the queue moves up
    std::vector<disk_piece> pieces;
    const size_t n = layer->tensors.size();
    for (size_t k = 0; k < n; k++)
    {
        const ggml_moe_disk_tensor * t = layer->tensors[(tensor->index + k) % n].get();
        for (const int32_t i : coming)
        {
            if (state_of(t, i).load(std::memory_order_relaxed) == PIECE_READ)
            {
                pieces.push_back({ t, i });
            }
        }
        for (const int32_t i : missing)
        {
            pieces.push_back({ t, i });
        }
    }
    {
        std::lock_guard<std::mutex> hold(disk->lock);
        for (auto it = disk->ahead.begin(); it != disk->ahead.end(); )
        {
            const bool here = it->tensor->layer == layer;
            it = here ? disk->ahead.erase(it) : it + 1;
            disk->n_queued -= here;
        }
        disk->n_queued -= (int) disk->now.size(); //Left by a product that was given up half way
        disk->now.clear();
    }
    if (!pieces.empty())
    {
        queue(disk, pieces, false);
    }

    PROFILE(ggml_moe_disk_counted += ggml_time_us() - t_ask;)
    PROFILE(ggml_disk_profile_add(GGML_DISK_PROFILE_ASK, ggml_time_us() - t_ask);)
    report(disk);
}

static void guess(const void * data, const int32_t * experts, int64_t n, bool later)
{
    ggml_moe_disk_tensor * tensor = ggml_moe_disk_find(data);
    if (tensor == nullptr)
    {
        return;
    }
    disk_layer    * layer = tensor->layer;
    ggml_moe_disk * disk  = layer->disk;
    if (disk->n_readers > 0)
    {
        guess_places(layer, experts, n, later);
        return;
    }
    for (size_t i = 0; i < layer->held.size(); i++)
    {
        if (layer->guessed[i] == 2)
        {
            layer->guessed[i] = 0;
            if (layer->held[i])
            {
                disk->order.splice(disk->order.end(), disk->order, layer->place[i]);
            }
        }
    }
    std::vector<int32_t> missing;
    for (int64_t k = 0; k < n; k++)
    {
        const int32_t i = experts[k];
        if (i >= 0 && i < (int32_t) layer->held.size() && !layer->held[i])
        {
            disk->total += layer->size;
            layer->held[i]    = 1;
            layer->guessed[i] = 1;
            layer->place[i]   = disk->order.insert(disk->order.begin(), { layer, i });
            disk->n_guessed++;
            PROFILE(ggml_disk_profile_count(0, 0, 1, 0, 0);)
            missing.push_back(i);
        }
    }
    std::vector<disk_piece> pieces;
    for (const int32_t i : missing)
    {
        for (const auto & t : layer->tensors)
        {
            state_of(t.get(), i).store(PIECE_READ, std::memory_order_relaxed);
            pieces.push_back({ t.get(), i });
        }
    }
    if (!pieces.empty())
    {
        queue(disk, pieces, true);
    }
}

void ggml_moe_disk_guess(const void * data, const int32_t * experts, int64_t n)
{
    guess(data, experts, n, false);
}

void ggml_moe_disk_guess_next(const void * data, const int32_t * experts, int64_t n)
{
    guess(data, experts, n, true);
}

enum early_state : uint8_t
{
    EARLY_NOT,
    EARLY_BUSY,
    EARLY_READY,
    EARLY_COPIED, //Read past the file cache, so there is nothing to let go of
};

static const int N_AHEAD_THREADS = 2; //More do not make an SSD faster
static const int N_COPY_THREADS  = 4;

static std::atomic<uint8_t> & early_of(const ggml_moe_disk_tensor * t, int32_t expert)
{
    return t->layer->early[t->index*t->layer->held.size() + expert];
}

static void read_ahead(ggml_moe_disk * disk)
{
    ahead_reader & ahead = disk->ahead_reads;
    std::unique_lock<std::mutex> hold(ahead.lock);
    while (!ahead.stop)
    {
        if (!ahead.todo.empty())
        {
            const disk_piece piece = ahead.todo.front();
            ahead.todo.pop_front();
            hold.unlock();
            uint8_t now = EARLY_NOT;
            std::atomic<uint8_t> & state = early_of(piece.tensor, piece.expert);
            if (state.compare_exchange_strong(now, EARLY_BUSY, std::memory_order_acq_rel))
            {
                ask_for(disk, piece.tensor, piece.expert);
                touch(piece.tensor, piece.expert, 0, 1);
                state.store(EARLY_READY, std::memory_order_release);
            }
            hold.lock();
        }
        else if (!ahead.done.empty())
        {
            const disk_piece piece = ahead.done.front();
            ahead.done.pop_front();
            hold.unlock();
            drop(piece.tensor, piece.expert);
            hold.lock();
        }
        else
        {
            ahead.work.wait(hold);
        }
    }
}

//The lock is held
static void start_ahead(ggml_moe_disk * disk, disk_layer * layer)
{
    ahead_reader & ahead = disk->ahead_reads;
    ahead.layer    = layer;
    ahead.n_copied = 0;
    ahead.todo.clear();
    const int32_t n_expert = (int32_t) layer->held.size();
    if (layer->early.empty())
    {
        layer->early = std::vector<std::atomic<uint8_t>>(layer->tensors.size()*n_expert);
        layer->used.assign(n_expert, 0);
    }
    for (auto & state : layer->early)
    {
        state.store(EARLY_NOT, std::memory_order_relaxed);
    }
    for (int likely = 1; likely >= 0; likely--)
    {
        for (const auto & t : layer->tensors)
        {
            for (int32_t i = 0; i < n_expert; i++)
            {
                if (!layer->held[i] && layer->used[i] == likely)
                {
                    ahead.todo.push_back({ t.get(), i });
                }
            }
        }
    }
}

static disk_layer * layer_after(ggml_moe_disk * disk, const disk_layer * layer)
{
    bool found = false;
    for (const auto & l : disk->layers)
    {
        if (found && !l->tensors.empty())
        {
            return l.get();
        }
        found = found || l.get() == layer;
    }
    return nullptr;
}

bool ggml_moe_disk_copy(const void * data, const uint8_t * used, void * to)
{
    ggml_moe_disk_tensor * tensor = ggml_moe_disk_find(data);
    if (tensor == nullptr)
    {
        return false;
    }
    disk_layer    * layer = tensor->layer;
    ggml_moe_disk * disk  = layer->disk;
    ahead_reader  & ahead = disk->ahead_reads;
    watch_memory(disk);
    PROFILE(const int64_t from = ggml_time_us();)

    const int32_t n_expert = (int32_t) layer->held.size();
    {
        std::lock_guard<std::mutex> hold(ahead.lock);
        for (size_t i = ahead.threads.size(); i < N_AHEAD_THREADS; i++)
        {
            ahead.threads.emplace_back(read_ahead, disk);
        }
        if (ahead.layer != layer)
        {
            start_ahead(disk, layer);
        }
        if (ahead.n_copied == 0)
        {
            //From here on only what is needed, and this tensor's pieces are read below
            std::deque<disk_piece> needed;
            for (const disk_piece & piece : ahead.todo)
            {
                if (used[piece.expert] && piece.tensor != tensor)
                {
                    needed.push_back(piece);
                }
            }
            ahead.todo.swap(needed);
            std::copy(used, used + n_expert, layer->used.begin());
        }
    }
    ahead.work.notify_all();

    //What is there already goes first, while the rest is still coming
    std::vector<int32_t> order;
    for (const bool here : { true, false })
    {
        for (int32_t i = 0; i < n_expert; i++)
        {
            if (used[i] && here == (layer->held[i] || early_of(tensor, i).load(std::memory_order_acquire) == EARLY_READY))
            {
                order.push_back(i);
            }
        }
    }
    std::atomic<size_t> next{0};
    const auto copy = [&]
    {
        static thread_local std::unique_ptr<char, decltype(&free)> page_aligned(nullptr, free);
        static thread_local size_t n_aligned = 0;
        const size_t page = page_size();
        const size_t most = (tensor->size + 2*page - 1) & ~(page - 1);
        for (size_t k = next++; k < order.size(); k = next++)
        {
            const int32_t i = order[k];
            char * place = (char *) to + tensor->size*i;
            std::atomic<uint8_t> & early = early_of(tensor, i);
            if (layer->held[i] && state_of(tensor, i).load(std::memory_order_acquire) == PIECE_READY)
            {
                memcpy(place, ggml_moe_disk_data(tensor, i), tensor->size);
                continue;
            }
            uint8_t now = EARLY_NOT;
            if (!early.compare_exchange_strong(now, EARLY_BUSY, std::memory_order_acq_rel))
            {
                while (early.load(std::memory_order_acquire) == EARLY_BUSY)
                {
                    std::this_thread::yield();
                }
                memcpy(place, tensor->data + tensor->size*i, tensor->size);
                continue;
            }
            if (n_aligned < most)
            {
                void * room = nullptr;
                GGML_ASSERT(posix_memalign(&room, page, most) == 0);
                page_aligned.reset((char *) room);
                n_aligned = most;
            }
            if (!read_piece(disk, tensor, i, page_aligned.get(), tensor->direct))
            {
                GGML_ABORT("moe disk: could not read the model's file: %s", strerror(errno));
            }
            memcpy(place, page_aligned.get() + ((tensor->offset + tensor->size*i) & (page - 1)), tensor->size);
            early.store(EARLY_COPIED, std::memory_order_release);
        }
    };
    std::vector<std::thread> others;
    for (int i = 1; i < N_COPY_THREADS; i++)
    {
        others.emplace_back(copy);
    }
    copy();
    for (std::thread & t : others)
    {
        t.join();
    }

    {
        std::lock_guard<std::mutex> hold(ahead.lock);
        if (++ahead.n_copied == layer->tensors.size())
        {
            for (const auto & t : layer->tensors)
            {
                for (int32_t i = 0; i < n_expert; i++)
                {
                    const uint8_t state = early_of(t.get(), i).load(std::memory_order_acquire);
                    if (!layer->held[i] && (state == EARLY_READY || state == EARLY_BUSY))
                    {
                        ahead.done.push_back({ t.get(), i });
                    }
                }
            }
            disk_layer * after = layer_after(disk, layer);
            ahead.layer = nullptr;
            ahead.todo.clear();
            if (after)
            {
                start_ahead(disk, after);
            }
        }
    }
    ahead.work.notify_all();
    PROFILE(ggml_disk_profile_add(GGML_DISK_PROFILE_READING, ggml_time_us() - from);)
    return true;
}

int32_t ggml_moe_disk_turn(const ggml_moe_disk_tensor * tensor, int32_t i)
{
    const disk_layer * layer = tensor->layer;
    return i < (int32_t) layer->turn.size() ? layer->turn[i] : -1;
}

void ggml_moe_disk_wait(ggml_moe_disk_tensor * tensor, int32_t expert, int ith, int nth)
{
    ggml_moe_disk * disk = tensor->layer->disk;
    std::atomic<uint8_t> & state = state_of(tensor, expert);
    if (state.load(std::memory_order_acquire) == PIECE_READY)
    {
        return;
    }
    const int64_t from = ggml_time_us();
    while (true)
    {
        uint8_t now = state.load(std::memory_order_acquire);
        if (now == PIECE_READY)
        {
            break;
        }
        if (disk->n_readers > 0)
        {
            if (disk->compute_reads && disk->n_queued.load(std::memory_order_relaxed) > 0)
            {
                std::unique_lock<std::mutex> hold(disk->lock);
                read_next(disk, hold, false);
            }
#if defined(__aarch64__)
            else if (ggml_cpu_rest_rounds() > 0)
            {
                static_assert(sizeof(std::atomic<uint8_t>) == 1, "read on its own below");
                if (__builtin_arm_ldaex((uint8_t *) &state) != PIECE_READY)
                {
                    __builtin_arm_wfe();
                }
            }
#endif
            else
            {
                std::this_thread::yield();
            }
            continue;
        }
        if (now == PIECE_READ)
        {
            ask(disk, tensor, expert);
        }
        else if (now == PIECE_LOOK)
        {
            const bool here = in_memory((uintptr_t) tensor->data + tensor->size*expert + tensor->size/2);
            if (state.compare_exchange_strong(now, here ? PIECE_ASKED : PIECE_READ, std::memory_order_acq_rel) && !here)
            {
                disk->n_lost.fetch_add(1, std::memory_order_relaxed);
            }
        }
        else if (now == PIECE_ASKED)
        {
            arrived(tensor, expert, ith, nth);
        }
        else if (!ask_next(disk, false))
        {
            std::this_thread::yield();
        }
    }
    PROFILE(if (ith == 0) { ggml_moe_disk_counted += ggml_time_us() - from; ggml_disk_profile_add(GGML_DISK_PROFILE_WAIT, ggml_time_us() - from); })
    if (ith == 0)
    {
        disk->us_waited.fetch_add(ggml_time_us() - from, std::memory_order_relaxed);
    }
}

ggml_moe_disk_t ggml_moe_disk_new(size_t budget)
{
    ggml_moe_disk * disk = new ggml_moe_disk;
    disk->asked    = budget;
    disk->budget   = budget;
    disk->least    = budget/4;
    disk->swapouts = count_swapouts();
    const char * readers = getenv("LLAMA_MOE_DISK_READERS");
    const char * compute = getenv("LLAMA_MOE_DISK_COMPUTE_READS");
    disk->n_readers     = readers ? atoi(readers) : 0;
    disk->compute_reads = compute && atoi(compute) > 0;
    if (disk->n_readers == 0)
    {
        disk->helper = std::thread(help, disk);
    }
    for (int i = 0; i < disk->n_readers; i++)
    {
        disk->readers.emplace_back(read_all, disk);
    }
    return disk;
}

bool ggml_moe_disk_add(ggml_moe_disk_t disk, int layer, const struct ggml_tensor * tensor, const char * path, size_t offset)
{
    if (tensor->data == nullptr || tensor->ne[3] != 1 || layer < 0)
    {
        return false;
    }
    //So that every measurement starts with none of the experts in the file cache
    PROFILE(msync((void *) ((uintptr_t) tensor->data & ~(page_size() - 1)), ggml_nbytes(tensor), MS_SYNC | MS_INVALIDATE);)
    const int file = open(path, O_RDONLY);
    if (file < 0)
    {
        GGML_LOG_ERROR("moe disk: could not open %s: %s\n", path, strerror(errno));
        return false;
    }
    fcntl(file, F_RDAHEAD, 0);
    if (disk->n_readers > 0)
    {
        fcntl(file, F_NOCACHE, 1);
    }

    const int direct = open(path, O_RDONLY);
    if (direct < 0)
    {
        GGML_LOG_ERROR("moe disk: could not open %s: %s\n", path, strerror(errno));
        close(file);
        return false;
    }
    fcntl(direct, F_RDAHEAD, 0);
    fcntl(direct, F_NOCACHE, 1);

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
        l->guessed.assign(n_expert, 0);
        l->place.resize(n_expert);
    }
    GGML_ASSERT(l->held.size() == n_expert && l->tensors.size() < 31);

    ggml_moe_disk_tensor * t = new ggml_moe_disk_tensor { l, (int) l->tensors.size(), (char *) tensor->data, tensor->nb[2], file, offset, direct };
    l->tensors.emplace_back(t);
    l->size += t->size;
    l->state = std::vector<std::atomic<uint8_t>>(l->tensors.size()*n_expert);

    std::lock_guard<std::mutex> hold(registry_lock);
    registry[tensor->data] = t;
    registry_version.fetch_add(1, std::memory_order_release);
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
    {
        std::lock_guard<std::mutex> hold(disk->ahead_reads.lock);
        disk->ahead_reads.stop = true;
        disk->ahead_reads.work.notify_all();
    }
    for (std::thread & t : disk->ahead_reads.threads)
    {
        t.join();
    }
    if (disk->helper.joinable())
    {
        disk->helper.join();
    }
    for (std::thread & reader : disk->readers)
    {
        reader.join();
    }
    for (const disk_pool & pool : disk->pools)
    {
        munmap(pool.data, pool.size*pool.n_places);
    }
    {
        std::lock_guard<std::mutex> hold(registry_lock);
        for (const auto & l : disk->layers)
        {
            for (const auto & t : l->tensors)
            {
                registry.erase(t->data);
                registry_version.fetch_add(1, std::memory_order_release);
                n_registered.fetch_sub(1);
                close(t->file);
                close(t->direct);
            }
        }
    }
    delete disk;
}

#else

ggml_moe_disk_tensor * ggml_moe_disk_find(const void *) { return nullptr; }
void ggml_moe_disk_want(ggml_moe_disk_tensor *, const int64_t *, int64_t) {}
int32_t ggml_moe_disk_turn(const ggml_moe_disk_tensor *, int32_t) { return -1; }
const char * ggml_moe_disk_data(const ggml_moe_disk_tensor *, int32_t) { return nullptr; }
void ggml_moe_disk_wait(ggml_moe_disk_tensor *, int32_t, int, int) {}
void ggml_moe_disk_guess(const void *, const int32_t *, int64_t) {}
void ggml_moe_disk_guess_next(const void *, const int32_t *, int64_t) {}
bool ggml_moe_disk_copy(const void *, const uint8_t *, void *) { return false; }
ggml_moe_disk_t ggml_moe_disk_new(size_t) { return nullptr; }
bool ggml_moe_disk_add(ggml_moe_disk_t, int, const struct ggml_tensor *, const char *, size_t) { return false; }
void ggml_moe_disk_get_stats(ggml_moe_disk_t, struct ggml_moe_disk_stats *) {}
void ggml_moe_disk_free(ggml_moe_disk_t) {}

#endif
