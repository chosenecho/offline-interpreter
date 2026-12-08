#include <napi/native_api.h>
#include <hilog/log.h>
#include <mindspore/context.h>
#include <mindspore/model.h>
#include <mindspore/tensor.h>
#include <mindspore/types.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstring>
#include <fstream>
#include <memory>
#include <mutex>
#include <string>
#include <sys/stat.h>
#include <unordered_map>
#include <vector>

#if defined(__aarch64__)
#include <sys/auxv.h>
#ifndef HWCAP_ASIMDDP
#define HWCAP_ASIMDDP (1 << 20)
#endif
#ifndef HWCAP2_I8MM
#define HWCAP2_I8MM (1 << 13)
#endif
#endif

#ifdef ENABLE_LLAMA_CPP
#include "llama.h"
#endif

#include "cann_llm_bridge.h"
#include "fbank_extractor.h"

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0x3200
#define LOG_TAG "OfflineAiNapi"

namespace {

bool file_exists(const std::string& p) {
    if (p.empty()) return false;
    struct stat st{};
    return stat(p.c_str(), &st) == 0 && S_ISREG(st.st_mode);
}

std::string get_napi_string(napi_env env, napi_value val) {
    size_t len = 0;
    if (napi_get_value_string_utf8(env, val, nullptr, 0, &len) != napi_ok) {
        return "";
    }
    std::string out(len, '\0');
    size_t copied = 0;
    napi_get_value_string_utf8(env, val, out.data(), len + 1, &copied);
    out.resize(copied);
    return out;
}

void set_prop_str(napi_env env, napi_value obj, const char* key, const std::string& v) {
    napi_value nv = nullptr;
    napi_create_string_utf8(env, v.c_str(), v.size(), &nv);
    napi_set_named_property(env, obj, key, nv);
}

void set_prop_i64(napi_env env, napi_value obj, const char* key, int64_t v) {
    napi_value nv = nullptr;
    napi_create_int64(env, v, &nv);
    napi_set_named_property(env, obj, key, nv);
}

void set_prop_bool(napi_env env, napi_value obj, const char* key, bool v) {
    napi_value nv = nullptr;
    napi_get_boolean(env, v, &nv);
    napi_set_named_property(env, obj, key, nv);
}

// ======================= Translator Session Registry =======================

struct TranslatorSession {
    std::mutex mu;
    std::string backend = "stub";
    std::string model_path;
    int decode_threads = 4;
    int prefill_threads = 4;
    int context_len = 512;

    std::unique_ptr<offline_ai::CannLlmBridge> cann;
#ifdef ENABLE_LLAMA_CPP
    llama_model* model = nullptr;
    llama_context* ctx = nullptr;
    const llama_vocab* vocab = nullptr;
    std::vector<llama_token> last_prompt_tokens;
#endif

    ~TranslatorSession() {
        if (cann) {
            cann->release();
        }
#ifdef ENABLE_LLAMA_CPP
        if (ctx) llama_free(ctx);
        if (model) llama_model_free(model);
#endif
    }
};

std::mutex g_trans_mu;
std::unordered_map<int64_t, std::shared_ptr<TranslatorSession>> g_translators;
std::atomic<int64_t> g_next_handle{1000};

#ifdef ENABLE_LLAMA_CPP
std::string apply_hymt3_chat_template(const llama_model* model, const std::string& user_prompt) {
    const char* tmpl = llama_model_chat_template(model, nullptr);
    llama_chat_message msg{"user", user_prompt.c_str()};
    std::vector<char> buf(user_prompt.size() * 2 + 256);
    int32_t needed = llama_chat_apply_template(
        tmpl, &msg, 1, true, buf.data(), static_cast<int32_t>(buf.size())
    );
    if (needed < 0) {
        needed = llama_chat_apply_template(
            "hunyuan-dense", &msg, 1, true, buf.data(), static_cast<int32_t>(buf.size())
        );
    }
    if (needed > static_cast<int32_t>(buf.size())) {
        buf.resize(static_cast<size_t>(needed) + 1);
        needed = llama_chat_apply_template(
            tmpl ? tmpl : "hunyuan-dense", &msg, 1, true, buf.data(), static_cast<int32_t>(buf.size())
        );
        if (needed < 0) {
            needed = llama_chat_apply_template(
                "hunyuan-dense", &msg, 1, true, buf.data(), static_cast<int32_t>(buf.size())
            );
        }
    }
    if (needed < 0) {
        return user_prompt;
    }
    return std::string(buf.data(), static_cast<size_t>(needed));
}
#endif

// ======================= MindSpore Lite NNRt Registry =======================

struct MindSporeSession {
    std::mutex mu;
    std::string model_path;
    std::string backend = "mindspore-cpu";
    std::string device_name = "CPU";
    int perf_mode = 3;  // OH_AI_PERFORMANCE_HIGH
    bool is_asr = false;
    OH_AI_ModelHandle model = nullptr;
    OH_AI_ContextHandle ctx = nullptr;
    offline_ai::FbankExtractor fbank;
    std::vector<std::string> tokens;

