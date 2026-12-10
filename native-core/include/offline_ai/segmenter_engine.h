#pragma once

#include <cstdint>
#include <mutex>
#include <string>
#include <vector>

#include "offline_ai/ort_dyn_runner.h"

namespace offline_ai {

struct LocalTurnSegment {
    int start_sample = 0;
    int end_sample = 0;
    int frame_hop_samples = 270;
    int local_speaker = 0;
    double clean_duration_sec = 0.0;
    double overlap_ratio = 0.0;
    std::vector<uint8_t> clean_mask;
};

struct SegmentTurnsResult {
    std::vector<LocalTurnSegment> turns;
    int cut_sample = 0;
    int64_t latency_ms = 0;
    std::string error;
};

// Stateless local neural speaker segmenter (reverb-diarization-v1 / pyannote-segmentation-3.0).
// Outputs single-speaker turn boundaries + non-overlapping clean_mask with zero cross-window state.
class LocalSegmenterEngine {
public:
    bool init(const std::string& onnx_path, int num_threads, std::string& err);
    SegmentTurnsResult segment_turns(
        const float* samples,
        size_t count,
        int sample_rate,
        bool streaming_probe
    );
    // Deterministic post-processing boundary: callers with a model and tests using
    // fixed score tracks use the exact same smoothing, clean mask and timings.
    static SegmentTurnsResult postprocess_logits(
        const std::vector<float>& logits, int total_frames, int num_classes,
        size_t used_samples, int sample_rate, bool streaming_probe);
    void release();

    const std::string& backend() const { return backend_; }

private:
    static void morph_close(std::vector<uint8_t>& track, int max_gap_frames);
    static void morph_open(std::vector<uint8_t>& track, int min_run_frames);

    std::mutex mu_;
    OrtDynRunner ort_;
    std::string backend_ = "none";
};

}  // namespace offline_ai
