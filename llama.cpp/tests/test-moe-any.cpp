//Makes a tiny random model of every kind with experts and checks that reading them from the file gives the same odds as the ordinary path
//test-moe-any [-v] [-t] [-g] [-k FOLDER] [NAME...] with names from the table below, "types" or "odd". Everything without names

#include "ggml.h"
#include "ggml-backend.h"
#include "ggml-cpp.h"
#include "gguf.h"
#include "llama.h"

#include <algorithm>
#include <cinttypes>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <map>
#include <random>
#include <set>
#include <string>
#include <vector>

#include <sys/stat.h>
#include <sys/resource.h>
#include <unistd.h>

static const int N_VOCAB  = 96;
static const int N_PROMPT = 40; //Enough to count as reading a prompt
static const int N_SINGLE = 6;

static int  n_bad   = 0;
static bool verbose = false;
static std::string log_text;

static void keep_log(ggml_log_level, const char * text, void *)
{
    log_text += text;
    if (verbose)
    {
        fputs(text, stderr);
    }
}

static bool logged(const char * text)
{
    return log_text.find(text) != std::string::npos;
}

static std::string last_error()
{
    const size_t at = log_text.rfind("error");
    return at == std::string::npos ? "" : log_text.substr(at, log_text.find('\n', at) - at);
}

struct family
{
    const char * arch;
    const char * keys;         //Beside the common ones, key=value with spaces between
    bool         draft = false; //Has a block that drafts
};

//"!key" takes a setting away. A whole number, a number with a point, true or false, "text", [a,list] or {a,list} that repeats until each layer has one
static const char * COMMON =
    "context_length=512 embedding_length=256 feed_forward_length=512 attention.head_count=4 attention.head_count_kv=2 "
    "attention.key_length=64 attention.value_length=64 attention.layer_norm_rms_epsilon=1.0e-5 attention.layer_norm_epsilon=1.0e-5 "
    "rope.dimension_count=64 vocab_size=96 expert_count=8 expert_used_count=3 expert_feed_forward_length=512 "
    "expert_shared_count=1 expert_shared_feed_forward_length=512 expert_gating_func=1 expert_weights_norm=true expert_weights_scale=1.0 "
    "leading_dense_block_count=1 "
    //Only read by the kinds that know them
    "attention.key_length_mla=64 attention.value_length_mla=64 attention.key_length_mla_swa=64 attention.value_length_mla_swa=64 "
    "attention.kv_lora_rank=64 attention.kv_lora_rank_swa=64 attention.q_lora_rank=64 attention.sliding_window=16 rope.freq_base_swa=10000.0 "
    "attention.key_length_swa=64 attention.value_length_swa=64 rope.dimension_count_swa=64 rope.dimension_sections=[11,11,10,0] "
    "attention.indexer.head_count=4 attention.indexer.key_length=128 attention.indexer.top_k=16 attention.indexer.kpool=2 "
    "attention.indexer.block_size=4 attention.indexer.local_blocks=2 attention.indexer.candidate_block_size=4 "
    "attention.indexer.candidate_top_k_blocks=4 attention.compress_rope_freq_base=10000.0 attention.output_group_count=4 attention.output_lora_rank=64 "
    "ssm.conv_kernel=4 ssm.group_count=1 ssm.inner_size=256 ssm.state_size=16 ssm.time_step_rank=4 ssm.norm_epsilon=1.0e-5 "
    "kda.gate_lower_bound=-1.0 kda.head_dim=64 full_attention_interval=2 "
    "hyper_connection.count=4 hyper_connection.epsilon=1.0e-5 hyper_connection.sinkhorn_iterations=4 hyper_connection.magnitude=1.0 hyper_connection.low_rank=16 "
    "logit_scale=1.0 embedding_scale=1.0 residual_scale=1.0 attention.scale=0.1 attention.clamp_kqv=8.0 swiglu_clamp_exp={10.0} attention.sliding_window_pattern={true,false} attention.compress_ratios={0,4} "
    "activation.situ_beta=2.0 activation.situ_linear_beta=2.0 attn_res.block_size=2 moe_latent_size=256 interleave_moe_layer_step=1 "
    "attention.log_scale_alpha=0.1 attention.log_scale_floor=8192 attention.qk_clip=10.0 attention.relative_clip=8.0 attention.relative_extent=8 "
    "attention.relative_length=8 shortconv.l_cache=3 vocab_size_unpadded=96 experts_per_group=2 expert_group_scale=0.05 "
    "attention.pass_lora_rank=16 metis.continuation_logit_limit=8.0 metis.memory_length=32 metis.pass_count=2 metis.route_length=32 "
    "final_logit_softcapping=30.0 post_norm_epsilon=1.0e-5 attention.latent_norm_rms_epsilon=1.0e-5 router_hidden_size=64 "
    "embedding_length_per_layer_input=32 engram.pad_token_id=0 ple.heads_per_ngram=2 ple.ngram_size=2 ple.conv_kernel=2 ple.eos_token_id=1 "
    "hash_layer_count=0 rope.scaling.yarn_log_multiplier=0.1";

//Attention through a small latent: the head kept for it is that latent and the turned part of the key
#define LATENT "rope.dimension_count=32 attention.key_length=96 attention.key_length_swa=96 rope.dimension_count_swa=32 attention.head_count_kv=1 "

