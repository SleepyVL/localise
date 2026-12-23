//The card's side of the tiered expert block: it works out the experts in its memory, the processor does the rest
#import "ggml-metal-tier.h"
#import "ggml-metal-amd.h"

#import "ggml-impl.h"
#import "ggml-backend-impl.h"
#import "ggml-metal-fusion.h"
#import "ggml-metal-ops.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <pthread.h>
#include <stdatomic.h>
#include <unistd.h>

//Burst k sends the input of block k to shared memory. The processor then does the misses while the card does the hits
//All encoders are serial: barriers in concurrent ones give wrong numbers on AMD cards
//Slots are written on a second queue. Metal does not order two queues, so events have to: without them copies have
//overtaken the end of a graph, even with hazard tracking on

#define MAX_PICKS (GGML_TIER_MAX_TOKENS*GGML_TIER_MAX_USED)
#define MAX_PROBES 32
#define MAX_WAIT_S 20 //Seconds for one block. Real ones can take one when the card reads new memory

//A matrix of the file that the card reads in place, or no buffer when the driver refused it
struct tier_source
{
    id<MTLBuffer> buffer;
    size_t offset;
};

struct tier_matrix
{
    enum ggml_type type;
    int32_t n_in;
    int32_t n_out;
    size_t offset;      //In the layer's buffer
    size_t slot_bytes;
};

struct tier_layer
{
    struct tier * tier;
    int32_t n_slots;
    id<MTLBuffer> buffer;
    int n_first;                    //1: gate and up are one matrix of 2*n_ff rows, 2: they are apart
    struct tier_matrix first[2];
    struct tier_matrix down;
    struct tier_source from[3];     //Gate, up, down
};

struct tier_copy
{
    id<MTLBuffer> src;
    size_t src_offset;
    id<MTLBuffer> dst;
    size_t dst_offset;
    size_t size;
    bool ends;                      //The last one of an expert
};

//When the parts of one graph ran, in seconds on the card's clock
#define MAX_SPANS 128
struct tier_spans
{
    int n;                          //Blocks. The job behind the last one is bursts[n]
    id<MTLCommandBuffer> bursts[MAX_SPANS + 1];
    id<MTLCommandBuffer> hits[MAX_SPANS];   //Nil when the card had no hits
    double encoded[MAX_SPANS];
    double sent[MAX_SPANS];         //When the next burst was sent, so the misses were done
};

//Sums over graphs, in ms
struct tier_sides
{
    int n_graphs;
    int n_blocks;
    int n_hits_longer;
    int n_encoded_late;
    double encoded_late;
    double between;                 //From the end of a burst to the start of the next
    double hits;
    double misses;
    double start_delay;             //From sending a burst to its start, when the card was idle
    int n_start_delays;
    double worst_order;             //Above 0 the two clocks do not agree
    double as_if[4];                //The same as between, if the hits took a part of their time, see SCALES
    int n_as_if[4];
};

struct tier_times
{
    int n_graphs;
    int n_blocks;
    int n_picks;
    int n_misses;
    int n_waits;
    int n_shared;                   //Hits on an expert that an earlier token picked too
    int64_t start_us;
    int64_t encode_us;
    int64_t wait_us;
    int64_t misses_us;
    int64_t total_us;
    _Atomic int64_t burst_ns;       //On the card's own clock
    _Atomic int64_t hits_ns;
    _Atomic int64_t tail_ns;
};

struct tier
{
    int report_every;               //GGML_METAL_TIER_TIMES=N: a line every N graphs, 0 for none
    //GGML_METAL_TIER_TEST, never for real use: "slow" and "late" add long copies, "nowait" and "noafter" leave out a wait
    bool test_slow;
    bool test_late;
    id<MTLEvent> test_event;
    uint64_t test_value;
    bool test_nowait;
    bool test_all;
    bool test_noafter;
    int test_bad_copy;              //This batch of copies never ends
    bool test_early;                //That batch says first that it is done
    int test_stuck;                 //A job of this graph never ends, and waits stop after a second
    id<MTLEvent> test_never;
    id<MTLBuffer> slow_from;
    id<MTLBuffer> slow_to;
    int ops_at;                     //GGML_METAL_TIER_OPS=N: times every operation after graph N
    struct tier_spans spans;
    struct tier_sides sides;
    double start_delay;
    struct tier_times times[2][GGML_TIER_MAX_TOKENS + 1]; //Whole model, then graphs of one block (drafts)

    ggml_metal_device_t dev;
    ggml_metal_library_t lib;
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;      //The backend's own
    id<MTLCommandQueue> copy_queue;

    //The end of a graph signals n_graphs, the end of a batch of copies n_flushes
    id<MTLEvent> graph_done;
    id<MTLEvent> copies_done;
    uint64_t n_graphs;
    uint64_t n_flushes;
    id<MTLCommandBuffer> last_graph;
    id<MTLCommandBuffer> last_copies;
    NSMutableArray * sent_copies;   //Batches that have not been seen to end
    bool copies_failed;             //For good, as a slot may hold anything
    bool stuck;                     //For good, as nobody may wait for the card again

    struct tier_layer * layers;
    int n_layers;

    struct tier_copy * copies;
    int n_copies;
    int n_waiting;                  //Experts in copies
    bool flush_later;
    bool paced;                     //GGML_METAL_TIER_PACED=0 sends them all behind the first burst
    int max_copies;

    id<MTLBuffer> sent;             //Shared: input, picks and weights of the block at hand
    id<MTLBuffer> sum;
    id<MTLBuffer> slots;
    id<MTLBuffer> sums16;
    id<MTLBuffer> gate_up;
    id<MTLBuffer> mid;
    id<MTLBuffer> outs;

    struct tier_matrix probes[MAX_PROBES];
    bool probe_ok[MAX_PROBES];
    int n_probes;

    pthread_mutex_t mutex;          //Contexts that share the tier take turns
};

static struct ggml_metal_buffer_id at(id<MTLBuffer> buffer, size_t offset)
{
    return (struct ggml_metal_buffer_id) { (void *) buffer, offset };
}

static struct ggml_metal_buffer_id tensor_at(const struct ggml_tensor * t)
{
    ggml_backend_buffer_t buffer = t->view_src ? t->view_src->buffer : t->buffer;
    const struct ggml_metal_buffer_id res = ggml_metal_buffer_get_id(buffer->context, t);
    GGML_ASSERT(res.metal != NULL);
    return res;
}

//A failed copy leaves rubbish in a slot and nothing else would notice, so every batch is checked
static bool copies_ok(struct tier * tier)
{
    for (NSUInteger i = 0; i < [tier->sent_copies count]; )
    {
        id<MTLCommandBuffer> job = [tier->sent_copies objectAtIndex:i];
        const MTLCommandBufferStatus status = [job status];
        if (status < MTLCommandBufferStatusCompleted)
        {
            i++;
            continue;
        }
        if (status == MTLCommandBufferStatusError && !tier->copies_failed)
        {
            GGML_LOG_ERROR("%s: a copy of experts failed on the card: %s\n", __func__, [[job error].localizedDescription UTF8String]);
            tier->copies_failed = true;
        }
        [tier->sent_copies removeObjectAtIndex:i];
    }
    return !tier->copies_failed;
}

static bool in_range(const struct ggml_tier_layer * layer, const int32_t * ids, int n_picks)
{
    for (int i = 0; i < n_picks; i++)
    {
        if (ids[i] < 0 || ids[i] >= layer->n_expert)
        {
            GGML_LOG_ERROR("%s: the card picked expert %d of %d in layer %d\n", __func__, ids[i], layer->n_expert, layer->il);
            return false;
        }
    }
    return true;
}

static void dispatch(ggml_metal_encoder_t enc, size_t n_threads)
{
    ggml_metal_encoder_dispatch_threadgroups(enc, (int) ((n_threads + 63)/64), 1, 1, 64, 1, 1);
}

