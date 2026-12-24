//score-places MODEL OUT KEPT_MIB GPU_FROM TEXT...: reads the first 2,048 tokens of each text in steps of 1,024 and writes the odds of the
//likeliest words at every fourth place, to compare two ways of doing the sums over the same text. GPU_FROM 0 leaves everything to the processor

#include "ggml-backend.h"
#include "llama.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <numeric>
#include <sstream>
#include <string>
#include <vector>

static const int N_STEP   = 1024;
static const int N_STEPS  = 2;
static const int EVERY    = 4;
static const int N_LIKELY = 100;

//With SCORE_FIND set: the first sum whose result is not a number, and the largest numbers that went in
static bool find_bad(ggml_tensor * t, bool ask, void * data)
{
    int & n_said = *(int *) data;
    if (ask) { return t->type == GGML_TYPE_F32 && n_said < 6; }
    const auto most = [](const ggml_tensor * x, int64_t & n_bad)
    {
        std::vector<float> numbers(ggml_nbytes(x)/sizeof(float));
        ggml_backend_tensor_get(x, numbers.data(), 0, numbers.size()*sizeof(float));
        float top = 0;
        n_bad = 0;
        for (float n : numbers)
        {
            if (std::isfinite(n)) { top = std::max(top, std::fabs(n)); } else { n_bad++; }
        }
        return top;
    };
    int64_t n_bad = 0;
    const float top = most(t, n_bad);
    if ((n_bad == 0 && top < 30000) || ggml_is_empty(t) || strstr(t->name, "mask")) { return true; }
    n_said += n_bad > 0;
    fprintf(stderr, "%s %s [%d %d %d]: %d not finite, most %.4g, from", ggml_op_desc(t), t->name, (int) t->ne[0], (int) t->ne[1], (int) t->ne[2], (int) n_bad, top);
    for (const ggml_tensor * s : t->src)
    {
        if (!s) { continue; }
        int64_t n = 0;
        const bool can = s->type == GGML_TYPE_F32 && s->buffer && ggml_nbytes(s) < 1 << 28;
        const float m = can ? most(s, n) : 0;
        fprintf(stderr, " %s (%s, %.4g, %d not finite)", s->name, ggml_type_name(s->type), m, (int) n);
    }
    fprintf(stderr, "\n");
    return true;
}

int main(int argc, char ** argv)
{
    if (argc < 6)
    {
        fprintf(stderr, "score-places MODEL OUT KEPT_MIB GPU_FROM TEXT...\n");
        return 1;
    }
    const int from = atoi(argv[4]);
    llama_backend_init();
    llama_log_set([](ggml_log_level level, const char * text, void *)
    {
        if (level >= GGML_LOG_LEVEL_WARN || strstr(text, "moe disk")) { fputs(text, stderr); }
    }, nullptr);

    llama_model_params mparams = llama_model_default_params();
    const llama_model_tensor_buft_override experts[] = { { "\\.ffn_(up|down|gate|gate_up)_(ch|)exps", ggml_backend_cpu_buffer_type() }, { nullptr, nullptr } };
    mparams.n_gpu_layers          = from > 0 ? 99 : 0;
    mparams.tensor_buft_overrides = from > 0 ? experts : nullptr;
    mparams.use_extra_bufts       = false;
    mparams.moe_disk_size         = (size_t) atoi(argv[3]) << 20;
    llama_model * model = llama_model_load_from_file(argv[1], mparams);
    if (!model) { return 1; }

    llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx     = N_STEP*N_STEPS;
    cparams.n_batch   = cparams.n_ubatch = N_STEP;
    cparams.n_outputs_max = N_STEP/EVERY;
    cparams.n_threads = cparams.n_threads_batch = 8;
    cparams.moe_disk_gpu_from = from;
    int n_said = 0;
    if (getenv("SCORE_FIND"))
    {
        cparams.cb_eval           = find_bad;
        cparams.cb_eval_user_data = &n_said;
    }
    llama_context * ctx = llama_init_from_model(model, cparams);
    if (!ctx) { return 1; }

    const llama_vocab * vocab = llama_model_get_vocab(model);
    const int n_vocab = llama_vocab_n_tokens(vocab);
    FILE * out = fopen(argv[2], "w");
    if (!out) { return 1; }
    const char * comma = "[";
    for (int k = 5; k < argc; k++)
    {
        std::ifstream file(argv[k]);
        std::stringstream all;
        all << file.rdbuf();
        const std::string text = all.str();
        std::vector<llama_token> tokens(text.size() + 8);
        const int n = llama_tokenize(vocab, text.c_str(), text.size(), tokens.data(), tokens.size(), true, false);
        if (n <= N_STEP*N_STEPS) { fprintf(stderr, "%s is too short: %d tokens\n", argv[k], n); continue; }

        llama_memory_clear(llama_get_memory(ctx), true);
        double loss = 0;
        int places = 0;
        const int64_t start = llama_time_us();
        for (int step = 0; step < N_STEPS; step++)
        {
            llama_batch batch = llama_batch_init(N_STEP, 0, 1);
            batch.n_tokens = N_STEP;
            for (int i = 0; i < N_STEP; i++)
            {
                batch.token[i]     = tokens[step*N_STEP + i];
                batch.pos[i]       = step*N_STEP + i;
                batch.n_seq_id[i]  = 1;
                batch.seq_id[i][0] = 0;
                batch.logits[i]    = i % EVERY == EVERY - 1;
            }
            if (llama_decode(ctx, batch) != 0) { fprintf(stderr, "stopped\n"); return 1; }
            for (int i = EVERY - 1; i < N_STEP; i += EVERY)
            {
                const int place = step*N_STEP + i;
                const float * logits = llama_get_logits_ith(ctx, i);
                const float most = *std::max_element(logits, logits + n_vocab);
                double sum = 0;
                for (int v = 0; v < n_vocab; v++) { sum += std::exp((double) logits[v] - most); }
                const double base = most + std::log(sum);
                std::vector<int> order(n_vocab);
                std::iota(order.begin(), order.end(), 0);
                std::partial_sort(order.begin(), order.begin() + N_LIKELY, order.end(), [&](int a, int b) { return logits[a] > logits[b]; });
                const int next = tokens[place + 1];
                order.resize(N_LIKELY);
                if (std::find(order.begin(), order.end(), next) == order.end()) { order.push_back(next); }
                fprintf(out, "%s[%d,%d,[", comma, (k - 5)*10000 + place, next);
                comma = ",\n";
                for (size_t j = 0; j < order.size(); j++) { fprintf(out, "%s[%d,%.5f]", j ? "," : "", order[j], logits[order[j]] - base); }
                fprintf(out, "]]");
                loss += base - logits[next];
                places++;
            }
            llama_batch_free(batch);
        }
        printf("%s: %d places, loss %.4f, %.0f tokens a second with the counting\n", argv[k], places, loss/places, N_STEP*N_STEPS*1e6/(llama_time_us() - start));
        fflush(stdout);
    }
    fprintf(out, "]\n");
    fclose(out);
    llama_free(ctx);
    llama_model_free(model);
    llama_backend_free();
    return 0;
}
