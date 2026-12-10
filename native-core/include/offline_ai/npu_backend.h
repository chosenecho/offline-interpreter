#pragma once

#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

namespace offline_ai {

struct NpuDeviceReport {
    bool available = false;
    size_t device_id = 0;
    std::string device_name;
};

// Platform-agnostic NPU runner interface implemented per OS:
// - HarmonyOS: NnrtOmcRunner (Kirin NPU via libneural_network_core.so + libhiai_foundation.so)
// - Android (future): QnnRunner / NnapiRunner
class NpuRunnerInterface {
public:
    virtual ~NpuRunnerInterface() = default;

    virtual bool init_omc(
        const std::string& model_path,
        const std::string& cache_dir,
        int perf_mode,
        bool enable_dynamic_shape,
        std::string& err
    ) = 0;

    virtual void release() = 0;
    virtual bool is_ready() const = 0;
    virtual const std::string& device_name() const = 0;

    virtual bool run_campp_fixed3s(
        const float* fbank_298x80,
        std::vector<float>& out_embd,
        std::string& err
    ) const = 0;

    virtual bool run_qwen3_encoder_2s(
        const float* mel_128x200,
        const float* attn_mask_26,
        int valid_tokens,
        std::vector<float>& out_embd,
        std::string& err
    ) const = 0;

    virtual bool run_qwen3_tts_decoder_24f(
        const float* latent_512x24,
        std::vector<float>& out_wav,
        std::string& err
    ) const {
        (void)latent_512x24;
        (void)out_wav;
        err = "run_qwen3_tts_decoder_24f not implemented";
        return false;
    }
};

using NpuRunnerFactory = std::function<std::unique_ptr<NpuRunnerInterface>()>;
using NpuProbeFn = std::function<NpuDeviceReport()>;

class NpuBackendRegistry {
public:
    static NpuBackendRegistry& instance() {
        static NpuBackendRegistry reg;
        return reg;
    }

    void register_backend(NpuRunnerFactory factory, NpuProbeFn probe_fn = nullptr) {
        std::lock_guard<std::mutex> lock(mu_);
        factory_ = std::move(factory);
        probe_fn_ = std::move(probe_fn);
    }

    std::unique_ptr<NpuRunnerInterface> create_runner() const {
        std::lock_guard<std::mutex> lock(mu_);
        return factory_ ? factory_() : nullptr;
    }

    NpuDeviceReport probe_device() const {
        std::lock_guard<std::mutex> lock(mu_);
        if (probe_fn_) return probe_fn_();
        return {};
    }

private:
    mutable std::mutex mu_;
    NpuRunnerFactory factory_;
    NpuProbeFn probe_fn_;
};

}  // namespace offline_ai