static void set_kernel(struct tier * tier, ggml_metal_encoder_t enc, const char * name)
{
    struct ggml_metal_pipeline_with_params pipeline = ggml_metal_library_get_pipeline(tier->lib, name);
    if (!pipeline.pipeline)
    {
        pipeline = ggml_metal_library_compile_pipeline(tier->lib, name, name, NULL);
    }
    ggml_metal_encoder_set_pipeline(enc, pipeline);
}

static bool encode_picks(struct tier * tier, ggml_metal_encoder_t enc, const struct ggml_metal_amd_picks * p)
{
    if (ggml_metal_amd_encode_picks(tier->lib, enc, p))
    {
        return true;
    }
    if (p->type != GGML_TYPE_F32)
    {
        return false;
    }
    uint32_t args[] = { p->n_in, p->n_out, p->n_picks, p->per_x };
    set_kernel(tier, enc, "kernel_tier_picks_f32");
    ggml_metal_encoder_set_bytes(enc, args, sizeof(args), 0);
    ggml_metal_encoder_set_buffer(enc, p->w, 1);
    ggml_metal_encoder_set_buffer(enc, p->x, 2);
    ggml_metal_encoder_set_buffer(enc, p->slots, 3);
    ggml_metal_encoder_set_buffer(enc, p->dst, 4);
    dispatch(enc, (size_t) p->n_out*p->n_picks);
    return true;
}

static void encode_send(struct tier * tier, ggml_metal_encoder_t enc, const struct ggml_tensor * op)
{
    uint32_t args[] = { ggml_nelements(op->src[0]), ggml_nelements(op->src[1]) };
    set_kernel(tier, enc, "kernel_tier_send");
    ggml_metal_encoder_set_bytes(enc, args, sizeof(args), 0);
    ggml_metal_encoder_set_buffer(enc, tensor_at(op->src[0]), 1);
    ggml_metal_encoder_set_buffer(enc, tensor_at(op->src[1]), 2);
    ggml_metal_encoder_set_buffer(enc, tensor_at(op->src[2]), 3);
    ggml_metal_encoder_set_buffer(enc, at(tier->sent, 0), 4);
    dispatch(enc, args[0] + args[1]);
}

static void encode_add(struct tier * tier, ggml_metal_encoder_t enc, const struct ggml_tensor * op, bool hits)
{
    uint32_t args[] = { ggml_nelements(op), hits };
    set_kernel(tier, enc, "kernel_tier_add");
    ggml_metal_encoder_set_bytes(enc, args, sizeof(args), 0);
    ggml_metal_encoder_set_buffer(enc, at(tier->sum, 0), 1);
    ggml_metal_encoder_set_buffer(enc, tensor_at(op), 2);
    dispatch(enc, args[0]);
}

static size_t bytes_of(const struct tier_matrix * m)
{
    return ggml_row_size(m->type, m->n_in)*m->n_out;
}

enum { STEP_SLOTS = 1, STEP_FIRST = 2, STEP_SWIGLU = 4, STEP_DOWN = 8, STEP_SUM = 16, STEP_ALL = 31 };

static void encode_steps(struct tier * tier, ggml_metal_encoder_t enc, const struct ggml_tier_layer * layer, int n_used, int n_tokens,
        struct ggml_metal_buffer_id x, struct ggml_metal_buffer_id ids, struct ggml_metal_buffer_id weights, struct ggml_metal_buffer_id dst, int steps)
{
    const struct tier_layer * card = layer->card;
    const int n_picks = n_used*n_tokens;

    //The table goes along with the job, so changing slot_of later cannot reach a running one
    if (steps & STEP_SLOTS)
    {
        uint32_t args[] = { n_picks, layer->n_expert };
        set_kernel(tier, enc, "kernel_tier_slots");
        ggml_metal_encoder_set_bytes(enc, args, sizeof(args), 0);
        ggml_metal_encoder_set_bytes(enc, layer->slot_of, layer->n_expert*sizeof(int32_t), 1);
        ggml_metal_encoder_set_buffer(enc, ids, 2);
        ggml_metal_encoder_set_buffer(enc, at(tier->slots, 0), 3);
        dispatch(enc, n_picks);
    }

    struct ggml_metal_amd_picks p = {0};
    p.n_picks = n_picks;
    p.xs = at(tier->sums16, 0);
    p.slots = at(tier->slots, 0);

    bool ok = true;
    for (int i = 0; i < card->n_first && (steps & STEP_FIRST); i++)
    {
        const struct tier_matrix * m = &card->first[i];
        p.type = m->type;
        p.n_in = m->n_in;
        p.n_out = m->n_out;
        p.per_x = n_used;
        p.w = at(card->buffer, m->offset);
        p.x = x;
        p.dst = at(tier->gate_up, (size_t) i*n_picks*m->n_out*sizeof(float));
        ok = ok && encode_picks(tier, enc, &p);
    }
    if (steps & STEP_SWIGLU)
    {
        uint32_t args[] = { layer->n_ff, n_picks, card->first[0].n_out, card->n_first == 1 ? layer->n_ff : n_picks*layer->n_ff };
        set_kernel(tier, enc, "kernel_tier_swiglu");
        ggml_metal_encoder_set_bytes(enc, args, sizeof(args), 0);
        ggml_metal_encoder_set_buffer(enc, at(tier->gate_up, 0), 1);
        ggml_metal_encoder_set_buffer(enc, at(tier->mid, 0), 2);
        dispatch(enc, (size_t) layer->n_ff*n_picks);
    }
    if (steps & STEP_DOWN)
    {
        p.type = card->down.type;
        p.n_in = card->down.n_in;
        p.n_out = card->down.n_out;
        p.per_x = 1;
        p.w = at(card->buffer, card->down.offset);
        p.x = at(tier->mid, 0);
        p.dst = at(tier->outs, 0);
        ok = ok && encode_picks(tier, enc, &p);
    }
    GGML_ASSERT(ok); //Init gives no slots to a layer without kernels
    if (steps & STEP_SUM)
    {
        uint32_t args[] = { layer->n_embd, n_tokens, n_used };
        set_kernel(tier, enc, "kernel_tier_sum");
        ggml_metal_encoder_set_bytes(enc, args, sizeof(args), 0);
        ggml_metal_encoder_set_buffer(enc, at(tier->outs, 0), 1);
        ggml_metal_encoder_set_buffer(enc, weights, 2);
        ggml_metal_encoder_set_buffer(enc, dst, 3);
        dispatch(enc, (size_t) layer->n_embd*n_tokens);
    }
}

static void encode_hits(struct tier * tier, ggml_metal_encoder_t enc, const struct ggml_tensor * op)
{
    encode_steps(tier, enc, ggml_tier_op_layer(op), op->src[1]->ne[0], op->src[1]->ne[1],
        tensor_at(op->src[0]), tensor_at(op->src[1]), tensor_at(op->src[2]), tensor_at(op), STEP_ALL);
}

static bool is_tier_op(const struct ggml_tensor * op)
{
    const char * id = ggml_internal_op_id(op);
    return id != NULL && strcmp(id, GGML_TIER_OP) == 0;
}

bool ggml_metal_tier_supports_op(ggml_metal_device_t dev, const struct ggml_tensor * op)
{
    if (!is_tier_op(op))
    {
        return false;
    }
    const struct tier_layer * card = ggml_tier_op_layer(op)->card;
    return card != NULL && card->tier->dev == dev &&
        op->type == GGML_TYPE_F32 && op->src[0]->type == GGML_TYPE_F32 && op->src[1]->type == GGML_TYPE_I32 && op->src[2]->type == GGML_TYPE_F32 &&
        ggml_is_contiguous(op) && ggml_is_contiguous(op->src[0]) && ggml_is_contiguous(op->src[1]) && ggml_is_contiguous(op->src[2]) &&
        op->src[1]->ne[0] <= GGML_TIER_MAX_USED && op->src[1]->ne[1] <= GGML_TIER_MAX_TOKENS;
}