static const family FAMILIES[] =
{
    { "llama",           "" },
    { "granite",         "" },
    { "granitemoe",      "" },
    { "granitehybrid",     "attention.head_count_kv=[0,2,0] ssm.inner_size=512 ssm.time_step_rank=8" },
    { "granite_swa",     "" },
    { "minicpm",         "" },
    { "mistral3",        "" },
    { "qwen2moe",        "" },
    { "qwen3moe",        "" },
    { "qwen3vlmoe",      "" },
    { "qwen3next",         "nextn_predict_layers=1 ssm.inner_size=256 ssm.state_size=64 ssm.time_step_rank=4 ssm.group_count=4", true },
    { "qwen35moe",         "nextn_predict_layers=1 ssm.inner_size=256 ssm.state_size=64 ssm.time_step_rank=4 ssm.group_count=4", true },
    { "qwen4exp",          "nextn_predict_layers=1 ssm.inner_size=256 ssm.state_size=64 ssm.time_step_rank=4 ssm.group_count=4", true },
    { "clover_moe",        "ssm.inner_size=256 ssm.state_size=64 ssm.time_step_rank=4 ssm.group_count=4" },
    { "rnd1",            "" },
    { "deepseek",        "" },
    { "deepseek2",       "nextn_predict_layers=1 " LATENT, true },
    { "deepseek2-ocr",   "attention.head_count_kv=4 !attention.key_length_mla !attention.value_length_mla" },
    { "mistral4",        LATENT },
    { "deepseek32",      "nextn_predict_layers=1 " LATENT, true },
    { "deepseek4",       "expert_gating_func=4 attention.head_count_kv=1" },
    { "deepseek41",      "expert_gating_func=4 attention.head_count_kv=1 attention.compress_ratios=[0,2,2] attention.kv_source_layers=[1] attention.indexer.source_layers=[1]" },
    { "glm4moe",         "nextn_predict_layers=1", true },
    { "glm-dsa",         "nextn_predict_layers=1 " LATENT, true },
    { "glm5-next",       "nextn_predict_layers=1 rope.dimension_count=0 attention.head_count_kv=[1,0,1,1]", true },
    { "gpt-oss",         "" },
    { "gemma4",          "" },
    { "grok",            "" },
    { "lfm2moe",           "attention.head_count_kv=[0,2,0]" },
    { "nemotron_h",        "attention.head_count_kv=[0,2,0] feed_forward_length=[0,0,512]" },
    { "nemotron_h_moe",    "nextn_predict_layers=1 attention.head_count_kv=[0,2,0,2] feed_forward_length=[0,0,512,512] ssm.inner_size=512 ssm.time_step_rank=8", true },
    { "kimi-linear",     "rope.dimension_count=32 attention.key_length=96 attention.head_count_kv=[0,1,0]" },
    { "kimi-k3",         "rope.dimension_count=32 attention.key_length=96 attention.head_count_kv=[0,1,0]" },
    { "kimi-k31",        "rope.dimension_count=32 attention.key_length=96 attention.head_count_kv=[0,1,0]" },
    { "raon1",           "rope.dimension_count=32 attention.key_length=96 attention.head_count_kv=[0,1,0]" },
    { "inkling2",        "" },
    { "minimax-01",      "" },
    { "minimax-m2",      "" },
    { "minimax-m3",      "" },
    { "olmoe",             "attention.head_count_kv=4" },
    { "llada-moe",       "" },
    { "phimoe",          "" },
    { "dbrx",            "" },
    { "arctic",          "" },
    { "jamba",             "attention.head_count_kv=[0,2,0] ssm.inner_size=512" },
    { "muse-spark",      "" },
    { "maion-coder",     "" },
    { "maple",           "" },
    { "ernie4_5-moe",    "" },
    { "hunyuan-moe",     "" },
    { "hy_v3",           "nextn_predict_layers=1", true },
    { "hy_v4",           LATENT "attention.indexer.types={true}" },
    { "hy_v4_flash",     LATENT "attention.sliding_window_pattern={false,true} attention.indexer.types=[true,false,true] rope.dimension_sections=[6,5,5,0]" },
    { "bailingmoe",      "" },
    { "bailingmoe2",     "" },
    { "bailingmoe3",     "nextn_predict_layers=1 rope.dimension_count=32 attention.key_length=96 attention.head_count_kv=[1,0,1,1]", true },
    { "dots1",             "attention.head_count_kv=4" },
    { "dots3note",       LATENT "attention.indexer.types=[false,true,false]" },
    { "exaone-moe",      "" },
    { "flint",           "attention.rope_pattern={true}" },
    { "afmoe",           "" },
    { "laguna",          "" },
    { "minicpm5_moe",    "" },
    { "k2-horizon",      "" },
    { "mistral-large4",  LATENT },
    { "beam",            "" },
    { "bienenelfe1",     "" },
    { "mimo2",           "nextn_predict_layers=1", true },
    { "mellum",          "nextn_predict_layers=1", true },
    { "step35",          "nextn_predict_layers=1", true },
    { "cohere2moe",      "nextn_predict_layers=1", true },
    { "xing4_0",         "nextn_predict_layers=1 " LATENT, true },
    { "llama4",          "" },
    { "smallthinker",    "" },
    { "grovemoe",        "" },
    { "ergo",            "" },
    { "metis16",           "block_count=4 attention.head_count_kv=[0,2,0,2] ssm.inner_size=512 ssm.time_step_rank=8" },
    { "zaya1",             "ssm.conv_kernel=2 expert_used_count=1" },
    { "zonos3",            "ssm.inner_size=256 ssm.state_size=64 ssm.time_step_rank=4 ssm.group_count=4" },
};

