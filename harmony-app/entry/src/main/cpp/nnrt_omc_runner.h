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

// Dynamic dlopen runner for Huawei Kirin NPU (.omc) via NNRt C API (libneural_network_core.so).
class NnrtOmcRunner : public NpuRunnerInterface {
public:
    using DeviceReport = NpuDeviceReport;
    NnrtOmcRunner() = default;
    ~NnrtOmcRunner() override { release(); }
    NnrtOmcRunner(const NnrtOmcRunner&) = delete;
    NnrtOmcRunner& operator=(const NnrtOmcRunner&) = delete;

    static std::mutex& nnrt_global_mutex() { static std::mutex mu; return mu; }
    static DeviceReport probe_hiai_device() { std::lock_guard<std::mutex> lk(nnrt_global_mutex()); return probe_hiai_device_locked(); }

    bool init_omc(const std::string& omc_path, const std::string& cache_dir, int perf_mode, bool enable_dynamic_shape, std::string& err) override {
        std::lock_guard<std::mutex> lk(nnrt_global_mutex());
        release_locked();
        const auto& f = api();
        if (!f.ready) { err = "libneural_network_core.so unavailable"; return false; }
        const DeviceReport dev = probe_hiai_device_locked();
        if (!dev.available) { err = "No Kirin HIAI_F / NNRt device available"; return false; }
        device_id_ = dev.device_id;
        device_name_ = dev.device_name;

        OH_NNCompilation* comp = f.construct_from_file(omc_path.c_str());
        if (!comp) { err = "OH_NNCompilation_ConstructWithOfflineModelFile failed: " + omc_path; return false; }
        if (const auto rc = f.set_device(comp, device_id_); rc != OH_NN_SUCCESS) {
            f.destroy_comp(&comp); err = "SetDevice failed rc=" + std::to_string(rc); return false;
        }
        if (!cache_dir.empty() && f.set_cache) (void)f.set_cache(comp, cache_dir.c_str(), 1);
        if (f.set_perf_mode) (void)f.set_perf_mode(comp, static_cast<OH_NN_PerformanceMode>(std::max(0, std::min(4, perf_mode))));
        if (f.set_priority) (void)f.set_priority(comp, OH_NN_PRIORITY_HIGH);
        if (f.enable_fp16) (void)f.enable_fp16(comp, true);
        if (enable_dynamic_shape && f.hiai_set_dyn_status && f.hiai_set_dyn_max_cache && f.hiai_set_dyn_cache_mode) {
            (void)f.hiai_set_dyn_status(comp, 1);
            (void)f.hiai_set_dyn_max_cache(comp, 4);
            (void)f.hiai_set_dyn_cache_mode(comp, 0);
        }
        if (const auto rc = f.build_comp(comp); rc != OH_NN_SUCCESS) {
            f.destroy_comp(&comp); err = "OH_NNCompilation_Build failed rc=" + std::to_string(rc); return false;
        }
        executor_ = f.construct_exec(comp);
        f.destroy_comp(&comp);
        if (!executor_) { err = "OH_NNExecutor_Construct failed"; return false; }

        (void)f.get_input_count(executor_, &input_count_);
        (void)f.get_output_count(executor_, &output_count_);
        if (input_count_ == 0 || output_count_ == 0) { release_locked(); err = "OMC executor has 0 inputs/outputs"; return false; }

        if (!enable_dynamic_shape) {
            static_inputs_.resize(input_count_, nullptr);
            static_outputs_.resize(output_count_, nullptr);
            auto alloc = [&](size_t n, auto create_desc, std::vector<NN_Tensor*>& dst) -> bool {
                for (size_t i = 0; i < n; ++i) {
                    NN_TensorDesc* d = create_desc(executor_, i);
                    if (!d) return false;
                    dst[i] = f.create_tensor(device_id_, d);
                    f.destroy_tensor_desc(&d);
                    if (!dst[i]) return false;
                }
                return true;
            };
            if (!alloc(input_count_, f.create_in_desc, static_inputs_) || !alloc(output_count_, f.create_out_desc, static_outputs_)) {
                release_static_tensors_locked();
            }
        }
        return true;
    }

    const std::string& device_name() const override { return device_name_; }
    bool is_ready() const override { return executor_ != nullptr; }

