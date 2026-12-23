//Checks that a draft context with a smaller vocabulary gives the same logits for the tokens it keeps
#include "llama.h"

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

static int nTokens = 6;

static std::vector<float> draftLogits(llama_model * model, llama_context * target, uint32_t nDraftVocab, size_t tier = 0)
{
    llama_context_params params = llama_context_default_params();
    params.n_ctx = 64;
    params.n_batch = params.n_ubatch = 16;
    params.n_outputs_max = 16;
    params.n_outputs_max_per_seq = 16;
    params.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_DISABLED;
    params.ctx_type = LLAMA_CONTEXT_TYPE_MTP;
    params.ctx_other = target;
    params.n_draft_vocab = nDraftVocab;
    params.moe_tier_size = tier;
    llama_context * ctx = llama_init_from_model(model, params);
    if (!ctx) { return {}; }

    const int nEmbd = llama_model_n_embd_out(model);
    const int nVocab = llama_vocab_n_tokens(llama_model_get_vocab(model));
    llama_batch batch = llama_batch_init(nTokens, nEmbd, 1);
    batch.token = (llama_token *) malloc(sizeof(llama_token) * nTokens);
    batch.n_tokens = nTokens;
    for (int i = 0; i < nTokens; i++)
    {
        batch.token[i] = (i * 37 + 5) % nVocab;
        batch.pos[i] = i;
        batch.n_seq_id[i] = 1;
        batch.seq_id[i][0] = 0;
        batch.logits[i] = 1;
        for (int k = 0; k < nEmbd; k++) { batch.embd[i * nEmbd + k] = sinf((float) (i * 131 + k * 17)); }
    }
    std::vector<float> out;
    if (llama_decode(ctx, batch) == 0)
    {
        for (int i = 0; i < nTokens; i++)
        {
            const float * logits = llama_get_logits_ith(ctx, i);
            out.insert(out.end(), logits, logits + nVocab);
        }
    }
    llama_batch_free(batch);
    llama_free(ctx);
    return out;
}

int main(int argc, char ** argv)
{
    if (argc < 2)
    {
        //LLAMA_TEST_MTP=1 test-llama-archs -a qwen4exp -s 1 -o DIR makes a model for this
        printf("usage: test-draft-vocab MODEL [LAYERS ON THE CARD] [TIER MIB], nothing checked\n");
        return 0;
    }
    llama_backend_init();

    const llama_token end = 120;
    llama_model_kv_override overrides[2] = {};
    overrides[0].tag = LLAMA_KV_OVERRIDE_TYPE_INT;
    strcpy(overrides[0].key, "tokenizer.ggml.eos_token_id");
    overrides[0].val_i64 = end;

    llama_model_params params = llama_model_default_params();
    params.n_gpu_layers = argc > 2 ? atoi(argv[2]) : 0;
    params.kv_overrides = overrides;
    params.load_mtp = true;
    params.use_extra_bufts = false;
    const size_t tier = argc > 3 ? (size_t) atoi(argv[3]) << 20 : 0;
    llama_model_tensor_buft_override cpuExperts[] = { { "exps", ggml_backend_cpu_buffer_type() }, { nullptr, nullptr } };
    if (tier) { params.tensor_buft_overrides = cpuExperts; }
    llama_model * model = llama_model_load_from_file(argv[1], params);
    if (!model) { return 2; }
    llama_context_params targetParams = llama_context_default_params();
    targetParams.n_ctx = 64;
    llama_context * target = llama_init_from_model(model, targetParams);
    if (!target) { return 2; }

    const int nVocab = llama_vocab_n_tokens(llama_model_get_vocab(model));
    const bool hasEnd = llama_vocab_is_eog(llama_model_get_vocab(model), end);
    const std::vector<float> all = draftLogits(model, target, 0);
    int bad = all.empty() || !hasEnd;
    for (int kept : { 32, 64, 100, nVocab, nVocab + 5 })
    {
        const std::vector<float> some = draftLogits(model, target, kept);
        if (some.size() != all.size()) { bad++; continue; }
        double worst = 0;
        int nInf = 0, wrong = 0;
        for (size_t i = 0; i < all.size(); i++)
        {
            const int id = i % nVocab;
            if (id < kept || id == end)
            {
                worst = std::fmax(worst, std::isfinite(some[i]) ? fabs(some[i] - all[i]) : INFINITY);
            }
            else if (std::isinf(some[i]) && some[i] < 0) { nInf++; }
            else { wrong++; }
        }
        const int wantInf = nTokens * (kept >= nVocab ? 0 : nVocab - kept - (end >= kept));
        const bool ok = worst <= 1e-5 && wrong == 0 && nInf == wantInf;
        printf("first %3d of %d tokens: worst difference %.1e, %d left out: %s\n", kept, nVocab, worst, nInf, ok ? "ok" : "WRONG");
        bad += !ok;
    }
    if (tier)
    {
        nTokens = 4; //The tier only takes batches of up to 4 tokens
        const std::vector<float> without = draftLogits(model, target, 0);
        const std::vector<float> with = draftLogits(model, target, 0, tier);
        double diff = 0, sum = 0;
        for (size_t i = 0; i < with.size() && with.size() == without.size(); i++)
        {
            diff += (with[i] - without[i]) * (with[i] - without[i]);
            sum += without[i] * without[i];
        }
        const bool ok = sum > 0 && diff/sum < 1e-6;
        printf("draft block with an expert tier: error %.1e: %s\n", diff/sum, ok ? "ok" : "WRONG");
        bad += !ok;
    }
    llama_free(target);
    llama_model_free(model);
    printf("%s\n", bad ? "FAILED" : "all right");
    return bad ? 1 : 0;
}