    bool rebuild_model(std::string& err) {
        if (model) {
            OH_AI_ModelDestroy(&model);
            model = nullptr;
        }
        if (ctx) {
            OH_AI_ContextDestroy(&ctx);
            ctx = nullptr;
        }

        ctx = OH_AI_ContextCreate();
        if (!ctx) {
            err = "OH_AI_ContextCreate failed";
            return false;
        }
        OH_AI_ContextSetThreadNum(ctx, 4);
        OH_AI_ContextSetThreadAffinityMode(ctx, 1);  // big cores first

        // 1. Prefer dedicated Kirin NPU accelerator via NNRt
        size_t nnrt_count = 0;
        NNRTDeviceDesc* descs = OH_AI_GetAllNNRTDeviceDescs(&nnrt_count);
        bool has_accel = false;
        size_t accel_id = 0;
        std::string accel_name;
        if (descs && nnrt_count > 0) {
            for (size_t i = 0; i < nnrt_count; ++i) {
                NNRTDeviceDesc* d = OH_AI_GetElementOfNNRTDeviceDescs(descs, i);
                if (!d) continue;
                if (OH_AI_GetTypeFromNNRTDeviceDesc(d) == OH_AI_NNRTDEVICE_ACCELERATOR) {
                    has_accel = true;
                    accel_id = OH_AI_GetDeviceIdFromNNRTDeviceDesc(d);
                    const char* n = OH_AI_GetNameFromNNRTDeviceDesc(d);
                    accel_name = n ? n : "Kirin-NNRt-Accelerator";
                    break;
                }
            }
            OH_AI_DestroyAllNNRTDeviceDescs(&descs);
        }

        if (has_accel) {
            OH_AI_DeviceInfoHandle nnrt_dev = OH_AI_CreateNNRTDeviceInfoByType(OH_AI_NNRTDEVICE_ACCELERATOR);
            if (nnrt_dev) {
                OH_AI_DeviceInfoSetDeviceId(nnrt_dev, accel_id);
                OH_AI_DeviceInfoSetPerformanceMode(
                    nnrt_dev, static_cast<OH_AI_PerformanceMode>(std::max(0, std::min(4, perf_mode)))
                );
                OH_AI_DeviceInfoSetPriority(nnrt_dev, OH_AI_PRIORITY_HIGH);
                OH_AI_ContextAddDeviceInfo(ctx, nnrt_dev);
                backend = "mindspore-nnrt-npu";
                device_name = accel_name;
            }
        }

        // 2. Always append CPU fallback for heterogeneous unsupported ops
        OH_AI_DeviceInfoHandle cpu_dev = OH_AI_DeviceInfoCreate(OH_AI_DEVICETYPE_CPU);
        if (cpu_dev) {
#if defined(__aarch64__)
            OH_AI_DeviceInfoSetEnableFP16(cpu_dev, true);
#else
            OH_AI_DeviceInfoSetEnableFP16(cpu_dev, false);
#endif
            OH_AI_ContextAddDeviceInfo(ctx, cpu_dev);
            if (!has_accel) {
                backend = "mindspore-cpu";
                device_name = "CPU";
            }
        }

        model = OH_AI_ModelCreate();
        if (!model) {
            err = "OH_AI_ModelCreate failed";
            return false;
        }
        OH_AI_Status st = OH_AI_ModelBuildFromFile(model, model_path.c_str(), OH_AI_MODELTYPE_MINDIR, ctx);
        if (st != OH_AI_STATUS_SUCCESS) {
            err = "OH_AI_ModelBuildFromFile failed (status=" + std::to_string(static_cast<int>(st)) + ")";
            OH_AI_ModelDestroy(&model);
            model = nullptr;
            return false;
        }
        return true;
    }

    ~MindSporeSession() {
        if (model) OH_AI_ModelDestroy(&model);
        if (ctx) OH_AI_ContextDestroy(&ctx);
    }
};

std::mutex g_ms_mu;
std::unordered_map<int64_t, std::shared_ptr<MindSporeSession>> g_ms_models;

// ======================= 1. probeNpuHardware =======================

napi_value ProbeNpuHardware(napi_env env, napi_callback_info /*info*/) {
    napi_value result = nullptr;
    napi_create_object(env, &result);

#if defined(__aarch64__)
    std::string arch = "arm64-v8a";
    std::string feats = "neon";
    unsigned long hwcap = getauxval(AT_HWCAP);
    unsigned long hwcap2 = getauxval(AT_HWCAP2);
    if (hwcap & HWCAP_ASIMDDP) feats += "+dotprod";
    if (hwcap2 & HWCAP2_I8MM) feats += "+i8mm";
#ifdef ENABLE_LLAMA_CPP
    std::string llama_label = "llama.cpp ARM64 (KleidiAI + " + feats + ")";
#else
    std::string llama_label = "Stub (llama.cpp disabled)";
#endif
#elif defined(__x86_64__)
    std::string arch = "x86_64";
    std::string feats = "avx2+fma";
#ifdef ENABLE_LLAMA_CPP
    std::string llama_label = "llama.cpp x86_64 (AVX2+FMA)";
#else
    std::string llama_label = "Stub (llama.cpp disabled)";
#endif
#else
    std::string arch = "unknown";
    std::string feats = "generic";
    std::string llama_label = "llama.cpp generic";
#endif

    set_prop_str(env, result, "arch", arch);
    set_prop_str(env, result, "cpuFeatures", feats);
    set_prop_str(env, result, "llamaBackendLabel", llama_label);

    napi_value arr = nullptr;
    napi_create_array(env, &arr);
    bool has_accel = false;
    size_t nnrt_count = 0;
    NNRTDeviceDesc* descs = OH_AI_GetAllNNRTDeviceDescs(&nnrt_count);
    if (descs && nnrt_count > 0) {
        for (size_t i = 0; i < nnrt_count; ++i) {
            NNRTDeviceDesc* d = OH_AI_GetElementOfNNRTDeviceDescs(descs, i);
            if (!d) continue;
            OH_AI_NNRTDeviceType dt = OH_AI_GetTypeFromNNRTDeviceDesc(d);
            std::string type_str = "OTHERS";
            if (dt == OH_AI_NNRTDEVICE_ACCELERATOR) {
                type_str = "ACCELERATOR";
                has_accel = true;
            } else if (dt == OH_AI_NNRTDEVICE_GPU) {
                type_str = "GPU";
            } else if (dt == OH_AI_NNRTDEVICE_CPU) {
                type_str = "CPU";
            }
            const char* name_c = OH_AI_GetNameFromNNRTDeviceDesc(d);
            napi_value item = nullptr;
            napi_create_object(env, &item);
            set_prop_i64(env, item, "deviceId", static_cast<int64_t>(OH_AI_GetDeviceIdFromNNRTDeviceDesc(d)));
            set_prop_str(env, item, "deviceName", name_c ? name_c : "Unknown");
            set_prop_str(env, item, "deviceType", type_str);
            napi_set_element(env, arr, static_cast<uint32_t>(i), item);
        }
        OH_AI_DestroyAllNNRTDeviceDescs(&descs);
    }

    set_prop_bool(env, result, "hasNnrtAccelerator", has_accel);
    napi_set_named_property(env, result, "nnrtDevices", arr);
    set_prop_bool(env, result, "hasCannLlmLibrary", offline_ai::CannLlmBridge::is_library_available());
    set_prop_bool(env, result, "hasMindSporeNdk", true);
    return result;
}

// ======================= 2. Translator Async N-API =======================

struct InitTransWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::string model_path;
    int decode_threads = 4;
    int prefill_threads = 4;
    int context_len = 512;
    std::string cann_dir;

