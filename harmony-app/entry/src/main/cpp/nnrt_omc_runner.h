#pragma once

#include <dlfcn.h>

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <mutex>
#include <string>
#include <type_traits>
#include <vector>

#include <neural_network_runtime/neural_network_core.h>

#include "offline_ai/npu_backend.h"

namespace offline_ai {

// Dynamic dlopen runner for Huawei CANN Kit (.omc) on Kirin 9030 NPU via NNRt C API
// (libneural_network_core.so + optional libhiai_foundation.so for dynamic_dims caching).
// Loads cleanly on both Kirin 9030 Pro (arm64-v8a) and x86_64 emulator without link-time failure.
class NnrtOmcRunner : public NpuRunnerInterface {
public:
    using DeviceReport = NpuDeviceReport;

    NnrtOmcRunner() = default;
    ~NnrtOmcRunner() override { release(); }

    NnrtOmcRunner(const NnrtOmcRunner&) = delete;
    NnrtOmcRunner& operator=(const NnrtOmcRunner&) = delete;

    static std::mutex& nnrt_global_mutex() {
        // neural_network_core.h: "Currently, the APIs of Neural Network Core do not support multi-thread calling."
        static std::mutex mu;
        return mu;
    }

    static DeviceReport probe_hiai_device() {
        std::lock_guard<std::mutex> lock(nnrt_global_mutex());
        return probe_hiai_device_locked();
    }

    bool init_omc(
        const std::string& omc_path,
        const std::string& cache_dir,
        int perf_mode,
        bool enable_dynamic_shape,
        std::string& err
    ) override {
        std::lock_guard<std::mutex> lock(nnrt_global_mutex());
        release_locked();
        const auto& fns = api();
        if (!fns.ready) {
            err = "libneural_network_core.so unavailable";
            return false;
        }
        DeviceReport dev = probe_hiai_device_locked();
        if (!dev.available) {
            err = "No Kirin HIAI_F / NNRt accelerator device available";
            return false;
        }
        device_id_ = dev.device_id;
        device_name_ = dev.device_name;

        OH_NNCompilation* comp = fns.construct_from_file(omc_path.c_str());
        if (!comp) {
            err = "OH_NNCompilation_ConstructWithOfflineModelFile failed: " + omc_path;
            return false;
        }

        OH_NN_ReturnCode rc = fns.set_device(comp, device_id_);
        if (rc != OH_NN_SUCCESS) {
            fns.destroy_comp(&comp);
            err = "OH_NNCompilation_SetDevice failed (rc=" + std::to_string(rc) + ")";
            return false;
        }

        if (!cache_dir.empty() && fns.set_cache) {
            (void)fns.set_cache(comp, cache_dir.c_str(), 1);
        }
        if (fns.set_perf_mode) {
            const auto pm = static_cast<OH_NN_PerformanceMode>(std::max(0, std::min(4, perf_mode)));
            (void)fns.set_perf_mode(comp, pm);
        }
        if (fns.set_priority) {
            (void)fns.set_priority(comp, OH_NN_PRIORITY_HIGH);
        }
        if (fns.enable_fp16) {
            (void)fns.enable_fp16(comp, true);
        }

        if (enable_dynamic_shape && fns.hiai_set_dyn_status && fns.hiai_set_dyn_max_cache && fns.hiai_set_dyn_cache_mode) {
            (void)fns.hiai_set_dyn_status(comp, 1 /* HIAI_DYNAMIC_SHAPE_ENABLED */);
            (void)fns.hiai_set_dyn_max_cache(comp, 4);
            (void)fns.hiai_set_dyn_cache_mode(comp, 0 /* HIAI_DYNAMIC_SHAPE_CACHE_BUILDED_MODEL */);
        }

        rc = fns.build_comp(comp);
        if (rc != OH_NN_SUCCESS) {
            fns.destroy_comp(&comp);
            err = "OH_NNCompilation_Build failed for OMC (rc=" + std::to_string(rc) + ")";
            return false;
        }

        executor_ = fns.construct_exec(comp);
        fns.destroy_comp(&comp);
        if (!executor_) {
            err = "OH_NNExecutor_Construct failed";
            return false;
        }

        (void)fns.get_input_count(executor_, &input_count_);
        (void)fns.get_output_count(executor_, &output_count_);
        if (input_count_ == 0 || output_count_ == 0) {
            release_locked();
            err = "OMC executor has 0 inputs or outputs";
            return false;
        }

        // Pre-allocate persistent zero-copy shared memory tensors for static-shape OMC models
        // to eliminate per-call ION/DMA allocation overhead on Kirin Da Vinci NPU.
        if (!enable_dynamic_shape) {
            static_inputs_.resize(input_count_, nullptr);
            static_outputs_.resize(output_count_, nullptr);
            bool prealloc_ok = true;
            for (size_t i = 0; i < input_count_ && prealloc_ok; ++i) {
                NN_TensorDesc* desc = fns.create_in_desc(executor_, i);
                if (!desc) {
                    prealloc_ok = false;
                    break;
                }
                static_inputs_[i] = fns.create_tensor(device_id_, desc);
                fns.destroy_tensor_desc(&desc);
                if (!static_inputs_[i]) {
                    prealloc_ok = false;
                }
            }
            for (size_t i = 0; i < output_count_ && prealloc_ok; ++i) {
                NN_TensorDesc* desc = fns.create_out_desc(executor_, i);
                if (!desc) {
                    prealloc_ok = false;
                    break;
                }
                static_outputs_[i] = fns.create_tensor(device_id_, desc);
                fns.destroy_tensor_desc(&desc);
                if (!static_outputs_[i]) {
                    prealloc_ok = false;
                }
            }
            if (!prealloc_ok) {
                release_static_tensors_locked();
            }
        }
        return true;
    }

