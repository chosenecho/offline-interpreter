#pragma once

#include <dlfcn.h>

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <string>
#include <type_traits>
#include <vector>

#include <neural_network_runtime/neural_network_core.h>

namespace offline_ai {

// Dynamic dlopen runner for Huawei CANN Kit (.omc) on Kirin 9030 NPU via NNRt C API
// Uses libneural_network_core.so for fixed-shape CAM++.
// Loads cleanly on both Kirin 9030 Pro (arm64-v8a) and x86_64 emulator without link-time failure.
class NnrtOmcRunner {
public:
    struct DeviceReport {
        bool available = false;
        size_t device_id = 0;
        std::string device_name;
    };

    NnrtOmcRunner() = default;
    ~NnrtOmcRunner() { release(); }

    NnrtOmcRunner(const NnrtOmcRunner&) = delete;
    NnrtOmcRunner& operator=(const NnrtOmcRunner&) = delete;

    static DeviceReport probe_hiai_device() {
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

    bool init_omc(
        const std::string& omc_path,
        const std::string& cache_dir,
        int perf_mode,
        std::string& err
    ) {
        release();
        const auto& fns = api();
        if (!fns.ready) {
            err = "libneural_network_core.so unavailable";
            return false;
        }
        DeviceReport dev = probe_hiai_device();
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
            release();
            err = "OMC executor has 0 inputs or outputs";
            return false;
        }
        return true;
    }

    const std::string& device_name() const { return device_name_; }
    bool is_ready() const { return executor_ != nullptr; }

    bool run_campp_fixed3s(
        const float* fbank_298x80,
        std::vector<float>& out_embd,
        std::string& err
    ) const {
        const auto& fns = api();
        if (!executor_ || !fns.ready || !fbank_298x80) {
            err = "NNRt OMC CAM++ not ready";
            return false;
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
        std::memcpy(in_buf, fbank_298x80, static_cast<size_t>(298) * 80 * sizeof(float));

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

    void release() {
        const auto& fns = api();
        if (executor_ && fns.destroy_exec) {
            fns.destroy_exec(&executor_);
            executor_ = nullptr;
        }
        input_count_ = 0;
        output_count_ = 0;
    }

private:
    struct NnrtApiTable {
        bool ready = false;
        void* core_lib = nullptr;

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

            return tbl;
        }();
        return t;
    }

    size_t device_id_ = 0;
    std::string device_name_;
    OH_NNExecutor* executor_ = nullptr;
    size_t input_count_ = 0;
    size_t output_count_ = 0;
};

}  // namespace offline_ai