    int64_t out_handle = 0;
    std::string out_backend;
    std::string out_error;
};

void ExecuteInitTrans(napi_env /*env*/, void* data) {
    auto* w = static_cast<InitTransWork*>(data);
    auto session = std::make_shared<TranslatorSession>();
    session->model_path = w->model_path;
    session->decode_threads = w->decode_threads > 0 ? w->decode_threads : 4;
    session->prefill_threads = w->prefill_threads > 0 ? w->prefill_threads : session->decode_threads;
    session->context_len = w->context_len > 0 ? w->context_len : 512;

    // 1. Try Huawei CANNKit LLM Engine if config files & runtime exist
    if (!w->cann_dir.empty()) {
        const std::string ctx_json = w->cann_dir + "/context.json";
        const std::string exec_json = w->cann_dir + "/executor.json";
        if (file_exists(ctx_json) && file_exists(exec_json)) {
            auto cann = std::make_unique<offline_ai::CannLlmBridge>();
            std::string cann_err;
            if (cann->init(ctx_json, exec_json, cann_err)) {
                session->cann = std::move(cann);
                session->backend = "cann-npu-llm";
                int64_t id = g_next_handle.fetch_add(1);
                {
                    std::lock_guard<std::mutex> lock(g_trans_mu);
                    g_translators[id] = session;
                }
                w->out_handle = id;
                w->out_backend = session->backend;
                OH_LOG_INFO(LOG_APP, "CANNKit LLM Engine initialized OK from %{public}s", w->cann_dir.c_str());
                return;
            }
            OH_LOG_WARN(LOG_APP, "CANNKit LLM skipped: %{public}s; falling back to llama.cpp", cann_err.c_str());
        }
    }

    // 2. Mainline Hy-MT3-1.8B via llama.cpp (ARM64 KleidiAI / x86_64 AVX2)
#ifdef ENABLE_LLAMA_CPP
    if (!file_exists(session->model_path)) {
        w->out_error = "GGUF model file not found: " + session->model_path;
        return;
    }
    llama_backend_init();
    llama_model_params mparams = llama_model_default_params();
    mparams.n_gpu_layers = 0;

    session->model = llama_model_load_from_file(session->model_path.c_str(), mparams);
    if (!session->model) {
        w->out_error = "Failed to load GGUF model: " + session->model_path;
        return;
    }

    llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx = static_cast<uint32_t>(session->context_len);
    cparams.n_batch = 512;
    cparams.n_threads = session->decode_threads;
    cparams.n_threads_batch = session->prefill_threads;
    cparams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED;

    session->ctx = llama_init_from_model(session->model, cparams);
    if (!session->ctx) {
        w->out_error = "Failed to create llama_context";
        return;
    }
    session->vocab = llama_model_get_vocab(session->model);
#if defined(__aarch64__)
    session->backend = "llama-cpp-kleidiai";
#elif defined(__x86_64__)
    session->backend = "llama-cpp-avx2";
#else
    session->backend = "llama-cpp-cpu";
#endif
    int64_t id = g_next_handle.fetch_add(1);
    {
        std::lock_guard<std::mutex> lock(g_trans_mu);
        g_translators[id] = session;
    }
    w->out_handle = id;
    w->out_backend = session->backend;
    OH_LOG_INFO(LOG_APP, "Hy-MT3 llama.cpp loaded OK (backend=%{public}s, dec=%{public}d, pf=%{public}d)",
                session->backend.c_str(), session->decode_threads, session->prefill_threads);
#else
    session->backend = "stub";
    int64_t id = g_next_handle.fetch_add(1);
    {
        std::lock_guard<std::mutex> lock(g_trans_mu);
        g_translators[id] = session;
    }
    w->out_handle = id;
    w->out_backend = session->backend;
#endif
}

void CompleteInitTrans(napi_env env, napi_status /*status*/, void* data) {
    auto* w = static_cast<InitTransWork*>(data);
    napi_value obj = nullptr;
    napi_create_object(env, &obj);
    set_prop_i64(env, obj, "handle", w->out_handle);
    set_prop_str(env, obj, "backend", w->out_backend);
    set_prop_str(env, obj, "errorMessage", w->out_error);
    napi_resolve_deferred(env, w->deferred, obj);
    napi_delete_async_work(env, w->work);
    delete w;
}

napi_value InitTranslatorAsync(napi_env env, napi_callback_info info) {
    size_t argc = 5;
    napi_value args[5] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    auto* w = new InitTransWork();
    if (argc >= 1) w->model_path = get_napi_string(env, args[0]);
    if (argc >= 2) napi_get_value_int32(env, args[1], &w->decode_threads);
    if (argc >= 3) napi_get_value_int32(env, args[2], &w->prefill_threads);
    if (argc >= 4) napi_get_value_int32(env, args[3], &w->context_len);
    if (argc >= 5) w->cann_dir = get_napi_string(env, args[4]);

    napi_value promise = nullptr;
    napi_create_promise(env, &w->deferred, &promise);
    napi_value res_name = nullptr;
    napi_create_string_utf8(env, "InitTranslatorWork", NAPI_AUTO_LENGTH, &res_name);
    napi_create_async_work(env, nullptr, res_name, ExecuteInitTrans, CompleteInitTrans, w, &w->work);
    napi_queue_async_work(env, w->work);
    return promise;
}

// Extract the longest valid UTF-8 prefix from pending buffer, leaving incomplete trailing bytes
static std::string take_valid_utf8_prefix(std::string& pending) {
    if (pending.empty()) {
        return "";
    }
    size_t valid_len = 0;
    const size_t n = pending.size();
    while (valid_len < n) {
        const unsigned char c = static_cast<unsigned char>(pending[valid_len]);
        size_t need = 1;
        if ((c & 0x80) == 0) {
            need = 1;
        } else if ((c & 0xE0) == 0xC0) {
            need = 2;
        } else if ((c & 0xF0) == 0xE0) {
            need = 3;
        } else if ((c & 0xF8) == 0xF0) {
            need = 4;
        } else {
            // Invalid leading byte, skip to avoid stalling
            valid_len += 1;
            continue;
        }
        if (valid_len + need > n) {
            break;
        }
        valid_len += need;
    }
    if (valid_len == 0) {
        return "";
    }
    std::string out = pending.substr(0, valid_len);
    pending.erase(0, valid_len);
    return out;
}