    const std::string& device_name() const override { return device_name_; }
    bool is_ready() const override { return executor_ != nullptr; }

    bool run_encoder_adaptor(
        const float* padded_lfr,
        int t_bucket,
        int t_valid,
        std::vector<float>& out_embd,
        int& out_t,
        int& out_d,
        std::string& err
    ) const {
        const auto& fns = api();
        if (!executor_ || !fns.ready || !padded_lfr || t_bucket <= 0) {
            err = "NNRt OMC encoder_adaptor not ready";
            return false;
        }

        std::vector<NN_TensorDesc*> in_descs(input_count_, nullptr);
        std::vector<NN_Tensor*> in_tensors(input_count_, nullptr);
        std::vector<NN_TensorDesc*> out_descs(output_count_, nullptr);
        std::vector<NN_Tensor*> out_tensors(output_count_, nullptr);

        auto cleanup = [&]() {
            for (auto*& t : in_tensors) if (t) fns.destroy_tensor(&t);
            for (auto*& d : in_descs) if (d) fns.destroy_tensor_desc(&d);
            for (auto*& t : out_tensors) if (t) fns.destroy_tensor(&t);
            for (auto*& d : out_descs) if (d) fns.destroy_tensor_desc(&d);
        };

        in_descs[0] = fns.create_in_desc(executor_, 0);
        if (!in_descs[0]) { cleanup(); err = "CreateInputTensorDesc(0) failed"; return false; }
        const int32_t sp_shape[3] = {1, t_bucket, 560};
        (void)fns.desc_set_shape(in_descs[0], sp_shape, 3);
        in_tensors[0] = fns.create_tensor(device_id_, in_descs[0]);
        if (!in_tensors[0]) { cleanup(); err = "OH_NNTensor_Create(in0) failed"; return false; }
        void* in0_ptr = fns.tensor_get_data(in_tensors[0]);
        const size_t sp_bytes = static_cast<size_t>(t_bucket) * 560 * sizeof(float);
        if (!in0_ptr) { cleanup(); err = "OH_NNTensor_GetDataBuffer(in0) null"; return false; }
        std::memcpy(in0_ptr, padded_lfr, sp_bytes);

        if (input_count_ >= 2) {
            in_descs[1] = fns.create_in_desc(executor_, 1);
            if (!in_descs[1]) { cleanup(); err = "CreateInputTensorDesc(1) failed"; return false; }
            const int32_t len_shape[1] = {1};
            (void)fns.desc_set_shape(in_descs[1], len_shape, 1);
            in_tensors[1] = fns.create_tensor(device_id_, in_descs[1]);
            if (!in_tensors[1]) { cleanup(); err = "OH_NNTensor_Create(in1) failed"; return false; }
            int32_t* len_ptr = static_cast<int32_t*>(fns.tensor_get_data(in_tensors[1]));
            if (len_ptr) len_ptr[0] = std::max(1, std::min(t_bucket, t_valid));
        }

        out_descs[0] = fns.create_out_desc(executor_, 0);
        if (!out_descs[0]) { cleanup(); err = "CreateOutputTensorDesc(0) failed"; return false; }
        const int32_t out_shape_hint[3] = {1, t_bucket, 1024};
        (void)fns.desc_set_shape(out_descs[0], out_shape_hint, 3);
        out_tensors[0] = fns.create_tensor(device_id_, out_descs[0]);
        if (!out_tensors[0]) { cleanup(); err = "OH_NNTensor_Create(out0) failed"; return false; }

        OH_NN_ReturnCode rc = fns.run_sync(
            executor_, in_tensors.data(), in_tensors.size(), out_tensors.data(), out_tensors.size()
        );
        if (rc != OH_NN_SUCCESS) {
            cleanup();
            err = "OH_NNExecutor_RunSync(encoder_adaptor) failed (rc=" + std::to_string(rc) + ")";
            return false;
        }

        const float* out_ptr = static_cast<const float*>(fns.tensor_get_data(out_tensors[0]));
        size_t out_bytes = 0;
        (void)fns.tensor_get_size(out_tensors[0], &out_bytes);
        if (!out_ptr || out_bytes < static_cast<size_t>(t_bucket) * 1024 * sizeof(float)) {
            cleanup();
            err = "Unexpected OMC encoder_adaptor output buffer size";
            return false;
        }
        out_t = t_bucket;
        out_d = 1024;
        out_embd.assign(out_ptr, out_ptr + static_cast<size_t>(t_bucket) * 1024);
        cleanup();
        return true;
    }

