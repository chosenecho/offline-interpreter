#include <jni.h>
#include <android/log.h>
#include <chrono>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

#ifdef ENABLE_LLAMA_CPP
#include "llama.h"
#endif

#define LOG_TAG "HyMtJni"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, LOG_TAG, __VA_ARGS__)

namespace {

struct HyMtSession {
    std::string model_path;
    int decode_threads = 4;
    int prefill_threads = 4;
    int context_len = 512;
    std::mutex mu;
    long long last_prefill_ms = 0;
    long long last_decode_ms = 0;
    long long last_prompt_tokens = 0;
    long long last_gen_tokens = 0;
    long long last_total_ms = 0;
#ifdef ENABLE_LLAMA_CPP
    llama_model* model = nullptr;
    llama_context* ctx = nullptr;
    const llama_vocab* vocab = nullptr;
#endif
};

#ifdef ENABLE_LLAMA_CPP
std::string apply_hymt3_chat_template(const llama_model* model, const std::string& user_prompt) {
    const char* tmpl = llama_model_chat_template(model, nullptr);
    llama_chat_message msg{"user", user_prompt.c_str()};
    std::vector<char> buf(user_prompt.size() * 2 + 256);
    int32_t needed = llama_chat_apply_template(tmpl, &msg, 1, true, buf.data(), static_cast<int32_t>(buf.size()));
    if (needed < 0) {
        needed = llama_chat_apply_template("hunyuan-dense", &msg, 1, true, buf.data(), static_cast<int32_t>(buf.size()));
    }
    if (needed > static_cast<int32_t>(buf.size())) {
        buf.resize(static_cast<size_t>(needed) + 1);
        needed = llama_chat_apply_template(tmpl ? tmpl : "hunyuan-dense", &msg, 1, true, buf.data(), static_cast<int32_t>(buf.size()));
        if (needed < 0) {
            needed = llama_chat_apply_template("hunyuan-dense", &msg, 1, true, buf.data(), static_cast<int32_t>(buf.size()));
        }
    }
    if (needed < 0) {
        return user_prompt;
    }
    return std::string(buf.data(), static_cast<size_t>(needed));
}
#endif

}  // namespace