static void CallJsTokenCallback(napi_env env, napi_value js_cb, void* /*context*/, void* data) {
    auto* piece = static_cast<std::string*>(data);
    if (env != nullptr && js_cb != nullptr && piece != nullptr && !piece->empty()) {
        napi_value undefined = nullptr;
        napi_get_undefined(env, &undefined);
        napi_value arg = nullptr;
        napi_create_string_utf8(env, piece->c_str(), piece->size(), &arg);
        napi_value ret = nullptr;
        napi_call_function(env, undefined, js_cb, 1, &arg, &ret);
    }
    delete piece;
}

struct TranslateWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    napi_threadsafe_function tsfn = nullptr;
    int64_t handle = 0;
    std::string prompt;
    float temperature = 0.0f;
    int max_tokens = 160;

    std::string out_text;
    int64_t prefill_ms = 0;
    int64_t decode_ms = 0;
    int64_t prompt_tokens = 0;
    int64_t cached_tokens = 0;
    int64_t gen_tokens = 0;
    int64_t total_ms = 0;
    std::string backend;
    std::string error;
};

void ExecuteTranslate(napi_env /*env*/, void* data) {
    auto* w = static_cast<TranslateWork*>(data);
    std::shared_ptr<TranslatorSession> session;
    {
        std::lock_guard<std::mutex> lock(g_trans_mu);
        auto it = g_translators.find(w->handle);
        if (it != g_translators.end()) {
            session = it->second;
        }
    }
    if (!session) {
        w->error = "Invalid translator handle";
        return;
    }

    std::lock_guard<std::mutex> lock(session->mu);
    w->backend = session->backend;

    // CANNKit NPU LLM path
    if (session->cann) {
        auto res = session->cann->generate(w->prompt);
        if (!res.ok) {
            w->error = res.error;
            return;
        }
        w->out_text = res.text;
        w->total_ms = res.total_ms;
        w->gen_tokens = res.output_tokens;
        w->decode_ms = std::max<int64_t>(1, res.total_ms);
        if (w->tsfn != nullptr && !res.text.empty()) {
            napi_call_threadsafe_function(w->tsfn, new std::string(res.text), napi_tsfn_nonblocking);
        }
        return;
    }

#ifdef ENABLE_LLAMA_CPP
    if (!session->ctx || !session->vocab) {
        w->error = "llama_context not ready";
        return;
    }

    const std::string formatted = apply_hymt3_chat_template(session->model, w->prompt);

    int32_t n_prompt = -llama_tokenize(
        session->vocab, formatted.c_str(), static_cast<int32_t>(formatted.size()), nullptr, 0, true, true
    );
    if (n_prompt <= 0) {
        w->error = "Tokenization failed";
        return;
    }
    std::vector<llama_token> tokens(static_cast<size_t>(n_prompt));
    if (llama_tokenize(
            session->vocab, formatted.c_str(), static_cast<int32_t>(formatted.size()),
            tokens.data(), n_prompt, true, true
        ) < 0) {
        w->error = "Tokenization write failed";
        return;
    }

    // Longest-Common-Prefix (LCP) KV Cache reuse: avoid re-prefilling static prompt prefix
    llama_memory_t mem = llama_get_memory(session->ctx);
    size_t n_common = 0;
    const size_t max_common = std::min(session->last_prompt_tokens.size(), tokens.size());
    if (max_common > 1) {
        while (n_common < max_common - 1 && session->last_prompt_tokens[n_common] == tokens[n_common]) {
            ++n_common;
        }
    }

    bool reused_kv = false;
    if (n_common > 0 && mem != nullptr) {
        if (llama_memory_seq_rm(mem, 0, static_cast<llama_pos>(n_common), -1)) {
            reused_kv = true;
        }
    }
    if (!reused_kv) {
        n_common = 0;
        if (mem != nullptr) {
            llama_memory_clear(mem, true);
        }
        session->last_prompt_tokens.clear();
    }

    auto sparams = llama_sampler_chain_default_params();
    llama_sampler* smpl = llama_sampler_chain_init(sparams);
    llama_sampler_chain_add(
        smpl,
        llama_sampler_init_penalties(llama_vocab_n_tokens(session->vocab), 32, 1.05f, 0.0f, 0.0f)
    );
    if (w->temperature <= 0.05f) {
        llama_sampler_chain_add(smpl, llama_sampler_init_greedy());
    } else {
        llama_sampler_chain_add(smpl, llama_sampler_init_top_k(20));
        llama_sampler_chain_add(smpl, llama_sampler_init_top_p(0.6f, 1));
        llama_sampler_chain_add(smpl, llama_sampler_init_temp(w->temperature));
        llama_sampler_chain_add(smpl, llama_sampler_init_dist(42));
    }

    const auto t_start = std::chrono::steady_clock::now();
    llama_batch batch = llama_batch_get_one(
        tokens.data() + n_common,
        static_cast<int32_t>(tokens.size() - n_common)
    );

    // If partial-KV prefill fails for any reason, transparently retry with clean KV cache
    if (llama_decode(session->ctx, batch) != 0) {
        if (n_common > 0) {
            n_common = 0;
            session->last_prompt_tokens.clear();
            if (mem != nullptr) {
                llama_memory_clear(mem, true);
            }
            batch = llama_batch_get_one(tokens.data(), static_cast<int32_t>(tokens.size()));
            if (llama_decode(session->ctx, batch) != 0) {
                llama_sampler_free(smpl);
                w->error = "llama_decode failed";
                return;
            }
        } else {
            llama_sampler_free(smpl);
            session->last_prompt_tokens.clear();
            w->error = "llama_decode failed";
            return;
        }
    }

    const int64_t prefill_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - t_start
    ).count();

    std::string output;
    std::string pending_utf8;
    const int limit = w->max_tokens > 0 ? w->max_tokens : 160;
    int n_gen = 0;
    bool decode_ok = true;

    for (int i = 0; i < limit; ++i) {
        llama_token tok = llama_sampler_sample(smpl, session->ctx, -1);
        if (llama_vocab_is_eog(session->vocab, tok)) {
            break;
        }
        char piece[256];
        int32_t n = llama_token_to_piece(session->vocab, tok, piece, sizeof(piece), 0, true);
        if (n > 0) {
            output.append(piece, static_cast<size_t>(n));
            if (w->tsfn != nullptr) {
                pending_utf8.append(piece, static_cast<size_t>(n));
                std::string chunk = take_valid_utf8_prefix(pending_utf8);
                if (!chunk.empty()) {
                    napi_call_threadsafe_function(w->tsfn, new std::string(std::move(chunk)), napi_tsfn_nonblocking);
                }
            }
        }
        n_gen++;
        if (i + 1 >= limit) {
            break;
        }
        batch = llama_batch_get_one(&tok, 1);
        if (llama_decode(session->ctx, batch) != 0) {
            decode_ok = false;
            w->error = "llama_decode failed";
            break;
        }
    }

    if (decode_ok) {
        session->last_prompt_tokens = std::move(tokens);
    } else {
        session->last_prompt_tokens.clear();
    }

    const int64_t total_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - t_start
    ).count();
    llama_sampler_free(smpl);

    w->out_text = output;
    w->prefill_ms = prefill_ms;
    w->decode_ms = std::max<int64_t>(1, total_ms - prefill_ms);
    w->prompt_tokens = n_prompt;
    w->cached_tokens = static_cast<int64_t>(n_common);
    w->gen_tokens = n_gen;
    w->total_ms = total_ms;
    OH_LOG_INFO(LOG_APP,
        "Hy-MT3 done: prompt=%{public}lld (cached=%{public}lld), gen=%{public}lld, prefill=%{public}lldms, decode=%{public}lldms",
        static_cast<long long>(w->prompt_tokens),
        static_cast<long long>(w->cached_tokens),
        static_cast<long long>(w->gen_tokens),
        static_cast<long long>(w->prefill_ms),
        static_cast<long long>(w->decode_ms));