    // Static 24-frame Qwen3-TTS 12Hz Codec Decoder on Kirin 9030 NPU:
    //   Input:  latent [1, 512, 24] fp32
    //   Output: wav    [1, 1, 46080] fp32
    bool run_qwen3_tts_decoder_24f(
        const float* latent_512x24,
        std::vector<float>& out_wav,
        std::string& err
    ) const override {
        std::lock_guard<std::mutex> lock(nnrt_global_mutex());
        const auto& fns = api();
        if (!executor_ || !fns.ready || !latent_512x24) {
            err = "NNRt OMC Qwen3-TTS 24f decoder not ready";
            return false;
        }
        constexpr size_t kInBytes = 512u * 24u * sizeof(float);
        constexpr size_t kOutSamples = 24u * 1920u;
        constexpr size_t kOutBytes = kOutSamples * sizeof(float);

        if (static_inputs_.size() >= 1 && static_outputs_.size() >= 1 &&
            static_inputs_[0] && static_outputs_[0]) {
            size_t in_sz = 0, out_sz = 0;
            (void)fns.tensor_get_size(static_inputs_[0], &in_sz);
            (void)fns.tensor_get_size(static_outputs_[0], &out_sz);
            void* in_buf = fns.tensor_get_data(static_inputs_[0]);
            if (!in_buf || in_sz < kInBytes) {
                err = "Qwen3-TTS OMC input tensor mismatch (" + std::to_string(in_sz) + ")";
                return false;
            }
            std::memcpy(in_buf, latent_512x24, kInBytes);
            NN_Tensor* ins[1] = {static_inputs_[0]};
            NN_Tensor* outs[1] = {static_outputs_[0]};
            const OH_NN_ReturnCode rc = fns.run_sync(executor_, ins, 1, outs, 1);
            if (rc != OH_NN_SUCCESS) {
                err = "OH_NNExecutor_RunSync(Qwen3-TTS-24f) failed (rc=" + std::to_string(rc) + ")";
                return false;
            }
            const float* out_buf = static_cast<const float*>(fns.tensor_get_data(static_outputs_[0]));
            if (!out_buf || out_sz < kOutBytes) {
                err = "Qwen3-TTS OMC output tensor mismatch (" + std::to_string(out_sz) + ")";
                return false;
            }
            out_wav.assign(out_buf, out_buf + kOutSamples);
            return true;
        }
        err = "Qwen3-TTS OMC static tensors unavailable";
        return false;
    }

