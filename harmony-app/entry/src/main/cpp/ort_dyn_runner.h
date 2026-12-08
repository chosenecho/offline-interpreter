#pragma once

#include <dlfcn.h>

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>

#include "third_party/onnxruntime_c_api.h"

namespace offline_ai {

// Dynamic dlopen wrapper around sherpa_onnx HAR's bundled libonnxruntime.so (v1.16.3, API v16).
// Zero extra .so size in HAP; runs 100% asynchronously off ArkTS main thread.
class OrtDynRunner {
public:
    OrtDynRunner() = default;
    ~OrtDynRunner() { release(); }

    OrtDynRunner(const OrtDynRunner&) = delete;
    OrtDynRunner& operator=(const OrtDynRunner&) = delete;

    static bool is_library_available() {
        const OrtApi* api = acquire_api();
        return api != nullptr;
    }

    bool init(const std::string& onnx_path, int num_threads, std::string& err) {
        release();
        api_ = acquire_api();
        if (!api_) {
            err = "libonnxruntime.so (OrtGetApiBase v16) unavailable";
            return false;
        }

        OrtStatus* st = api_->CreateEnv(ORT_LOGGING_LEVEL_WARNING, "OfflineAiOrt", &env_);
        if (!check_status(st, err)) {
            release();
            return false;
        }

        st = api_->CreateSessionOptions(&opts_);
        if (!check_status(st, err)) {
            release();
            return false;
        }
        (void)api_->SetIntraOpNumThreads(opts_, std::max(1, num_threads));
        (void)api_->SetInterOpNumThreads(opts_, 1);
        (void)api_->SetSessionGraphOptimizationLevel(opts_, ORT_ENABLE_ALL);

        st = api_->CreateSession(env_, onnx_path.c_str(), opts_, &session_);
        if (!check_status(st, err)) {
            release();
            return false;
        }

        st = api_->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &mem_info_);
        if (!check_status(st, err)) {
            release();
            return false;
        }

        OrtAllocator* alloc = nullptr;
        st = api_->GetAllocatorWithDefaultOptions(&alloc);
        if (!check_status(st, err) || !alloc) {
            release();
            return false;
        }

        size_t in_count = 0;
        st = api_->SessionGetInputCount(session_, &in_count);
        if (!check_status(st, err) || in_count == 0) {
            if (err.empty()) err = "ONNX model has 0 inputs";
            release();
            return false;
        }
        input_names_.clear();
        for (size_t i = 0; i < in_count; ++i) {
            char* name = nullptr;
            st = api_->SessionGetInputName(session_, i, alloc, &name);
            if (!check_status(st, err) || !name) {
                release();
                return false;
            }
            input_names_.emplace_back(name);
            (void)api_->AllocatorFree(alloc, name);
        }

        size_t out_count = 0;
        st = api_->SessionGetOutputCount(session_, &out_count);
        if (!check_status(st, err) || out_count == 0) {
            if (err.empty()) err = "ONNX model has 0 outputs";
            release();
            return false;
        }
        output_names_.clear();
        for (size_t i = 0; i < out_count; ++i) {
            char* name = nullptr;
            st = api_->SessionGetOutputName(session_, i, alloc, &name);
            if (!check_status(st, err) || !name) {
                release();
                return false;
            }
            output_names_.emplace_back(name);
            (void)api_->AllocatorFree(alloc, name);
        }
        return true;
    }