#else
    w->out_text = "[Hy-MT3 Stub] " + w->prompt;
    w->total_ms = 12;
    w->decode_ms = 10;
    w->gen_tokens = 8;
#endif
}

void CompleteTranslate(napi_env env, napi_status /*status*/, void* data) {
    auto* w = static_cast<TranslateWork*>(data);
    if (w->tsfn != nullptr) {
        napi_release_threadsafe_function(w->tsfn, napi_tsfn_release);
        w->tsfn = nullptr;
    }
    napi_value obj = nullptr;
    napi_create_object(env, &obj);
    set_prop_str(env, obj, "text", w->out_text);
    set_prop_i64(env, obj, "prefillMs", w->prefill_ms);
    set_prop_i64(env, obj, "decodeMs", w->decode_ms);
    set_prop_i64(env, obj, "promptTokens", w->prompt_tokens);
    set_prop_i64(env, obj, "cachedTokens", w->cached_tokens);
    set_prop_i64(env, obj, "genTokens", w->gen_tokens);
    set_prop_i64(env, obj, "totalMs", w->total_ms);
    set_prop_str(env, obj, "backend", w->backend);
    set_prop_str(env, obj, "errorMessage", w->error);
    napi_resolve_deferred(env, w->deferred, obj);
    napi_delete_async_work(env, w->work);
    delete w;
}

napi_value TranslateAsync(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value args[4] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    auto* w = new TranslateWork();
    if (argc >= 1) napi_get_value_int64(env, args[0], &w->handle);
    if (argc >= 2) w->prompt = get_napi_string(env, args[1]);
    if (argc >= 3) {
        double temp = 0.0;
        napi_get_value_double(env, args[2], &temp);
        w->temperature = static_cast<float>(temp);
    }
    if (argc >= 4) napi_get_value_int32(env, args[3], &w->max_tokens);

    napi_value promise = nullptr;
    napi_create_promise(env, &w->deferred, &promise);
    napi_value res_name = nullptr;
    napi_create_string_utf8(env, "TranslateWork", NAPI_AUTO_LENGTH, &res_name);
    napi_create_async_work(env, nullptr, res_name, ExecuteTranslate, CompleteTranslate, w, &w->work);
    napi_queue_async_work(env, w->work);
    return promise;
}

napi_value TranslateStreamAsync(napi_env env, napi_callback_info info) {
    size_t argc = 5;
    napi_value args[5] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    auto* w = new TranslateWork();
    if (argc >= 1) napi_get_value_int64(env, args[0], &w->handle);
    if (argc >= 2) w->prompt = get_napi_string(env, args[1]);
    if (argc >= 3) {
        double temp = 0.0;
        napi_get_value_double(env, args[2], &temp);
        w->temperature = static_cast<float>(temp);
    }
    if (argc >= 4) napi_get_value_int32(env, args[3], &w->max_tokens);
    if (argc >= 5) {
        napi_valuetype cb_type = napi_undefined;
        napi_typeof(env, args[4], &cb_type);
        if (cb_type == napi_function) {
            napi_value cb_name = nullptr;
            napi_create_string_utf8(env, "TranslateTokenCb", NAPI_AUTO_LENGTH, &cb_name);
            napi_create_threadsafe_function(
                env, args[4], nullptr, cb_name, 0, 1, nullptr, nullptr, nullptr, CallJsTokenCallback, &w->tsfn
            );
        }
    }

    napi_value promise = nullptr;
    napi_create_promise(env, &w->deferred, &promise);
    napi_value res_name = nullptr;
    napi_create_string_utf8(env, "TranslateStreamWork", NAPI_AUTO_LENGTH, &res_name);
    napi_create_async_work(env, nullptr, res_name, ExecuteTranslate, CompleteTranslate, w, &w->work);
    napi_queue_async_work(env, w->work);
    return promise;
}