    // Static 2.0s Qwen3-ASR AudioEncoder on Kirin 9030 NPU:
    //   Inputs:  mel [1, 128, 200] fp32 + attn_mask [1, 1, 1, 26] fp32
    //   Output:  audio_embd [1, 26, 1024] fp32 (caller receives first valid_tokens rows)
    bool run_qwen3_encoder_2s(
        const float* mel_128x200,
        const float* attn_mask_26,
        int valid_tokens,
        std::vector<float>& out_embd,
        std::string& err
    ) const override {
        std::lock_guard<std::mutex> lock(nnrt_global_mutex());
        const auto& fns = api();
        if (!executor_ || !fns.ready || !mel_128x200 || !attn_mask_26 || valid_tokens <= 0 || valid_tokens > 26) {
            err = "NNRt OMC Qwen3-ASR 2s encoder not ready or invalid valid_tokens";
            return false;
        }
        constexpr size_t kMelBytes = 128u * 200u * sizeof(float);
        constexpr size_t kMaskBytes = 26u * sizeof(float);
        constexpr size_t kOutDim = 1024u;
        constexpr size_t kOutBytes = 26u * kOutDim * sizeof(float);

        if (static_inputs_.size() >= 2 && static_outputs_.size() >= 1 &&
            static_inputs_[0] && static_inputs_[1] && static_outputs_[0]) {
            size_t sz0 = 0;
            size_t sz1 = 0;
            (void)fns.tensor_get_size(static_inputs_[0], &sz0);
            (void)fns.tensor_get_size(static_inputs_[1], &sz1);
            // Auto-match input order by tensor byte size so OMG input reordering can never corrupt buffers
            const size_t mel_idx = (sz0 >= kMelBytes) ? 0u : ((sz1 >= kMelBytes) ? 1u : 0u);
            const size_t mask_idx = 1u - mel_idx;
            const size_t mel_sz = (mel_idx == 0u) ? sz0 : sz1;
            const size_t mask_sz = (mask_idx == 0u) ? sz0 : sz1;
            void* mel_buf = fns.tensor_get_data(static_inputs_[mel_idx]);
            void* mask_buf = fns.tensor_get_data(static_inputs_[mask_idx]);
            if (!mel_buf || !mask_buf || mel_sz < kMelBytes || mask_sz < kMaskBytes) {
                err = "Qwen3-ASR OMC input tensor buffer/size mismatch (sz0=" +
                      std::to_string(sz0) + ", sz1=" + std::to_string(sz1) + ")";
                return false;
            }
            std::memcpy(mel_buf, mel_128x200, kMelBytes);
            std::memcpy(mask_buf, attn_mask_26, kMaskBytes);

            NN_Tensor* ins[2] = {static_inputs_[0], static_inputs_[1]};
            NN_Tensor* outs[1] = {static_outputs_[0]};
            const OH_NN_ReturnCode rc = fns.run_sync(executor_, ins, 2, outs, 1);
            if (rc != OH_NN_SUCCESS) {
                err = "OH_NNExecutor_RunSync(Qwen3-ASR-2s) failed (rc=" + std::to_string(rc) + ")";
                return false;
            }
            const float* out_buf = static_cast<const float*>(fns.tensor_get_data(static_outputs_[0]));
            size_t out_bytes = 0;
            (void)fns.tensor_get_size(static_outputs_[0], &out_bytes);
            if (!out_buf || out_bytes < kOutBytes) {
                err = "Unexpected Qwen3-ASR OMC output size (" + std::to_string(out_bytes) + ")";
                return false;
            }
            out_embd.assign(out_buf, out_buf + static_cast<size_t>(valid_tokens) * kOutDim);
            return true;
        }

        // Fallback per-call tensor allocation if persistent pre-allocation was unavailable
        if (input_count_ < 2 || output_count_ < 1) {
            err = "Qwen3-ASR OMC expects 2 inputs and 1 output";
            return false;
        }
        NN_TensorDesc* in0_d = fns.create_in_desc(executor_, 0);
        NN_TensorDesc* in1_d = fns.create_in_desc(executor_, 1);
        NN_TensorDesc* out0_d = fns.create_out_desc(executor_, 0);
        NN_Tensor* in0_t = in0_d ? fns.create_tensor(device_id_, in0_d) : nullptr;
        NN_Tensor* in1_t = in1_d ? fns.create_tensor(device_id_, in1_d) : nullptr;
        NN_Tensor* out0_t = out0_d ? fns.create_tensor(device_id_, out0_d) : nullptr;
        auto cleanup = [&]() {
            if (in0_t) fns.destroy_tensor(&in0_t);
            if (in1_t) fns.destroy_tensor(&in1_t);
            if (out0_t) fns.destroy_tensor(&out0_t);
            if (in0_d) fns.destroy_tensor_desc(&in0_d);
            if (in1_d) fns.destroy_tensor_desc(&in1_d);
            if (out0_d) fns.destroy_tensor_desc(&out0_d);
        };
        if (!in0_t || !in1_t || !out0_t) {
            cleanup();
            err = "Qwen3-ASR OMC OH_NNTensor_Create failed";
            return false;
        }
        size_t sz0 = 0;
        size_t sz1 = 0;
        (void)fns.tensor_get_size(in0_t, &sz0);
        (void)fns.tensor_get_size(in1_t, &sz1);
        NN_Tensor* mel_t = (sz0 >= kMelBytes) ? in0_t : in1_t;
        NN_Tensor* mask_t = (mel_t == in0_t) ? in1_t : in0_t;
        std::memcpy(fns.tensor_get_data(mel_t), mel_128x200, kMelBytes);
        std::memcpy(fns.tensor_get_data(mask_t), attn_mask_26, kMaskBytes);
        NN_Tensor* ins[2] = {in0_t, in1_t};
        NN_Tensor* outs[1] = {out0_t};
        const OH_NN_ReturnCode rc = fns.run_sync(executor_, ins, 2, outs, 1);
        if (rc != OH_NN_SUCCESS) {
            cleanup();
            err = "OH_NNExecutor_RunSync(Qwen3-ASR-2s fallback) failed (rc=" + std::to_string(rc) + ")";
            return false;
        }
        const float* out_buf = static_cast<const float*>(fns.tensor_get_data(out0_t));
        size_t out_bytes = 0;
        (void)fns.tensor_get_size(out0_t, &out_bytes);
        if (!out_buf || out_bytes < kOutBytes) {
            cleanup();
            err = "Unexpected Qwen3-ASR OMC fallback output size";
            return false;
        }
        out_embd.assign(out_buf, out_buf + static_cast<size_t>(valid_tokens) * kOutDim);
        cleanup();
        return true;
    }