static void set_key(gguf_context * gguf, const std::string & key, const std::string & value)
{
    if (value[0] == '[')
    {
        std::vector<std::string> items;
        for (size_t at = 1; at < value.size(); )
        {
            const size_t end = value.find_first_of(",]", at);
            items.push_back(value.substr(at, end - at));
            at = end + 1;
        }
        if (items[0] == "true" || items[0] == "false")
        {
            std::vector<uint8_t> list;
            for (const auto & i : items) { list.push_back(i == "true"); }
            gguf_set_arr_data(gguf, key.c_str(), GGUF_TYPE_BOOL, list.data(), list.size());
        }
        else if (items[0].find('.') != std::string::npos)
        {
            std::vector<float> list;
            for (const auto & i : items) { list.push_back(strtof(i.c_str(), nullptr)); }
            gguf_set_arr_data(gguf, key.c_str(), GGUF_TYPE_FLOAT32, list.data(), list.size());
        }
        else
        {
            std::vector<int32_t> list;
            for (const auto & i : items) { list.push_back(atoi(i.c_str())); }
            gguf_set_arr_data(gguf, key.c_str(), GGUF_TYPE_INT32, list.data(), list.size());
        }
    }
    else if (value[0] == '"')
    {
        gguf_set_val_str(gguf, key.c_str(), value.substr(1, value.size() - 2).c_str());
    }
    else if (value == "true" || value == "false")
    {
        gguf_set_val_bool(gguf, key.c_str(), value == "true");
    }
    else if (value.find('.') != std::string::npos)
    {
        gguf_set_val_f32(gguf, key.c_str(), strtof(value.c_str(), nullptr));
    }
    else
    {
        gguf_set_val_u32(gguf, key.c_str(), (uint32_t) atol(value.c_str()));
    }
}

static void set_keys(gguf_context * gguf, const std::string & arch, const std::string & keys)
{
    for (size_t at = 0; at < keys.size(); )
    {
        const size_t end   = std::min(keys.find(' ', at), keys.size());
        const std::string item = keys.substr(at, end - at);
        const size_t equals = item.find('=');
        if (item[0] == '!')
        {
            gguf_remove_key(gguf, (arch + "." + item.substr(1)).c_str());
        }
        if (equals != std::string::npos)
        {
            std::string value = item.substr(equals + 1);
            if (value[0] == '{')
            {
                const std::string part = value.substr(1, value.size() - 2);
                const uint32_t n_layer = gguf_get_val_u32(gguf, gguf_find_key(gguf, (arch + ".block_count").c_str()));
                value = "[" + part;
                for (uint32_t i = 1; i < n_layer; i++)
                {
                    value += "," + part;
                }
                size_t cut = 0; //Behind the last one that is needed
                for (uint32_t i = 0; i < n_layer; i++)
                {
                    cut = std::min(value.find(',', cut + 1), value.size());
                }
                value = value.substr(0, cut) + "]";
            }
            set_key(gguf, arch + "." + item.substr(0, equals), value);
        }
        at = end + 1;
    }
}

static bool is_expert(const std::string & name)
{
    return name.find("_exps.weight") != std::string::npos && name.find("ffn_norm") == std::string::npos;
}

struct recipe
{
    ggml_type type     = GGML_TYPE_Q4_0; //Of the experts
    bool      merged   = true;           //Leave a joined gate and up as it is
    int       n_files  = 1;
};

static int n_joined = 0; //Tensors of the last model that hold gate and up in one

