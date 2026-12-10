#pragma once

#include <dlfcn.h>

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>

#include "third_party/onnxruntime_c_api.h"

namespace offline_ai {

// Dynamic dlopen wrapper around libonnxruntime.so (API v16).
// Platform-agnostic across HarmonyOS, Android, and Linux host.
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

    bool init(const std::string& onnx_path, int num_threads, std::string& err, bool allow_spinning = true) {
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
        if (!allow_spinning && api_->AddSessionConfigEntry) {
            OrtStatus* spin_st = api_->AddSessionConfigEntry(opts_, "session.intra_op.allow_spinning", "0");
            if (spin_st) api_->ReleaseStatus(spin_st);
        }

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

    // Run Silero-VAD v5 ONNX:
    //   inputs:  input [1, input_len] (f32, 576 @ 16kHz), state [2, 1, 128] (f32), sr [] (i64)
    //   outputs: output [1, 1] (f32 speech prob), stateN [2, 1, 128] (f32 updated in-place)
    bool run_silero_vad_v5(
        const float* input_buf,
        int input_len,
        float* state_2x1x128,
        size_t state_elems,
        int64_t sample_rate,
        float& out_prob,
        std::string& err
    ) const {
        if (!api_ || !session_ || !mem_info_ || !input_buf || !state_2x1x128 ||
            input_len <= 0 || state_elems < 256 || input_names_.size() < 3 || output_names_.size() < 2) {
            err = "ORT Silero-VAD v5 not initialized or schema mismatch";
            return false;
        }

        const int64_t in_shape[2] = {1, static_cast<int64_t>(input_len)};
        const int64_t state_shape[3] = {2, 1, 128};
        int64_t sr_val = sample_rate;

        OrtValue* in_vals[3] = {nullptr, nullptr, nullptr};
        OrtStatus* st = api_->CreateTensorWithDataAsOrtValue(
            mem_info_, const_cast<float*>(input_buf),
            static_cast<size_t>(input_len) * sizeof(float),
            in_shape, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &in_vals[0]
        );
        if (!check_status(st, err)) return false;

        st = api_->CreateTensorWithDataAsOrtValue(
            mem_info_, state_2x1x128,
            256u * sizeof(float),
            state_shape, 3, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &in_vals[1]
        );
        if (!check_status(st, err)) {
            api_->ReleaseValue(in_vals[0]);
            return false;
        }

        st = api_->CreateTensorWithDataAsOrtValue(
            mem_info_, &sr_val,
            sizeof(int64_t),
            nullptr, 0, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &in_vals[2]
        );
        if (!check_status(st, err)) {
            api_->ReleaseValue(in_vals[0]);
            api_->ReleaseValue(in_vals[1]);
            return false;
        }

        const char* in_names[3] = {input_names_[0].c_str(), input_names_[1].c_str(), input_names_[2].c_str()};
        const char* out_names[2] = {output_names_[0].c_str(), output_names_[1].c_str()};
        OrtValue* out_vals[2] = {nullptr, nullptr};

        st = api_->Run(session_, nullptr, in_names, in_vals, 3, out_names, 2, out_vals);
        api_->ReleaseValue(in_vals[0]);
        api_->ReleaseValue(in_vals[1]);
        api_->ReleaseValue(in_vals[2]);
        if (!check_status(st, err) || !out_vals[0] || !out_vals[1]) {
            if (out_vals[0]) api_->ReleaseValue(out_vals[0]);
            if (out_vals[1]) api_->ReleaseValue(out_vals[1]);
            return false;
        }

        float* prob_ptr = nullptr;
        float* next_state_ptr = nullptr;
        st = api_->GetTensorMutableData(out_vals[0], reinterpret_cast<void**>(&prob_ptr));
        if (!check_status(st, err) || !prob_ptr) {
            api_->ReleaseValue(out_vals[0]);
            api_->ReleaseValue(out_vals[1]);
            return false;
        }
        st = api_->GetTensorMutableData(out_vals[1], reinterpret_cast<void**>(&next_state_ptr));
        if (!check_status(st, err) || !next_state_ptr) {
            api_->ReleaseValue(out_vals[0]);
            api_->ReleaseValue(out_vals[1]);
            return false;
        }

        out_prob = prob_ptr[0];
        std::memcpy(state_2x1x128, next_state_ptr, 256u * sizeof(float));
        api_->ReleaseValue(out_vals[0]);
        api_->ReleaseValue(out_vals[1]);
        return true;
    }

    // Run Qwen3-ASR AudioEncoder ONNX:
    //   mel:        [1, 128, num_frames] (f32, row-major)
    //   audio_embd: [1, out_t, 1024] (f32)
    bool run_qwen3_encoder(
        const float* mel_128xT,
        int num_frames,
        std::vector<float>& out_embd,
        int& out_t,
        int& out_d,
        std::string& err
    ) const {
        if (!api_ || !session_ || !mem_info_ || !mel_128xT || num_frames <= 0) {
            err = "ORT Qwen3 encoder not initialized";
            return false;
        }
        const int64_t in_shape[3] = {1, 128, static_cast<int64_t>(num_frames)};
        const size_t in_bytes = 128u * static_cast<size_t>(num_frames) * sizeof(float);
        OrtValue* in_tensor = nullptr;
        OrtStatus* st = api_->CreateTensorWithDataAsOrtValue(
            mem_info_,
            const_cast<float*>(mel_128xT),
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

        if (ndims < 3 || dims[1] <= 0 || dims[2] <= 0) {
            api_->ReleaseValue(out_val);
            err = "Unexpected Qwen3 encoder output shape";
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

    // Run Qwen3-TTS 12Hz Speech Tokenizer Decoder ONNX:
    //   latent: [1, 512, num_frames] (f32, row-major)
    //   wav:    [1, 1, num_frames * 1920] (f32 in [-1, 1], 24kHz)
    bool run_qwen3_tts_decoder(
        const float* latent_512xT,
        int num_frames,
        std::vector<float>& out_wav,
        std::string& err
    ) const {
        if (!api_ || !session_ || !mem_info_ || !latent_512xT || num_frames <= 0) {
            err = "ORT Qwen3-TTS decoder not initialized";
            return false;
        }
        const int64_t in_shape[3] = {1, 512, static_cast<int64_t>(num_frames)};
        const size_t in_bytes = 512u * static_cast<size_t>(num_frames) * sizeof(float);
        OrtValue* in_tensor = nullptr;
        OrtStatus* st = api_->CreateTensorWithDataAsOrtValue(
            mem_info_,
            const_cast<float*>(latent_512xT),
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

        size_t total = 1;
        for (int64_t d : dims) {
            if (d <= 0) {
                total = 0;
                break;
            }
            total *= static_cast<size_t>(d);
        }
        if (total == 0) {
            api_->ReleaseValue(out_val);
            err = "Unexpected Qwen3-TTS decoder output shape";
            return false;
        }

        float* raw = nullptr;
        st = api_->GetTensorMutableData(out_val, reinterpret_cast<void**>(&raw));
        if (!check_status(st, err) || !raw) {
            api_->ReleaseValue(out_val);
            return false;
        }

        out_wav.assign(raw, raw + total);
        api_->ReleaseValue(out_val);
        return true;
    }

    // Persistent state container for 100% bit-exact stateful causal streaming 12Hz TTS decoder (25 states, ~5 MB).
    struct StatefulTtsState {
        int64_t cache_len = 0;
        int64_t pos_offset = 0;
        std::vector<std::vector<float>> f32_states; // 23 float32 state tensors (indices 2..24)

        static const std::vector<std::vector<int64_t>>& f32_shapes() {
            static const std::vector<std::vector<int64_t>> kShapes = {
                {8, 16, 72, 64}, // k_cache
                {8, 16, 72, 64}, // v_cache
                {1, 512, 2},     // s_pre_conv
                {1, 1024, 6},    // s_up0_dw
                {1, 1024, 6},    // s_up1_dw
                {1, 1024, 6},    // s_dec_in
                {1, 1536, 1}, {1, 768, 6}, {1, 768, 18}, {1, 768, 54},
                {1, 768, 1},  {1, 384, 6}, {1, 384, 18}, {1, 384, 54},
                {1, 384, 1},  {1, 192, 6}, {1, 192, 18}, {1, 192, 54},
                {1, 192, 1},  {1, 96, 6},  {1, 96, 18},  {1, 96, 54},
                {1, 96, 6},      // s_dec_out
            };
            return kShapes;
        }

        void reset() {
            cache_len = 0;
            pos_offset = 0;
            const auto& shapes = f32_shapes();
            f32_states.resize(shapes.size());
            for (size_t i = 0; i < shapes.size(); ++i) {
                size_t elems = 1;
                for (int64_t d : shapes[i]) elems *= static_cast<size_t>(d);
                f32_states[i].assign(elems, 0.0f);
            }
        }
    };

    bool run_qwen3_tts_decoder_stateful(
        const float* latent_512xT,
        int num_frames,
        StatefulTtsState& state,
        std::vector<float>& out_wav,
        std::string& err
    ) const {
        if (!api_ || !session_ || !mem_info_ || !latent_512xT || num_frames <= 0) {
            err = "ORT stateful Qwen3-TTS decoder not initialized";
            return false;
        }
        if (input_names_.size() != 26 || output_names_.size() != 26) {
            err = "Expected 26 inputs & 26 outputs for stateful Qwen3-TTS decoder";
            return false;
        }
        const auto& shapes = StatefulTtsState::f32_shapes();
        if (state.f32_states.size() != shapes.size()) {
            state.reset();
        }

        std::vector<OrtValue*> in_vals(26, nullptr);
        std::vector<const char*> in_ptrs(26, nullptr);
        std::vector<const char*> out_ptrs(26, nullptr);
        std::vector<OrtValue*> out_vals(26, nullptr);
        for (size_t i = 0; i < 26; ++i) {
            in_ptrs[i] = input_names_[i].c_str();
            out_ptrs[i] = output_names_[i].c_str();
        }
        auto release_all = [&]() {
            for (OrtValue* v : in_vals) if (v) api_->ReleaseValue(v);
            for (OrtValue* v : out_vals) if (v) api_->ReleaseValue(v);
        };

        const int64_t lat_shape[3] = {1, 512, static_cast<int64_t>(num_frames)};
        OrtStatus* st = api_->CreateTensorWithDataAsOrtValue(
            mem_info_, const_cast<float*>(latent_512xT),
            512u * static_cast<size_t>(num_frames) * sizeof(float),
            lat_shape, 3, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &in_vals[0]
        );
        if (!check_status(st, err)) { release_all(); return false; }

        const int64_t s1_shape[1] = {1};
        st = api_->CreateTensorWithDataAsOrtValue(
            mem_info_, &state.cache_len, sizeof(int64_t),
            s1_shape, 1, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &in_vals[1]
        );
        if (!check_status(st, err)) { release_all(); return false; }

        st = api_->CreateTensorWithDataAsOrtValue(
            mem_info_, &state.pos_offset, sizeof(int64_t),
            s1_shape, 1, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &in_vals[2]
        );
        if (!check_status(st, err)) { release_all(); return false; }

        for (size_t i = 0; i < shapes.size(); ++i) {
            st = api_->CreateTensorWithDataAsOrtValue(
                mem_info_, state.f32_states[i].data(),
                state.f32_states[i].size() * sizeof(float),
                shapes[i].data(), shapes[i].size(),
                ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &in_vals[3 + i]
            );
            if (!check_status(st, err)) { release_all(); return false; }
        }

        st = api_->Run(
            session_, nullptr,
            in_ptrs.data(), in_vals.data(), 26,
            out_ptrs.data(), 26, out_vals.data()
        );
        if (!check_status(st, err)) { release_all(); return false; }

        // Read output wav [1, 1, num_frames * 1920]
        float* wav_raw = nullptr;
        st = api_->GetTensorMutableData(out_vals[0], reinterpret_cast<void**>(&wav_raw));
        if (!check_status(st, err) || !wav_raw) { release_all(); return false; }
        out_wav.assign(wav_raw, wav_raw + static_cast<size_t>(num_frames) * 1920u);

        // Update persistent states in place from outputs [1..25]
        int64_t* next_cl = nullptr;
        int64_t* next_po = nullptr;
        st = api_->GetTensorMutableData(out_vals[1], reinterpret_cast<void**>(&next_cl));
        if (!check_status(st, err) || !next_cl) { release_all(); return false; }
        st = api_->GetTensorMutableData(out_vals[2], reinterpret_cast<void**>(&next_po));
        if (!check_status(st, err) || !next_po) { release_all(); return false; }
        state.cache_len = next_cl[0];
        state.pos_offset = next_po[0];

        for (size_t i = 0; i < shapes.size(); ++i) {
            float* s_raw = nullptr;
            st = api_->GetTensorMutableData(out_vals[3 + i], reinterpret_cast<void**>(&s_raw));
            if (!check_status(st, err) || !s_raw) { release_all(); return false; }
            std::memcpy(state.f32_states[i].data(), s_raw, state.f32_states[i].size() * sizeof(float));
        }

        release_all();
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
    //   input:  [1, 1, num_samples] (f32)
    //   output: [1, T, C] (f32)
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

    size_t input_count() const { return input_names_.size(); }
    size_t output_count() const { return output_names_.size(); }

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