napi_value SetTranslatorThreads(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    int64_t handle = 0;
    int32_t dec = 4;
    int32_t pf = 4;
    if (argc >= 1) napi_get_value_int64(env, args[0], &handle);
    if (argc >= 2) napi_get_value_int32(env, args[1], &dec);
    if (argc >= 3) napi_get_value_int32(env, args[2], &pf);

    bool ok = false;
    std::shared_ptr<TranslatorSession> session;
    {
        std::lock_guard<std::mutex> lock(g_trans_mu);
        auto it = g_translators.find(handle);
        if (it != g_translators.end()) session = it->second;
    }
    if (session) {
        std::lock_guard<std::mutex> lock(session->mu);
        session->decode_threads = std::max(1, dec);
        session->prefill_threads = std::max(1, pf);
#ifdef ENABLE_LLAMA_CPP
        if (session->ctx) {
            llama_set_n_threads(session->ctx, session->decode_threads, session->prefill_threads);
            ok = true;
        }
#endif
    }
    napi_value ret = nullptr;
    napi_get_boolean(env, ok, &ret);
    return ret;
}

napi_value ReleaseTranslator(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t handle = 0;
    if (argc >= 1) napi_get_value_int64(env, args[0], &handle);
    {
        std::lock_guard<std::mutex> lock(g_trans_mu);
        g_translators.erase(handle);
    }
    napi_value undef = nullptr;
    napi_get_undefined(env, &undef);
    return undef;
}

// ======================= 3. MindSpore Lite NNRt Speaker & ASR =======================

struct InitMsWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::string ms_path;
    std::string tokens_path;
    int perf_mode = 3;
    bool is_asr = false;

    int64_t out_handle = 0;
    std::string out_backend;
    std::string out_device;
    std::string out_error;
};

void ExecuteInitMs(napi_env /*env*/, void* data) {
    auto* w = static_cast<InitMsWork*>(data);
    if (!file_exists(w->ms_path)) {
        w->out_error = "MindSpore .ms model not found: " + w->ms_path;
        return;
    }
    auto session = std::make_shared<MindSporeSession>();
    session->model_path = w->ms_path;
    session->perf_mode = w->perf_mode;
    session->is_asr = w->is_asr;
    if (w->is_asr && !w->tokens_path.empty()) {
        session->tokens = offline_ai::load_tokens_file(w->tokens_path);
    }

    std::string err;
    if (!session->rebuild_model(err)) {
        w->out_error = err;
        return;
    }

    int64_t id = g_next_handle.fetch_add(1);
    {
        std::lock_guard<std::mutex> lock(g_ms_mu);
        g_ms_models[id] = session;
    }
    w->out_handle = id;
    w->out_backend = session->backend;
    w->out_device = session->device_name;
    OH_LOG_INFO(LOG_APP, "MindSpore Lite loaded OK: %{public}s (backend=%{public}s, dev=%{public}s)",
                w->ms_path.c_str(), session->backend.c_str(), session->device_name.c_str());
}

void CompleteInitMs(napi_env env, napi_status /*status*/, void* data) {
    auto* w = static_cast<InitMsWork*>(data);
    napi_value obj = nullptr;
    napi_create_object(env, &obj);
    set_prop_i64(env, obj, "handle", w->out_handle);
    set_prop_str(env, obj, "backend", w->out_backend);
    set_prop_str(env, obj, "deviceName", w->out_device);
    set_prop_str(env, obj, "errorMessage", w->out_error);
    napi_resolve_deferred(env, w->deferred, obj);
    napi_delete_async_work(env, w->work);
    delete w;
}

napi_value InitMindSporeSpeakerAsync(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    auto* w = new InitMsWork();
    w->is_asr = false;
    if (argc >= 1) w->ms_path = get_napi_string(env, args[0]);
    if (argc >= 2) napi_get_value_int32(env, args[1], &w->perf_mode);

    napi_value promise = nullptr;
    napi_create_promise(env, &w->deferred, &promise);
    napi_value res_name = nullptr;
    napi_create_string_utf8(env, "InitMsSpeaker", NAPI_AUTO_LENGTH, &res_name);
    napi_create_async_work(env, nullptr, res_name, ExecuteInitMs, CompleteInitMs, w, &w->work);
    napi_queue_async_work(env, w->work);
    return promise;
}

napi_value InitMindSporeAsrAsync(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    auto* w = new InitMsWork();
    w->is_asr = true;
    if (argc >= 1) w->ms_path = get_napi_string(env, args[0]);
    if (argc >= 2) w->tokens_path = get_napi_string(env, args[1]);
    if (argc >= 3) napi_get_value_int32(env, args[2], &w->perf_mode);

    napi_value promise = nullptr;
    napi_create_promise(env, &w->deferred, &promise);
    napi_value res_name = nullptr;
    napi_create_string_utf8(env, "InitMsAsr", NAPI_AUTO_LENGTH, &res_name);
    napi_create_async_work(env, nullptr, res_name, ExecuteInitMs, CompleteInitMs, w, &w->work);
    napi_queue_async_work(env, w->work);
    return promise;
}

struct ExtractEmbWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    int64_t handle = 0;
    std::vector<float> samples;
    int sample_rate = 16000;

    std::vector<float> embedding;
    int64_t latency_ms = 0;
    std::string backend;
    std::string error;
};

