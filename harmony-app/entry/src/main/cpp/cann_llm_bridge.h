#pragma once

#include <chrono>
#include <cstdint>
#include <dlfcn.h>
#include <string>
#include <vector>

namespace offline_ai {

// Dynamic dlopen bridge to Huawei CANNKit LLM Engine (libcann_llm_engine.so, API 24+, Kirin X90 / CANN NPU)
class CannLlmBridge {
public:
    using ContextPtr = void*;
    using ExecutorPtr = void*;
    using PromptPtr = void*;
    using ReturnCode = int32_t;  // OH_NN_SUCCESS == 0

    struct RunResult {
        bool ok = false;
        std::string text;
        int64_t total_ms = 0;
        int64_t output_tokens = 0;
        std::string error;
    };

    static bool is_library_available() {
        void* handle = dlopen("libcann_llm_engine.so", RTLD_LAZY);
        if (!handle) {
            return false;
        }
        void* sym = dlsym(handle, "HMS_LLMEngineContext_CreateFromContextJson");
        dlclose(handle);
        return sym != nullptr;
    }

    CannLlmBridge() = default;
    ~CannLlmBridge() { release(); }

    bool init(const std::string& context_json, const std::string& executor_json, std::string& err) {
        lib_ = dlopen("libcann_llm_engine.so", RTLD_LAZY);
        if (!lib_) {
            err = "libcann_llm_engine.so unavailable on this device";
            return false;
        }

        fn_ctx_create_ = reinterpret_cast<FnCtxCreate>(dlsym(lib_, "HMS_LLMEngineContext_CreateFromContextJson"));
        fn_ctx_destroy_ = reinterpret_cast<FnCtxDestroy>(dlsym(lib_, "HMS_LLMEngine_Context_Destroy"));
        fn_exec_create_ = reinterpret_cast<FnExecCreate>(dlsym(lib_, "HMS_LLMEngineExecutor_CreateFromExecutorJson"));
        fn_exec_destroy_ = reinterpret_cast<FnExecDestroy>(dlsym(lib_, "HMS_LLMEngineExecutor_Destroy"));
        fn_prompt_create_ = reinterpret_cast<FnPromptCreate>(dlsym(lib_, "HMS_LLMEnginePrompt_Create"));
        fn_prompt_set_text_ = reinterpret_cast<FnPromptSetText>(dlsym(lib_, "HMS_LLMEnginePrompt_SetText"));
        fn_prompt_destroy_ = reinterpret_cast<FnPromptDestroy>(dlsym(lib_, "HMS_LLMEnginePrompt_Destroy"));
        fn_generate_ = reinterpret_cast<FnGenerate>(dlsym(lib_, "HMS_LLMEngineExecutor_Generate"));
        fn_get_all_len_ = reinterpret_cast<FnGetAllLen>(dlsym(lib_, "HMS_LLMEngineContext_GetAllGenerationLen"));
        fn_get_all_gen_ = reinterpret_cast<FnGetAllGen>(dlsym(lib_, "HMS_LLMEngineContext_GetAllGeneration"));
        fn_get_out_tokens_ = reinterpret_cast<FnGetOutTokens>(dlsym(lib_, "HMS_LLMEngineContext_GetOutputTokenCount"));

        if (!fn_ctx_create_ || !fn_ctx_destroy_ || !fn_exec_create_ || !fn_exec_destroy_ ||
            !fn_prompt_create_ || !fn_prompt_set_text_ || !fn_prompt_destroy_ ||
            !fn_generate_ || !fn_get_all_len_ || !fn_get_all_gen_) {
            err = "Missing required HMS_LLMEngine symbols in libcann_llm_engine.so";
            release();
            return false;
        }

        ctx_ = fn_ctx_create_(context_json.c_str());
        if (!ctx_) {
            err = "HMS_LLMEngineContext_CreateFromContextJson failed";
            release();
            return false;
        }
        executor_ = fn_exec_create_(executor_json.c_str());
        if (!executor_) {
            err = "HMS_LLMEngineExecutor_CreateFromExecutorJson failed";
            release();
            return false;
        }
        return true;
    }