//The engine is asked for a model without a file, and says which tensors it wants
static std::vector<std::string> make_model(const family & f, const recipe & r, const std::string & folder)
{
    gguf_context_ptr wanted(gguf_init_empty());
    gguf_set_val_str(wanted.get(), "general.architecture", f.arch);
    //Each word is one letter, so the server can be tried with these models too (-k keeps them)
    std::vector<std::string>  words;
    std::vector<const char *> texts;
    std::vector<int32_t>      kinds(N_VOCAB, 1);
    for (int i = 0; i < N_VOCAB; i++)
    {
        words.push_back(i < 94 ? std::string(1, (char) ('!' + i)) : i == 94 ? "\u0120" : "<end>");
    }
    for (const auto & w : words)
    {
        texts.push_back(w.c_str());
    }
    kinds.back() = 3;
    const char * merge = "a b";
    gguf_set_val_str(wanted.get(), "tokenizer.ggml.model", "gpt2");
    gguf_set_val_str(wanted.get(), "tokenizer.ggml.pre", "default");
    gguf_set_arr_str (wanted.get(), "tokenizer.ggml.tokens", texts.data(), texts.size());
    gguf_set_arr_str (wanted.get(), "tokenizer.ggml.merges", &merge, 1);
    gguf_set_arr_data(wanted.get(), "tokenizer.ggml.token_type", GGUF_TYPE_INT32, kinds.data(), kinds.size());
    gguf_set_val_u32(wanted.get(), "tokenizer.ggml.eos_token_id", N_VOCAB - 1);
    gguf_set_val_u32(wanted.get(), "tokenizer.ggml.bos_token_id", N_VOCAB - 1);
    set_key(wanted.get(), std::string(f.arch) + ".block_count", f.draft ? "4" : "3");
    set_keys(wanted.get(), f.arch, f.keys); //For the number of layers
    set_keys(wanted.get(), f.arch, COMMON);
    set_keys(wanted.get(), f.arch, f.keys);

    struct shape { std::string name; int64_t ne[4]; ggml_type type; };
    std::vector<shape> shapes;
    llama_model_params params = llama_model_default_params();
    params.n_gpu_layers = 0;
    params.load_mtp     = f.draft;
    params.use_extra_bufts = false;
    llama_model * model = llama_model_init_from_user(wanted.get(), [](ggml_tensor * t, void * data)
    {
        auto & all = *(std::vector<shape> *) data;
        if (std::none_of(all.begin(), all.end(), [&](const shape & s) { return s.name == t->name; }))
        {
            all.push_back({ t->name, { t->ne[0], t->ne[1], t->ne[2], t->ne[3] }, t->type });
        }
        memset(t->data, 0, ggml_nbytes(t));
    }, &shapes, params);
    if (model == nullptr)
    {
        return {};
    }
    llama_model_free(model);

    if (std::string(f.arch) == "mimo2") //Its draft block only knows the three joined in one
    {
        for (shape & s : shapes)
        {
            const size_t at = s.name.find("attn_q.weight");
            if (at != std::string::npos)
            {
                const std::string block = s.name.substr(0, at);
                for (const shape & o : shapes)
                {
                    s.ne[1] += o.name == block + "attn_k.weight" || o.name == block + "attn_v.weight" ? o.ne[1] : 0;
                }
                s.name = block + "attn_qkv.weight";
            }
        }
        shapes.erase(std::remove_if(shapes.begin(), shapes.end(), [](const shape & s)
        {
            return s.name.find("attn_k.weight") != std::string::npos || s.name.find("attn_v.weight") != std::string::npos;
        }), shapes.end());
    }
    n_joined = std::count_if(shapes.begin(), shapes.end(), [](const shape & s) { return s.name.find("ffn_gate_up_exps") != std::string::npos; });
    if (!r.merged)
    {
        std::vector<shape> apart;
        for (shape s : shapes)
        {
            const size_t at = s.name.find("ffn_gate_up_exps");
            if (at != std::string::npos)
            {
                s.ne[1] /= 2;
                shape up = s;
                s.name.replace(at, 16, "ffn_gate_exps");
                up.name.replace(at, 16, "ffn_up_exps");
                apart.push_back(up);
            }
            apart.push_back(s);
        }
        shapes = apart;
    }

    std::mt19937 random(11);
    std::normal_distribution<float> normal;
    std::vector<std::string> paths;
    const size_t per_file = shapes.size()/r.n_files + 1;
    for (int i = 0; i < r.n_files; i++)
    {
        gguf_context_ptr gguf(gguf_init_empty());
        if (i == 0)
        {
            gguf_set_kv(gguf.get(), wanted.get());
        }
        char name[64] = "/model.gguf";
        if (r.n_files > 1)
        {
            gguf_set_val_u16(gguf.get(), "split.no", i);
            gguf_set_val_u16(gguf.get(), "split.count", r.n_files);
            gguf_set_val_i32(gguf.get(), "split.tensors.count", shapes.size());
            snprintf(name, sizeof(name), "/model-%05d-of-%05d.gguf", i + 1, r.n_files);
        }
        ggml_context_ptr ctx(ggml_init({ (size_t) 192 << 20, nullptr, false }));
        for (size_t k = i*per_file; k < std::min(shapes.size(), (i + 1)*per_file); k++)
        {
            const shape & s = shapes[k];
            const bool expert = is_expert(s.name);
            const ggml_type type = expert ? r.type : s.type;
            ggml_tensor * t = ggml_new_tensor(ctx.get(), type, 4, s.ne);
            ggml_set_name(t, s.name.c_str());
            if (s.type == GGML_TYPE_I32)
            {
                memset(t->data, 0, ggml_nbytes(t));
                gguf_add_tensor(gguf.get(), t);
                continue;
            }
            const bool ones = s.name.find("norm") != std::string::npos || s.name.find(".scale") != std::string::npos;
            const bool fades = s.name.find("ssm_a") != std::string::npos; //Anything above 0 grows without end
            const float size = 1.0f/std::sqrt((float) s.ne[0]);
            std::vector<float> numbers(ggml_nelements(t));
            for (float & n : numbers)
            {
                n = ones ? 1.0f + 0.1f*normal(random) : fades ? -1.0f : size*normal(random);
            }
            if (type == GGML_TYPE_F32)
            {
                memcpy(t->data, numbers.data(), ggml_nbytes(t));
            }
            else
            {
                const std::vector<float> even(t->ne[0], 1.0f);
                ggml_quantize_chunk(type, numbers.data(), t->data, 0, ggml_nrows(t), t->ne[0], even.data());
            }
            gguf_add_tensor(gguf.get(), t);
        }
        paths.push_back(folder + name);
        if (!gguf_write_to_file(gguf.get(), paths.back().c_str(), false))
        {
            return {};
        }
    }
    return paths;
}

struct result
{
    bool               loaded = false;
    std::vector<float> odds;   //Of every place in the prompt and of each single token
    std::vector<float> drafts;
};

