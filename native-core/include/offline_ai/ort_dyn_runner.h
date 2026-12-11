#pragma once

#include <dlfcn.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstdint>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

#include "offline_ai/platform_hooks.h"
#include "third_party/onnxruntime_c_api.h"

namespace offline_ai {

// Dynamic dlopen wrapper around libonnxruntime.so (API v16).
class OrtDynRunner {
public:
    OrtDynRunner() = default;
    ~OrtDynRunner() { release(); }
    OrtDynRunner(const OrtDynRunner&) = delete;
    OrtDynRunner& operator=(const OrtDynRunner&) = delete;

    static bool is_library_available() { return acquire_api() != nullptr; }

    bool init(const std::string& onnx_path, int num_threads, std::string& err,
              bool allow_spinning = true, bool low_memory = false,
              bool cache_opt_graph = false, int shrink_arena_mode = -1) {
        release();
        api_ = acquire_api();
        if (!api_) { err = "libonnxruntime.so (OrtGetApiBase v16) unavailable"; return false; }
        OrtEnv* env = acquire_shared_env(api_, err);
        if (!env) { release(); return false; }

        auto ignore_st = [this](OrtStatus* st) { if (st) api_->ReleaseStatus(st); };
        auto configure_opts = [&](GraphOptimizationLevel opt_level, const std::string& save_opt_path) -> bool {
            if (opts_) { api_->ReleaseSessionOptions(opts_); opts_ = nullptr; }
            if (!check_status(api_->CreateSessionOptions(&opts_), err)) return false;
            ignore_st(api_->SetIntraOpNumThreads(opts_, std::max(1, num_threads)));
            ignore_st(api_->SetInterOpNumThreads(opts_, 1));
            ignore_st(api_->SetSessionGraphOptimizationLevel(opts_, opt_level));
            if (!allow_spinning && api_->AddSessionConfigEntry)
                ignore_st(api_->AddSessionConfigEntry(opts_, "session.intra_op.allow_spinning", "0"));
            if (low_memory && api_->AddSessionConfigEntry) {
                ignore_st(api_->AddSessionConfigEntry(opts_, "session.use_device_allocator_for_initializers", "1"));
                ignore_st(api_->AddSessionConfigEntry(opts_, "session.set_denormal_as_zero", "1"));
            }
            if (!save_opt_path.empty() && api_->SetOptimizedModelFilePath)
                ignore_st(api_->SetOptimizedModelFilePath(opts_, save_opt_path.c_str()));
            return true;
        };

        const bool shrink_arena = (shrink_arena_mode < 0) ? low_memory : (shrink_arena_mode > 0);
        if (shrink_arena && api_->CreateRunOptions && api_->AddRunConfigEntry) {
            if (OrtStatus* st = api_->CreateRunOptions(&run_opts_)) {
                api_->ReleaseStatus(st); run_opts_ = nullptr;
            } else if (run_opts_) {
                ignore_st(api_->AddRunConfigEntry(run_opts_, "memory.enable_memory_arena_shrinkage", "cpu:0"));
            }
        }

        const auto t0 = std::chrono::steady_clock::now();
        bool loaded_from_cache = false;
        const std::string opt_path = onnx_path + ".ort16.opt";
        const std::string tmp_opt_path = opt_path + ".tmp";

        if (cache_opt_graph) {
            struct stat src_st {}, opt_st {};
            if (stat(onnx_path.c_str(), &src_st) == 0 && stat(opt_path.c_str(), &opt_st) == 0 &&
                opt_st.st_size > 1024 && opt_st.st_mtime >= src_st.st_mtime) {
                std::string cache_err;
                if (configure_opts(ORT_DISABLE_ALL, "") &&
                    check_status(api_->CreateSession(env, opt_path.c_str(), opts_, &session_), cache_err) && session_) {
                    loaded_from_cache = true;
                } else {
                    session_ = nullptr;
                    std::remove(opt_path.c_str());
                }
            }
        }
        if (!loaded_from_cache) {
            if (!configure_opts(ORT_ENABLE_ALL, cache_opt_graph ? tmp_opt_path : "") ||
                !check_status(api_->CreateSession(env, onnx_path.c_str(), opts_, &session_), err)) {
                if (cache_opt_graph) std::remove(tmp_opt_path.c_str());
                release(); return false;
            }
            if (cache_opt_graph) {
                struct stat tmp_st {};
                if (stat(tmp_opt_path.c_str(), &tmp_st) != 0 || tmp_st.st_size <= 1024 ||
                    std::rename(tmp_opt_path.c_str(), opt_path.c_str()) != 0) {
                    std::remove(tmp_opt_path.c_str());
                }
            }
        }

        const int64_t load_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now() - t0).count();
        const size_t slash = onnx_path.find_last_of("/\\");
        const char* base = (slash != std::string::npos) ? (onnx_path.c_str() + slash + 1) : onnx_path.c_str();
        log_info("OrtDynRunner", "Loaded %s in %lldms (cached=%d threads=%d spin=%d low_mem=%d shrink=%d)",
                 base, static_cast<long long>(load_ms), loaded_from_cache ? 1 : 0, num_threads,
                 allow_spinning ? 1 : 0, low_memory ? 1 : 0, shrink_arena ? 1 : 0);
        trim_native_heap();