    bool run_qwen3_encoder_2s(const float* mel_128x200, const float* attn_mask_26, int valid_tokens,
                              std::vector<float>& out_embd, std::string& err) const override {
        std::lock_guard<std::mutex> lk(nnrt_global_mutex());
        const auto& f = api();
        if (!executor_ || !f.ready || !mel_128x200 || !attn_mask_26 || valid_tokens <= 0 || valid_tokens > 26 ||
            input_count_ < 2 || output_count_ < 1) {
            err = "NNRt OMC Qwen3-ASR 2s encoder not ready or invalid args";
            return false;
        }
        constexpr size_t kMelBytes = 128u * 200u * sizeof(float), kMaskBytes = 26u * sizeof(float);
        constexpr size_t kOutDim = 1024u, kOutBytes = 26u * kOutDim * sizeof(float);

        ScopedIo io(f, executor_, device_id_, static_inputs_, static_outputs_, 2, 1, nullptr);
        if (!io.ok()) { err = "Qwen3-ASR OMC tensor alloc failed"; return false; }

        size_t sz0 = 0, sz1 = 0;
        (void)f.tensor_get_size(io.ins[0], &sz0);
        (void)f.tensor_get_size(io.ins[1], &sz1);
        const size_t mi = sz0 >= kMelBytes ? 0u : (sz1 >= kMelBytes ? 1u : 0u), ki = 1u - mi;
        void* mbuf = f.tensor_get_data(io.ins[mi]);
        void* kbuf = f.tensor_get_data(io.ins[ki]);
        if (!mbuf || !kbuf || (mi == 0 ? sz0 : sz1) < kMelBytes || (ki == 0 ? sz0 : sz1) < kMaskBytes) {
            err = "Qwen3-ASR OMC input buffer/size mismatch"; return false;
        }
        std::memcpy(mbuf, mel_128x200, kMelBytes);
        std::memcpy(kbuf, attn_mask_26, kMaskBytes);
        if (const auto rc = f.run_sync(executor_, io.ins, 2, io.outs, 1); rc != OH_NN_SUCCESS) {
            err = "OH_NNExecutor_RunSync(Qwen3-ASR-2s) failed rc=" + std::to_string(rc); return false;
        }
        const float* obuf = static_cast<const float*>(f.tensor_get_data(io.outs[0]));
        size_t obytes = 0;
        (void)f.tensor_get_size(io.outs[0], &obytes);
        if (!obuf || obytes < kOutBytes) { err = "Unexpected Qwen3-ASR OMC output size"; return false; }
        out_embd.assign(obuf, obuf + static_cast<size_t>(valid_tokens) * kOutDim);
        return true;
    }

    bool run_campp_fixed3s(const float* fbank_298x80, std::vector<float>& out_embd, std::string& err) const override {
        std::lock_guard<std::mutex> lk(nnrt_global_mutex());
        const auto& f = api();
        if (!executor_ || !f.ready || !fbank_298x80) { err = "NNRt OMC CAM++ not ready"; return false; }
        constexpr size_t kInBytes = 298u * 80u * sizeof(float);
        const int32_t shape[3] = {1, 298, 80};
        ScopedIo io(f, executor_, device_id_, static_inputs_, static_outputs_, 1, 1, shape);
        if (!io.ok()) { err = "CAM++ OMC tensor alloc failed"; return false; }
        void* ibuf = f.tensor_get_data(io.ins[0]);
        size_t ibytes = 0;
        (void)f.tensor_get_size(io.ins[0], &ibytes);
        if (!ibuf || ibytes < kInBytes) { err = "CAM++ OMC input size mismatch"; return false; }
        std::memcpy(ibuf, fbank_298x80, kInBytes);
        if (const auto rc = f.run_sync(executor_, io.ins, 1, io.outs, 1); rc != OH_NN_SUCCESS) {
            err = "OH_NNExecutor_RunSync(CAM++) failed rc=" + std::to_string(rc); return false;
        }
        const float* obuf = static_cast<const float*>(f.tensor_get_data(io.outs[0]));
        size_t obytes = 0;
        (void)f.tensor_get_size(io.outs[0], &obytes);
        if (!obuf || obytes < 64 * sizeof(float)) { err = "Empty CAM++ OMC output"; return false; }
        out_embd.assign(obuf, obuf + (obytes / sizeof(float)));
        return true;
    }