bool ggml_metal_tier_has_op(const struct ggml_cgraph * gf)
{
    for (int i = 0; i < gf->n_nodes; ++i)
    {
        if (is_tier_op(gf->nodes[i]) && (gf->nodes[i]->flags & GGML_TENSOR_FLAG_COMPUTE))
        {
            return true;
        }
    }
    return false;
}

static int next_block(const struct ggml_cgraph * gf, int i)
{
    while (i < gf->n_nodes && !(is_tier_op(gf->nodes[i]) && (gf->nodes[i]->flags & GGML_TENSOR_FLAG_COMPUTE)))
    {
        i++;
    }
    return i;
}

static bool reads(const struct ggml_tensor * node, const struct ggml_tensor * t)
{
    if (node->view_src == t)
    {
        return true;
    }
    for (int i = 0; i < GGML_MAX_SRC; i++)
    {
        if (node->src[i] && (node->src[i] == t || node->src[i]->view_src == t))
        {
            return true;
        }
    }
    return false;
}

//The end of the nodes behind block i that do not need its result: they go with its hits
static int end_of_late_nodes(struct ggml_cgraph * gf, int i)
{
    const struct ggml_tensor * op = gf->nodes[i];
    const int end = next_block(gf, i + 1);
    int i1 = i + 1;
    while (i1 < end)
    {
        const int n = ggml_metal_fusion_max(gf, i1);
        for (int j = i1; j < i1 + n; j++)
        {
            if (j >= end || reads(gf->nodes[j], op))
            {
                return i1;
            }
        }
        i1 += n;
    }
    return end;
}

static void encode_nodes(struct ggml_metal_tier_run * run, id<MTLCommandBuffer> job, struct ggml_cgraph * gf, int i0, int i1)
{
    if (i0 >= i1)
    {
        return;
    }
    ggml_metal_op_t ops = ggml_metal_op_init(run->dev, job, gf, run->finfo, i0, i1, false, false, run->debug_graph);
    for (int i = 0; i < ggml_metal_op_n_nodes(ops); )
    {
        const int n = ggml_metal_op_encode(ops, i);
        if (n == 0)
        {
            break;
        }
        i += n;
    }
    ggml_metal_op_free(ops);
}

//Adds up the block before, does nodes i0 to i1, then sends what the block at i1 needs
static id<MTLCommandBuffer> encode_burst(struct tier * tier, struct ggml_metal_tier_run * run, struct ggml_cgraph * gf,
        const struct ggml_tensor * before, bool hits, int i0, int i1)
{
    id<MTLCommandBuffer> job = [tier->queue commandBufferWithUnretainedReferences];
    if (before)
    {
        ggml_metal_encoder_t enc = ggml_metal_encoder_init(job, false);
        encode_add(tier, enc, before, hits);
        ggml_metal_encoder_end_encoding(enc);
        ggml_metal_encoder_free(enc);
    }
    encode_nodes(run, job, gf, i0, i1);
    if (i1 < gf->n_nodes)
    {
        ggml_metal_encoder_t enc = ggml_metal_encoder_init(job, false);
        encode_send(tier, enc, gf->nodes[i1]);
        ggml_metal_encoder_end_encoding(enc);
        ggml_metal_encoder_free(enc);
    }
    return job;
}

//ggml_metal_synchronize checks and releases the job
static void commit(struct ggml_metal_tier_run * run, id<MTLCommandBuffer> job)
{
    [job commit];
    [job retain];
    [(NSMutableArray *) run->cmd_bufs_ext addObject:job];
    run->cmd_buf_last = (void *) job;
}

//Half a gigabyte, for tests
static void encode_long_copy(struct tier * tier, id<MTLCommandBuffer> job)
{
    id<MTLBlitCommandEncoder> blit = [job blitCommandEncoder];
    for (int i = 0; i < 8; i++)
    {
        [blit copyFromBuffer:tier->slow_from sourceOffset:0 toBuffer:tier->slow_to destinationOffset:0 size:[tier->slow_from length]];
    }
    [blit endEncoding];
}

//On the uptime clock, which stands still while the Mac sleeps
static bool wait_for(struct tier * tier, id<MTLCommandBuffer> job)
{
    MTLCommandBufferStatus status;
    uint64_t end = 0;
    for (uint32_t n = 1; (status = [job status]) < MTLCommandBufferStatusCompleted; n++)
    {
        if (n%4096 != 0)
        {
            continue;
        }
        const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        const int limit = tier->test_stuck > 0 ? 1 : MAX_WAIT_S;
        end = end == 0 ? now + limit*NSEC_PER_SEC : end;
        if (now > end)
        {
            GGML_LOG_ERROR("%s: a tiered block did not end on the card in %d s\n", __func__, limit);
            tier->stuck = true;
            return false;
        }
    }
    if (status == MTLCommandBufferStatusError)
    {
        GGML_LOG_ERROR("%s: a tiered block failed on the card: %s\n", __func__, [[job error].localizedDescription UTF8String]);
        return false;
    }
    return true;
}

static void keep(id<MTLCommandBuffer> * where, id<MTLCommandBuffer> job)
{
    [job retain];
    [*where release];
    *where = job;
}

static void add_card_time(struct tier * tier, id<MTLCommandBuffer> job, _Atomic int64_t * sum)
{
    if (tier->report_every > 0)
    {
        [job addCompletedHandler:^(id<MTLCommandBuffer> done) { atomic_fetch_add(sum, (int64_t) (([done GPUEndTime] - [done GPUStartTime])*1e9)); }];
    }
}

static void report(struct tier * tier, struct tier_times * t, bool one_block, int n_tokens)
{
    if (tier->report_every == 0 || t->n_graphs < tier->report_every)
    {
        return;
    }
    const double n = 1000.0*t->n_graphs;
    GGML_LOG_INFO("tier times: %s, %d tokens, %d graphs, %d blocks, %.1f%% hits, ms a graph: total %.2f = start %.2f, encode %.2f, wait %.2f, misses %.2f; card: bursts %.2f, hits %.2f, tail %.2f; %d waited for copies, %.1f%% of hits on an expert of an earlier token\n",
        one_block ? "draft" : "main", n_tokens, t->n_graphs, t->n_blocks/t->n_graphs, 100.0*(t->n_picks - t->n_misses)/t->n_picks, t->total_us/n, t->start_us/n, t->encode_us/n, t->wait_us/n, t->misses_us/n,
        atomic_exchange(&t->burst_ns, 0)/n/1000, atomic_exchange(&t->hits_ns, 0)/n/1000, atomic_exchange(&t->tail_ns, 0)/n/1000, t->n_waits, 100.0*t->n_shared/MAX(1, t->n_picks - t->n_misses));
    t->n_graphs = t->n_blocks = t->n_picks = t->n_misses = t->n_waits = t->n_shared = 0;
    t->start_us = t->encode_us = t->wait_us = t->misses_us = t->total_us = 0;
}

static const double SCALES[4] = { 1.0, 0.75, 0.5, 0.25 };

static double card_clock(void)
{
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW)/1e9;
}

static void drop_spans(struct tier_spans * spans)
{
    for (int k = 0; k <= spans->n; k++)
    {
        [spans->bursts[k] release];
        spans->bursts[k] = nil;
    }
    for (int k = 0; k < spans->n; k++)
    {
        [spans->hits[k] release];
        spans->hits[k] = nil;
    }
    spans->n = 0;
}