    bool run_campp_fixed3s(
        const float* fbank_298x80,
        std::vector<float>& out_embd,
        std::string& err
    ) const override {
        std::lock_guard<std::mutex> lock(nnrt_global_mutex());
        const auto& fns = api();
        if (!executor_ || !fns.ready || !fbank_298x80) {
            err = "NNRt OMC CAM++ not ready";
            return false;
        }
        constexpr size_t kInBytes = static_cast<size_t>(298) * 80 * sizeof(float);
        if (!static_inputs_.empty() && !static_outputs_.empty() && static_inputs_[0] && static_outputs_[0]) {
            void* in_buf = fns.tensor_get_data(static_inputs_[0]);
            size_t in_bytes = 0;
            (void)fns.tensor_get_size(static_inputs_[0], &in_bytes);
            if (in_buf && in_bytes >= kInBytes) {
                std::memcpy(in_buf, fbank_298x80, kInBytes);
                NN_Tensor* ins[1] = {static_inputs_[0]};
                NN_Tensor* outs[1] = {static_outputs_[0]};
                const OH_NN_ReturnCode rc = fns.run_sync(executor_, ins, 1, outs, 1);
                if (rc != OH_NN_SUCCESS) {
                    err = "OH_NNExecutor_RunSync(CAM++) failed (rc=" + std::to_string(rc) + ")";
                    return false;
                }
                const float* out_buf = static_cast<const float*>(fns.tensor_get_data(static_outputs_[0]));
                size_t out_bytes = 0;
                (void)fns.tensor_get_size(static_outputs_[0], &out_bytes);
                if (!out_buf || out_bytes < 64 * sizeof(float)) {
                    err = "Empty CAM++ OMC output";
                    return false;
                }
                out_embd.assign(out_buf, out_buf + (out_bytes / sizeof(float)));
                return true;
            }
        }
        NN_TensorDesc* in_desc = fns.create_in_desc(executor_, 0);
        NN_TensorDesc* out_desc = fns.create_out_desc(executor_, 0);
        if (!in_desc || !out_desc) {
            if (in_desc) fns.destroy_tensor_desc(&in_desc);
            if (out_desc) fns.destroy_tensor_desc(&out_desc);
            err = "CAM++ OMC CreateTensorDesc failed";
            return false;
        }
        const int32_t in_shape[3] = {1, 298, 80};
        (void)fns.desc_set_shape(in_desc, in_shape, 3);

        NN_Tensor* in_t = fns.create_tensor(device_id_, in_desc);
        NN_Tensor* out_t = fns.create_tensor(device_id_, out_desc);
        if (!in_t || !out_t) {
            if (in_t) fns.destroy_tensor(&in_t);
            if (out_t) fns.destroy_tensor(&out_t);
            fns.destroy_tensor_desc(&in_desc);
            fns.destroy_tensor_desc(&out_desc);
            err = "CAM++ OMC OH_NNTensor_Create failed";
            return false;
        }

        void* in_buf = fns.tensor_get_data(in_t);
        std::memcpy(in_buf, fbank_298x80, kInBytes);

        NN_Tensor* ins[1] = {in_t};
        NN_Tensor* outs[1] = {out_t};
        OH_NN_ReturnCode rc = fns.run_sync(executor_, ins, 1, outs, 1);
        if (rc == OH_NN_SUCCESS) {
            const float* out_buf = static_cast<const float*>(fns.tensor_get_data(out_t));
            size_t out_bytes = 0;
            (void)fns.tensor_get_size(out_t, &out_bytes);
            if (out_buf && out_bytes >= 64 * sizeof(float)) {
                out_embd.assign(out_buf, out_buf + (out_bytes / sizeof(float)));
            } else {
                rc = OH_NN_FAILED;
                err = "Empty CAM++ OMC output";
            }
        } else {
            err = "OH_NNExecutor_RunSync(CAM++) failed (rc=" + std::to_string(rc) + ")";
        }

        fns.destroy_tensor(&in_t);
        fns.destroy_tensor(&out_t);
        fns.destroy_tensor_desc(&in_desc);
        fns.destroy_tensor_desc(&out_desc);
        return rc == OH_NN_SUCCESS;
    }