    void release() override { std::lock_guard<std::mutex> lk(nnrt_global_mutex()); release_locked(); }

private:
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

    // Uses persistent zero-copy static tensors if preallocated; otherwise allocates and cleans up RAII temp tensors.
    struct ScopedIo {
        const NnrtApiTable& f;
        NN_Tensor* ins[2]{nullptr, nullptr};
        NN_Tensor* outs[1]{nullptr};
        size_t n_in = 0, n_out = 0;
        bool owned = false;

        ScopedIo(const NnrtApiTable& fns, OH_NNExecutor* exec, size_t dev,
                 const std::vector<NN_Tensor*>& sin, const std::vector<NN_Tensor*>& sout,
                 size_t nin, size_t nout, const int32_t* in0_shape3)
            : f(fns), n_in(nin), n_out(nout) {
            bool use_static = sin.size() >= nin && sout.size() >= nout;
            for (size_t i = 0; i < nin && use_static; ++i) use_static = sin[i] != nullptr;
            for (size_t i = 0; i < nout && use_static; ++i) use_static = sout[i] != nullptr;
            if (use_static) {
                for (size_t i = 0; i < nin; ++i) ins[i] = sin[i];
                for (size_t i = 0; i < nout; ++i) outs[i] = sout[i];
                return;
            }
            owned = true;
            for (size_t i = 0; i < nin; ++i) {
                NN_TensorDesc* d = f.create_in_desc(exec, i);
                if (!d) return;
                if (i == 0 && in0_shape3) (void)f.desc_set_shape(d, in0_shape3, 3);
                ins[i] = f.create_tensor(dev, d);
                f.destroy_tensor_desc(&d);
            }
            for (size_t i = 0; i < nout; ++i) {
                NN_TensorDesc* d = f.create_out_desc(exec, i);
                if (!d) return;
                outs[i] = f.create_tensor(dev, d);
                f.destroy_tensor_desc(&d);
            }
        }
        bool ok() const {
            for (size_t i = 0; i < n_in; ++i) if (!ins[i]) return false;
            for (size_t i = 0; i < n_out; ++i) if (!outs[i]) return false;
            return true;
        }
        ~ScopedIo() {
            if (!owned) return;
            for (size_t i = 0; i < n_in; ++i) if (ins[i]) f.destroy_tensor(&ins[i]);
            for (size_t i = 0; i < n_out; ++i) if (outs[i]) f.destroy_tensor(&outs[i]);
        }
    };

    static DeviceReport probe_hiai_device_locked() {
        DeviceReport rep;
        const auto& f = api();
        const size_t* ids = nullptr;
        uint32_t count = 0;
        if (!f.ready || f.get_all_devices(&ids, &count) != OH_NN_SUCCESS || !ids) return rep;
        for (uint32_t i = 0; i < count; ++i) {
            const char* name = nullptr;
            OH_NN_DeviceType dt = OH_NN_OTHERS;
            (void)f.get_device_name(ids[i], &name);
            (void)f.get_device_type(ids[i], &dt);
            const std::string sn = name ? name : "";
            if (sn.find("HIAI_F") != std::string::npos) return {true, ids[i], sn};
            if (!rep.available && dt == OH_NN_ACCELERATOR) rep = {true, ids[i], sn.empty() ? "Kirin-NNRt-NPU" : sn};
        }
        return rep;
    }

    void release_static_tensors_locked() {
        const auto& f = api();
        if (f.destroy_tensor) {
            for (auto*& t : static_inputs_) if (t) { f.destroy_tensor(&t); t = nullptr; }
            for (auto*& t : static_outputs_) if (t) { f.destroy_tensor(&t); t = nullptr; }
        }
        static_inputs_.clear();
        static_outputs_.clear();
    }

    void release_locked() {
        release_static_tensors_locked();
        if (executor_ && api().destroy_exec) { api().destroy_exec(&executor_); executor_ = nullptr; }
        input_count_ = output_count_ = 0;
    }