//Which side each layer waited for: the card's hits or the processor's misses
static void look_at_spans(struct tier * tier)
{
    struct tier_spans * spans = &tier->spans;
    struct tier_sides * sides = &tier->sides;
    if (spans->n > 0 && [spans->bursts[spans->n] status] == MTLCommandBufferStatusCompleted)
    {
        for (int k = 0; k < spans->n; k++)
        {
            const double end = [spans->bursts[k] GPUEndTime];
            const double next = [spans->bursts[k + 1] GPUStartTime];
            sides->worst_order = MAX(sides->worst_order, 1000*(spans->sent[k] - next));
            sides->n_encoded_late += spans->encoded[k] > end;
            sides->encoded_late += 1000*MAX(0, spans->encoded[k] - end);
            if (spans->hits[k] == nil)
            {
                continue;
            }
            const double hits = 1000*([spans->hits[k] GPUEndTime] - end);
            const double misses = 1000*(spans->sent[k] - end);
            if (misses > hits)
            {
                sides->start_delay += 1000*(next - spans->sent[k]);
                sides->n_start_delays++;
                tier->start_delay = sides->start_delay/sides->n_start_delays;
            }
            sides->n_blocks++;
            sides->n_hits_longer += hits >= misses;
            sides->between += 1000*(next - end);
            sides->hits += hits;
            sides->misses += misses;
            for (int i = 0; i < 4; i++)
            {
                sides->as_if[i] += MAX(hits*SCALES[i], misses + tier->start_delay);
                sides->n_as_if[i] += hits*SCALES[i] >= misses + tier->start_delay;
            }
        }
        sides->n_graphs++;
    }
    drop_spans(spans);
}

static void report_sides(struct tier * tier)
{
    struct tier_sides * s = &tier->sides;
    if (s->n_graphs < tier->report_every || s->n_blocks == 0)
    {
        return;
    }
    const double n = s->n_graphs;
    GGML_LOG_INFO("tier layers: %d graphs, ms a graph: from burst to burst %.2f, hits %.2f, misses %.2f, start delay %.3f each; hits longer in %.1f%% of layers; encoded late in %.1f%%, by %.2f; clocks %s (%.3f)\n",
        s->n_graphs, s->between/n, s->hits/n, s->misses/n, tier->start_delay, 100.0*s->n_hits_longer/s->n_blocks,
        100.0*s->n_encoded_late/s->n_blocks, s->encoded_late/n, s->worst_order > 0.01 ? "DISAGREE" : "agree", s->worst_order);
    GGML_LOG_INFO("tier layers: worked out with hits at 100, 75, 50, 25%% of their time: from burst to burst %.2f, %.2f, %.2f, %.2f; hits longer in %.1f, %.1f, %.1f, %.1f%%\n",
        s->as_if[0]/n, s->as_if[1]/n, s->as_if[2]/n, s->as_if[3]/n,
        100.0*s->n_as_if[0]/s->n_blocks, 100.0*s->n_as_if[1]/s->n_blocks, 100.0*s->n_as_if[2]/s->n_blocks, 100.0*s->n_as_if[3]/s->n_blocks);
    memset(s, 0, sizeof(*s));
}

static bool has_slots(const struct ggml_tier_layer * layer)
{
    const struct tier_layer * card = layer->card;
    if (card->n_slots == 0)
    {
        return false;
    }
    for (int i = 0; i < layer->n_expert; i++)
    {
        if (layer->slot_of[i] >= 0)
        {
            return true;
        }
    }
    return false;
}

//GGML_METAL_TIER_OPS=N: times each group of nodes 1 and 9 times over. Graphs after that give wrong results

#define OPS_REPEATS 9

struct tier_op_time
{
    char name[128];
    int count;
    double ms;
};

static int by_time(const void * a, const void * b)
{
    const double x = ((const struct tier_op_time *) a)->ms;
    const double y = ((const struct tier_op_time *) b)->ms;
    return x < y ? 1 : x > y ? -1 : 0;
}

static void add_time(struct tier_op_time * list, int * n, int max, const char * name, double ms)
{
    int i = 0;
    while (i < *n && strcmp(list[i].name, name) != 0)
    {
        i++;
    }
    if (i == *n)
    {
        if (i == max)
        {
            return;
        }
        snprintf(list[i].name, sizeof(list[i].name), "%s", name);
        list[i].count = 0;
        list[i].ms = 0;
        (*n)++;
    }
    list[i].count++;
    list[i].ms += ms;
}

static double time_nodes(struct tier * tier, struct ggml_metal_tier_run * run, struct ggml_cgraph * gf, int i0, int i1, int repeats, int warm)
{
    double res = 0;
    @autoreleasepool
    {
        //A large product runs first, as a card that comes from a pause is slow
        if (warm >= 0)
        {
            id<MTLCommandBuffer> before = [tier->queue commandBuffer];
            encode_nodes(run, before, gf, warm, warm + 1);
            [before commit];
        }
        id<MTLCommandBuffer> job = [tier->queue commandBuffer];
        ggml_metal_op_t ops = ggml_metal_op_init(run->dev, job, gf, run->finfo, i0, i1, false, false, 0);
        const int n = ggml_metal_op_n_nodes(ops);
        for (int k = 0; k < repeats; k++)
        {
            for (int i = 0; i < n; )
            {
                const int done = ggml_metal_op_encode(ops, i);
                i += MAX(1, done);
            }
        }
        ggml_metal_op_free(ops);
        if (n > 0)
        {
            [job commit];
            [job waitUntilCompleted];
            res = ([job GPUEndTime] - [job GPUStartTime])*1000;
        }
    }
    return res;
}

static void time_hits(struct tier * tier, struct ggml_metal_tier_run * run, struct ggml_cgraph * gf, int warm, int n_tokens)
{
    static const struct { int step; const char * name; } steps[] =
    {
        { STEP_ALL, "all steps" }, { STEP_SLOTS, "look-up" }, { STEP_FIRST, "gate and up" }, { STEP_SWIGLU, "swiglu" }, { STEP_DOWN, "down" }, { STEP_SUM, "sum" },
    };
    enum { MAX_NAMES = 64 };
    struct tier_op_time * by_format = calloc(MAX_NAMES, sizeof(struct tier_op_time));
    int n_formats = 0;
    for (int k = 0; k < 6; k++)
    {
        double ms = 0;
        int n_picks = 0;
        for (int i = next_block(gf, 0); i < gf->n_nodes; i = next_block(gf, i + 1))
        {
            const struct ggml_tier_layer * layer = ggml_tier_op_layer(gf->nodes[i]);
            const struct tier_layer * card = layer->card;
            const int n_used = gf->nodes[i]->src[1]->ne[0];
            const int n = n_used*n_tokens;
            if (card->n_slots <= 0)
            {
                continue;
            }
            double took[2];
            for (int r = 0; r < 2; r++)
            {
                @autoreleasepool
                {
                    id<MTLCommandBuffer> before = [tier->queue commandBuffer];
                    encode_nodes(run, before, gf, warm, warm + 1);
                    [before commit];
                    id<MTLCommandBuffer> job = [tier->queue commandBuffer];
                    id<MTLBuffer> slots = [tier->device newBufferWithLength:n*sizeof(int32_t) options:MTLResourceStorageModeShared];
                    id<MTLBuffer> x = [tier->device newBufferWithLength:n_tokens*(size_t) layer->n_embd*sizeof(float) options:MTLResourceStorageModePrivate];
                    id<MTLBuffer> dst = [tier->device newBufferWithLength:n_tokens*(size_t) layer->n_embd*sizeof(float) options:MTLResourceStorageModePrivate];
                    for (int j = 0; j < n; j++)
                    {
                        ((int32_t *) [slots contents])[j] = (j*7 + i)%card->n_slots;
                    }
                    id<MTLBlitCommandEncoder> blit = [job blitCommandEncoder];
                    [blit fillBuffer:x range:NSMakeRange(0, [x length]) value:0];
                    [blit copyFromBuffer:slots sourceOffset:0 toBuffer:tier->slots destinationOffset:0 size:[slots length]];
                    [blit endEncoding];
                    ggml_metal_encoder_t enc = ggml_metal_encoder_init(job, false);
                    for (int j = 0; j < (r ? OPS_REPEATS : 1); j++)
                    {
                        //The look-up is left out: it is too short to matter and would leave few hits
                        const int step = steps[k].step == STEP_ALL ? STEP_ALL & ~STEP_SLOTS : steps[k].step;
                        encode_steps(tier, enc, layer, n_used, n_tokens, at(x, 0), at(slots, 0), at(x, 0), at(dst, 0), step);
                    }
                    ggml_metal_encoder_end_encoding(enc);
                    ggml_metal_encoder_free(enc);
                    [job commit];
                    [job waitUntilCompleted];
                    [slots release];
                    [x release];
                    [dst release];
                    took[r] = ([job GPUEndTime] - [job GPUStartTime])*1000;
                }
            }
            const double one = (took[1] - took[0])/(OPS_REPEATS - 1);
            ms += one;
            n_picks += n;
            if (steps[k].step == STEP_FIRST || steps[k].step == STEP_DOWN)
            {
                const struct tier_matrix * m = steps[k].step == STEP_DOWN ? &card->down : &card->first[0];
                const size_t bytes = steps[k].step == STEP_DOWN ? bytes_of(m) : bytes_of(m) + (card->n_first == 2 ? bytes_of(&card->first[1]) : 0);
                char name[128];
                snprintf(name, sizeof(name), "%-11s %s%s%s %dx%d, %.3f MB a pick", steps[k].name, ggml_type_name(m->type),
                    steps[k].step == STEP_FIRST && card->n_first == 2 ? " and " : "", steps[k].step == STEP_FIRST && card->n_first == 2 ? ggml_type_name(card->first[1].type) : "",
                    m->n_in, m->n_out, bytes/1e6);
                add_time(by_format, &n_formats, MAX_NAMES, name, 1000*one/n);
            }
        }
        if (n_picks > 0)
        {
            GGML_LOG_INFO("tier hits: %d tokens, %-11s %7.3f ms, %6.2f us a pick\n", n_tokens, steps[k].name, ms, 1000*ms/n_picks);
        }
    }
    for (int i = 0; i < n_formats; i++)
    {
        GGML_LOG_INFO("tier hits: %d tokens, %3d blocks, %6.2f us a pick, %s\n", n_tokens, by_format[i].count, by_format[i].ms/by_format[i].count, by_format[i].name);
    }
    free(by_format);
}