    void release() override {
        std::lock_guard<std::mutex> lock(nnrt_global_mutex());
        release_locked();
    }

private:
    static DeviceReport probe_hiai_device_locked() {
        DeviceReport rep;
        const auto& fns = api();
        if (!fns.ready) return rep;

        const size_t* ids = nullptr;
        uint32_t count = 0;
        if (fns.get_all_devices(&ids, &count) != OH_NN_SUCCESS || !ids || count == 0) {
            return rep;
        }
        // Prefer HIAI_F (Huawei Kirin Da Vinci NPU) or first OH_NN_ACCELERATOR
        for (uint32_t i = 0; i < count; ++i) {
            const char* name = nullptr;
            OH_NN_DeviceType dt = OH_NN_OTHERS;
            (void)fns.get_device_name(ids[i], &name);
            (void)fns.get_device_type(ids[i], &dt);
            const std::string sname = name ? name : "";
            if (sname.find("HIAI_F") != std::string::npos) {
                rep.available = true;
                rep.device_id = ids[i];
                rep.device_name = sname;
                return rep;
            }
            if (!rep.available && dt == OH_NN_ACCELERATOR) {
                rep.available = true;
                rep.device_id = ids[i];
                rep.device_name = sname.empty() ? "Kirin-NNRt-NPU" : sname;
            }
        }
        return rep;
    }

