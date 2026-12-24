#include "moe-disk.h"

#include "file-guard.h"
#include "ggml-cpu.h"
#include "ggml-impl.h"

#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <deque>
#include <list>
#include <memory>
#include <mutex>
#include <string>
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

struct disk_layer
{
    ggml_moe_disk * disk;
    std::vector<std::unique_ptr<ggml_moe_disk_tensor>> tensors;
    size_t   size  = 0; //Of one expert in all of the layer's tensors
    uint32_t ready = 0; //Tensors whose experts were already asked for along with another tensor's

    std::vector<std::atomic<uint8_t>> state; //Of each piece, by tensor and then expert
    std::vector<int32_t>              turn;  //The experts of this product, the ones in memory first

    std::vector<int> held;
    std::vector<int> guessed; //1: read early for this product, 2: that was wrong, so it goes first after the next guess
    std::vector<std::list<std::pair<disk_layer *, int32_t>>::iterator> place;
};

struct ggml_moe_disk
{
    size_t asked  = 0; //Bytes of experts to keep, as asked for
    size_t budget = 0; //The same, less what was given up because the Mac ran short of memory
    size_t least  = 0;
    size_t total  = 0;

    std::vector<std::pair<std::string, int>> files;
    std::vector<const void *> guarded;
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
    drop(next.first, next.second);
    return true;
}

//Asking macOS for a piece or dropping one takes a fifth of a millisecond, so this thread does it and not the ones with sums to do
static void help(ggml_moe_disk * disk)
{
    std::deque<disk_piece> coming;
    while (!disk->stop)
    {
        disk_piece piece;
        if (coming.size() < 4 && ask_next(disk, true, &piece))
        {
            coming.push_back(piece);
        }
        else if (!coming.empty())
        {
            arrived(coming.front().tensor, coming.front().expert, 0, 1);
            coming.pop_front();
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

//Always so when one graph runs at a time, but an expert left out of the turns would be left out of the sum
static bool same_experts(const disk_layer * layer, const int64_t * rows)
{
    const int32_t n_expert = (int32_t) layer->held.size();
    return std::count_if(rows, rows + n_expert, [](int64_t n) { return n > 0; }) == (ptrdiff_t) layer->turn.size() &&
        std::all_of(layer->turn.begin(), layer->turn.end(), [&](int32_t i) { return rows[i] > 0; });
}

void ggml_moe_disk_want(ggml_moe_disk_tensor * tensor, const int64_t * rows, int64_t n_rows)
{
    disk_layer    * layer = tensor->layer;
    ggml_moe_disk * disk  = layer->disk;

    const uint32_t bit = 1u << tensor->index;
    if (layer->ready & bit)
    {
        layer->ready &= ~bit;
        if (same_experts(layer, rows))
        {
            return;
        }
    }
    layer->ready = ((1u << layer->tensors.size()) - 1) & ~bit;

    watch_memory(disk);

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

    const int64_t now = ggml_time_us();
    if (now - disk->reported > REPORT_US)
    {
        disk->reported = now;
        GGML_LOG_INFO("moe disk: %llu of %llu experts read, %llu pieces read again, %.1f GB, waited %.1f s, keeping %zu of %zu MiB, %llu of %llu guesses right\n",
            (unsigned long long) disk->n_missed, (unsigned long long) disk->n_picked, (unsigned long long) disk->n_lost.load(),
            disk->n_bytes.load()/1e9, disk->us_waited.load()/1e6, disk->total/1024/1024, disk->budget/1024/1024, (unsigned long long) disk->n_right, (unsigned long long) disk->n_guessed);
    }
}

void ggml_moe_disk_guess(const void * data, const int32_t * experts, int64_t n)
{
    ggml_moe_disk_tensor * tensor = ggml_moe_disk_find(data);
    if (tensor == nullptr)
    {
        return;
    }
    disk_layer    * layer = tensor->layer;
    ggml_moe_disk * disk  = layer->disk;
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
    disk->helper = std::thread(help, disk);
    return disk;
}

//A program started from the Dock may only have 256 files open, and a big model has more expert tensors than that
static int open_once(ggml_moe_disk * disk, const char * path)
{
    for (const auto & file : disk->files)
    {
        if (file.first == path)
        {
            return file.second;
        }
    }
    const int file = open(path, O_RDONLY);
    if (file < 0)
    {
        GGML_LOG_ERROR("moe disk: could not open %s: %s\n", path, strerror(errno));
        return file;
    }
    fcntl(file, F_RDAHEAD, 0);
    disk->files.emplace_back(path, file);
    return file;
}

bool ggml_moe_disk_add(ggml_moe_disk_t disk, int layer, const struct ggml_tensor * tensor, const char * path, size_t offset)
{
    //A few models use the same experts in more than one layer
    if (tensor->data == nullptr || tensor->ne[3] != 1 || layer < 0 || ggml_moe_disk_find(tensor->data) != nullptr)
    {
        return false;
    }
    const int file = open_once(disk, path);
    if (file < 0)
    {
        return false;
    }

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
    if (l->held.size() != n_expert || l->tensors.size() >= 31)
    {
        return false;
    }

    ggml_moe_disk_tensor * t = new ggml_moe_disk_tensor { l, (int) l->tensors.size(), (char *) tensor->data, tensor->nb[2], file, offset };
    l->tensors.emplace_back(t);
    l->size += t->size;
    l->state = std::vector<std::atomic<uint8_t>>(l->tensors.size()*n_expert);

    std::lock_guard<std::mutex> hold(registry_lock);
    registry[tensor->data] = t;
    registry_version.fetch_add(1, std::memory_order_release);
    n_registered.fetch_add(1);
    return true;
}

void ggml_moe_disk_guard(ggml_moe_disk_t disk, const void * data, size_t size)
{
    disk->guarded.push_back(data);
    ggml_file_guard_add(data, size);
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
        disk->work.notify_one();
    }
    disk->helper.join();
    {
        std::lock_guard<std::mutex> hold(registry_lock);
        for (const auto & l : disk->layers)
        {
            for (const auto & t : l->tensors)
            {
                registry.erase(t->data);
                registry_version.fetch_add(1, std::memory_order_release);
                n_registered.fetch_sub(1);
            }
        }
    }
    for (const void * data : disk->guarded)
    {
        ggml_file_guard_remove(data);
    }
    for (const auto & file : disk->files)
    {
        close(file.second);
    }
    delete disk;
}

#else

ggml_moe_disk_tensor * ggml_moe_disk_find(const void *) { return nullptr; }
void ggml_moe_disk_want(ggml_moe_disk_tensor *, const int64_t *, int64_t) {}
int32_t ggml_moe_disk_turn(const ggml_moe_disk_tensor *, int32_t) { return -1; }
void ggml_moe_disk_wait(ggml_moe_disk_tensor *, int32_t, int, int) {}
void ggml_moe_disk_guess(const void *, const int32_t *, int64_t) {}
ggml_moe_disk_t ggml_moe_disk_new(size_t) { return nullptr; }
bool ggml_moe_disk_add(ggml_moe_disk_t, int, const struct ggml_tensor *, const char *, size_t) { return false; }
void ggml_moe_disk_guard(ggml_moe_disk_t, const void *, size_t) {}
void ggml_moe_disk_get_stats(ggml_moe_disk_t, struct ggml_moe_disk_stats *) {}
void ggml_moe_disk_free(ggml_moe_disk_t) {}

#endif