static void time_ops(struct tier * tier, struct ggml_metal_tier_run * run, struct ggml_cgraph * gf)
{
    enum { MAX_NAMES = 512 };
    struct tier_op_time * by_op = calloc(MAX_NAMES, sizeof(struct tier_op_time));
    struct tier_op_time * by_shape = calloc(MAX_NAMES, sizeof(struct tier_op_time));
    int n_ops = 0;
    int n_shapes = 0;
    double sum[2] = { 0, 0 };   //In the bursts and the tail, then beside the hits
    int groups[2] = { 0, 0 };
    int late_until = 0;
    int warm = -1;
    for (int i = 0; i < gf->n_nodes; i++)
    {
        const struct ggml_tensor * node = gf->nodes[i];
        if (node->op == GGML_OP_MUL_MAT && !is_tier_op(node) && (warm < 0 || ggml_nbytes(node->src[0]) > ggml_nbytes(gf->nodes[warm]->src[0])))
        {
            warm = i;
        }
    }
    if (warm >= 0)
    {
        time_hits(tier, run, gf, warm, 1);
        time_hits(tier, run, gf, warm, 4);
    }
    for (int i = 0; i < gf->n_nodes; )
    {
        const struct ggml_tensor * node = gf->nodes[i];
        if (is_tier_op(node))
        {
            late_until = end_of_late_nodes(gf, i);
            i++;
            continue;
        }
        const int n = ggml_metal_fusion_max(gf, i);
        if (!ggml_op_is_empty(node->op) && !ggml_is_empty(node))
        {
            const double once = time_nodes(tier, run, gf, i, i + n, 1, warm);
            const double ms = (time_nodes(tier, run, gf, i, i + n, OPS_REPEATS, warm) - once)/(OPS_REPEATS - 1);
            const bool late = i < late_until;
            char op[64];
            char shape[128];
            const struct ggml_tensor * a = node->src[0] ? node->src[0] : node;
            snprintf(op, sizeof(op), "%s%s", ggml_op_desc(node), n > 1 ? " (group)" : "");
            snprintf(shape, sizeof(shape), "%s %s [%d,%d,%d] to [%d,%d,%d], %d nodes%s", ggml_op_desc(node), ggml_type_name(a->type),
                (int) a->ne[0], (int) a->ne[1], (int) a->ne[2], (int) node->ne[0], (int) node->ne[1], (int) node->ne[2], n, late ? ", late" : "");
            add_time(by_op, &n_ops, MAX_NAMES, op, ms);
            add_time(by_shape, &n_shapes, MAX_NAMES, shape, ms);
            sum[late] += ms;
            groups[late]++;
        }
        i += n;
    }
    qsort(by_op, n_ops, sizeof(by_op[0]), by_time);
    qsort(by_shape, n_shapes, sizeof(by_shape[0]), by_time);
    GGML_LOG_INFO("tier ops: bursts and tail %.2f ms in %d groups, beside the hits %.2f ms in %d groups\n", sum[0], groups[0], sum[1], groups[1]);
    for (int i = 0; i < n_ops; i++)
    {
        GGML_LOG_INFO("tier ops: %8.3f ms %5d x %s\n", by_op[i].ms, by_op[i].count, by_op[i].name);
    }
    for (int i = 0; i < MIN(n_shapes, 60); i++)
    {
        GGML_LOG_INFO("tier shapes: %8.3f ms %5d x %7.1f us %s\n", by_shape[i].ms, by_shape[i].count, 1000*by_shape[i].ms/by_shape[i].count, by_shape[i].name);
    }
    free(by_op);
    free(by_shape);
}

static void tier_flush(void * handle);
static void send_copies(struct tier * tier, int n_experts);

//A copy costs the graph its full time unless the card is idle, so this sends what fits while the misses run
//At least n_missing go out, or an empty tier would stay empty for ever
static void send_what_fits(struct tier * tier, const struct ggml_tier_layer * layer, bool hits, const int32_t * ids, int n_picks, int n_missing)
{
    //Fixed and not measured as it runs, so that the same text always gets the same slots
    const int miss_us = 72;
    const int copy_us = 320;
    int n_misses = 0;
    for (int i = 0; i < n_picks; i++)
    {
        n_misses += !hits || layer->slot_of[ids[i]] < 0;
    }
    const int hits_us = hits ? 550 + 8*(n_picks - n_misses) : 0;
    const int idle_us = MAX(0, n_misses*miss_us - hits_us);
    const int n = MAX(n_missing, tier->test_all ? 1 + tier->n_waiting/8 : (idle_us + copy_us/2)/copy_us);
    if (n > 0)
    {
        send_copies(tier, MIN(n, tier->n_waiting));
    }
}

static enum ggml_status compute(struct tier * tier, struct ggml_metal_tier_run * run, struct ggml_cgraph * gf)
{
    const int64_t t_start = ggml_time_us();
    if (tier->stuck || !copies_ok(tier))
    {
        return GGML_STATUS_FAILED;
    }
    ggml_metal_device_rsets_keep_alive(run->dev);
    look_at_spans(tier);
    report_sides(tier);

    //Copies still under way hold up the first hit job, not the burst before it
    bool copies_running = tier->last_copies && [tier->last_copies status] < MTLCommandBufferStatusCompleted;
    const uint64_t running = tier->n_flushes; //Not those that this graph sends
    const int n_waiting = tier->n_waiting;