    void release_static_tensors_locked() {
        const auto& fns = api();
        if (fns.destroy_tensor) {
            for (auto*& t : static_inputs_) {
                if (t) {
                    fns.destroy_tensor(&t);
                    t = nullptr;
                }
            }
            for (auto*& t : static_outputs_) {
                if (t) {
                    fns.destroy_tensor(&t);
                    t = nullptr;
                }
            }
        }
        static_inputs_.clear();
        static_outputs_.clear();
    }

    void release_locked() {
        release_static_tensors_locked();
        const auto& fns = api();
        if (executor_ && fns.destroy_exec) {
            fns.destroy_exec(&executor_);
            executor_ = nullptr;
        }
        input_count_ = 0;
        output_count_ = 0;
    }
    struct NnrtApiTable {
        bool ready = false;
        void* core_lib = nullptr;
        void* hiai_lib = nullptr;

        OH_NN_ReturnCode (*get_all_devices)(const size_t**, uint32_t*) = nullptr;
        OH_NN_ReturnCode (*get_device_name)(size_t, const char**) = nullptr;
        OH_NN_ReturnCode (*get_device_type)(size_t, OH_NN_DeviceType*) = nullptr;

        OH_NNCompilation* (*construct_from_file)(const char*) = nullptr;
        OH_NN_ReturnCode (*set_device)(OH_NNCompilation*, size_t) = nullptr;
        OH_NN_ReturnCode (*set_cache)(OH_NNCompilation*, const char*, uint32_t) = nullptr;
        OH_NN_ReturnCode (*set_perf_mode)(OH_NNCompilation*, OH_NN_PerformanceMode) = nullptr;
        OH_NN_ReturnCode (*set_priority)(OH_NNCompilation*, OH_NN_Priority) = nullptr;
        OH_NN_ReturnCode (*enable_fp16)(OH_NNCompilation*, bool) = nullptr;
        OH_NN_ReturnCode (*build_comp)(OH_NNCompilation*) = nullptr;
        void (*destroy_comp)(OH_NNCompilation**) = nullptr;

        OH_NNExecutor* (*construct_exec)(OH_NNCompilation*) = nullptr;
        void (*destroy_exec)(OH_NNExecutor**) = nullptr;
        OH_NN_ReturnCode (*get_input_count)(const OH_NNExecutor*, size_t*) = nullptr;
        OH_NN_ReturnCode (*get_output_count)(const OH_NNExecutor*, size_t*) = nullptr;
        NN_TensorDesc* (*create_in_desc)(const OH_NNExecutor*, size_t) = nullptr;
        NN_TensorDesc* (*create_out_desc)(const OH_NNExecutor*, size_t) = nullptr;
        OH_NN_ReturnCode (*desc_set_shape)(NN_TensorDesc*, const int32_t*, size_t) = nullptr;
        OH_NN_ReturnCode (*destroy_tensor_desc)(NN_TensorDesc**) = nullptr;

        NN_Tensor* (*create_tensor)(size_t, NN_TensorDesc*) = nullptr;
        void* (*tensor_get_data)(const NN_Tensor*) = nullptr;
        OH_NN_ReturnCode (*tensor_get_size)(const NN_Tensor*, size_t*) = nullptr;
        OH_NN_ReturnCode (*destroy_tensor)(NN_Tensor**) = nullptr;

        OH_NN_ReturnCode (*run_sync)(OH_NNExecutor*, NN_Tensor*[], size_t, NN_Tensor*[], size_t) = nullptr;

        OH_NN_ReturnCode (*hiai_set_dyn_status)(OH_NNCompilation*, int) = nullptr;
        OH_NN_ReturnCode (*hiai_set_dyn_max_cache)(OH_NNCompilation*, size_t) = nullptr;
        OH_NN_ReturnCode (*hiai_set_dyn_cache_mode)(OH_NNCompilation*, int) = nullptr;
    };

