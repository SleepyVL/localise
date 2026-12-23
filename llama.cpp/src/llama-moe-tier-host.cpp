//Computes the experts that have no slot on the card
#include "llama-moe-tier-host.h"

#include "ggml-cpu.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstring>
#include <mutex>
#include <thread>
#include <vector>

#if defined(__x86_64__) || defined(_M_X64)
#include <immintrin.h>
#endif

//Tasks for each expert, once for gate with up and once for down
static constexpr int PARTS = 4;

static inline void relax() {
#if defined(__x86_64__) || defined(_M_X64)
    _mm_pause();
#elif defined(__aarch64__)
    __asm__ volatile("yield");
#endif
}

static ggml_type dot_type(ggml_type type) {
    return ggml_get_type_traits_cpu(type)->vec_dot_type;
}

static void to_dot_type(ggml_type vt, const float * x, int64_t n, uint8_t * dst) {
    if (vt == GGML_TYPE_F32) {
        memcpy(dst, x, n*sizeof(float));
    } else {
        ggml_get_type_traits_cpu(vt)->from_float(x, dst, n);
    }
}

struct llama_moe_tier_host::impl {
    struct pick {
        int32_t token;
        float   weight;
    };

    //A missed expert and its picks, so that tokens that share it read its weights once
    struct expert {
        const char * gate;
        const char * up;
        const char * down;
        int          n_picks;
        int32_t      picks[GGML_TIER_MAX_TOKENS];
    };

    //Only written by the caller, while the pool is idle
    const ggml_tier_layer * layer = nullptr;
    ggml_vec_dot_t dot_gate = nullptr;
    ggml_vec_dot_t dot_up   = nullptr;
    ggml_vec_dot_t dot_down = nullptr;
    ggml_type vt_down = GGML_TYPE_F32;
    std::vector<pick>   picks;
    std::vector<expert> experts;
    std::vector<int32_t> expert_at; //Index in experts, -1 for none
    size_t xq_size   = 0;           //Of one token
    size_t midq_size = 0;           //Of one pick
    std::vector<uint8_t> xq_gate;
    std::vector<uint8_t> xq_up;
    std::vector<uint8_t> midq;
    std::vector<float>   mid;
    std::vector<float>   res;
    bool same_xq = true;

    //Number of tasks << 32 | next task, in one atomic so that a thread that wakes late never takes work of an old layer
    struct queue {
        std::atomic<uint64_t> state { 0 };

        static bool has_work(uint64_t s) { return (uint32_t) s < (uint32_t) (s >> 32); }

        void open(uint32_t n) {
            state.store((uint64_t) n << 32, std::memory_order_seq_cst);
        }
        bool empty() const {
            return !has_work(state.load(std::memory_order_acquire));
        }
        int next() const {
            return (uint32_t) state.load(std::memory_order_acquire);
        }
        int take() {
            if (empty()) {
                return -1;
            }
            const uint64_t s = state.fetch_add(1, std::memory_order_acq_rel);
            return has_work(s) ? (int) (uint32_t) s : -1;
        }
    };

    //The last thread at an expert's gate and up rows puts it in ready, and downs goes in that order
    static constexpr int MAX_EXPERTS = GGML_TIER_MAX_TOKENS*GGML_TIER_MAX_USED;
    queue gate_ups;
    queue downs;
    std::atomic<int> n_gate_up_done[MAX_EXPERTS];
    std::atomic<int> ready[MAX_EXPERTS];          //-1 when there is none yet
    std::atomic<int> n_ready     { 0 };
    std::atomic<int> n_down_left { 0 };           //The layer is finished at 0
    std::atomic<uint32_t> n_layers { 0 };

    std::vector<std::thread> threads;
    std::atomic<int>         n_asleep { 0 };
    std::mutex               mutex;
    std::condition_variable  wake;
    bool                     stop = false;
    int                      spin_us;

    void open() {
        const int n = experts.size();
        for (int i = 0; i < n; ++i) {
            n_gate_up_done[i].store(0, std::memory_order_relaxed);
            ready[i].store(-1, std::memory_order_relaxed);
        }
        n_ready.store(0, std::memory_order_relaxed);
        n_down_left.store(n*PARTS, std::memory_order_relaxed);
        downs.open(n*PARTS);
        gate_ups.open(n*PARTS);
        n_layers.fetch_add(1, std::memory_order_seq_cst);
    }