    int block = next_block(gf, 0);
    const bool one_block = next_block(gf, block + 1) >= gf->n_nodes;
    struct tier_times * times = &tier->times[one_block][gf->nodes[block]->src[1]->ne[1]];
    id<MTLCommandBuffer> burst = encode_burst(tier, run, gf, NULL, false, 0, block);
    times->start_us += ggml_time_us() - t_start;
    while (block < gf->n_nodes)
    {
        const struct ggml_tensor * op = gf->nodes[block];
        const struct ggml_tier_layer * layer = ggml_tier_op_layer(op);
        const int n_used = op->src[1]->ne[0];
        const int n_tokens = op->src[1]->ne[1];

        const int64_t t0 = ggml_time_us();
        add_card_time(tier, burst, &times->burst_ns);
        commit(run, burst);

        //Safe here, as nothing in this graph reads these slots. Drafts are too short for it
        if (tier->flush_later && !one_block && !tier->paced)
        {
            tier_flush(tier);
        }

        const bool spans = tier->report_every > 0 && tier->spans.n < MAX_SPANS && next_block(gf, next_block(gf, 0) + 1) < gf->n_nodes;
        if (spans)
        {
            tier->spans.bursts[tier->spans.n] = [burst retain];
        }

        const bool hits = has_slots(layer);
        const int late = end_of_late_nodes(gf, block);
        if (hits || late > block + 1)
        {
            const bool delay = tier->test_late && hits && next_block(gf, block + 1) >= gf->n_nodes;
            if (delay)
            {
                id<MTLCommandBuffer> copy = [tier->queue commandBuffer];
                encode_long_copy(tier, copy);
                [copy encodeSignalEvent:tier->test_event value:++tier->test_value];
                [copy commit];
            }
            id<MTLCommandBuffer> job = [tier->queue commandBufferWithUnretainedReferences];
            if (delay)
            {
                [job encodeWaitForEvent:tier->test_event value:tier->test_value];
            }
            if (hits)
            {
                //Tests pass without this wait on AMD cards, but Metal promises no order and it fails on Apple ones
                if (copies_running && !tier->test_nowait)
                {
                    [job encodeWaitForEvent:tier->copies_done value:running];
                    copies_running = false;
                    times->n_waits++;
                }
                ggml_metal_encoder_t enc = ggml_metal_encoder_init(job, false);
                encode_hits(tier, enc, op);
                ggml_metal_encoder_end_encoding(enc);
                ggml_metal_encoder_free(enc);
            }
            if (tier->test_stuck > 0 && tier->n_graphs + 1 == (uint64_t) tier->test_stuck)
            {
                [job encodeWaitForEvent:tier->test_never value:1];
            }
            encode_nodes(run, job, gf, block + 1, late);
            add_card_time(tier, job, &times->hits_ns);
            commit(run, job);
            if (spans && hits)
            {
                tier->spans.hits[tier->spans.n] = [job retain];
            }
        }

        const int next = next_block(gf, late);
        id<MTLCommandBuffer> next_burst = encode_burst(tier, run, gf, op, hits, late, next);

        const int64_t t1 = ggml_time_us();
        if (spans)
        {
            tier->spans.encoded[tier->spans.n] = card_clock();
        }
        if (!wait_for(tier, burst))
        {
            return GGML_STATUS_FAILED;
        }
        const int64_t t2 = ggml_time_us();
        const float * x = [tier->sent contents];
        const int32_t * ids = (const int32_t *) (x + ggml_nelements(op->src[0]));
        const float * weights = (const float *) (ids + n_used*n_tokens);
        if (!in_range(layer, ids, n_used*n_tokens))
        {
            return GGML_STATUS_FAILED;
        }
        if (tier->flush_later && !one_block && tier->paced)
        {
            //At least 4 experts a graph, 12 with one token: from a replay of a real answer
            const int floor = next < gf->n_nodes ? 0 : n_tokens == 1 ? 12 : 4;
            send_what_fits(tier, layer, hits, ids, n_used*n_tokens, floor - (n_waiting - tier->n_waiting));
        }
        const int n_misses = layer->misses(layer, x, ids, weights, n_used, n_tokens, !hits, [tier->sum contents]);
        if (n_misses < 0)
        {
            return GGML_STATUS_FAILED;
        }

        times->n_blocks++;
        times->n_picks += n_used*n_tokens;
        times->n_misses += n_misses;
        for (int i = n_used; i < n_used*n_tokens && hits && tier->report_every > 0; i++)
        {
            for (int j = 0; j < i - i%n_used; j++)
            {
                if (ids[j] == ids[i] && layer->slot_of[ids[i]] >= 0)
                {
                    times->n_shared++;
                    break;
                }
            }
        }
        times->encode_us += t1 - t0;
        times->wait_us += t2 - t1;
        times->misses_us += ggml_time_us() - t2;

        burst = next_burst;
        block = next;
        if (spans)
        {
            tier->spans.sent[tier->spans.n++] = card_clock();
        }
    }

    //A copy that is only seen to fail after this fails the next graph
    if (!copies_ok(tier))
    {
        return GGML_STATUS_FAILED;
    }
    [burst encodeSignalEvent:tier->graph_done value:++tier->n_graphs];
    add_card_time(tier, burst, &times->tail_ns);
    commit(run, burst);
    keep(&tier->last_graph, burst);
    if (tier->spans.n > 0)
    {
        tier->spans.bursts[tier->spans.n] = [burst retain];
    }
    times->n_graphs++;
    times->total_us += ggml_time_us() - t_start;
    report(tier, times, one_block, (int) (times - tier->times[one_block]));
    if (tier->ops_at > 0 && tier->n_graphs == (uint64_t) tier->ops_at)
    {
        [burst waitUntilCompleted];
        time_ops(tier, run, gf);
    }
    return GGML_STATUS_SUCCESS;
}

enum ggml_status ggml_metal_tier_graph_compute(struct ggml_metal_tier_run * run, struct ggml_cgraph * gf)
{
    const struct tier_layer * card = ggml_tier_op_layer(gf->nodes[next_block(gf, 0)])->card;
    struct tier * tier = card->tier;

    enum ggml_status res;
    pthread_mutex_lock(&tier->mutex);
    @autoreleasepool
    {
        res = compute(tier, run, gf);
        run->stuck = tier->stuck;
    }
    pthread_mutex_unlock(&tier->mutex);
    return res;
}

//System memory that the card reads in place, as whole pages around the matrix
static struct tier_source source_of(struct tier * tier, const struct ggml_tier_mat * m, int32_t n_expert)
{
    const size_t page = sysconf(_SC_PAGESIZE);
    const uintptr_t first = (uintptr_t) m->data & ~(page - 1);
    const uintptr_t end = ((uintptr_t) m->data + (n_expert - 1)*m->nb_expert + m->n_out*m->nb_row + page - 1) & ~(page - 1);
    struct tier_source res = { nil, (uintptr_t) m->data - first };
    if (end - first <= [tier->device maxBufferLength])
    {
        res.buffer = [tier->device newBufferWithBytesNoCopy:(void *) first length:end - first options:MTLResourceStorageModeShared deallocator:nil];
    }
    return res;
}

static bool has_kernel(struct tier * tier, const struct tier_matrix * m)
{
    for (int i = 0; i < tier->n_probes; i++)
    {
        const struct tier_matrix * known = &tier->probes[i];
        if (known->type == m->type && known->n_in == m->n_in && known->n_out == m->n_out)
        {
            return tier->probe_ok[i];
        }
    }
    bool res;
    //A queue holds 64 unfinished jobs and then blocks for ever, so this one, which is never sent, has to go at once
    @autoreleasepool
    {
        id<MTLCommandBuffer> job = [tier->queue commandBuffer];
        ggml_metal_encoder_t enc = ggml_metal_encoder_init(job, false);
        struct ggml_metal_amd_picks p = {0};
        p.type = m->type;
        p.n_in = m->n_in;
        p.n_out = m->n_out;
        p.n_picks = 1;
        p.per_x = 1;
        p.w = at(tier->outs, 0);
        p.x = at(tier->outs, 0);
        p.xs = at(tier->sums16, 0);
        p.slots = at(tier->slots, 0);
        p.dst = at(tier->outs, 0);
        res = encode_picks(tier, enc, &p);
        ggml_metal_encoder_end_encoding(enc);
        ggml_metal_encoder_free(enc);
    }
    if (tier->n_probes < MAX_PROBES)
    {
        tier->probes[tier->n_probes] = *m;
        tier->probe_ok[tier->n_probes++] = res;
    }
    return res;
}

