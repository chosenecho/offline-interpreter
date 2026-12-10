#pragma once

#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

#include "offline_ai/audio_dsp.h"
#include "offline_ai/npu_backend.h"
#include "offline_ai/ort_dyn_runner.h"

namespace offline_ai {

struct SpeakerExtractResult {
    std::vector<float> embedding;
    double clean_duration_sec = 0.0;
    bool low_quality = false;
    int64_t latency_ms = 0;
    int64_t queue_wait_ms = 0;
    std::string backend;
    std::string error;
};

// Deterministic single-backend CAM++ speaker embedding engine.
// Uses platform-agnostic NpuRunnerInterface (Kirin NNRt on HarmonyOS, QNN on Android) or CPU ORT.
class CamppEngine {
public:
    ~CamppEngine();

    bool init(
        const std::string& model_path,
        const std::string& cache_dir,
        bool use_npu,
        int num_threads,
        std::string& err
    );

    SpeakerExtractResult extract_masked(
        const float* samples,
        size_t count,
        const uint8_t* clean_mask,
        size_t mask_len,
        int frame_hop_samples,
        int sample_rate
    );

    void release();

    bool is_npu() const { return is_npu_; }
    const std::string& backend() const { return backend_; }
    const std::string& device_name() const { return device_name_; }

private:
    bool run_fixed_3s(const std::vector<float>& win_48k, std::vector<float>& out_emb, std::string& err);

    std::mutex mu_;
    bool is_npu_ = false;
    bool initialized_ = false;
    std::string backend_ = "none";
    std::string device_name_ = "CPU";
    std::unique_ptr<NpuRunnerInterface> npu_;
    OrtDynRunner ort_;
    KaldiFbankExtractor fbank_{KaldiFbankExtractor::campp_config()};
};

}  // namespace offline_ai