extern "C" {

JNIEXPORT jlong JNICALL
Java_com_offline_interpreter_ai_HyMtJniTranslator_nativeInit(
    JNIEnv* env,
    jobject /*thiz*/,
    jstring modelPath,
    jint decodeThreads,
    jint prefillThreads,
    jint contextLen
) {
    const char* path_c = env->GetStringUTFChars(modelPath, nullptr);
    auto* session = new HyMtSession();
    session->model_path = path_c ? path_c : "";
    session->decode_threads = decodeThreads > 0 ? decodeThreads : 4;
    session->prefill_threads = prefillThreads > 0 ? prefillThreads : session->decode_threads;
    session->context_len = contextLen > 0 ? contextLen : 512;
    env->ReleaseStringUTFChars(modelPath, path_c);

#ifdef ENABLE_LLAMA_CPP
    llama_backend_init();

    llama_model_params mparams = llama_model_default_params();
    mparams.n_gpu_layers = 0;  // CPU 端侧稳定档（IQ2_M 仅 ~666MB）

    session->model = llama_model_load_from_file(session->model_path.c_str(), mparams);
    if (!session->model) {
        LOGE("Failed to load Hy-MT3 GGUF from: %s", session->model_path.c_str());
        delete session;
        return 0L;
    }

    llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx = static_cast<uint32_t>(session->context_len);
    cparams.n_batch = 512;
    cparams.n_threads = session->decode_threads;
    cparams.n_threads_batch = session->prefill_threads;
    cparams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED;

    session->ctx = llama_init_from_model(session->model, cparams);
    if (!session->ctx) {
        LOGE("Failed to create llama_context");
        llama_model_free(session->model);
        delete session;
        return 0L;
    }
    session->vocab = llama_model_get_vocab(session->model);
    LOGI("Hy-MT3-1.8B (llama.cpp) loaded OK: %s (decode=%d, prefill=%d, ctx=%d, fa=ON)",
         session->model_path.c_str(), session->decode_threads, session->prefill_threads, session->context_len);
    LOGI("System SIMD: %s", llama_print_system_info());
#else
    LOGW("hy_mt_jni built in Stub mode (place llama.cpp in cpp/third_party/llama.cpp to enable real IQ2_M inference)");
#endif
    return reinterpret_cast<jlong>(session);
}

JNIEXPORT jstring JNICALL
Java_com_offline_interpreter_ai_HyMtJniTranslator_nativeTranslate(
    JNIEnv* env,
    jobject /*thiz*/,
    jlong handle,
    jstring prompt,
    jfloat temperature,
    jint maxTokens
) {
    auto* session = reinterpret_cast<HyMtSession*>(handle);
    if (!session) {
        return env->NewStringUTF("");
    }
    const char* prompt_c = env->GetStringUTFChars(prompt, nullptr);
    std::string prompt_str = prompt_c ? prompt_c : "";
    env->ReleaseStringUTFChars(prompt, prompt_c);

    std::lock_guard<std::mutex> lock(session->mu);
#ifdef ENABLE_LLAMA_CPP
    if (!session->ctx || !session->vocab) {
        return env->NewStringUTF("");
    }

    // 清空上一句 KV Cache，保证低内存与零串扰（上下文已由 HyMtPromptBuilder 注入 prompt）
    llama_memory_clear(llama_get_memory(session->ctx), true);

    std::string formatted = apply_hymt3_chat_template(session->model, prompt_str);

    // 1. Tokenize
    int32_t n_prompt = -llama_tokenize(session->vocab, formatted.c_str(), static_cast<int32_t>(formatted.size()), nullptr, 0, true, true);
    if (n_prompt <= 0) {
        return env->NewStringUTF("");
    }
    std::vector<llama_token> tokens(static_cast<size_t>(n_prompt));
    if (llama_tokenize(session->vocab, formatted.c_str(), static_cast<int32_t>(formatted.size()), tokens.data(), n_prompt, true, true) < 0) {
        LOGE("Tokenization failed");
        return env->NewStringUTF("");
    }

    // 2. 极速低延迟采样链：仅对最近 64 个 token 做 1.05 去重惩罚 + Greedy（跳过 12 万词表 softmax 排序）
    auto sparams = llama_sampler_chain_default_params();
    llama_sampler* smpl = llama_sampler_chain_init(sparams);
    llama_sampler_chain_add(
        smpl,
        llama_sampler_init_penalties(llama_vocab_n_tokens(session->vocab), 64, 1.05f, 0.0f, 0.0f)
    );
    if (temperature <= 0.25f) {
        llama_sampler_chain_add(smpl, llama_sampler_init_greedy());
    } else {
        llama_sampler_chain_add(smpl, llama_sampler_init_top_k(20));
        llama_sampler_chain_add(smpl, llama_sampler_init_top_p(0.6f, 1));
        llama_sampler_chain_add(smpl, llama_sampler_init_temp(temperature));
        llama_sampler_chain_add(smpl, llama_sampler_init_dist(42));
    }

    // 3. Prefill + Decode（带精确耗时统计）
    const auto t_start = std::chrono::steady_clock::now();
    llama_batch batch = llama_batch_get_one(tokens.data(), static_cast<int32_t>(tokens.size()));
    std::string output;
    int limit = maxTokens > 0 ? maxTokens : 160;
    int n_gen = 0;
    long long prefill_ms = 0;

    for (int i = 0; i < limit; ++i) {
        if (llama_decode(session->ctx, batch) != 0) {
            LOGE("llama_decode failed at step %d", i);
            break;
        }
        if (i == 0) {
            prefill_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                std::chrono::steady_clock::now() - t_start
            ).count();
        }
        llama_token tok = llama_sampler_sample(smpl, session->ctx, -1);
        if (llama_vocab_is_eog(session->vocab, tok)) {
            break;
        }
        char piece[256];
        int32_t n = llama_token_to_piece(session->vocab, tok, piece, sizeof(piece), 0, true);
        if (n > 0) {
            output.append(piece, static_cast<size_t>(n));
        }
        n_gen++;
        batch = llama_batch_get_one(&tok, 1);
    }

    const auto total_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - t_start
    ).count();
    const long long decode_ms = (total_ms - prefill_ms) > 0 ? (total_ms - prefill_ms) : 1;
    session->last_prefill_ms = prefill_ms;
    session->last_decode_ms = decode_ms;
    session->last_prompt_tokens = n_prompt;
    session->last_gen_tokens = n_gen;
    session->last_total_ms = total_ms;
    const double tps = (n_gen * 1000.0) / static_cast<double>(decode_ms);
    LOGI("Translate done: prompt=%d tok (%lldms), gen=%d tok (%lldms, %.1f tok/s), total=%lldms",
         n_prompt, prefill_ms, n_gen, decode_ms, tps, total_ms);

    llama_sampler_free(smpl);
    return env->NewStringUTF(output.c_str());
#else
    (void)temperature;
    (void)maxTokens;
    std::string marker = "【待翻译文本】\n";
    size_t pos = prompt_str.rfind(marker);
    std::string src = (pos != std::string::npos)
        ? prompt_str.substr(pos + marker.size())
        : prompt_str.substr(prompt_str.rfind("\n\n") == std::string::npos ? 0 : prompt_str.rfind("\n\n") + 2);
    std::string output = "[Hy-MT3-IQ2_M Stub] " + src;
    return env->NewStringUTF(output.c_str());
#endif
}

JNIEXPORT jlongArray JNICALL
Java_com_offline_interpreter_ai_HyMtJniTranslator_nativeGetLastStats(
    JNIEnv* env,
    jobject /*thiz*/,
    jlong handle
) {
    jlongArray arr = env->NewLongArray(5);
    if (!arr) return nullptr;
    jlong values[5] = {0, 0, 0, 0, 0};
    auto* session = reinterpret_cast<HyMtSession*>(handle);
    if (session) {
        std::lock_guard<std::mutex> lock(session->mu);
        values[0] = static_cast<jlong>(session->last_prefill_ms);
        values[1] = static_cast<jlong>(session->last_decode_ms);
        values[2] = static_cast<jlong>(session->last_prompt_tokens);
        values[3] = static_cast<jlong>(session->last_gen_tokens);
        values[4] = static_cast<jlong>(session->last_total_ms);
    }
    env->SetLongArrayRegion(arr, 0, 5, values);
    return arr;
}

JNIEXPORT void JNICALL
Java_com_offline_interpreter_ai_HyMtJniTranslator_nativeRelease(
    JNIEnv* /*env*/,
    jobject /*thiz*/,
    jlong handle
) {
    auto* session = reinterpret_cast<HyMtSession*>(handle);
    if (!session) return;
#ifdef ENABLE_LLAMA_CPP
    if (session->ctx) llama_free(session->ctx);
    if (session->model) llama_model_free(session->model);
#endif
    delete session;
    LOGI("Hy-MT3 session released");
}

}  // extern "C"