static size_t slot_bytes(const struct tier_layer * card)
{
    return (card->n_first == 0 ? 0 : bytes_of(&card->first[0]) + (card->n_first == 2 ? bytes_of(&card->first[1]) : 0)) + bytes_of(&card->down);
}

//Sets where each matrix lies in the layer's buffer, and returns the size of all
static size_t layer_bytes(struct tier_layer * card, int32_t n_slots)
{
    size_t size = 0;
    struct tier_matrix * all[] = { &card->first[0], card->n_first == 2 ? &card->first[1] : NULL, &card->down };
    for (int i = 0; i < 3; i++)
    {
        if (all[i])
        {
            all[i]->slot_bytes = bytes_of(all[i]);
            all[i]->offset = size;
            size = GGML_PAD(size + n_slots*all[i]->slot_bytes, 256);
        }
    }
    return size;
}

static void tier_promote(void * handle, const struct ggml_tier_layer * layer, int32_t expert, int32_t slot);
static void tier_free(void * handle)
{
    struct tier * tier = handle;
    if (tier->stuck)
    {
        return; //The card may still use all of it
    }
    [tier->last_graph waitUntilCompleted];
    [tier->last_copies waitUntilCompleted];
    [tier->last_graph release];
    [tier->last_copies release];
    [tier->sent_copies release];
    drop_spans(&tier->spans);
    for (int i = 0; i < tier->n_layers; i++)
    {
        [tier->layers[i].buffer release];
        for (int k = 0; k < 3; k++)
        {
            [tier->layers[i].from[k].buffer release];
        }
    }
    for (int i = 0; i < tier->n_copies; i++)
    {
        [tier->copies[i].src release];
    }
    [tier->sent release];
    [tier->sum release];
    [tier->slots release];
    [tier->sums16 release];
    [tier->gate_up release];
    [tier->mid release];
    [tier->outs release];
    [tier->graph_done release];
    [tier->copies_done release];
    [tier->copy_queue release];
    [tier->slow_from release];
    [tier->slow_to release];
    [tier->test_event release];
    [tier->test_never release];
    pthread_mutex_destroy(&tier->mutex);
    free(tier->copies);
    free(tier->layers);
    free(tier);
}

//3 for "name", N for "name=N", 0 without it
static int number_after(const char * text, const char * name)
{
    const char * at = strstr(text, name);
    return !at ? 0 : at[strlen(name)] == '=' ? atoi(at + strlen(name) + 1) : 3;
}

static void * tier_init(ggml_backend_dev_t dev, struct ggml_tier_layer ** layers, int n_layers, size_t size, int32_t * n_slots)
{
    int n_embd = 0;
    int n_ff = 0;
    for (int i = 0; i < n_layers; i++)
    {
        n_embd = MAX(n_embd, layers[i]->n_embd);
        n_ff = MAX(n_ff, layers[i]->n_ff);
        n_slots[i] = 0;
    }

    struct tier * tier = calloc(1, sizeof(struct tier));
    pthread_mutex_init(&tier->mutex, NULL);
    tier->report_every = getenv("GGML_METAL_TIER_TIMES") ? atoi(getenv("GGML_METAL_TIER_TIMES")) : 0;
    tier->paced = !getenv("GGML_METAL_TIER_PACED") || atoi(getenv("GGML_METAL_TIER_PACED")) != 0;
    tier->ops_at = getenv("GGML_METAL_TIER_OPS") ? atoi(getenv("GGML_METAL_TIER_OPS")) : 0;
    tier->dev = dev->context;
    tier->lib = ggml_metal_device_get_library(tier->dev);
    tier->device = ggml_metal_device_get_obj(tier->dev);
    tier->queue = ggml_metal_device_get_queue(tier->dev);
    tier->copy_queue = [tier->device newCommandQueue];
    tier->graph_done = [tier->device newEvent];
    tier->copies_done = [tier->device newEvent];
    tier->n_layers = n_layers;
    tier->sent_copies = [[NSMutableArray alloc] init];
    tier->layers = calloc(n_layers, sizeof(struct tier_layer));

    const MTLResourceOptions shared = MTLResourceStorageModeShared;
    const MTLResourceOptions private = MTLResourceStorageModePrivate;
    MTLResourceOptions slots_options = private;
    const char * test = getenv("GGML_METAL_TIER_TEST");
    if (test)
    {
        tier->test_nowait = strstr(test, "nowait") != NULL;
        tier->test_all = strstr(test, "all") != NULL;
        tier->test_noafter = strstr(test, "noafter") != NULL;
        tier->test_slow = strstr(test, "slow") != NULL;
        tier->test_late = strstr(test, "late") != NULL;
        tier->test_bad_copy = number_after(test, "badcopy");
        tier->test_early = strstr(test, "early") != NULL;
        tier->test_stuck = number_after(test, "stuck");
        tier->test_event = [tier->device newEvent];
        tier->test_never = [tier->device newEvent];
        //Hazard tracking would hide a missing wait
        const bool untracked = strstr(test, "untracked") || ((tier->test_nowait || tier->test_noafter) && !strstr(test, "tracked"));
        slots_options |= untracked ? MTLResourceHazardTrackingModeUntracked : 0;
        if (tier->test_slow || tier->test_late)
        {
            tier->slow_from = [tier->device newBufferWithLength:64 << 20 options:shared];
            tier->slow_to = [tier->device newBufferWithLength:64 << 20 options:private];
        }
        GGML_LOG_WARN("%s: GGML_METAL_TIER_TEST is on, never for real use: %s\n", __func__, test);
    }
    tier->sent = [tier->device newBufferWithLength:(GGML_TIER_MAX_TOKENS*(size_t) n_embd + 2*MAX_PICKS)*4 options:shared];
    tier->sum = [tier->device newBufferWithLength:GGML_TIER_MAX_TOKENS*(size_t) n_embd*4 options:shared];
    tier->slots = [tier->device newBufferWithLength:MAX_PICKS*4 options:private];
    tier->sums16 = [tier->device newBufferWithLength:MAX_PICKS*(size_t) (MAX(n_embd, n_ff)/16 + 1)*4 options:private];
    tier->gate_up = [tier->device newBufferWithLength:MAX_PICKS*(size_t) n_ff*2*4 options:private];
    tier->mid = [tier->device newBufferWithLength:MAX_PICKS*(size_t) n_ff*4 options:private];
    tier->outs = [tier->device newBufferWithLength:MAX_PICKS*(size_t) n_embd*4 options:private];
    if (!tier->copy_queue || !tier->graph_done || !tier->copies_done ||
        !tier->sent || !tier->sum || !tier->slots || !tier->sums16 || !tier->gate_up || !tier->mid || !tier->outs)
    {
        GGML_LOG_ERROR("%s: no memory for the tier's own buffers\n", __func__);
        tier_free(tier);
        return NULL;
    }

    //Every layer gets the same number of slots, whatever the size of its experts
    size_t round_bytes = 0;
    @autoreleasepool
    {
        for (int i = 0; i < n_layers; i++)
        {
            const struct ggml_tier_layer * l = layers[i];
            struct tier_layer * card = &tier->layers[i];
            card->tier = tier;
            const struct tier_matrix gate = { l->gate.type, l->n_embd, l->n_ff, 0, 0 };
            const struct tier_matrix up = { l->up.type, l->n_embd, l->n_ff, 0, 0 };
            card->first[0] = gate;
            card->first[1] = up;
            card->n_first = gate.type == up.type ? 1 : 2;
            if (card->n_first == 1)
            {
                card->first[0].n_out = 2*l->n_ff;
            }
            card->down = (struct tier_matrix) { l->down.type, l->n_ff, l->n_embd, 0, 0 };

            const bool ok = has_kernel(tier, &card->first[0]) && (card->n_first == 1 || has_kernel(tier, &card->first[1])) && has_kernel(tier, &card->down);
            //setBytes takes no more than 4 KiB
            if (ok && l->n_expert*sizeof(int32_t) <= 4096)
            {
                round_bytes += slot_bytes(card);
                card->n_slots = -1;
            }
        }
    }

    size_t used = 0;
    int n_with = 0;
    for (int i = 0; i < n_layers; i++)
    {
        struct ggml_tier_layer * l = layers[i];
        struct tier_layer * card = &tier->layers[i];
        const bool suits = card->n_slots < 0;
        if (suits)
        {
            card->n_slots = MIN(size/round_bytes, (size_t) l->n_expert);
            if (card->n_slots > 0)
            {
                const size_t bytes = layer_bytes(card, card->n_slots);
                card->buffer = [tier->device newBufferWithLength:bytes options:slots_options];
                if (!card->buffer)
                {
                    GGML_LOG_WARN("%s: no card memory for layer %d of the tier\n", __func__, l->il);
                    card->n_slots = 0;
                }
                else
                {
                    used += bytes;
                    n_with++;
                    card->from[0] = source_of(tier, &l->gate, l->n_expert);
                    card->from[1] = source_of(tier, &l->up, l->n_expert);
                    card->from[2] = source_of(tier, &l->down, l->n_expert);
                }
            }
        }
        l->card = card;
        n_slots[i] = suits ? card->n_slots : -1;
    }
    GGML_LOG_INFO("%s: %d of %d layers have slots on the card, %d in the first, %.0f MiB\n", __func__, n_with, n_layers, MAX(n_slots[0], 0), used/1048576.0);

    //For tests: GGML_METAL_TIER_FILL=N puts experts 0 to N-1 of each layer in the tier
    const char * fill = getenv("GGML_METAL_TIER_FILL");
    if (fill)
    {
        for (int i = 0; i < n_layers; i++)
        {
            for (int e = 0; e < MIN(atoi(fill), n_slots[i]); e++)
            {
                //Not slot e for expert e, so that a mix-up of the two shows
                const int slot = n_slots[i] - 1 - e;
                tier_promote(tier, layers[i], e, slot);
                layers[i]->slot_of[e] = slot;
            }
            n_slots[i] = 0;
        }
        tier_flush(tier);
    }
    return tier;
}