static bool decode(llama_context * ctx, int first, int n, std::vector<float> & odds, const float * rows, int n_row)
{
    llama_batch batch = llama_batch_init(n, n_row, 1);
    if (rows)
    {
        batch.token = (llama_token *) malloc(sizeof(llama_token)*n);
        memcpy(batch.embd, rows, sizeof(float)*n*n_row);
    }
    batch.n_tokens = n;
    for (int i = 0; i < n; i++)
    {
        batch.token[i]     = ((first + i)*37 + 5) % N_VOCAB;
        batch.pos[i]       = first + i;
        batch.n_seq_id[i]  = 1;
        batch.seq_id[i][0] = 0;
        batch.logits[i]    = 1;
    }
    const bool ok = llama_decode(ctx, batch) == 0;
    for (int i = 0; ok && i < n; i++)
    {
        const float * logits = llama_get_logits_ith(ctx, i);
        if (logits == nullptr)
        {
            llama_batch_free(batch);
            return false;
        }
        odds.insert(odds.end(), logits, logits + N_VOCAB);
    }
    llama_batch_free(batch);
    return ok;
}

enum chip { PROCESSOR, GRAPHICS, PROMPTS }; //Prompts: the graphics chip reads them, the processor does the single tokens
static chip chip_used = PROCESSOR;

static size_t tier_size = 0; //Of the experts the graphics card shares. Without a card the processor does all of them in the same way

static result run(const std::string & path, size_t kept, bool draft, int n_threads = 2, std::function<void(int)> between = nullptr)
{
    log_text.clear();
    result out;
    llama_model_params mparams = llama_model_default_params();
    mparams.n_gpu_layers    = 0;
    mparams.use_extra_bufts = false; //The experts in the file cannot be repacked, so the others are not either
    mparams.moe_disk_size   = kept;
    mparams.load_mtp        = draft;
    const llama_model_tensor_buft_override experts[] = { { "\\.ffn_(up|down|gate|gate_up)_(ch|)exps", ggml_backend_cpu_buffer_type() }, { nullptr, nullptr } };
    if (chip_used != PROCESSOR)
    {
        mparams.n_gpu_layers          = 99;
        mparams.tensor_buft_overrides = experts;
    }
    llama_model * model = llama_model_load_from_file(path.c_str(), mparams);
    if (model == nullptr)
    {
        return out;
    }
    llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx           = 128;
    cparams.n_batch         = cparams.n_ubatch = 64;
    cparams.n_outputs_max   = 64;
    cparams.n_threads       = cparams.n_threads_batch = n_threads;
    cparams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_DISABLED;
    cparams.op_offload       = chip_used != PROCESSOR; //A graphics card would do the long prompts in the ordinary way, and it rounds differently
    cparams.moe_disk_gpu_from = chip_used == PROMPTS ? 32 : 0;
    cparams.moe_tier_size    = tier_size;
    cparams.moe_tier_threads = n_threads;
    llama_context * ctx = llama_init_from_model(model, cparams);
    if (ctx != nullptr)
    {
        out.loaded = decode(ctx, 0, N_PROMPT, out.odds, nullptr, 0);
        for (int i = 0; out.loaded && i < N_SINGLE; i++)
        {
            if (between)
            {
                between(i);
            }
            out.loaded = decode(ctx, N_PROMPT + i, 1, out.odds, nullptr, 0);
        }
        if (out.loaded && draft)
        {
            cparams.ctx_type  = LLAMA_CONTEXT_TYPE_MTP;
            cparams.ctx_other = ctx;
            llama_context * drafter = llama_init_from_model(model, cparams);
            const int n_row = llama_model_n_embd_out(model);
            std::vector<float> rows(4*n_row);
            for (size_t i = 0; i < rows.size(); i++)
            {
                rows[i] = std::sin((float) (i*131 % 1009));
            }
            out.loaded = drafter != nullptr && decode(drafter, 0, 4, out.drafts, rows.data(), n_row) && decode(drafter, 4, 1, out.drafts, rows.data(), n_row);
            //The two contexts take turns, as they do in a chat
            out.loaded = out.loaded && decode(ctx, N_PROMPT + N_SINGLE, 1, out.odds, nullptr, 0) && decode(drafter, 5, 1, out.drafts, rows.data(), n_row);
            llama_free(drafter);
        }
        llama_free(ctx);
    }
    llama_model_free(model);
    return out;
}

static bool finite(const std::vector<float> & numbers)
{
    return !numbers.empty() && std::all_of(numbers.begin(), numbers.end(), [](float n) { return std::isfinite(n); });
}

static double worst(const std::vector<float> & a, const std::vector<float> & b)
{
    double most = a.size() == b.size() ? 0 : INFINITY;
    for (size_t i = 0; i < a.size() && i < b.size(); i++)
    {
        most = std::max(most, (double) std::fabs(a[i] - b[i]));
    }
    return most;
}

static bool same(const std::vector<float> & a, const std::vector<float> & b)
{
    return a.size() == b.size() && memcmp(a.data(), b.data(), a.size()*sizeof(float)) == 0;
}

static size_t expert_bytes(const std::vector<std::string> & paths, size_t & n_layers)
{
    size_t bytes = 0;
    std::set<std::string> layers;
    for (const std::string & path : paths)
    {
        gguf_context_ptr gguf(gguf_init_from_file(path.c_str(), { true, nullptr }));
        for (int64_t i = 0; i < gguf_get_n_tensors(gguf.get()); i++)
        {
            const std::string name = gguf_get_tensor_name(gguf.get(), i);
            if (is_expert(name))
            {
                bytes += gguf_get_tensor_size(gguf.get(), i);
                layers.insert(name.substr(0, name.find(".ffn")));
            }
        }
    }
    n_layers = layers.size();
    return bytes;
}