    static const NnrtApiTable& api() {
        static NnrtApiTable t = []() {
            NnrtApiTable tbl;
            tbl.core_lib = dlopen("libneural_network_core.so", RTLD_LAZY);
            if (!tbl.core_lib) return tbl;
            auto load = [](void* lib, auto& fn, const char* sym) {
                fn = reinterpret_cast<std::remove_reference_t<decltype(fn)>>(dlsym(lib, sym));
            };
            load(tbl.core_lib, tbl.get_all_devices, "OH_NNDevice_GetAllDevicesID");
            load(tbl.core_lib, tbl.get_device_name, "OH_NNDevice_GetName");
            load(tbl.core_lib, tbl.get_device_type, "OH_NNDevice_GetType");
            load(tbl.core_lib, tbl.construct_from_file, "OH_NNCompilation_ConstructWithOfflineModelFile");
            load(tbl.core_lib, tbl.set_device, "OH_NNCompilation_SetDevice");
            load(tbl.core_lib, tbl.set_cache, "OH_NNCompilation_SetCache");
            load(tbl.core_lib, tbl.set_perf_mode, "OH_NNCompilation_SetPerformanceMode");
            load(tbl.core_lib, tbl.set_priority, "OH_NNCompilation_SetPriority");
            load(tbl.core_lib, tbl.enable_fp16, "OH_NNCompilation_EnableFloat16");
            load(tbl.core_lib, tbl.build_comp, "OH_NNCompilation_Build");
            load(tbl.core_lib, tbl.destroy_comp, "OH_NNCompilation_Destroy");
            load(tbl.core_lib, tbl.construct_exec, "OH_NNExecutor_Construct");
            load(tbl.core_lib, tbl.destroy_exec, "OH_NNExecutor_Destroy");
            load(tbl.core_lib, tbl.get_input_count, "OH_NNExecutor_GetInputCount");
            load(tbl.core_lib, tbl.get_output_count, "OH_NNExecutor_GetOutputCount");
            load(tbl.core_lib, tbl.create_in_desc, "OH_NNExecutor_CreateInputTensorDesc");
            load(tbl.core_lib, tbl.create_out_desc, "OH_NNExecutor_CreateOutputTensorDesc");
            load(tbl.core_lib, tbl.desc_set_shape, "OH_NNTensorDesc_SetShape");
            load(tbl.core_lib, tbl.destroy_tensor_desc, "OH_NNTensorDesc_Destroy");
            load(tbl.core_lib, tbl.create_tensor, "OH_NNTensor_Create");
            load(tbl.core_lib, tbl.tensor_get_data, "OH_NNTensor_GetDataBuffer");
            load(tbl.core_lib, tbl.tensor_get_size, "OH_NNTensor_GetSize");
            load(tbl.core_lib, tbl.destroy_tensor, "OH_NNTensor_Destroy");
            load(tbl.core_lib, tbl.run_sync, "OH_NNExecutor_RunSync");
            tbl.ready = tbl.get_all_devices && tbl.get_device_name && tbl.get_device_type &&
                        tbl.construct_from_file && tbl.set_device && tbl.build_comp && tbl.destroy_comp &&
                        tbl.construct_exec && tbl.destroy_exec && tbl.get_input_count && tbl.get_output_count &&
                        tbl.create_in_desc && tbl.create_out_desc && tbl.desc_set_shape && tbl.destroy_tensor_desc &&
                        tbl.create_tensor && tbl.tensor_get_data && tbl.tensor_get_size && tbl.destroy_tensor && tbl.run_sync;
            if ((tbl.hiai_lib = dlopen("libhiai_foundation.so", RTLD_LAZY))) {
                load(tbl.hiai_lib, tbl.hiai_set_dyn_status, "HMS_HiAIOptions_SetDynamicShapeStatus");
                load(tbl.hiai_lib, tbl.hiai_set_dyn_max_cache, "HMS_HiAIOptions_SetDynamicShapeMaxCache");
                load(tbl.hiai_lib, tbl.hiai_set_dyn_cache_mode, "HMS_HiAIOptions_SetDynamicShapeCacheMode");
            }
            return tbl;
        }();
        return t;
    }

    size_t device_id_ = 0, input_count_ = 0, output_count_ = 0;
    std::string device_name_;
    OH_NNExecutor* executor_ = nullptr;
    std::vector<NN_Tensor*> static_inputs_, static_outputs_;
};

}  // namespace offline_ai