    RunResult generate(const std::string& prompt_text) {
        RunResult res;
        if (!ctx_ || !executor_) {
            res.error = "CANN LLM engine not initialized";
            return res;
        }

        PromptPtr prompt = fn_prompt_create_();
        if (!prompt) {
            res.error = "HMS_LLMEnginePrompt_Create failed";
            return res;
        }

        const auto t0 = std::chrono::steady_clock::now();
        ReturnCode rc = fn_prompt_set_text_(prompt, prompt_text.c_str());
        if (rc != 0) {
            fn_prompt_destroy_(&prompt);
            res.error = "HMS_LLMEnginePrompt_SetText failed";
            return res;
        }

        rc = fn_generate_(executor_, ctx_, prompt);
        fn_prompt_destroy_(&prompt);
        res.total_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now() - t0
        ).count();

        if (rc != 0) {
            res.error = "HMS_LLMEngineExecutor_Generate failed (rc=" + std::to_string(rc) + ")";
            return res;
        }

        uint32_t gen_len = 0;
        if (fn_get_all_len_(ctx_, &gen_len) == 0 && gen_len > 0) {
            std::vector<char> buf(static_cast<size_t>(gen_len) + 1, '\0');
            if (fn_get_all_gen_(ctx_, buf.data(), gen_len) == 0) {
                res.text.assign(buf.data(), strnlen(buf.data(), gen_len));
            }
        }
        if (fn_get_out_tokens_) {
            uint64_t tok_count = 0;
            if (fn_get_out_tokens_(ctx_, &tok_count) == 0) {
                res.output_tokens = static_cast<int64_t>(tok_count);
            }
        }
        res.ok = true;
        return res;
    }

    void release() {
        if (executor_ && fn_exec_destroy_) {
            fn_exec_destroy_(&executor_);
            executor_ = nullptr;
        }
        if (ctx_ && fn_ctx_destroy_) {
            fn_ctx_destroy_(&ctx_);
            ctx_ = nullptr;
        }
        if (lib_) {
            dlclose(lib_);
            lib_ = nullptr;
        }
    }

private:
    using FnCtxCreate = ContextPtr (*)(const char*);
    using FnCtxDestroy = void (*)(ContextPtr*);
    using FnExecCreate = ExecutorPtr (*)(const char*);
    using FnExecDestroy = void (*)(ExecutorPtr*);
    using FnPromptCreate = PromptPtr (*)(void);
    using FnPromptSetText = ReturnCode (*)(PromptPtr, const char*);
    using FnPromptDestroy = void (*)(PromptPtr*);
    using FnGenerate = ReturnCode (*)(ExecutorPtr, ContextPtr, const void*);
    using FnGetAllLen = ReturnCode (*)(const void*, uint32_t*);
    using FnGetAllGen = ReturnCode (*)(const void*, char*, uint32_t);
    using FnGetOutTokens = ReturnCode (*)(const void*, uint64_t*);

    void* lib_ = nullptr;
    ContextPtr ctx_ = nullptr;
    ExecutorPtr executor_ = nullptr;

    FnCtxCreate fn_ctx_create_ = nullptr;
    FnCtxDestroy fn_ctx_destroy_ = nullptr;
    FnExecCreate fn_exec_create_ = nullptr;
    FnExecDestroy fn_exec_destroy_ = nullptr;
    FnPromptCreate fn_prompt_create_ = nullptr;
    FnPromptSetText fn_prompt_set_text_ = nullptr;
    FnPromptDestroy fn_prompt_destroy_ = nullptr;
    FnGenerate fn_generate_ = nullptr;
    FnGetAllLen fn_get_all_len_ = nullptr;
    FnGetAllGen fn_get_all_gen_ = nullptr;
    FnGetOutTokens fn_get_out_tokens_ = nullptr;
};

}  // namespace offline_ai
