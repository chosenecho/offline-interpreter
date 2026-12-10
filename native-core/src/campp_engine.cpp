#include "offline_ai/campp_engine.h"

#include <algorithm>
#include <chrono>

#include "offline_ai/llama_shared.h"
#include "offline_ai/platform_hooks.h"

namespace offline_ai {

CamppEngine::~CamppEngine() {
    release();
}

void CamppEngine::release() {
    std::lock_guard<std::mutex> lock(mu_);
    if (npu_) {
        npu_->release();
        npu_.reset();
    }
    ort_.release();
    initialized_ = false;
    is_npu_ = false;
    backend_ = "none";
    device_name_ = "CPU";
}

bool CamppEngine::init(
    const std::string& model_path,
    const std::string& cache_dir,
    bool use_npu,
    int num_threads,
    std::string& err
) {
    release();
    std::lock_guard<std::mutex> lock(mu_);
    if (!file_exists(model_path)) {
        err = "CAM++ model not found: " + model_path;
        return false;
    }

    if (use_npu) {
        auto runner = NpuBackendRegistry::instance().create_runner();
        if (!runner) {
            err = "No NPU backend registered";
            return false;
        }
        ensure_dir_exists(cache_dir);
        if (!runner->init_omc(model_path, cache_dir, 3 /* PERFORMANCE_HIGH */, false, err)) {
            return false;
        }
        is_npu_ = true;
        initialized_ = true;
        backend_ = "campp-omc-npu";
        device_name_ = runner->device_name();
        npu_ = std::move(runner);
        return true;
    }

    if (!ort_.init(model_path, std::max(1, num_threads), err)) {
        return false;
    }
    is_npu_ = false;
    initialized_ = true;
    backend_ = "campp-ort-cpu";
    device_name_ = "CPU";
    return true;
}

bool CamppEngine::run_fixed_3s(const std::vector<float>& win_48k, std::vector<float>& out_emb, std::string& err) {
    int num_frames = 0;
    std::vector<float> feats = fbank_.compute(win_48k.data(), win_48k.size(), num_frames);
    if (num_frames != kCamppFixedFrames) {
        err = "Unexpected CAM++ frame count: " + std::to_string(num_frames);
        return false;
    }
    if (is_npu_) {
        ScopedTrace tr("CamppNpu");
        if (!npu_ || !npu_->run_campp_fixed3s(feats.data(), out_emb, err)) return false;
    } else {
        ScopedTrace tr("CamppCpu");
        if (!ort_.run_campp(feats.data(), num_frames, out_emb, err)) return false;
    }
    l2_normalize_inplace(out_emb);
    return true;
}

SpeakerExtractResult CamppEngine::extract_masked(
    const float* samples,
    size_t count,
    const uint8_t* clean_mask,
    size_t mask_len,
    int frame_hop_samples,
    int sample_rate
) {
    SpeakerExtractResult res;
    std::lock_guard<std::mutex> lock(mu_);
    if (!initialized_) {
        res.error = "CAM++ not initialized";
        return res;
    }
    if (!samples || count < 400) {
        res.error = "Audio too short for CAM++";
        return res;
    }

    const auto t0 = std::chrono::steady_clock::now();
    res.backend = backend_;
    const int sr = sample_rate > 0 ? sample_rate : 16000;

    std::vector<float> clean_raw = extract_masked_clean_speech(samples, count, clean_mask, mask_len, frame_hop_samples);
    if (clean_raw.size() < 400) {
        clean_raw.assign(samples, samples + count);
        res.clean_duration_sec = 0.0;
        res.low_quality = true;
    } else {
        res.clean_duration_sec = static_cast<double>(clean_raw.size()) / static_cast<double>(sr);
        res.low_quality = (res.clean_duration_sec < 0.90);
    }

    std::vector<float> agc = preprocess_utterance_audio(clean_raw.data(), clean_raw.size());

    std::vector<float> accum;
    if (is_npu_) {
        const std::vector<std::vector<float>> windows = fit_speaker_windows_3s(agc.data(), agc.size());
        if (windows.empty()) {
            res.error = "Empty CAM++ window";
            return res;
        }
        for (const auto& win : windows) {
            std::vector<float> emb;
            if (!run_fixed_3s(win, emb, res.error)) {
                return res;
            }
            if (accum.empty()) {
                accum = std::move(emb);
            } else if (accum.size() == emb.size()) {
                for (size_t i = 0; i < accum.size(); ++i) {
                    accum[i] += emb[i];
                }
            }
        }
    } else {
        constexpr size_t kMaxCamppSamples = 128000;  // 8.0 s @ 16 kHz
        const float* slice_ptr = agc.data();
        size_t slice_len = agc.size();
        if (slice_len > kMaxCamppSamples) {
            constexpr size_t kStep = 4000;  // 0.25 s
            size_t best_start = 0;
            double best_energy = -1.0;
            for (size_t start = 0; start + kMaxCamppSamples <= slice_len; start += kStep) {
                double e = 0.0;
                for (size_t i = 0; i < kMaxCamppSamples; i += 4) {
                    const double v = static_cast<double>(agc[start + i]);
                    e += v * v;
                }
                if (e > best_energy) {
                    best_energy = e;
                    best_start = start;
                }
            }
            slice_ptr = agc.data() + best_start;
            slice_len = kMaxCamppSamples;
        }
        int num_frames = 0;
        std::vector<float> feats = fbank_.compute(slice_ptr, slice_len, num_frames);
        if (num_frames <= 0) {
            res.error = "Audio too short for CAM++ Fbank";
            return res;
        }
        ScopedTrace tr("CamppCpu");
        if (!ort_.run_campp(feats.data(), num_frames, accum, res.error)) {
            return res;
        }
    }
    l2_normalize_inplace(accum);
    res.embedding = std::move(accum);
    res.latency_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - t0
    ).count();
    return res;
}

}  // namespace offline_ai