        OrtAllocator* alloc = nullptr;
        if (!check_status(api_->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &mem_info_), err) ||
            !check_status(api_->GetAllocatorWithDefaultOptions(&alloc), err) || !alloc) {
            release(); return false;
        }

        auto load_names = [&](bool is_in, std::vector<std::string>& dst) -> bool {
            size_t count = 0;
            OrtStatus* st = is_in ? api_->SessionGetInputCount(session_, &count)
                                  : api_->SessionGetOutputCount(session_, &count);
            if (!check_status(st, err) || count == 0) {
                if (err.empty()) err = is_in ? "ONNX model has 0 inputs" : "ONNX model has 0 outputs";
                return false;
            }
            dst.clear();
            for (size_t i = 0; i < count; ++i) {
                char* name = nullptr;
                st = is_in ? api_->SessionGetInputName(session_, i, alloc, &name)
                           : api_->SessionGetOutputName(session_, i, alloc, &name);
                if (!check_status(st, err) || !name) return false;
                dst.emplace_back(name);
                ignore_st(api_->AllocatorFree(alloc, name));
            }
            return true;
        };
        if (!load_names(true, input_names_) || !load_names(false, output_names_)) { release(); return false; }
        return true;
    }

    bool run_silero_vad_v5(const float* input_buf, int input_len, float* state_2x1x128,
                           size_t state_elems, int64_t sample_rate, float& out_prob, std::string& err) const {
        if (!ready() || !input_buf || !state_2x1x128 || input_len <= 0 || state_elems < 256 ||
            input_names_.size() < 3 || output_names_.size() < 2) {
            err = "ORT Silero-VAD v5 not initialized or schema mismatch"; return false;
        }
        const int64_t s0[2] = {1, input_len}, s1[3] = {2, 1, 128};
        int64_t sr = sample_rate;
        OrtVal in0(api_), in1(api_), in2(api_), out0(api_), out1(api_);
        if (!make_f32(input_buf, static_cast<size_t>(input_len), s0, 2, in0.v, err) ||
            !make_f32(state_2x1x128, 256, s1, 3, in1.v, err) ||
            !make_i64(&sr, 1, nullptr, 0, in2.v, err)) return false;
        const char* in_n[3] = {input_names_[0].c_str(), input_names_[1].c_str(), input_names_[2].c_str()};
        const OrtValue* in_v[3] = {in0.v, in1.v, in2.v};
        const char* out_n[2] = {output_names_[0].c_str(), output_names_[1].c_str()};
        OrtValue* outs[2] = {nullptr, nullptr};
        const bool ok = check_status(api_->Run(session_, nullptr, in_n, in_v, 3, out_n, 2, outs), err);
        out0.v = outs[0]; out1.v = outs[1];
        if (!ok || !out0.v || !out1.v) return false;
        float *p = nullptr, *st_next = nullptr;
        if (!check_status(api_->GetTensorMutableData(out0.v, reinterpret_cast<void**>(&p)), err) || !p ||
            !check_status(api_->GetTensorMutableData(out1.v, reinterpret_cast<void**>(&st_next)), err) || !st_next)
            return false;
        out_prob = p[0];
        std::memcpy(state_2x1x128, st_next, 256u * sizeof(float));
        return true;
    }

    bool run_qwen3_encoder(const float* mel_128xT, int num_frames, std::vector<float>& out_embd,
                           int& out_t, int& out_d, std::string& err) const {
        if (!ready() || !mel_128xT || num_frames <= 0) { err = "ORT Qwen3 encoder not initialized"; return false; }
        const int64_t sh[3] = {1, 128, num_frames};
        OrtVal in0(api_), out0(api_);
        if (!make_f32(mel_128xT, 128u * static_cast<size_t>(num_frames), sh, 3, in0.v, err)) return false;
        const char *in_n = input_names_[0].c_str(), *out_n = output_names_[0].c_str();
        if (!check_status(api_->Run(session_, run_opts_, &in_n, &in0.v, 1, &out_n, 1, &out0.v), err) || !out0.v)
            return false;
        std::vector<int64_t> dims;
        if (!extract_f32(out0.v, out_embd, &dims, err)) return false;
        if (dims.size() < 3 || dims[1] <= 0 || dims[2] <= 0) { err = "Unexpected Qwen3 encoder output shape"; return false; }
        out_t = static_cast<int>(dims[1]);
        out_d = static_cast<int>(dims[2]);
        return true;
    }

    bool run_campp(const float* fbank, int num_frames, std::vector<float>& out_embd, std::string& err) const {
        if (!ready() || !fbank || num_frames <= 0) { err = "ORT CAM++ not initialized"; return false; }
        const int64_t sh[3] = {1, num_frames, 80};
        OrtVal in0(api_), out0(api_);
        if (!make_f32(fbank, static_cast<size_t>(num_frames) * 80u, sh, 3, in0.v, err)) return false;
        const char *in_n = input_names_[0].c_str(), *out_n = output_names_[0].c_str();
        if (!check_status(api_->Run(session_, run_opts_, &in_n, &in0.v, 1, &out_n, 1, &out0.v), err) || !out0.v)
            return false;
        if (!extract_f32(out0.v, out_embd, nullptr, err) || out_embd.empty()) {
            if (err.empty()) err = "Empty CAM++ ORT output";
            return false;
        }
        return true;
    }

    bool run_matcha_acoustic(const int64_t* tokens, size_t n_tokens, float noise_scale, float length_scale,
                             std::vector<float>& out_mel, int& out_frames, std::string& err) const {
        out_mel.clear(); out_frames = 0;
        if (!ready() || !tokens || n_tokens == 0) { err = "OrtDynRunner(matcha) not initialized or empty tokens"; return false; }
        const int64_t s_x[2] = {1, static_cast<int64_t>(n_tokens)}, s1[1] = {1};
        int64_t x_len = static_cast<int64_t>(n_tokens);
        float ns = noise_scale, ls = length_scale;
        OrtVal vx(api_), vl(api_), vns(api_), vls(api_), out0(api_);
        if (!make_i64(tokens, n_tokens, s_x, 2, vx.v, err) ||
            !make_i64(&x_len, 1, s1, 1, vl.v, err) ||
            !make_f32(&ns, 1, s1, 1, vns.v, err) ||
            !make_f32(&ls, 1, s1, 1, vls.v, err)) return false;
        const char* in_n[4] = {
            input_names_.size() > 0 ? input_names_[0].c_str() : "x",
            input_names_.size() > 1 ? input_names_[1].c_str() : "x_length",
            input_names_.size() > 2 ? input_names_[2].c_str() : "noise_scale",
            input_names_.size() > 3 ? input_names_[3].c_str() : "length_scale"
        };
        const OrtValue* in_v[4] = {vx.v, vl.v, vns.v, vls.v};
        const char* out_n = output_names_.empty() ? "mel" : output_names_[0].c_str();
        if (!check_status(api_->Run(session_, run_opts_, in_n, in_v, 4, &out_n, 1, &out0.v), err) || !out0.v)
            return false;
        std::vector<int64_t> dims;
        if (!extract_f32(out0.v, out_mel, &dims, err)) return false;
        if (dims.size() < 3 || dims[1] != 80 || dims[2] <= 0) { err = "Unexpected Matcha mel shape"; return false; }
        out_frames = static_cast<int>(dims[2]);
        return true;
    }

    bool run_vocos_16k(const float* mel_80xT, int n_frames, std::vector<float>& out_mag,
                       std::vector<float>& out_cx, std::vector<float>& out_cy,
                       int& out_bins, std::string& err) const {
        out_mag.clear(); out_cx.clear(); out_cy.clear(); out_bins = 0;
        if (!ready() || !mel_80xT || n_frames <= 0) { err = "OrtDynRunner(vocos) not initialized or empty mel"; return false; }
        const int64_t sh[3] = {1, 80, n_frames};
        OrtVal v_mel(api_), o0(api_), o1(api_), o2(api_);
        if (!make_f32(mel_80xT, 80u * static_cast<size_t>(n_frames), sh, 3, v_mel.v, err)) return false;
        const char* in_n = input_names_.empty() ? "mels" : input_names_[0].c_str();
        const char* out_n[3] = {
            output_names_.size() > 0 ? output_names_[0].c_str() : "mag",
            output_names_.size() > 1 ? output_names_[1].c_str() : "x",
            output_names_.size() > 2 ? output_names_[2].c_str() : "y"
        };
        OrtValue* outs[3] = {nullptr, nullptr, nullptr};
        const bool ok = check_status(api_->Run(session_, run_opts_, &in_n, &v_mel.v, 1, out_n, 3, outs), err);
        o0.v = outs[0]; o1.v = outs[1]; o2.v = outs[2];
        if (!ok) return false;
        std::vector<int64_t> dims;
        if (!extract_f32(o0.v, out_mag, &dims, err) || !extract_f32(o1.v, out_cx, nullptr, err) ||
            !extract_f32(o2.v, out_cy, nullptr, err) || dims.size() < 3 || dims[1] <= 0) {
            if (err.empty()) err = "Failed to read Vocos outputs";
            return false;
        }
        out_bins = static_cast<int>(dims[1]);
        return true;
    }

    void release() {
        const bool had = (session_ != nullptr);
        if (api_) {
            if (run_opts_) { api_->ReleaseRunOptions(run_opts_); run_opts_ = nullptr; }
            if (session_) { api_->ReleaseSession(session_); session_ = nullptr; }
            if (opts_) { api_->ReleaseSessionOptions(opts_); opts_ = nullptr; }
            if (mem_info_) { api_->ReleaseMemoryInfo(mem_info_); mem_info_ = nullptr; }
        }
        input_names_.clear();
        output_names_.clear();
        if (had) trim_native_heap();
    }