void ExecuteExtractEmb(napi_env /*env*/, void* data) {
    auto* w = static_cast<ExtractEmbWork*>(data);
    std::shared_ptr<MindSporeSession> session;
    {
        std::lock_guard<std::mutex> lock(g_ms_mu);
        auto it = g_ms_models.find(w->handle);
        if (it != g_ms_models.end()) session = it->second;
    }
    if (!session || !session->model) {
        w->error = "Invalid MindSpore speaker handle";
        return;
    }

    std::lock_guard<std::mutex> lock(session->mu);
    w->backend = session->backend;
    const auto t0 = std::chrono::steady_clock::now();

    int num_frames = 0;
    std::vector<float> fbank = session->fbank.compute(w->samples.data(), w->samples.size(), num_frames);
    if (num_frames <= 0) {
        w->error = "Audio too short for Fbank";
        return;
    }

    OH_AI_TensorHandleArray inputs = OH_AI_ModelGetInputs(session->model);
    if (inputs.handle_num < 1) {
        w->error = "MindSpore speaker model has no input tensor";
        return;
    }

    OH_AI_ShapeInfo shape_info{};
    shape_info.shape_num = 3;
    shape_info.shape[0] = 1;
    shape_info.shape[1] = num_frames;
    shape_info.shape[2] = 80;
    OH_AI_Status st = OH_AI_ModelResize(session->model, inputs, &shape_info, 1);
    if (st != OH_AI_STATUS_SUCCESS) {
        w->error = "OH_AI_ModelResize failed for CAM++";
        return;
    }

    void* in_data = OH_AI_TensorGetMutableData(inputs.handle_list[0]);
    if (!in_data) {
        w->error = "Null input tensor buffer";
        return;
    }
    std::memcpy(in_data, fbank.data(), fbank.size() * sizeof(float));

    OH_AI_TensorHandleArray outputs{0, nullptr};
    st = OH_AI_ModelPredict(session->model, inputs, &outputs, nullptr, nullptr);
    w->latency_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - t0
    ).count();
    if (st != OH_AI_STATUS_SUCCESS || outputs.handle_num < 1) {
        w->error = "OH_AI_ModelPredict failed for CAM++";
        return;
    }

    const int64_t elem_num = OH_AI_TensorGetElementNum(outputs.handle_list[0]);
    const float* out_ptr = static_cast<const float*>(OH_AI_TensorGetData(outputs.handle_list[0]));
    if (!out_ptr || elem_num <= 0) {
        w->error = "Empty output embedding";
        return;
    }
    w->embedding.assign(out_ptr, out_ptr + elem_num);
    // L2 normalize
    double sum_sq = 0.0;
    for (float v : w->embedding) sum_sq += static_cast<double>(v) * static_cast<double>(v);
    const double norm = std::sqrt(sum_sq);
    if (norm > 1e-8) {
        for (float& v : w->embedding) v = static_cast<float>(static_cast<double>(v) / norm);
    }
}

void CompleteExtractEmb(napi_env env, napi_status /*status*/, void* data) {
    auto* w = static_cast<ExtractEmbWork*>(data);
    napi_value obj = nullptr;
    napi_create_object(env, &obj);

    napi_value ab = nullptr;
    void* ab_data = nullptr;
    const size_t byte_len = w->embedding.size() * sizeof(float);
    napi_create_arraybuffer(env, byte_len, &ab_data, &ab);
    if (byte_len > 0 && ab_data) {
        std::memcpy(ab_data, w->embedding.data(), byte_len);
    }
    napi_value f32 = nullptr;
    napi_create_typedarray(env, napi_float32_array, w->embedding.size(), ab, 0, &f32);
    napi_set_named_property(env, obj, "embedding", f32);

    set_prop_i64(env, obj, "latencyMs", w->latency_ms);
    set_prop_str(env, obj, "backend", w->backend);
    set_prop_str(env, obj, "errorMessage", w->error);
    napi_resolve_deferred(env, w->deferred, obj);
    napi_delete_async_work(env, w->work);
    delete w;
}

napi_value ExtractSpeakerEmbeddingAsync(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    auto* w = new ExtractEmbWork();
    if (argc >= 1) napi_get_value_int64(env, args[0], &w->handle);
    if (argc >= 2) {
        napi_typedarray_type type;
        size_t length = 0;
        void* raw = nullptr;
        if (napi_get_typedarray_info(env, args[1], &type, &length, &raw, nullptr, nullptr) == napi_ok &&
            type == napi_float32_array && raw && length > 0) {
            const float* src = static_cast<const float*>(raw);
            w->samples.assign(src, src + length);
        }
    }
    if (argc >= 3) napi_get_value_int32(env, args[2], &w->sample_rate);

    napi_value promise = nullptr;
    napi_create_promise(env, &w->deferred, &promise);
    napi_value res_name = nullptr;
    napi_create_string_utf8(env, "ExtractEmbWork", NAPI_AUTO_LENGTH, &res_name);
    napi_create_async_work(env, nullptr, res_name, ExecuteExtractEmb, CompleteExtractEmb, w, &w->work);
    napi_queue_async_work(env, w->work);
    return promise;
}

struct RecognizeAsrWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    int64_t handle = 0;
    std::vector<float> samples;
    int sample_rate = 16000;

    std::string text;
    std::string detected_lang = "en";
    int64_t latency_ms = 0;
    std::string backend;
    std::string error;
};