    void gate_up(int task) {
        const auto & l = *layer;
        const auto & e = experts[task/PARTS];
        const int part = task%PARTS;
        for (int r = l.n_ff*part/PARTS; r < l.n_ff*(part + 1)/PARTS; ++r) {
            for (int i = 0; i < e.n_picks; ++i) {
                const int32_t k = e.picks[i];
                const uint8_t * xg = xq_gate.data() + picks[k].token*xq_size;
                const uint8_t * xu = same_xq ? xg : xq_up.data() + picks[k].token*xq_size;
                float g = 0.0f;
                float u = 0.0f;
                dot_gate(l.n_embd, &g, 0, e.gate + r*l.gate.nb_row, 0, xg, 0, 1);
                dot_up  (l.n_embd, &u, 0, e.up   + r*l.up.nb_row,   0, xu, 0, 1);
                mid[(size_t) k*l.n_ff + r] = g/(1.0f + expf(-g))*u;
            }
        }
    }

    void down(int task) {
        const auto & l = *layer;
        const auto & e = experts[task/PARTS];
        const int part = task%PARTS;
        for (int r = l.n_embd*part/PARTS; r < l.n_embd*(part + 1)/PARTS; ++r) {
            for (int i = 0; i < e.n_picks; ++i) {
                const int32_t k = e.picks[i];
                dot_down(l.n_ff, &res[(size_t) k*l.n_embd + r], 0, e.down + r*l.down.nb_row, 0, midq.data() + k*midq_size, 0, 1);
            }
        }
    }

    bool work() {
        int task = gate_ups.take();
        if (task >= 0) {
            const int i = task/PARTS;
            gate_up(task);
            if (n_gate_up_done[i].fetch_add(1, std::memory_order_acq_rel) + 1 == PARTS) {
                for (int p = 0; p < experts[i].n_picks; ++p) {
                    const int32_t k = experts[i].picks[p];
                    to_dot_type(vt_down, mid.data() + (size_t) k*layer->n_ff, layer->n_ff, midq.data() + k*midq_size);
                }
                ready[n_ready.fetch_add(1, std::memory_order_acq_rel)].store(i, std::memory_order_release);
            }
            return true;
        }
        if (downs.next()/PARTS >= n_ready.load(std::memory_order_acquire)) {
            return false;
        }
        task = downs.take();
        if (task < 0) {
            return false;
        }
        //Its expert may still be in work if other threads took the tasks before it
        int i;
        while ((i = ready[task/PARTS].load(std::memory_order_acquire)) < 0) {
            relax();
        }
        down(i*PARTS + task%PARTS);
        n_down_left.fetch_sub(1, std::memory_order_acq_rel);
        return true;
    }

    void work_layer() {
        while (!gate_ups.empty() || !downs.empty()) {
            if (!work()) {
                relax();
            }
        }
    }

    void run_thread() {
        using clock = std::chrono::steady_clock;
        uint32_t seen = 0;
        for (;;) {
            seen = n_layers.load(std::memory_order_seq_cst);
            work_layer();
            const auto waiting = [&]() { return n_layers.load(std::memory_order_seq_cst) == seen; };
            if (spin_us > 0) {
                const auto until = clock::now() + std::chrono::microseconds(spin_us);
                while (waiting() && clock::now() < until) {
                    for (int i = 0; i < 32 && waiting(); ++i) {
                        relax();
                    }
                }
            }
            if (!waiting()) {
                continue;
            }
            std::unique_lock<std::mutex> lock(mutex);
            n_asleep.fetch_add(1, std::memory_order_seq_cst);
            wake.wait(lock, [&]() { return stop || !waiting(); });
            n_asleep.fetch_sub(1, std::memory_order_seq_cst);
            if (stop) {
                return;
            }
        }
    }

    ~impl() {
        {
            std::lock_guard<std::mutex> lock(mutex);
            stop = true;
        }
        wake.notify_all();
        for (auto & t : threads) {
            t.join();
        }
    }
};

llama_moe_tier_host::llama_moe_tier_host(int n_threads, int spin_us) : pimpl(new impl) {
    pimpl->spin_us = std::max(spin_us, 0);
    for (int i = 1; i < n_threads; ++i) {
        pimpl->threads.emplace_back([p = pimpl.get()]() { p->run_thread(); });
    }
}

llama_moe_tier_host::~llama_moe_tier_host() = default;

template <typename T>
static void at_least(std::vector<T> & v, size_t n) {
    if (v.size() < n) {
        v.resize(n);
    }
}