    // Run Fun-ASR-MLT-Nano encoder_adaptor.onnx:
    //   inputs:  speech [1, T, 560] (f32), speech_lengths [1] (i32)
    //   outputs: audio_embd [1, T, 1024] (f32)
    bool run_encoder_adaptor(
        const float* speech_lfr,
        int t_frames,
        int t_valid,
        std::vector<float>& out_embd,
        int& out_t,
        int& out_d,
        std::string& err
    ) const {
        if (!api_ || !session_ || !mem_info_ || !speech_lfr || t_frames <= 0) {
            err = "ORT encoder_adaptor not initialized";
            return false;
        }

        const int64_t sp_shape[3] = {1, static_cast<int64_t>(t_frames), 560};
        const size_t sp_bytes = static_cast<size_t>(t_frames) * 560 * sizeof(float);
        OrtValue* sp_tensor = nullptr;
        OrtStatus* st = api_->CreateTensorWithDataAsOrtValue(
            mem_info_,
            const_cast<float*>(speech_lfr),
            sp_bytes,
            sp_shape,
            3,
            ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,
            &sp_tensor
        );
        if (!check_status(st, err)) return false;

        int32_t len_val = std::max(1, std::min(t_frames, t_valid));
        const int64_t len_shape[1] = {1};
        OrtValue* len_tensor = nullptr;
        if (input_names_.size() >= 2) {
            st = api_->CreateTensorWithDataAsOrtValue(
                mem_info_,
                &len_val,
                sizeof(int32_t),
                len_shape,
                1,
                ONNX_TENSOR_ELEMENT_DATA_TYPE_INT32,
                &len_tensor
            );
            if (!check_status(st, err)) {
                api_->ReleaseValue(sp_tensor);
                return false;
            }
        }

        std::vector<const char*> in_ptrs;
        std::vector<const OrtValue*> in_vals;
        in_ptrs.push_back(input_names_[0].c_str());
        in_vals.push_back(sp_tensor);
        if (len_tensor != nullptr) {
            in_ptrs.push_back(input_names_[1].c_str());
            in_vals.push_back(len_tensor);
        }

        const char* out_ptr = output_names_[0].c_str();
        OrtValue* out_val = nullptr;
        st = api_->Run(
            session_,
            nullptr,
            in_ptrs.data(),
            in_vals.data(),
            in_vals.size(),
            &out_ptr,
            1,
            &out_val
        );

        if (len_tensor) api_->ReleaseValue(len_tensor);
        api_->ReleaseValue(sp_tensor);
        if (!check_status(st, err) || !out_val) {
            if (out_val) api_->ReleaseValue(out_val);
            return false;
        }

        OrtTensorTypeAndShapeInfo* info = nullptr;
        st = api_->GetTensorTypeAndShape(out_val, &info);
        if (!check_status(st, err) || !info) {
            api_->ReleaseValue(out_val);
            return false;
        }

        size_t ndims = 0;
        (void)api_->GetDimensionsCount(info, &ndims);
        std::vector<int64_t> dims(ndims, 0);
        if (ndims > 0) {
            (void)api_->GetDimensions(info, dims.data(), ndims);
        }
        api_->ReleaseTensorTypeAndShapeInfo(info);

        if (ndims < 3 || dims[1] <= 0 || dims[2] <= 0) {
            api_->ReleaseValue(out_val);
            err = "Unexpected encoder_adaptor output shape";
            return false;
        }

        float* raw = nullptr;
        st = api_->GetTensorMutableData(out_val, reinterpret_cast<void**>(&raw));
        if (!check_status(st, err) || !raw) {
            api_->ReleaseValue(out_val);
            return false;
        }

        out_t = static_cast<int>(dims[1]);
        out_d = static_cast<int>(dims[2]);
        const size_t total = static_cast<size_t>(out_t) * static_cast<size_t>(out_d);
        out_embd.assign(raw, raw + total);
        api_->ReleaseValue(out_val);
        return true;
    }

    // Run 3D-Speaker CAM++ ONNX:
    //   input:  [1, num_frames, 80] (f32)
    //   output: [1, D] (f32)
    bool run_campp(
        const float* fbank,
        int num_frames,
        std::vector<float>& out_embd,
        std::string& err
    ) const {
        if (!api_ || !session_ || !mem_info_ || !fbank || num_frames <= 0) {
            err = "ORT CAM++ not initialized";
            return false;
        }
        const int64_t in_shape[3] = {1, static_cast<int64_t>(num_frames), 80};
        const size_t in_bytes = static_cast<size_t>(num_frames) * 80 * sizeof(float);
        OrtValue* in_tensor = nullptr;
        OrtStatus* st = api_->CreateTensorWithDataAsOrtValue(
            mem_info_,
            const_cast<float*>(fbank),
            in_bytes,
            in_shape,
            3,
            ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,
            &in_tensor
        );
        if (!check_status(st, err)) return false;

        const char* in_ptr = input_names_[0].c_str();
        const char* out_ptr = output_names_[0].c_str();
        OrtValue* out_val = nullptr;
        st = api_->Run(session_, nullptr, &in_ptr, &in_tensor, 1, &out_ptr, 1, &out_val);
        api_->ReleaseValue(in_tensor);
        if (!check_status(st, err) || !out_val) {
            if (out_val) api_->ReleaseValue(out_val);
            return false;
        }

        OrtTensorTypeAndShapeInfo* info = nullptr;
        st = api_->GetTensorTypeAndShape(out_val, &info);
        if (!check_status(st, err) || !info) {
            api_->ReleaseValue(out_val);
            return false;
        }
        size_t elem_count = 0;
        (void)api_->GetTensorShapeElementCount(info, &elem_count);
        api_->ReleaseTensorTypeAndShapeInfo(info);

        float* raw = nullptr;
        st = api_->GetTensorMutableData(out_val, reinterpret_cast<void**>(&raw));
        if (!check_status(st, err) || !raw || elem_count == 0) {
            api_->ReleaseValue(out_val);
            if (err.empty()) err = "Empty CAM++ ORT output";
            return false;
        }
        out_embd.assign(raw, raw + elem_count);
        api_->ReleaseValue(out_val);
        return true;
    }