void ExecuteRecognizeAsr(napi_env /*env*/, void* data) {
    auto* w = static_cast<RecognizeAsrWork*>(data);
    std::shared_ptr<MindSporeSession> session;
    {
        std::lock_guard<std::mutex> lock(g_ms_mu);
        auto it = g_ms_models.find(w->handle);
        if (it != g_ms_models.end()) session = it->second;
    }
    if (!session || !session->model) {
        w->error = "Invalid MindSpore ASR handle";
        return;
    }

    std::lock_guard<std::mutex> lock(session->mu);
    w->backend = session->backend;
    const auto t0 = std::chrono::steady_clock::now();

    int fbank_frames = 0;
    std::vector<float> fbank = session->fbank.compute(w->samples.data(), w->samples.size(), fbank_frames);
    int lfr_frames = 0;
    std::vector<float> lfr = offline_ai::FbankExtractor::apply_lfr(fbank, fbank_frames, 80, 7, 6, lfr_frames);
    if (lfr_frames <= 0) {
        w->error = "Audio too short for SenseVoice LFR";
        return;
    }

    OH_AI_TensorHandleArray inputs = OH_AI_ModelGetInputs(session->model);
    if (inputs.handle_num < 4) {
        w->error = "SenseVoice .ms expects 4 inputs (x, x_len, language, textnorm)";
        return;
    }

    OH_AI_ShapeInfo shapes[4]{};
    shapes[0].shape_num = 3;
    shapes[0].shape[0] = 1;
    shapes[0].shape[1] = lfr_frames;
    shapes[0].shape[2] = 560;

    shapes[1].shape_num = 1;
    shapes[1].shape[0] = 1;

    shapes[2].shape_num = 1;
    shapes[2].shape[0] = 1;

    shapes[3].shape_num = 1;
    shapes[3].shape[0] = 1;

    OH_AI_Status st = OH_AI_ModelResize(session->model, inputs, shapes, 4);
    if (st != OH_AI_STATUS_SUCCESS) {
        w->error = "OH_AI_ModelResize failed for SenseVoice";
        return;
    }

    std::memcpy(OH_AI_TensorGetMutableData(inputs.handle_list[0]), lfr.data(), lfr.size() * sizeof(float));
    int32_t* len_buf = static_cast<int32_t*>(OH_AI_TensorGetMutableData(inputs.handle_list[1]));
    int32_t* lang_buf = static_cast<int32_t*>(OH_AI_TensorGetMutableData(inputs.handle_list[2]));
    int32_t* itn_buf = static_cast<int32_t*>(OH_AI_TensorGetMutableData(inputs.handle_list[3]));
    if (len_buf) len_buf[0] = lfr_frames;
    if (lang_buf) lang_buf[0] = 0;   // auto language detection
    if (itn_buf) itn_buf[0] = 14;    // with ITN punctuation

    OH_AI_TensorHandleArray outputs{0, nullptr};
    st = OH_AI_ModelPredict(session->model, inputs, &outputs, nullptr, nullptr);
    w->latency_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - t0
    ).count();
    if (st != OH_AI_STATUS_SUCCESS || outputs.handle_num < 1) {
        w->error = "OH_AI_ModelPredict failed for SenseVoice";
        return;
    }

    size_t out_dims = 0;
    const int64_t* out_shape = OH_AI_TensorGetShape(outputs.handle_list[0], &out_dims);
    const float* logits = static_cast<const float*>(OH_AI_TensorGetData(outputs.handle_list[0]));
    if (!logits || !out_shape || out_dims < 3) {
        w->error = "Unexpected SenseVoice logits shape";
        return;
    }
    const int out_t = static_cast<int>(out_shape[1]);
    const int vocab_sz = static_cast<int>(out_shape[2]);
    auto decoded = offline_ai::decode_sensevoice_ctc(logits, out_t, vocab_sz, session->tokens);
    w->text = decoded.text;
    w->detected_lang = decoded.detected_lang;
}

void CompleteRecognizeAsr(napi_env env, napi_status /*status*/, void* data) {
    auto* w = static_cast<RecognizeAsrWork*>(data);
    napi_value obj = nullptr;
    napi_create_object(env, &obj);
    set_prop_str(env, obj, "text", w->text);
    set_prop_str(env, obj, "detectedLang", w->detected_lang);
    set_prop_i64(env, obj, "latencyMs", w->latency_ms);
    set_prop_str(env, obj, "backend", w->backend);
    set_prop_str(env, obj, "errorMessage", w->error);
    napi_resolve_deferred(env, w->deferred, obj);
    napi_delete_async_work(env, w->work);
    delete w;
}

napi_value RecognizeAsrAsync(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    auto* w = new RecognizeAsrWork();
    if (argc >= 1) napi_get_value_int64(env, args[0], &w->handle);
    if (argc >= 2) {
        napi_typedarray_type type;
        size_t length = 0;
        void* raw = nullptr;
        if (napi_get_typedarray_info(env, args[1], &type, &length, &raw, nullptr, nullptr) == napi_ok &&
            type == napi_float32_array && raw && length > 0) {
            const float* src = static_cast<const float*>(raw);
            w->samples.assign(src, src + length);
        }
    }
    if (argc >= 3) napi_get_value_int32(env, args[2], &w->sample_rate);

    napi_value promise = nullptr;
    napi_create_promise(env, &w->deferred, &promise);
    napi_value res_name = nullptr;
    napi_create_string_utf8(env, "RecognizeAsrWork", NAPI_AUTO_LENGTH, &res_name);
    napi_create_async_work(env, nullptr, res_name, ExecuteRecognizeAsr, CompleteRecognizeAsr, w, &w->work);
    napi_queue_async_work(env, w->work);
    return promise;
}

napi_value SetMindSporePerfMode(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    int64_t handle = 0;
    int32_t perf_mode = 3;
    if (argc >= 1) napi_get_value_int64(env, args[0], &handle);
    if (argc >= 2) napi_get_value_int32(env, args[1], &perf_mode);

    bool ok = false;
    std::shared_ptr<MindSporeSession> session;
    {
        std::lock_guard<std::mutex> lock(g_ms_mu);
        auto it = g_ms_models.find(handle);
        if (it != g_ms_models.end()) session = it->second;
    }
    if (session) {
        std::lock_guard<std::mutex> lock(session->mu);
        if (session->perf_mode != perf_mode) {
            session->perf_mode = perf_mode;
            std::string err;
            ok = session->rebuild_model(err);
        } else {
            ok = true;
        }
    }
    napi_value ret = nullptr;
    napi_get_boolean(env, ok, &ret);
    return ret;
}

napi_value ReleaseMindSporeModel(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t handle = 0;
    if (argc >= 1) napi_get_value_int64(env, args[0], &handle);
    {
        std::lock_guard<std::mutex> lock(g_ms_mu);
        g_ms_models.erase(handle);
    }
    napi_value undef = nullptr;
    napi_get_undefined(env, &undef);
    return undef;
}

napi_value InitModule(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"probeNpuHardware", nullptr, ProbeNpuHardware, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"initTranslatorAsync", nullptr, InitTranslatorAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"translateAsync", nullptr, TranslateAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"translateStreamAsync", nullptr, TranslateStreamAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setTranslatorThreads", nullptr, SetTranslatorThreads, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"releaseTranslator", nullptr, ReleaseTranslator, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"initMindSporeSpeakerAsync", nullptr, InitMindSporeSpeakerAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"extractSpeakerEmbeddingAsync", nullptr, ExtractSpeakerEmbeddingAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"initMindSporeAsrAsync", nullptr, InitMindSporeAsrAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"recognizeAsrAsync", nullptr, RecognizeAsrAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setMindSporePerfMode", nullptr, SetMindSporePerfMode, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"releaseMindSporeModel", nullptr, ReleaseMindSporeModel, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}

napi_module g_offline_ai_module = {
    1,
    0,
    nullptr,
    InitModule,
    "offline_ai_napi",
    nullptr,
    {0}
};

}  // namespace

extern "C" __attribute__((constructor)) void RegisterOfflineAiNapiModule(void) {
    napi_module_register(&g_offline_ai_module);
}