static bool in_range(const ggml_tier_layer & layer, const int32_t * ids, int n_picks) {
    return std::all_of(ids, ids + n_picks, [&](int32_t id) { return id >= 0 && id < layer.n_expert; });
}

int llama_moe_tier_host::misses(const ggml_tier_layer & layer, const float * x, const int32_t * ids, const float * weights,
        int n_used, int n_tokens, bool all, float * out) {
    if (!in_range(layer, ids, n_used*n_tokens)) {
        return -1;
    }
    impl & p = *pimpl;

    p.layer = &layer;
    p.picks.clear();
    p.experts.clear();
    if ((int) p.expert_at.size() < layer.n_expert) {
        p.expert_at.resize(layer.n_expert, -1);
    }
    for (int t = 0; t < n_tokens; ++t) {
        for (int k = 0; k < n_used; ++k) {
            const int32_t id = ids[t*n_used + k];
            if (!all && layer.slot_of[id] >= 0) {
                continue;
            }
            int32_t at = p.expert_at[id];
            if (at < 0 || p.experts[at].n_picks == GGML_TIER_MAX_TOKENS) {
                at = p.expert_at[id] = p.experts.size();
                p.experts.push_back({ layer.gate.data + id*layer.gate.nb_expert, layer.up.data + id*layer.up.nb_expert,
                        layer.down.data + id*layer.down.nb_expert, 0, {} });
            }
            auto & e = p.experts[at];
            e.picks[e.n_picks++] = p.picks.size();
            p.picks.push_back({ t, weights[t*n_used + k] });
        }
    }
    for (int i = 0; i < n_tokens*n_used; ++i) {
        p.expert_at[ids[i]] = -1;
    }

    const size_t n_embd = layer.n_embd;
    const size_t n_ff   = layer.n_ff;
    memset(out, 0, sizeof(float)*n_embd*n_tokens);
    const int n_picks = p.picks.size();
    GGML_ASSERT((int) p.experts.size() <= impl::MAX_EXPERTS);
    if (n_picks == 0) {
        return 0;
    }

    p.dot_gate = ggml_get_type_traits_cpu(layer.gate.type)->vec_dot;
    p.dot_up   = ggml_get_type_traits_cpu(layer.up.type)->vec_dot;
    p.dot_down = ggml_get_type_traits_cpu(layer.down.type)->vec_dot;

    const ggml_type vt_gate = dot_type(layer.gate.type);
    const ggml_type vt_up   = dot_type(layer.up.type);
    p.vt_down   = dot_type(layer.down.type);
    p.same_xq   = vt_gate == vt_up;
    p.xq_size   = std::max(ggml_row_size(vt_gate, n_embd), ggml_row_size(vt_up, n_embd));
    p.midq_size = ggml_row_size(p.vt_down, n_ff);
    at_least(p.xq_gate, p.xq_size*n_tokens);
    at_least(p.xq_up,   p.same_xq ? 0 : p.xq_size*n_tokens);
    at_least(p.midq,    p.midq_size*n_picks);
    at_least(p.mid,     n_ff*n_picks);
    at_least(p.res,     n_embd*n_picks);
    for (int i = 0; i < n_picks; ++i) {
        const int t = p.picks[i].token;
        if (i > 0 && p.picks[i - 1].token == t) {
            continue;
        }
        to_dot_type(vt_gate, x + t*n_embd, n_embd, p.xq_gate.data() + t*p.xq_size);
        if (!p.same_xq) {
            to_dot_type(vt_up, x + t*n_embd, n_embd, p.xq_up.data() + t*p.xq_size);
        }
    }

    p.open();
    if (p.n_asleep.load(std::memory_order_seq_cst) > 0) {
        { std::lock_guard<std::mutex> lock(p.mutex); }
        p.wake.notify_all();
    }
    p.work_layer();
    while (p.n_down_left.load(std::memory_order_acquire) > 0) {
        relax();
    }

    //In the order of the picks, so that the sum does not depend on the threads
    for (int i = 0; i < n_picks; ++i) {
        const float   w   = p.picks[i].weight;
        const float * res = p.res.data() + i*n_embd;
        float       * o   = out + p.picks[i].token*n_embd;
        for (size_t r = 0; r < n_embd; ++r) {
            o[r] += w*res[r];
        }
    }
    return n_picks;
}

