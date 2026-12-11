#pragma once

#include <cstdint>
#include <functional>
#include <optional>
#include <string>
#include <unordered_map>
#include <vector>

namespace offline_ai {

class SelfVoiceMatcher {
public:
    static float cosine_similarity(const std::vector<float>& a, const std::vector<float>& b);
    static std::optional<float> max_anchor_similarity(
        const std::vector<float>& emb,
        const std::vector<std::vector<float>>& anchors
    );
    static std::vector<float> l2_normalize(const std::vector<float>& vec);
    static std::vector<float> average_normalized(const std::vector<float>& a, const std::vector<float>& b);
};

struct SpeakerProfile {
    std::string id;
    std::string default_label;
    std::string custom_name;  // empty == null
    int color_index = 0;
    int sample_count = 0;

    std::string display_name() const {
        return !custom_name.empty() ? custom_name : default_label;
    }
};

struct SpeakerClusterNode {
    std::string id;
    std::string default_label;
    std::string custom_name;
    int color_index = 0;
    std::vector<float> centroid;
    int sample_count = 0;
    bool user_locked = false;
};

struct SpeakerRevision {
    std::string from_id;
    std::string into_id;
};

struct ClusterMatchProbe {
    std::string speaker_id;  // empty == null
    float best_sim = -1.0f;
    float margin = 0.0f;
    int cluster_count = 0;
};

struct SpeakerClusterOutcome {
    std::string speaker_id;  // empty == null
    std::vector<SpeakerRevision> revisions;
    float best_sim = -2.0f;
    float second_best_sim = -2.0f;
};

struct SpeakerClusterSnapshot {
    std::vector<SpeakerClusterNode> clusters;
    std::string last_speaker_id;
    int next_slot_index = 0;
};

// 1:1 C++17 port of SpeakerClusterer.ets
class SpeakerClusterer {
public:
    explicit SpeakerClusterer(
        int max_speakers = 6,
        float min_create_clean_sec = 1.40f,
        float match_threshold = 0.56f,
        float short_match_threshold = 0.45f
    );

    ClusterMatchProbe classify_embedding(const std::vector<float>& embedding) const;

    SpeakerClusterOutcome assign_other_speaker(
        int64_t subtitle_id,
        const std::vector<float>& embedding,
        float clean_duration_sec,
        float overlap_ratio = 0.0f,
        bool low_quality = false,
        bool allow_centroid_update = true
    );

    std::vector<SpeakerRevision> run_background_ahc_merge();

    bool rename_speaker(const std::string& speaker_id, const std::string& new_name);
    bool merge_speakers(const std::string& from_id, const std::string& into_id);

    std::vector<SpeakerProfile> profile_list() const;
    std::string display_name_for(const std::string& speaker_id) const;
    int speaker_count() const { return static_cast<int>(clusters_.size()); }

    SpeakerClusterSnapshot snapshot() const;
    void restore(const SpeakerClusterSnapshot& snap);
    void restore_profiles(const std::vector<SpeakerProfile>& profiles);
    void reset();

private:
    struct PureEmbeddingEntry {
        int64_t subtitle_id = 0;
        std::string cluster_id;
        std::vector<float> embedding;
    };

    float compute_average_linkage_sim(const std::string& id_a, const std::string& id_b) const;
    SpeakerClusterNode& create_new_cluster(const std::vector<float>& norm_emb);
    void update_centroid(SpeakerClusterNode& cluster, const std::vector<float>& norm_emb);

    int max_speakers_ = 6;
    float min_create_clean_sec_ = 1.40f;
    float match_threshold_ = 0.56f;
    float short_match_threshold_ = 0.45f;

    std::vector<std::string> cluster_order_;
    std::unordered_map<std::string, SpeakerClusterNode> clusters_;
    std::vector<PureEmbeddingEntry> history_pool_;
    int high_quality_since_ahc_ = 0;
    std::string last_speaker_id_;
    int next_slot_index_ = 0;
};

// ---- Pure C++17 CAM++ segment/sentence-boundary speaker switch helpers ----

struct SpeakerExtractOut {
    std::vector<float> embedding;
    float clean_duration_sec = 0.0f;
    bool low_quality = false;
    bool ok = false;
};

struct SpeakerAnalysis {
    int segment_id = 0;
    std::vector<float> embedding;
    std::optional<float> self_similarity;
    float clean_sec = 0.0f;
    float overlap_ratio = 0.0f;
    bool low_quality = false;
    int64_t speaker_ms = 0;
};

struct SpeakerSegmentSlice {
    int segment_id = 0;
    int64_t start_ms = 0;
    int64_t end_ms = 0;
    std::vector<float> samples;
    std::string cause;
    bool pause_tail = false;
    size_t overlap_prefix_samples = 0;
};

using SpeakerExtractorFn = std::function<SpeakerExtractOut(const float* pcm, size_t n)>;

class SpeakerSwitchAnalyzer {
public:
    static bool should_split_sentence_card(
        bool multi_speaker_enabled,
        const SpeakerClusterer& clusterer,
        const std::string& current_speaker_id,
        const SpeakerAnalysis& analysis
    );

    static size_t probe_mid_stream_speaker_switch(
        bool multi_speaker_enabled,
        const SpeakerClusterer& clusterer,
        const float* pcm,
        size_t n_samples,
        const SpeakerExtractorFn& extractor
    );

    static std::vector<SpeakerSegmentSlice> split_by_speaker_change(
        bool multi_speaker_enabled,
        const SpeakerClusterer& clusterer,
        const SpeakerSegmentSlice& seg,
        const SpeakerExtractorFn& extractor
    );

    static std::vector<std::vector<float>> extract_bilingual_anchors(
        const float* pcm,
        size_t n_samples,
        const SpeakerExtractorFn& extractor
    );

    static float window_rms(
        const float* pcm,
        size_t n_samples,
        size_t center_sample,
        size_t half_win = 800
    );

    static size_t find_energy_valley(
        const float* pcm,
        size_t n_samples,
        size_t center_sample,
        size_t min_sample,
        size_t max_sample
    );
};

}  // namespace offline_ai
