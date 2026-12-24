#include "ggml-disk-profile.h"

#include "ggml-impl.h"

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cstring>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

static const int KINDS     = 3;
static const int NAMES     = 24;      //Lines of the list of nodes
static const int64_t A_GAP = 200000;  //A longer pause is somebody thinking, not the engine

struct node_time
{
    int64_t us = 0;
    int64_t n  = 0;
};

static std::atomic<int>     kind{2};
static std::atomic<int64_t> times[KINDS][GGML_DISK_PROFILE_PARTS];
static std::atomic<int64_t> counts[KINDS][5];
static int64_t n_graphs[KINDS], n_tokens_in[KINDS], us_graphs[KINDS];
static int64_t begun = 0, ended = 0;
static std::mutex names_lock;
static std::unordered_map<std::string, node_time> names[KINDS];

void ggml_disk_profile_add(ggml_disk_profile_part part, int64_t us)
{
    times[kind][part].fetch_add(us, std::memory_order_relaxed);
}

void ggml_disk_profile_count(int64_t picked, int64_t missed, int64_t guessed, int64_t right, int64_t bytes)
{
    const int64_t all[5] = { picked, missed, guessed, right, bytes };
    for (int i = 0; i < 5; i++)
    {
        counts[kind][i].fetch_add(all[i], std::memory_order_relaxed);
    }
}

void ggml_disk_profile_node(const ggml_tensor * node, bool expert, int64_t us, int64_t us_counted)
{
    ggml_disk_profile_add(expert ? GGML_DISK_PROFILE_PRODUCT : GGML_DISK_PROFILE_OTHER, us - us_counted);
    //"Qcur-12 (view)" and "Qcur-3" are the same thing in two layers
    char name[GGML_MAX_NAME + 32];
    size_t n = 0;
    for (const char * c = node->name; *c && *c != ' ' && n < GGML_MAX_NAME; c++)
    {
        if (!isdigit((unsigned char) *c) && *c != '-')
        {
            name[n++] = *c;
        }
    }
    snprintf(name + n, sizeof(name) - n, " %s", ggml_op_name(node->op));
    std::lock_guard<std::mutex> hold(names_lock);
    node_time & t = names[kind][name];
    t.us += us - us_counted;
    t.n++;
}

void ggml_disk_profile_begin(int which)
{
    const int64_t now = ggml_time_us();
    kind = which;
    if (which != 2 && ended > 0 && now - ended < A_GAP)
    {
        ggml_disk_profile_add(GGML_DISK_PROFILE_OUTSIDE, now - ended);
    }
    begun = now;
}

void ggml_disk_profile_built(void)
{
    ggml_disk_profile_add(GGML_DISK_PROFILE_BUILD, ggml_time_us() - begun);
}

void ggml_disk_profile_end(int64_t n_tokens)
{
    ended = ggml_time_us();
    n_graphs[kind]++;
    n_tokens_in[kind] += n_tokens;
    us_graphs[kind] += ended - begun;
}

static void print_kind(int k, double per, const char * title)
{
    if (n_graphs[k] == 0)
    {
        return;
    }
    const auto ms = [&](int part) { return times[k][part].load()/1000.0/per; };
    double sum = 0;
    for (int part = 0; part < GGML_DISK_PROFILE_BUSY; part++)
    {
        sum += ms(part);
    }
    GGML_LOG_INFO("disk profile: %s: %.3f graphs, %.2f tokens a graph, sum %.2f of %.2f ms = wait %.2f, ask %.2f, products %.2f, other %.2f, split %.2f, commit %.2f, build %.2f, outside %.2f\n",
        title, n_graphs[k]/per, n_tokens_in[k]/(double) n_graphs[k], sum, us_graphs[k]/1000.0/per + ms(GGML_DISK_PROFILE_OUTSIDE), ms(GGML_DISK_PROFILE_WAIT), ms(GGML_DISK_PROFILE_ASK), ms(GGML_DISK_PROFILE_PRODUCT),
        ms(GGML_DISK_PROFILE_OTHER), ms(GGML_DISK_PROFILE_SPLIT), ms(GGML_DISK_PROFILE_COMMIT), ms(GGML_DISK_PROFILE_BUILD), ms(GGML_DISK_PROFILE_OUTSIDE));
    const double picked = counts[k][0].load(), missed = counts[k][1].load(), guessed = counts[k][2].load(), right = counts[k][3].load(), bytes = counts[k][4].load();
    const double reading = times[k][GGML_DISK_PROFILE_READING].load();
    GGML_LOG_INFO("disk profile: %s: at the same time: reading %.2f ms (%.2f GB/s then), starting reads %.2f, letting go %.2f, graphics chip busy %.2f | %.1f experts, %.1f missed, %.1f guessed of which %.1f right, %.1f MB read\n",
        title, reading/1000/per, reading > 0 ? bytes/1000/reading : 0.0, ms(GGML_DISK_PROFILE_ASKING), ms(GGML_DISK_PROFILE_DROPPING), ms(GGML_DISK_PROFILE_BUSY),
        picked/per, missed/per, guessed/per, right/per, bytes/1e6/per);

    std::vector<std::pair<std::string, node_time>> list(names[k].begin(), names[k].end());
    std::sort(list.begin(), list.end(), [](const auto & a, const auto & b) { return a.second.us > b.second.us; });
    double rest = 0, n_rest = 0, n_all = 0;
    for (size_t i = 0; i < list.size(); i++)
    {
        const double us = list[i].second.us/per, n = list[i].second.n/per;
        n_all += n;
        if (i < (size_t) NAMES)
        {
            GGML_LOG_INFO("disk profile: %s:   %7.3f ms %6.1f times  %s\n", title, us/1000, n, list[i].first.c_str());
            continue;
        }
        rest += us;
        n_rest += n;
    }
    GGML_LOG_INFO("disk profile: %s:   %7.3f ms %6.1f times  the other nodes, %.0f in all\n", title, rest/1000, n_rest, n_all);
}

void ggml_disk_profile_print(int64_t n_written)
{
    std::lock_guard<std::mutex> hold(names_lock);
    if (n_written > 0)
    {
        GGML_LOG_INFO("disk profile: per token over %lld written tokens\n", (long long) n_written);
        print_kind(0, (double) n_written, "model");
        print_kind(1, (double) n_written, "draft");
        print_kind(2, (double) std::max<int64_t>(n_tokens_in[2], 1), "prompt, per token read");
    }
    for (int k = 0; k < KINDS; k++)
    {
        for (auto & t : times[k])  { t = 0; }
        for (auto & c : counts[k]) { c = 0; }
        n_graphs[k] = n_tokens_in[k] = us_graphs[k] = 0;
        names[k].clear();
    }
}