    static const NnrtApiTable& api() {
        static NnrtApiTable t = []() {
            NnrtApiTable tbl;
            tbl.core_lib = dlopen("libneural_network_core.so", RTLD_LAZY);
            if (!tbl.core_lib) return tbl;

            auto load = [&](auto& fn, const char* sym) {
                fn = reinterpret_cast<std::remove_reference_t<decltype(fn)>>(dlsym(tbl.core_lib, sym));
            };
            load(tbl.get_all_devices, "OH_NNDevice_GetAllDevicesID");
            load(tbl.get_device_name, "OH_NNDevice_GetName");
            load(tbl.get_device_type, "OH_NNDevice_GetType");
            load(tbl.construct_from_file, "OH_NNCompilation_ConstructWithOfflineModelFile");
            load(tbl.set_device, "OH_NNCompilation_SetDevice");
            load(tbl.set_cache, "OH_NNCompilation_SetCache");
            load(tbl.set_perf_mode, "OH_NNCompilation_SetPerformanceMode");
            load(tbl.set_priority, "OH_NNCompilation_SetPriority");
            load(tbl.enable_fp16, "OH_NNCompilation_EnableFloat16");
            load(tbl.build_comp, "OH_NNCompilation_Build");
            load(tbl.destroy_comp, "OH_NNCompilation_Destroy");
            load(tbl.construct_exec, "OH_NNExecutor_Construct");
            load(tbl.destroy_exec, "OH_NNExecutor_Destroy");
            load(tbl.get_input_count, "OH_NNExecutor_GetInputCount");
            load(tbl.get_output_count, "OH_NNExecutor_GetOutputCount");
            load(tbl.create_in_desc, "OH_NNExecutor_CreateInputTensorDesc");
            load(tbl.create_out_desc, "OH_NNExecutor_CreateOutputTensorDesc");
            load(tbl.desc_set_shape, "OH_NNTensorDesc_SetShape");
            load(tbl.destroy_tensor_desc, "OH_NNTensorDesc_Destroy");
            load(tbl.create_tensor, "OH_NNTensor_Create");
            load(tbl.tensor_get_data, "OH_NNTensor_GetDataBuffer");
            load(tbl.tensor_get_size, "OH_NNTensor_GetSize");
            load(tbl.destroy_tensor, "OH_NNTensor_Destroy");
            load(tbl.run_sync, "OH_NNExecutor_RunSync");

            tbl.ready = tbl.get_all_devices && tbl.get_device_name && tbl.get_device_type &&
                        tbl.construct_from_file && tbl.set_device && tbl.build_comp && tbl.destroy_comp &&
                        tbl.construct_exec && tbl.destroy_exec && tbl.get_input_count && tbl.get_output_count &&
                        tbl.create_in_desc && tbl.create_out_desc && tbl.desc_set_shape && tbl.destroy_tensor_desc &&
                        tbl.create_tensor && tbl.tensor_get_data && tbl.tensor_get_size && tbl.destroy_tensor &&
                        tbl.run_sync;

            tbl.hiai_lib = dlopen("libhiai_foundation.so", RTLD_LAZY);
            if (tbl.hiai_lib) {
                tbl.hiai_set_dyn_status = reinterpret_cast<decltype(tbl.hiai_set_dyn_status)>(
                    dlsym(tbl.hiai_lib, "HMS_HiAIOptions_SetDynamicShapeStatus"));
                tbl.hiai_set_dyn_max_cache = reinterpret_cast<decltype(tbl.hiai_set_dyn_max_cache)>(
                    dlsym(tbl.hiai_lib, "HMS_HiAIOptions_SetDynamicShapeMaxCache"));
                tbl.hiai_set_dyn_cache_mode = reinterpret_cast<decltype(tbl.hiai_set_dyn_cache_mode)>(
                    dlsym(tbl.hiai_lib, "HMS_HiAIOptions_SetDynamicShapeCacheMode"));
            }
            return tbl;
        }();
        return t;
    }

    size_t device_id_ = 0;
    std::string device_name_;
    OH_NNExecutor* executor_ = nullptr;
    size_t input_count_ = 0;
    size_t output_count_ = 0;
    std::vector<NN_Tensor*> static_inputs_;
    std::vector<NN_Tensor*> static_outputs_;
};

}  // namespace offline_ai