static void add_copy(struct tier * tier, const struct tier_layer * card, const struct tier_source * from, const struct ggml_tier_mat * m,
        const struct tier_matrix * to, int32_t expert, int32_t slot, size_t offset)
{
    if (tier->n_copies == tier->max_copies)
    {
        tier->max_copies = MAX(64, 2*tier->max_copies);
        tier->copies = realloc(tier->copies, tier->max_copies*sizeof(struct tier_copy));
    }
    struct tier_copy * c = &tier->copies[tier->n_copies++];
    c->ends = false;
    c->size = m->n_out*m->nb_row;
    c->dst = card->buffer;
    c->dst_offset = to->offset + slot*to->slot_bytes + offset;
    if (from->buffer)
    {
        c->src = [from->buffer retain];
        c->src_offset = from->offset + expert*m->nb_expert;
    }
    else
    {
        c->src = [tier->device newBufferWithBytes:m->data + expert*m->nb_expert length:c->size options:MTLResourceStorageModeShared];
        c->src_offset = 0;
        GGML_ASSERT(c->src);
    }
}

static void tier_promote(void * handle, const struct ggml_tier_layer * layer, int32_t expert, int32_t slot)
{
    struct tier * tier = handle;
    const struct tier_layer * card = layer->card;
    GGML_ASSERT(expert >= 0 && expert < layer->n_expert && slot >= 0 && slot < card->n_slots);

    add_copy(tier, card, &card->from[0], &layer->gate, &card->first[0], expert, slot, 0);
    if (card->n_first == 1)
    {
        add_copy(tier, card, &card->from[1], &layer->up, &card->first[0], expert, slot, card->first[0].slot_bytes/2);
    }
    else
    {
        add_copy(tier, card, &card->from[1], &layer->up, &card->first[1], expert, slot, 0);
    }
    add_copy(tier, card, &card->from[2], &layer->down, &card->down, expert, slot, 0);
    tier->copies[tier->n_copies - 1].ends = true;
    tier->n_waiting++;
}

//True if one of the first n copies goes to the slot of copy n too
static bool is_second(const struct tier * tier, int n)
{
    const struct tier_copy * c = &tier->copies[n];
    for (int i = 0; i < n; i++)
    {
        if (tier->copies[i].dst == c->dst && tier->copies[i].dst_offset == c->dst_offset)
        {
            return true;
        }
    }
    return false;
}

//Ends before a slot that it fills already: copies within a job have no order, and the later expert has to win
static void send_copies(struct tier * tier, int n_experts)
{
    if (tier->n_copies == 0)
    {
        return;
    }
    int n_done = 0;
    @autoreleasepool
    {
        id<MTLCommandBuffer> job = [tier->copy_queue commandBuffer];
        if (!tier->test_noafter && tier->last_graph && [tier->last_graph status] < MTLCommandBufferStatusCompleted)
        {
            [job encodeWaitForEvent:tier->graph_done value:tier->n_graphs];
        }
        if (tier->last_copies && [tier->last_copies status] < MTLCommandBufferStatusCompleted)
        {
            [job encodeWaitForEvent:tier->copies_done value:tier->n_flushes];
        }
        if (tier->test_slow)
        {
            encode_long_copy(tier, job);
        }
        if (tier->test_bad_copy > 0 && tier->n_flushes + 1 == (uint64_t) tier->test_bad_copy)
        {
            if (tier->test_early)
            {
                [job encodeSignalEvent:tier->copies_done value:tier->n_flushes + 1];
            }
            [job encodeWaitForEvent:tier->test_never value:1];
        }
        id<MTLBlitCommandEncoder> blit = [job blitCommandEncoder];
        bool starts = true;
        for (int n = 0; n < n_experts && n_done < tier->n_copies; n_done++)
        {
            const struct tier_copy * c = &tier->copies[n_done];
            if (starts && is_second(tier, n_done))
            {
                break;
            }
            starts = c->ends;
            n += c->ends;
            tier->n_waiting -= c->ends;
            [blit copyFromBuffer:c->src sourceOffset:c->src_offset toBuffer:c->dst destinationOffset:c->dst_offset size:c->size];
            [c->src release]; //The job keeps it
        }
        [blit endEncoding];
        [job encodeSignalEvent:tier->copies_done value:++tier->n_flushes];
        [job commit];
        keep(&tier->last_copies, job);
        copies_ok(tier);
        [tier->sent_copies addObject:job];
    }
    tier->n_copies -= n_done;
    memmove(tier->copies, tier->copies + n_done, tier->n_copies*sizeof(struct tier_copy));
    tier->flush_later = tier->flush_later && tier->n_copies > 0;
}

static void tier_flush(void * handle)
{
    struct tier * tier = handle;
    while (tier->n_copies > 0)
    {
        send_copies(tier, tier->n_waiting);
    }
}

static void tier_flush_later(void * handle)
{
    struct tier * tier = handle;
    tier->flush_later = tier->n_copies > 0;
}

static int32_t tier_waiting(void * handle)
{
    const struct tier * tier = handle;
    return tier->n_waiting;
}

const struct ggml_tier_card_i * ggml_metal_tier_card(void)
{
    static const struct ggml_tier_card_i card =
    {
        /*.init    =*/ tier_init,
        /*.free    =*/ tier_free,
        /*.promote =*/ tier_promote,
        /*.flush   =*/ tier_flush,
        /*.flush_later =*/ tier_flush_later,
        /*.waiting =*/ tier_waiting,
    };
    return &card;
}