static void fail(const std::string & name, const std::string & why)
{
    printf("%-28s FAILED: %s\n", name.c_str(), why.c_str());
    n_bad++;
}

static void drop_files(const std::vector<std::string> & paths)
{
    for (const std::string & path : paths)
    {
        unlink(path.c_str());
    }
}

static void compare(const std::string & name, const family & f, const recipe & r, const std::string & folder, bool keep)
{
    log_text.clear();
    const std::vector<std::string> paths = make_model(f, r, folder);
    if (paths.empty())
    {
        return fail(name, "could not be made: " + last_error());
    }
    size_t n_layers = 0;
    const size_t all = expert_bytes(paths, n_layers);
    const result plain = run(paths[0], 0, f.draft);
    if (!plain.loaded && !r.merged && last_error().find("ffn_gate_up_exps") != std::string::npos)
    {
        printf("%-28s not a form this kind comes in\n", name.c_str());
    }
    else if (!plain.loaded)
    {
        fail(name, "does not run in the ordinary way: " + last_error());
    }
    else if (!finite(plain.odds) || (f.draft && !finite(plain.drafts)))
    {
        fail(name, "the made-up weights give no usable odds");
    }
    else
    {
        std::string wrong;
        //Less than one expert, less than a layer needs, some and more than there is
        for (const size_t kept : { (size_t) 1, all/n_layers/4, all/2, all*2 })
        {
            const result disk = run(paths[0], kept, f.draft);
            char line[200];
            snprintf(line, sizeof(line), "%zu of %zu KiB kept: ", kept/1024, all/1024);
            if (!disk.loaded)                    { wrong = std::string(line) + "does not run: " + last_error(); }
            else if (!logged("moe disk: on"))    { wrong = std::string(line) + "the disk mode is not on"; }
            else if (!logged("experts read"))    { wrong = std::string(line) + "no expert was asked for"; }
            else if (!same(plain.odds, disk.odds))     { wrong = std::string(line) + "other odds, by up to " + std::to_string(worst(plain.odds, disk.odds)); }
            else if (!same(plain.drafts, disk.drafts)) { wrong = std::string(line) + "other drafts, by up to " + std::to_string(worst(plain.drafts, disk.drafts)); }
            if (!wrong.empty())
            {
                break;
            }
        }
        if (wrong.empty())
        {
            printf("%-28s same odds, %.1f MB of experts in %d layers%s\n", name.c_str(), all/1e6, (int) n_layers, f.draft ? ", drafts too" : "");
        }
        else
        {
            fail(name, wrong);
        }
    }
    if (!keep)
    {
        drop_files(paths);
    }
    fflush(stdout);
}

static const family & find(const char * arch)
{
    return *std::find_if(std::begin(FAMILIES), std::end(FAMILIES), [&](const family & f) { return strcmp(f.arch, arch) == 0; });
}

static void compare_prompts(const family & f, const recipe & r, const std::string & name, const std::string & folder);

static void test_types(const std::string & folder, bool prompts)
{
    for (const ggml_type type : { GGML_TYPE_F32, GGML_TYPE_F16, GGML_TYPE_BF16, GGML_TYPE_Q4_0, GGML_TYPE_Q4_1, GGML_TYPE_Q5_0, GGML_TYPE_Q5_1, GGML_TYPE_Q8_0,
            GGML_TYPE_Q2_K, GGML_TYPE_Q3_K, GGML_TYPE_Q4_K, GGML_TYPE_Q5_K, GGML_TYPE_Q6_K, GGML_TYPE_IQ1_S, GGML_TYPE_IQ1_M, GGML_TYPE_IQ2_XXS, GGML_TYPE_IQ2_XS,
            GGML_TYPE_IQ2_S, GGML_TYPE_IQ3_XXS, GGML_TYPE_IQ3_S, GGML_TYPE_IQ4_NL, GGML_TYPE_IQ4_XS, GGML_TYPE_TQ1_0, GGML_TYPE_TQ2_0, GGML_TYPE_MXFP4 })
    {
        recipe r;
        r.type = type;
        if (prompts)
        {
            compare_prompts(find("qwen3moe"), r, std::string("qwen3moe ") + ggml_type_name(type), folder);
            continue;
        }
        compare(std::string("qwen3moe ") + ggml_type_name(type), find("qwen3moe"), r, folder, false);
    }
}

//The tier adds the numbers up in another order, so its odds are not equal to the last bit. Small weights round their input to
//8 bits, and now and then such a last bit tips that over to the next step, which F32 weights do not have
static void compare_tier(const family & f, const std::string & folder)
{
    const std::string name = std::string(f.arch) + ", tier";
    float off[2] = {};
    std::string said;
    for (const ggml_type type : { GGML_TYPE_F32, GGML_TYPE_Q4_0 })
    {
        recipe r;
        r.type = type;
        const auto paths = make_model(f, r, folder);
        const result plain = run(paths.at(0), 0, f.draft);
        tier_size = 64 << 20;
        const result tier  = run(paths.at(0), 0, f.draft);
        tier_size = 0;
        drop_files(paths);
        if (!plain.loaded || !tier.loaded)
        {
            return fail(name, "does not run: " + last_error());
        }
        const size_t at = log_text.find("moe tier: off");
        said = at == std::string::npos ? "" : log_text.substr(at, log_text.find('\n', at) - at);
        off[type != GGML_TYPE_F32] = std::max(worst(plain.odds, tier.odds), worst(plain.drafts, tier.drafts));
    }
    char line[100];
    snprintf(line, sizeof(line), "off by %.1e, and %.1e with Q4_0", off[0], off[1]);
    if (off[0] > 1e-4f || off[1] > 0.05f || (!said.empty() && off[0] + off[1] > 0))
    {
        return fail(name, line);
    }
    printf("%-28s %s\n", name.c_str(), said.empty() ? line : said.c_str());
    fflush(stdout);
}