private:
    struct OrtVal {
        const OrtApi* api = nullptr;
        OrtValue* v = nullptr;
        explicit OrtVal(const OrtApi* a) : api(a) {}
        ~OrtVal() { if (api && v) api->ReleaseValue(v); }
    };

    bool ready() const { return api_ && session_ && mem_info_; }

    bool make_f32(const float* data, size_t n, const int64_t* sh, size_t nd, OrtValue*& out, std::string& err) const {
        return check_status(api_->CreateTensorWithDataAsOrtValue(
            mem_info_, const_cast<float*>(data), n * sizeof(float), sh, nd, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &out), err);
    }
    bool make_i64(const int64_t* data, size_t n, const int64_t* sh, size_t nd, OrtValue*& out, std::string& err) const {
        return check_status(api_->CreateTensorWithDataAsOrtValue(
            mem_info_, const_cast<int64_t*>(data), n * sizeof(int64_t), sh, nd, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &out), err);
    }
    bool extract_f32(OrtValue* v, std::vector<float>& dst, std::vector<int64_t>* dims_out, std::string& err) const {
        if (!v) return false;
        OrtTensorTypeAndShapeInfo* info = nullptr;
        if (!check_status(api_->GetTensorTypeAndShape(v, &info), err) || !info) return false;
        size_t nd = 0, cnt = 0;
        if (OrtStatus* s = api_->GetDimensionsCount(info, &nd)) api_->ReleaseStatus(s);
        if (dims_out) {
            dims_out->assign(nd, 0);
            if (nd > 0) { if (OrtStatus* s = api_->GetDimensions(info, dims_out->data(), nd)) api_->ReleaseStatus(s); }
        }
        if (OrtStatus* s = api_->GetTensorShapeElementCount(info, &cnt)) api_->ReleaseStatus(s);
        api_->ReleaseTensorTypeAndShapeInfo(info);
        float* raw = nullptr;
        if (!check_status(api_->GetTensorMutableData(v, reinterpret_cast<void**>(&raw)), err) || !raw) return false;
        dst.assign(raw, raw + cnt);
        return true;
    }

    static OrtEnv* acquire_shared_env(const OrtApi* api, std::string& err) {
        static std::mutex mu;
        static OrtEnv* env = nullptr;
        std::lock_guard<std::mutex> lk(mu);
        if (env) return env;
        if (OrtStatus* st = api->CreateEnv(ORT_LOGGING_LEVEL_WARNING, "OfflineAiOrt", &env)) {
            const char* msg = api->GetErrorMessage(st);
            err = msg ? msg : "ORT CreateEnv failed";
            api->ReleaseStatus(st);
            env = nullptr;
        }
        return env;
    }
    static const OrtApi* acquire_api() {
        using Fn = const OrtApiBase* (*)(void);
        static const OrtApi* cached = nullptr;
        if (cached) return cached;
        void* lib = dlopen("libonnxruntime.so", RTLD_LAZY | RTLD_GLOBAL);
        if (!lib) lib = dlopen("libonnxruntime.so", RTLD_LAZY);
        if (!lib) return nullptr;
        auto fn = reinterpret_cast<Fn>(dlsym(lib, "OrtGetApiBase"));
        if (!fn) return nullptr;
        const OrtApiBase* base = fn();
        cached = (base && base->GetApi) ? base->GetApi(16) : nullptr;
        return cached;
    }
    bool check_status(OrtStatus* st, std::string& err) const {
        if (!st) return true;
        const char* msg = api_ ? api_->GetErrorMessage(st) : "ORT error";
        err = msg ? msg : "ORT error";
        if (api_) api_->ReleaseStatus(st);
        return false;
    }

    const OrtApi* api_ = nullptr;
    OrtSessionOptions* opts_ = nullptr;
    OrtRunOptions* run_opts_ = nullptr;
    OrtSession* session_ = nullptr;
    OrtMemoryInfo* mem_info_ = nullptr;
    std::vector<std::string> input_names_;
    std::vector<std::string> output_names_;
};

}  // namespace offline_ai