int llama_moe_tier_host::misses_plain(const ggml_tier_layer & layer, const float * x, const int32_t * ids, const float * weights,
        int n_used, int n_tokens, bool all, float * out) {
    if (!in_range(layer, ids, n_used*n_tokens)) {
        return -1;
    }
    const int64_t n_embd = layer.n_embd;
    const int64_t n_ff   = layer.n_ff;

    const auto dot_gate = ggml_get_type_traits_cpu(layer.gate.type)->vec_dot;
    const auto dot_up   = ggml_get_type_traits_cpu(layer.up.type)->vec_dot;
    const auto dot_down = ggml_get_type_traits_cpu(layer.down.type)->vec_dot;

    std::vector<uint8_t> xq_gate(ggml_row_size(dot_type(layer.gate.type), n_embd));
    std::vector<uint8_t> xq_up  (ggml_row_size(dot_type(layer.up.type),   n_embd));
    std::vector<uint8_t> midq   (ggml_row_size(dot_type(layer.down.type), n_ff));
    std::vector<float>   mid    (n_ff);

    memset(out, 0, sizeof(float)*n_embd*n_tokens);

    int n_done = 0;
    for (int t = 0; t < n_tokens; ++t) {
        to_dot_type(dot_type(layer.gate.type), x + t*n_embd, n_embd, xq_gate.data());
        to_dot_type(dot_type(layer.up.type),   x + t*n_embd, n_embd, xq_up.data());
        for (int k = 0; k < n_used; ++k) {
            const int32_t id = ids[t*n_used + k];
            if (!all && layer.slot_of[id] >= 0) {
                continue;
            }
            const char * gate = layer.gate.data + id*layer.gate.nb_expert;
            const char * up   = layer.up.data   + id*layer.up.nb_expert;
            const char * down = layer.down.data + id*layer.down.nb_expert;
            for (int64_t r = 0; r < n_ff; ++r) {
                float g = 0.0f;
                float u = 0.0f;
                dot_gate(n_embd, &g, 0, gate + r*layer.gate.nb_row, 0, xq_gate.data(), 0, 1);
                dot_up  (n_embd, &u, 0, up   + r*layer.up.nb_row,   0, xq_up.data(),   0, 1);
                mid[r] = g/(1.0f + expf(-g))*u;
            }
            to_dot_type(dot_type(layer.down.type), mid.data(), n_ff, midq.data());
            const float w = weights[t*n_used + k];
            for (int64_t r = 0; r < n_embd; ++r) {
                float d = 0.0f;
                dot_down(n_ff, &d, 0, down + r*layer.down.nb_row, 0, midq.data(), 0, 1);
                out[t*n_embd + r] += w*d;
            }
            n_done++;
        }
    }
    return n_done;
}

static double dot_exact(const ggml_tier_mat & m, int32_t id, int32_t r, const float * v, std::vector<float> & row) {
    const char * src = m.data + id*m.nb_expert + r*m.nb_row;
    if (m.type == GGML_TYPE_F32) {
        memcpy(row.data(), src, m.n_in*sizeof(float));
    } else {
        ggml_get_type_traits(m.type)->to_float(src, row.data(), m.n_in);
    }
    double sum = 0.0;
    for (int32_t i = 0; i < m.n_in; ++i) {
        sum += (double) row[i]*v[i];
    }
    return sum;
}

int llama_moe_tier_host::misses_exact(const ggml_tier_layer & layer, const float * x, const int32_t * ids, const float * weights,
        int n_used, int n_tokens, bool all, float * out) {
    if (!in_range(layer, ids, n_used*n_tokens)) {
        return -1;
    }
    const int64_t n_embd = layer.n_embd;
    std::vector<float>  row(std::max(layer.n_embd, layer.n_ff));
    std::vector<float>  mid(layer.n_ff);
    std::vector<double> sum(n_embd);

    int n_done = 0;
    for (int t = 0; t < n_tokens; ++t) {
        std::fill(sum.begin(), sum.end(), 0.0);
        for (int k = 0; k < n_used; ++k) {
            const int32_t id = ids[t*n_used + k];
            if (!all && layer.slot_of[id] >= 0) {
                continue;
            }
            for (int32_t r = 0; r < layer.n_ff; ++r) {
                const double g = dot_exact(layer.gate, id, r, x + t*n_embd, row);
                const double u = dot_exact(layer.up,   id, r, x + t*n_embd, row);
                mid[r] = g/(1.0 + exp(-g))*u;
            }
            for (int32_t r = 0; r < layer.n_embd; ++r) {
                sum[r] += weights[t*n_used + k]*dot_exact(layer.down, id, r, mid.data(), row);
            }
            n_done++;
        }
        std::copy(sum.begin(), sum.end(), out + t*n_embd);
    }
    return n_done;
}