static double typical(const std::vector<float> & a, const std::vector<float> & b)
{
    double sum = a.size() == b.size() ? 0 : INFINITY;
    for (size_t i = 0; i < a.size() && i < b.size(); i++)
    {
        sum += (a[i] - b[i])*(a[i] - b[i]);
    }
    return std::sqrt(sum/a.size());
}

//The graphics chip rounds differently, so this looks for crashes and for differences beyond the ones it has with all weights loaded
static void compare_prompts(const family & f, const recipe & r, const std::string & name, const std::string & folder)
{
    const auto paths = make_model(f, r, folder);
    if (paths.empty())
    {
        return fail(name, "could not be made: " + last_error());
    }
    size_t n_layers = 0;
    const size_t all = expert_bytes(paths, n_layers);
    const result plain = run(paths[0], 0, f.draft);
    chip_used = GRAPHICS;
    const result chip = run(paths[0], 0, f.draft);
    chip_used = PROMPTS;
    const result small = run(paths[0], 1, f.draft);
    const result half  = run(paths[0], all/2, f.draft);
    const bool used = !logged("prompts are left to the processor");
    chip_used = PROCESSOR;
    drop_files(paths);
    if (!plain.loaded || !small.loaded || !half.loaded)
    {
        return fail(name, "does not run: " + last_error());
    }
    char line[200];
    snprintf(line, sizeof(line), "off by %.1e typically, %.1e at most; all on the chip %.1e, %.1e%s", typical(plain.odds, half.odds), worst(plain.odds, half.odds),
        typical(plain.odds, chip.odds), worst(plain.odds, chip.odds), used ? "" : ", NOT USED");
    if (!used || !finite(small.odds) || !same(small.odds, half.odds) || !same(small.drafts, half.drafts) || (chip.loaded && typical(plain.odds, half.odds) > 0.01 + 3*typical(plain.odds, chip.odds)))
    {
        return fail(name, line);
    }
    printf("%-28s %s\n", name.c_str(), line);
    fflush(stdout);
}

static void check(const std::string & name, bool ok, const std::string & wrong)
{
    if (ok) { printf("%-28s as it should be\n", name.c_str()); }
    else    { fail(name, wrong + ": " + last_error()); }
    fflush(stdout);
}

static void test_dense(const std::string & folder)
{
    const auto paths = make_model({ "llama", "expert_count=0 expert_used_count=0" }, {}, folder);
    const result plain = run(paths.at(0), 0, false);
    const result disk  = run(paths.at(0), 1 << 20, false);
    check("a model without experts", plain.loaded && disk.loaded && same(plain.odds, disk.odds) &&
        logged("moe disk: off, the ordinary path is used: this model has no experts"), "other odds, or not said");
    drop_files(paths);
}

//A program started from the Dock may have 256 files open
static void test_few_files(const std::string & folder)
{
    const auto paths = make_model({ "qwen3moe", "block_count=40 expert_feed_forward_length=64" }, {}, folder);
    const result plain = run(paths.at(0), 0, false);
    rlimit normal;
    getrlimit(RLIMIT_NOFILE, &normal);
    rlimit few = normal;
    few.rlim_cur = 32;
    setrlimit(RLIMIT_NOFILE, &few);
    const result disk = run(paths.at(0), 1 << 20, false);
    setrlimit(RLIMIT_NOFILE, &normal);
    check("120 tensors, 32 open files", disk.loaded && same(plain.odds, disk.odds) && logged("moe disk: on, 120 expert tensors of 40 layers"), "not all on the disk");
    drop_files(paths);
}

static void test_file_goes(const std::string & folder)
{
    auto paths = make_model({ "qwen3moe", "" }, {}, folder);
    const std::string path = paths.at(0);
    const result plain = run(path, 0, false);

    int asked = 0;
    const result cut = run(path, 1, false, 2, [&](int i) { asked = i; if (i == 2) { truncate(path.c_str(), 1 << 16); } });
    check("a file cut short", !cut.loaded && asked == 2 && logged("the model's file can no longer be read"), "it went on, or did not say so");

    paths = make_model({ "qwen3moe", "" }, {}, folder);
    const result again = run(path, 1, false, 2, [&](int i) { if (i == 2) { unlink(path.c_str()); } });
    check("a file thrown away", again.loaded && same(plain.odds, again.odds), "other odds");
}

//Draft layers that the engine has no use for are refused, and the model runs as if it had none
static void test_no_draft(const std::string & folder)
{
    for (const family & f : { family { "qwen3moe", "nextn_predict_layers=1", true }, family { "gpt-oss", "nextn_predict_layers=1", true },
        family { "glm4moe", "block_count=5 nextn_predict_layers=2", true }, family { "qwen3moe", "", true } })
    {
        const auto paths = make_model(f, {}, folder);
        const result with = run(paths.at(0), 1 << 20, true);
        const bool   said = logged("drafting: off, the ordinary path is used: ");
        const result none = run(paths.at(0), 1 << 20, false);
        check(std::string("no drafts, ") + f.arch, !with.loaded && with.drafts.empty() && said && none.loaded &&
            with.odds.size() == none.odds.size() && same(with.odds, none.odds), "it was not refused");
        drop_files(paths);
    }
}