    // Run pyannote-segmentation-3.0 / reverb-diarization-v1 ONNX:
    //   input:  [1, 1, num_samples] (f32, typically 160000 = 10.0s @ 16kHz)
    //   output: [1, T, C] (f32, T=589, C=7 Powerset classes for 10s input)
    bool run_segmentation(
        const float* pcm,
        size_t num_samples,
        std::vector<float>& out_logits,
        int& out_frames,
        int& out_classes,
        std::string& err
    ) const {
        if (!api_ || !session_ || !mem_info_ || !pcm || num_samples == 0) {
            err = "ORT segmenter not initialized";
            return false;
        }
        const int64_t in_shape[3] = {1, 1, static_cast<int64_t>(num_samples)};
        const size_t in_bytes = num_samples * sizeof(float);
        OrtValue* in_tensor = nullptr;
        OrtStatus* st = api_->CreateTensorWithDataAsOrtValue(
            mem_info_,
            const_cast<float*>(pcm),
            in_bytes,
            in_shape,
            3,
            ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,
            &in_tensor
        );
        if (!check_status(st, err)) return false;

        const char* in_ptr = input_names_[0].c_str();
        const char* out_ptr = output_names_[0].c_str();
        OrtValue* out_val = nullptr;
        st = api_->Run(session_, nullptr, &in_ptr, &in_tensor, 1, &out_ptr, 1, &out_val);
        api_->ReleaseValue(in_tensor);
        if (!check_status(st, err) || !out_val) {
            if (out_val) api_->ReleaseValue(out_val);
            return false;
        }

        OrtTensorTypeAndShapeInfo* info = nullptr;
        st = api_->GetTensorTypeAndShape(out_val, &info);
        if (!check_status(st, err) || !info) {
            api_->ReleaseValue(out_val);
            return false;
        }
        size_t ndims = 0;
        (void)api_->GetDimensionsCount(info, &ndims);
        std::vector<int64_t> dims(ndims, 0);
        if (ndims > 0) {
            (void)api_->GetDimensions(info, dims.data(), ndims);
        }
        api_->ReleaseTensorTypeAndShapeInfo(info);

        if (ndims == 3 && dims[1] > 0 && dims[2] > 0) {
            out_frames = static_cast<int>(dims[1]);
            out_classes = static_cast<int>(dims[2]);
        } else if (ndims == 2 && dims[0] > 0 && dims[1] > 0) {
            out_frames = static_cast<int>(dims[0]);
            out_classes = static_cast<int>(dims[1]);
        } else {
            api_->ReleaseValue(out_val);
            err = "Unexpected segmentation output rank";
            return false;
        }

        float* raw = nullptr;
        st = api_->GetTensorMutableData(out_val, reinterpret_cast<void**>(&raw));
        if (!check_status(st, err) || !raw) {
            api_->ReleaseValue(out_val);
            return false;
        }
        const size_t total = static_cast<size_t>(out_frames) * static_cast<size_t>(out_classes);
        out_logits.assign(raw, raw + total);
        api_->ReleaseValue(out_val);
        return true;
    }

    void release() {
        if (api_) {
            if (session_) { api_->ReleaseSession(session_); session_ = nullptr; }
            if (opts_) { api_->ReleaseSessionOptions(opts_); opts_ = nullptr; }
            if (mem_info_) { api_->ReleaseMemoryInfo(mem_info_); mem_info_ = nullptr; }
            if (env_) { api_->ReleaseEnv(env_); env_ = nullptr; }
        }
        input_names_.clear();
        output_names_.clear();
    }

private:
    static const OrtApi* acquire_api() {
        using FnGetApiBase = const OrtApiBase* (*)(void);
        static void* lib = nullptr;
        static const OrtApi* cached = nullptr;
        if (cached) return cached;

        lib = dlopen("libonnxruntime.so", RTLD_LAZY | RTLD_GLOBAL);
        if (!lib) {
            lib = dlopen("libonnxruntime.so", RTLD_LAZY);
        }
        if (!lib) return nullptr;
        auto fn = reinterpret_cast<FnGetApiBase>(dlsym(lib, "OrtGetApiBase"));
        if (!fn) return nullptr;
        const OrtApiBase* base = fn();
        if (!base || !base->GetApi) return nullptr;
        cached = base->GetApi(16);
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
    OrtEnv* env_ = nullptr;
    OrtSessionOptions* opts_ = nullptr;
    OrtSession* session_ = nullptr;
    OrtMemoryInfo* mem_info_ = nullptr;
    std::vector<std::string> input_names_;
    std::vector<std::string> output_names_;
};

}  // namespace offline_ai