//The next reply uses other experts than the one that was stopped, whichever sum that was in
static void test_stopped(const std::string & folder)
{
    const auto paths = make_model({ "qwen3moe", "" }, {}, folder);
    struct { int left = -1; int seen = 0; } stop;
    const auto start = [&](size_t kept, llama_model *& model)
    {
        llama_model_params mparams = llama_model_default_params();
        mparams.n_gpu_layers    = 0;
        mparams.use_extra_bufts = false;
        mparams.moe_disk_size   = kept;
        model = llama_model_load_from_file(paths.at(0).c_str(), mparams);
        llama_context_params cparams = llama_context_default_params();
        cparams.n_ctx     = 64;
        cparams.n_threads = cparams.n_threads_batch = 2;
        cparams.abort_callback = [](void * data)
        {
            auto & s = *(decltype(stop) *) data;
            s.seen++;
            return s.left >= 0 && s.left-- == 0;
        };
        cparams.abort_callback_data = &stop;
        return llama_init_from_model(model, cparams);
    };
    const auto one = [&](llama_context * ctx, int token, std::vector<float> & odds)
    {
        llama_memory_clear(llama_get_memory(ctx), true);
        llama_token id = token;
        const bool ok = llama_decode(ctx, llama_batch_get_one(&id, 1)) == 0;
        const float * logits = ok ? llama_get_logits_ith(ctx, 0) : nullptr;
        odds.assign(logits, logits ? logits + N_VOCAB : logits);
        return ok;
    };
    llama_model * plain_model = nullptr;
    llama_model * disk_model  = nullptr;
    llama_context * plain = start(0, plain_model);
    llama_context * disk  = start(1, disk_model);

    std::vector<std::vector<float>> right(N_VOCAB);
    for (int i = 0; i < N_VOCAB; i++)
    {
        one(plain, i, right[i]);
    }
    std::vector<float> odds;
    stop.seen = 0;
    one(disk, 0, odds);
    const int n_sums = stop.seen;
    int n_stopped = 0, n_other = 0;
    for (int at = 0; at < n_sums; at++)
    {
        for (int k = 0; k < 4; k++)
        {
            stop.left  = at;
            n_stopped += !one(disk, (at*4 + k) % N_VOCAB, odds);
            stop.left  = -1;
            const int next = (at*4 + k + 17) % N_VOCAB;
            n_other += !one(disk, next, odds) || !same(right[next], odds);
        }
    }
    check("replies stopped half way", n_stopped == 4*n_sums && n_other == 0, std::to_string(n_other) + " of " + std::to_string(4*n_sums) + " gave other odds, " +
        std::to_string(n_stopped) + " stopped");
    llama_free(plain);
    llama_free(disk);
    llama_model_free(plain_model);
    llama_model_free(disk_model);
    drop_files(paths);
}

int main(int argc, char ** argv)
{
    std::vector<std::string> names;
    std::string folder;
    bool tier = false;
    bool prompts = false;
    for (int i = 1; i < argc; i++)
    {
        if      (strcmp(argv[i], "-v") == 0) { verbose = true; }
        else if (strcmp(argv[i], "-t") == 0) { tier = true; }
        else if (strcmp(argv[i], "-g") == 0) { prompts = true; }
        else if (strcmp(argv[i], "-k") == 0 && i + 1 < argc) { folder = argv[++i]; }
        else { names.push_back(argv[i]); }
    }
    const bool keep = !folder.empty();
    if (!keep)
    {
        const char * place = getenv("TMPDIR");
        folder = std::string(place ? place : "/tmp") + "/test-moe-any-XXXXXX";
        mkdtemp(&folder[0]);
    }
    llama_backend_init();
    llama_log_set(keep_log, nullptr);

    const auto wanted = [&](const char * name)
    {
        return names.empty() || std::find(names.begin(), names.end(), name) != names.end();
    };
    for (const family & f : FAMILIES)
    {
        if (!wanted(f.arch))
        {
            continue;
        }
        if (tier)
        {
            compare_tier(f, folder);
            continue;
        }
        if (prompts)
        {
            compare_prompts(f, {}, f.arch, folder);
            continue;
        }
        compare(f.arch, f, {}, folder, keep);
        recipe r;
        r.n_files = 3;
        r.merged  = false;
        if (n_joined > 0) //Older files have the two apart
        {
            compare(std::string(f.arch) + ", apart in 3 files", f, r, folder, keep);
        }
    }
    if (wanted("types"))   { test_types(folder, prompts); }
    if (wanted("odd") && !prompts)
    {
        recipe r;
        r.n_files = 3;
        compare("qwen3moe in 3 files", find("qwen3moe"), r, folder, false);
        test_dense(folder);
        test_few_files(folder);
        test_stopped(folder);
        test_no_draft(folder);
        test_file_goes(folder);
    }

    if (!keep)
    {
        rmdir(folder.c_str());
    }
    llama_backend_free();
    printf(n_bad ? "%d checks failed\n" : "every check passed\n", n_bad);
    return n_bad ? 1 : 0;
}
