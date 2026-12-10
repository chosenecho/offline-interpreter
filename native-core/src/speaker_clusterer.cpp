#include "offline_ai/speaker_clusterer.h"

#include <algorithm>
#include <cmath>
#include <limits>

#include "offline_ai/utf8_utils.h"

namespace offline_ai {

namespace {

constexpr size_t kMaxHistorySamples = 80;
constexpr float kAhcMergeThreshold = 0.68f;
constexpr int kAhcTriggerInterval = 5;
constexpr float kCentroidGateCleanSec = 1.60f;
constexpr float kCentroidGateMaxOverlap = 0.20f;
constexpr float kCentroidGateMinSim = 0.66f;
constexpr float kCentroidGateMinMargin = 0.10f;
constexpr int kSampleRate = 16000;

}  // namespace

// ---- SelfVoiceMatcher ----

float SelfVoiceMatcher::cosine_similarity(const std::vector<float>& a, const std::vector<float>& b) {
    if (a.size() != b.size() || a.empty()) return 0.0f;
    double dot = 0.0;
    double na = 0.0;
    double nb = 0.0;
    for (size_t i = 0; i < a.size(); ++i) {
        const double va = a[i];
        const double vb = b[i];
        dot += va * vb;
        na += va * va;
        nb += vb * vb;
    }
    const double denom = std::sqrt(na) * std::sqrt(nb);
    return denom <= 1e-8 ? 0.0f : static_cast<float>(dot / denom);
}

std::optional<float> SelfVoiceMatcher::max_anchor_similarity(
    const std::vector<float>& emb,
    const std::vector<std::vector<float>>& anchors
) {
    if (emb.empty() || anchors.empty()) return std::nullopt;
    float best = -2.0f;
    for (const auto& a : anchors) {
        const float sim = cosine_similarity(emb, a);
        if (sim > best) best = sim;
    }
    return best > -1.0f ? std::optional<float>(best) : std::nullopt;
}

std::vector<float> SelfVoiceMatcher::l2_normalize(const std::vector<float>& vec) {
    double sum_sq = 0.0;
    for (float v : vec) sum_sq += static_cast<double>(v) * v;
    const double norm = std::sqrt(sum_sq);
    std::vector<float> out(vec.size(), 0.0f);
    if (norm <= 1e-8) {
        return vec;
    }
    for (size_t i = 0; i < vec.size(); ++i) {
        out[i] = static_cast<float>(vec[i] / norm);
    }
    return out;
}

std::vector<float> SelfVoiceMatcher::average_normalized(const std::vector<float>& a, const std::vector<float>& b) {
    const size_t len = std::min(a.size(), b.size());
    std::vector<float> out(len, 0.0f);
    for (size_t i = 0; i < len; ++i) {
        out[i] = a[i] + b[i];
    }
    return l2_normalize(out);
}

// ---- SpeakerClusterer ----

SpeakerClusterer::SpeakerClusterer(
    int max_speakers,
    float min_create_clean_sec,
    float match_threshold,
    float short_match_threshold
)
    : max_speakers_(max_speakers),
      min_create_clean_sec_(min_create_clean_sec),
      match_threshold_(match_threshold),
      short_match_threshold_(short_match_threshold) {}

ClusterMatchProbe SpeakerClusterer::classify_embedding(const std::vector<float>& embedding) const {
    if (embedding.empty()) return {"", -1.0f, 0.0f, 0};
    const std::vector<float> norm_emb = SelfVoiceMatcher::l2_normalize(embedding);
    std::string best_id;
    float best_sim = -1.0f;
    float second_best_sim = -1.0f;
    int matchable_count = 0;
    for (const auto& id : cluster_order_) {
        const auto it = clusters_.find(id);
        if (it == clusters_.end()) continue;
        const auto& c = it->second;
        if (c.centroid.empty() || c.centroid.size() != norm_emb.size()) continue;
        ++matchable_count;
        const float sim = SelfVoiceMatcher::cosine_similarity(norm_emb, c.centroid);
        if (sim > best_sim) {
            second_best_sim = best_sim;
            best_sim = sim;
            best_id = c.id;
        } else if (sim > second_best_sim) {
            second_best_sim = sim;
        }
    }
    const float margin = second_best_sim > -1.0f ? (best_sim - second_best_sim) : 0.0f;
    return {best_id, best_sim, margin, matchable_count};
}

SpeakerClusterOutcome SpeakerClusterer::assign_other_speaker(
    int64_t subtitle_id,
    const std::vector<float>& embedding,
    float clean_duration_sec,
    float overlap_ratio,
    bool low_quality,
    bool allow_centroid_update
) {
    if (embedding.empty()) {
        return {last_speaker_id_, {}, -2.0f, -2.0f};
    }
    const std::vector<float> norm_emb = SelfVoiceMatcher::l2_normalize(embedding);
    if (!std::isfinite(norm_emb[0]) || SelfVoiceMatcher::cosine_similarity(norm_emb, norm_emb) < 0.99f) {
        return {"", {}, -2.0f, -2.0f};
    }

    SpeakerClusterNode* best_cluster = nullptr;
    float best_sim = -1.0f;
    float second_best_sim = -1.0f;
    int matchable_count = 0;
    for (const auto& id : cluster_order_) {
        auto it = clusters_.find(id);
        if (it == clusters_.end()) continue;
        auto& c = it->second;
        if (c.centroid.empty() || c.centroid.size() != norm_emb.size()) continue;
        ++matchable_count;
        const float sim = SelfVoiceMatcher::cosine_similarity(norm_emb, c.centroid);
        if (sim > best_sim) {
            second_best_sim = best_sim;
            best_sim = sim;
            best_cluster = &c;
        } else if (sim > second_best_sim) {
            second_best_sim = sim;
        }
    }
    const float margin = second_best_sim > -1.0f ? (best_sim - second_best_sim) : 1.0f;

    if (low_quality || clean_duration_sec < min_create_clean_sec_ || overlap_ratio >= 0.35f) {
        if (best_cluster != nullptr && best_sim >= short_match_threshold_) {
            last_speaker_id_ = best_cluster->id;
            return {best_cluster->id, {}, best_sim, second_best_sim};
        }
        return {last_speaker_id_, {}, best_sim, second_best_sim};
    }

    std::string assigned_id;
    bool created_new = false;
    const bool is_high_purity =
        clean_duration_sec >= kCentroidGateCleanSec && overlap_ratio < kCentroidGateMaxOverlap;

    const bool matched_by_margin =
        best_cluster != nullptr && matchable_count >= 2 && best_sim >= 0.48f && margin >= 0.15f;

    if (best_cluster != nullptr && (best_sim >= match_threshold_ || matched_by_margin)) {
        assigned_id = best_cluster->id;
        const bool can_update_centroid =
            allow_centroid_update &&
            is_high_purity &&
            best_sim >= kCentroidGateMinSim &&
            (matchable_count < 2 || margin >= kCentroidGateMinMargin);
        if (can_update_centroid) {
            update_centroid(*best_cluster, norm_emb);
        }
    } else if (matchable_count < max_speakers_) {
        SpeakerClusterNode& created = create_new_cluster(norm_emb);
        assigned_id = created.id;
        created_new = true;
    } else {
        last_speaker_id_.clear();
        return {"", {}, -2.0f, -2.0f};
    }

    last_speaker_id_ = assigned_id;

    std::vector<SpeakerRevision> revisions;
    if (allow_centroid_update && is_high_purity) {
        history_pool_.push_back({subtitle_id, assigned_id, norm_emb});
        while (history_pool_.size() > kMaxHistorySamples) {
            history_pool_.erase(history_pool_.begin());
        }
        ++high_quality_since_ahc_;
    }

    if (created_new || high_quality_since_ahc_ >= kAhcTriggerInterval) {
        high_quality_since_ahc_ = 0;
        revisions = run_background_ahc_merge();
        for (const auto& rev : revisions) {
            if (assigned_id == rev.from_id) assigned_id = rev.into_id;
            if (last_speaker_id_ == rev.from_id) last_speaker_id_ = rev.into_id;
        }
    }

    return {assigned_id, std::move(revisions), best_sim, second_best_sim};
}

std::vector<SpeakerRevision> SpeakerClusterer::run_background_ahc_merge() {
    std::vector<SpeakerRevision> merges;
    if (clusters_.size() < 2) return merges;

    bool merged_any = true;
    while (merged_any && clusters_.size() >= 2) {
        merged_any = false;
        std::vector<std::string> ids;
        for (const auto& id : cluster_order_) {
            const auto it = clusters_.find(id);
            if (it != clusters_.end() && !it->second.centroid.empty()) {
                ids.push_back(id);
            }
        }
        std::string best_a;
        std::string best_b;
        float best_avg_sim = -1.0f;
        for (size_t i = 0; i < ids.size(); ++i) {
            for (size_t j = i + 1; j < ids.size(); ++j) {
                const float avg = compute_average_linkage_sim(ids[i], ids[j]);
                if (avg > best_avg_sim) {
                    best_avg_sim = avg;
                    best_a = ids[i];
                    best_b = ids[j];
                }
            }
        }
        if (best_avg_sim >= kAhcMergeThreshold && !best_a.empty() && !best_b.empty()) {
            const auto it_a = clusters_.find(best_a);
            const auto it_b = clusters_.find(best_b);
            if (it_a == clusters_.end() || it_b == clusters_.end()) break;
            std::string into_id = best_a;
            std::string from_id = best_b;
            if (it_b->second.user_locked && !it_a->second.user_locked) {
                into_id = best_b;
                from_id = best_a;
            } else if (it_a->second.user_locked == it_b->second.user_locked &&
                       it_b->second.sample_count > it_a->second.sample_count) {
                into_id = best_b;
                from_id = best_a;
            }
            if (merge_speakers(from_id, into_id)) {
                merges.push_back({from_id, into_id});
                merged_any = true;
            }
        }
    }
    return merges;
}

float SpeakerClusterer::compute_average_linkage_sim(const std::string& id_a, const std::string& id_b) const {
    std::vector<const std::vector<float>*> vecs_a;
    std::vector<const std::vector<float>*> vecs_b;
    for (const auto& e : history_pool_) {
        if (e.cluster_id == id_a) vecs_a.push_back(&e.embedding);
        else if (e.cluster_id == id_b) vecs_b.push_back(&e.embedding);
    }
    const auto it_a = clusters_.find(id_a);
    const auto it_b = clusters_.find(id_b);
    if (vecs_a.empty() && it_a != clusters_.end() && !it_a->second.centroid.empty()) {
        vecs_a.push_back(&it_a->second.centroid);
    }
    if (vecs_b.empty() && it_b != clusters_.end() && !it_b->second.centroid.empty()) {
        vecs_b.push_back(&it_b->second.centroid);
    }
    if (vecs_a.empty() || vecs_b.empty()) return -1.0f;

    double sum = 0.0;
    int count = 0;
    for (const auto* va : vecs_a) {
        for (const auto* vb : vecs_b) {
            sum += SelfVoiceMatcher::cosine_similarity(*va, *vb);
            ++count;
        }
    }
    return count > 0 ? static_cast<float>(sum / count) : -1.0f;
}

bool SpeakerClusterer::rename_speaker(const std::string& speaker_id, const std::string& new_name) {
    auto it = clusters_.find(speaker_id);
    if (it == clusters_.end()) return false;
    const std::string trimmed = utf8::trim(new_name);
    it->second.custom_name = trimmed;
    it->second.user_locked = !trimmed.empty();
    return true;
}

bool SpeakerClusterer::merge_speakers(const std::string& from_id, const std::string& into_id) {
    if (from_id == into_id) return false;
    auto it_src = clusters_.find(from_id);
    auto it_dst = clusters_.find(into_id);
    if (it_src == clusters_.end() || it_dst == clusters_.end()) return false;

    auto& src = it_src->second;
    auto& dst = it_dst->second;
    if (dst.centroid.empty() && !src.centroid.empty()) {
        dst.centroid = src.centroid;
        dst.sample_count = src.sample_count;
    } else if (src.centroid.size() == dst.centroid.size() && !src.centroid.empty()) {
        const float total_w = static_cast<float>(std::max(1, src.sample_count + dst.sample_count));
        std::vector<float> merged(dst.centroid.size(), 0.0f);
        for (size_t i = 0; i < dst.centroid.size(); ++i) {
            merged[i] = (dst.centroid[i] * dst.sample_count + src.centroid[i] * src.sample_count) / total_w;
        }
        dst.centroid = SelfVoiceMatcher::l2_normalize(merged);
        dst.sample_count += src.sample_count;
    }
    for (auto& e : history_pool_) {
        if (e.cluster_id == from_id) e.cluster_id = into_id;
    }
    clusters_.erase(from_id);
    cluster_order_.erase(std::remove(cluster_order_.begin(), cluster_order_.end(), from_id), cluster_order_.end());
    if (last_speaker_id_ == from_id) last_speaker_id_ = into_id;
    return true;
}

std::vector<SpeakerProfile> SpeakerClusterer::profile_list() const {
    std::vector<SpeakerProfile> out;
    out.reserve(cluster_order_.size());
    for (const auto& id : cluster_order_) {
        const auto it = clusters_.find(id);
        if (it == clusters_.end()) continue;
        const auto& c = it->second;
        out.push_back({c.id, c.default_label, c.custom_name, c.color_index, c.sample_count});
    }
    return out;
}

std::string SpeakerClusterer::display_name_for(const std::string& speaker_id) const {
    if (speaker_id.empty()) return "";
    const auto it = clusters_.find(speaker_id);
    if (it == clusters_.end()) return "";
    return !it->second.custom_name.empty() ? it->second.custom_name : it->second.default_label;
}

SpeakerClusterSnapshot SpeakerClusterer::snapshot() const {
    SpeakerClusterSnapshot snap;
    for (const auto& id : cluster_order_) {
        const auto it = clusters_.find(id);
        if (it != clusters_.end()) snap.clusters.push_back(it->second);
    }
    snap.last_speaker_id = last_speaker_id_;
    snap.next_slot_index = next_slot_index_;
    return snap;
}

void SpeakerClusterer::restore(const SpeakerClusterSnapshot& snap) {
    reset();
    for (const auto& st : snap.clusters) {
        cluster_order_.push_back(st.id);
        clusters_[st.id] = st;
    }
    last_speaker_id_ = snap.last_speaker_id;
    next_slot_index_ = snap.next_slot_index;
}

void SpeakerClusterer::restore_profiles(const std::vector<SpeakerProfile>& profiles) {
    reset();
    for (const auto& p : profiles) {
        SpeakerClusterNode node;
        node.id = p.id;
        node.default_label = p.default_label;
        node.custom_name = p.custom_name;
        node.color_index = p.color_index;
        node.sample_count = p.sample_count;
        node.user_locked = !utf8::trim(p.custom_name).empty();
        cluster_order_.push_back(p.id);
        clusters_[p.id] = std::move(node);
    }
    next_slot_index_ = static_cast<int>(profiles.size());
}

void SpeakerClusterer::reset() {
    cluster_order_.clear();
    clusters_.clear();
    history_pool_.clear();
    high_quality_since_ahc_ = 0;
    last_speaker_id_.clear();
    next_slot_index_ = 0;
}

SpeakerClusterNode& SpeakerClusterer::create_new_cluster(const std::vector<float>& norm_emb) {
    std::string letter;
    int index = 0;
    do {
        index = next_slot_index_++;
        int value = index + 1;
        letter.clear();
        while (value > 0) {
            --value;
            letter.insert(letter.begin(), static_cast<char>('A' + (value % 26)));
            value /= 26;
        }
    } while (clusters_.count(letter) > 0);

    SpeakerClusterNode node;
    node.id = letter;
    node.default_label = "说话人 " + letter;
    node.color_index = index % 6;
    node.centroid = norm_emb;
    node.sample_count = 1;
    node.user_locked = false;
    cluster_order_.push_back(letter);
    clusters_[letter] = std::move(node);
    return clusters_[letter];
}

void SpeakerClusterer::update_centroid(SpeakerClusterNode& cluster, const std::vector<float>& norm_emb) {
    if (cluster.centroid.size() != norm_emb.size()) return;
    const float w_old = static_cast<float>(std::max(2, std::min(10, cluster.sample_count + 1)));
    std::vector<float> updated(norm_emb.size(), 0.0f);
    for (size_t i = 0; i < norm_emb.size(); ++i) {
        updated[i] = (cluster.centroid[i] * w_old + norm_emb[i]) / (w_old + 1.0f);
    }
    cluster.centroid = SelfVoiceMatcher::l2_normalize(updated);
    cluster.sample_count += 1;
}

// ---- SpeakerSwitchAnalyzer ----

bool SpeakerSwitchAnalyzer::should_split_sentence_card(
    bool multi_speaker_enabled,
    const SpeakerClusterer& clusterer,
    const std::string& current_speaker_id,
    const SpeakerAnalysis& analysis
) {
    if (!multi_speaker_enabled || current_speaker_id.empty() || analysis.embedding.empty() ||
        analysis.low_quality || analysis.clean_sec < 0.65f) {
        return false;
    }
    const ClusterMatchProbe probe = clusterer.classify_embedding(analysis.embedding);
    if (probe.cluster_count == 0) return false;
    if (probe.cluster_count >= 2) {
        if (!probe.speaker_id.empty() && probe.speaker_id != current_speaker_id) {
            if (analysis.clean_sec >= 1.20f && probe.best_sim >= 0.45f && probe.margin >= 0.08f) return true;
            if (analysis.clean_sec >= 0.85f && probe.best_sim >= 0.45f && probe.margin >= 0.10f) return true;
            if (analysis.clean_sec >= 0.65f && probe.best_sim >= 0.50f && probe.margin >= 0.18f) return true;
        } else if (analysis.clean_sec >= 1.40f && probe.best_sim < 0.42f) {
            return true;
        }
    } else if (probe.cluster_count == 1) {
        if ((analysis.clean_sec >= 1.40f && probe.best_sim < 0.46f) ||
            (analysis.clean_sec >= 0.85f && probe.best_sim < 0.32f)) {
            return true;
        }
    }
    return false;
}

size_t SpeakerSwitchAnalyzer::find_energy_valley(
    const float* pcm,
    size_t n_samples,
    size_t center_sample,
    size_t min_sample,
    size_t max_sample
) {
    if (!pcm || n_samples == 0) return 0;
    const size_t clamped_min = std::min(min_sample, n_samples);
    const size_t clamped_max = std::min(std::max(clamped_min, max_sample), n_samples);
    constexpr size_t kHalfSearch = 4800;  // ±300ms
    const size_t lo = (center_sample > kHalfSearch) ? std::max(clamped_min, center_sample - kHalfSearch) : clamped_min;
    const size_t hi = std::min(clamped_max, center_sample + kHalfSearch);
    if (hi <= lo) {
        return std::max(clamped_min, std::min(clamped_max, center_sample));
    }
    constexpr size_t kHalfWin = 800;  // 100ms window
    constexpr size_t kStep = 320;     // 20ms step
    size_t best_pos = std::max(lo, std::min(hi, center_sample));
    double best_energy = std::numeric_limits<double>::infinity();
    for (size_t p = lo; p <= hi; p += kStep) {
        const size_t s0 = p > kHalfWin ? (p - kHalfWin) : 0;
        const size_t s1 = std::min(n_samples, p + kHalfWin);
        double e = 0.0;
        for (size_t i = s0; i < s1; ++i) {
            const double v = pcm[i];
            e += v * v;
        }
        const double mean_e = (s1 > s0) ? (e / static_cast<double>(s1 - s0)) : 0.0;
        if (mean_e < best_energy) {
            best_energy = mean_e;
            best_pos = p;
        }
    }
    return best_pos;
}

size_t SpeakerSwitchAnalyzer::probe_mid_stream_speaker_switch(
    bool multi_speaker_enabled,
    const SpeakerClusterer& clusterer,
    const float* pcm,
    size_t n_samples,
    const SpeakerExtractorFn& extractor
) {
    constexpr size_t kMinProbeSamples = 64000;  // 4.0s
    if (!multi_speaker_enabled || !extractor || !pcm || n_samples < kMinProbeSamples) {
        return 0;
    }
    constexpr size_t kWinLen = 24000;          // 1.5s
    constexpr size_t kMinLeftSamples = 24000;  // 1.5s
    constexpr size_t kMinRightSamples = 19200; // 1.2s
    constexpr float kMinCleanSec = 0.50f;
    constexpr float kClusterMinSim = 0.54f;
    constexpr float kClusterMinMargin = 0.09f;

    const SpeakerExtractOut head_out = extractor(pcm, kWinLen);
    const SpeakerExtractOut tail_out = extractor(pcm + (n_samples - kWinLen), kWinLen);
    if (!head_out.ok || !tail_out.ok || head_out.embedding.empty() || tail_out.embedding.empty() ||
        head_out.clean_duration_sec < kMinCleanSec || tail_out.clean_duration_sec < kMinCleanSec) {
        return 0;
    }

    const std::vector<float> head_emb = SelfVoiceMatcher::l2_normalize(head_out.embedding);
    const std::vector<float> tail_emb = SelfVoiceMatcher::l2_normalize(tail_out.embedding);

    auto resolve_known = [&](const std::vector<float>& emb) -> std::string {
        const ClusterMatchProbe p = clusterer.classify_embedding(emb);
        if (p.cluster_count >= 2 && !p.speaker_id.empty() &&
            p.best_sim >= kClusterMinSim && p.margin >= kClusterMinMargin) {
            return p.speaker_id;
        }
        return "";
    };

    const std::string head_spk = resolve_known(head_emb);
    const std::string tail_spk = resolve_known(tail_emb);
    if (!head_spk.empty() && head_spk == tail_spk) return 0;

    const float ht_cos = SelfVoiceMatcher::cosine_similarity(head_emb, tail_emb);
    const bool has_multi = clusterer.speaker_count() >= 2;
    const bool flipped = !head_spk.empty() && !tail_spk.empty() && head_spk != tail_spk;
    const float blind_thr = has_multi ? 0.36f : 0.38f;
    if (!flipped && ht_cos >= blind_thr) return 0;

    size_t lo = kMinLeftSamples;
    size_t hi = n_samples - kMinRightSamples;
    for (int step = 0; step < 4 && hi > lo && (hi - lo) > 4800; ++step) {
        const size_t mid = (lo + hi) / 2;
        const size_t w0 = (mid > kWinLen / 2) ? std::min(n_samples - kWinLen, mid - kWinLen / 2) : 0;
        const SpeakerExtractOut mid_out = extractor(pcm + w0, kWinLen);
        if (!mid_out.ok || mid_out.embedding.empty()) break;
        const std::vector<float> mid_emb = SelfVoiceMatcher::l2_normalize(mid_out.embedding);
        const float sim_l = SelfVoiceMatcher::cosine_similarity(mid_emb, head_emb);
        const float sim_r = SelfVoiceMatcher::cosine_similarity(mid_emb, tail_emb);
        if (sim_l >= sim_r) lo = mid;
        else hi = mid;
    }

    const size_t est = (lo + hi) / 2;
    const size_t cut_pos = find_energy_valley(pcm, n_samples, est, kMinLeftSamples, n_samples - kMinRightSamples);
    if (cut_pos < kMinLeftSamples || n_samples - cut_pos < kMinRightSamples) return 0;

    const SpeakerExtractOut left_out = extractor(pcm, cut_pos);
    const SpeakerExtractOut right_out = extractor(pcm + cut_pos, n_samples - cut_pos);
    if (!left_out.ok || !right_out.ok || left_out.embedding.empty() || right_out.embedding.empty() ||
        left_out.clean_duration_sec < 0.90f || right_out.clean_duration_sec < 0.65f) {
        return 0;
    }

    const std::vector<float> left_emb = SelfVoiceMatcher::l2_normalize(left_out.embedding);
    const std::vector<float> right_emb = SelfVoiceMatcher::l2_normalize(right_out.embedding);
    const std::string left_spk = resolve_known(left_emb);
    const std::string right_spk = resolve_known(right_emb);
    if (!left_spk.empty() && left_spk == right_spk) return 0;

    const float lr_cos = SelfVoiceMatcher::cosine_similarity(left_emb, right_emb);
    const bool verify_flip = !left_spk.empty() && !right_spk.empty() && left_spk != right_spk;
    const float verify_thr = has_multi ? 0.40f : 0.42f;
    if (!verify_flip && lr_cos >= verify_thr) return 0;

    return cut_pos;
}

std::vector<SpeakerSegmentSlice> SpeakerSwitchAnalyzer::split_by_speaker_change(
    bool multi_speaker_enabled,
    const SpeakerClusterer& clusterer,
    const SpeakerSegmentSlice& seg,
    const SpeakerExtractorFn& extractor
) {
    constexpr size_t kMinSplitSamples = 48000;  // 3.0s
    if (!multi_speaker_enabled || !extractor || seg.samples.size() < kMinSplitSamples) {
        return {seg};
    }

    const float* pcm = seg.samples.data();
    const size_t total_len = seg.samples.size();
    constexpr size_t kWinLen = 24000;        // 1.5s
    constexpr size_t kHopLen = 21600;        // 1.35s
    constexpr float kMinCleanWindowSec = 0.45f;
    const bool has_multi = clusterer.speaker_count() >= 2;
    const float change_thr = has_multi ? 0.38f : 0.40f;
    const float verify_thr = has_multi ? 0.42f : 0.44f;
    constexpr size_t kMinTurnSamples = 19200; // 1.2s
    constexpr float kClusterMinSim = 0.54f;
    constexpr float kClusterMinMargin = 0.09f;

    std::vector<size_t> starts;
    for (size_t s = 0; s + kWinLen <= total_len; s += kHopLen) {
        starts.push_back(s);
    }
    if (starts.empty()) return {seg};
    const size_t last_start = total_len - kWinLen;
    if (last_start >= starts.back() + 5600) {
        starts.push_back(last_start);
    }
    if (starts.size() < 2) return {seg};

    std::vector<std::vector<float>> embs;
    std::vector<size_t> centers;
    for (size_t s : starts) {
        const SpeakerExtractOut out = extractor(pcm + s, kWinLen);
        if (out.ok && !out.embedding.empty() && out.clean_duration_sec >= kMinCleanWindowSec) {
            embs.push_back(SelfVoiceMatcher::l2_normalize(out.embedding));
            centers.push_back(s + kWinLen / 2);
        }
    }
    if (embs.size() < 2) return {seg};

    auto resolve_known = [&](const std::vector<float>& emb) -> std::string {
        const ClusterMatchProbe p = clusterer.classify_embedding(emb);
        if (p.cluster_count >= 2 && !p.speaker_id.empty() &&
            p.best_sim >= kClusterMinSim && p.margin >= kClusterMinMargin) {
            return p.speaker_id;
        }
        return "";
    };

    std::vector<size_t> cut_samples;
    std::vector<float> cur_centroid = embs[0];
    int cur_count = 1;
    std::string cur_known_spk = resolve_known(cur_centroid);
    size_t turn_start_sample = 0;
    size_t idx = 1;

    while (idx < embs.size()) {
        const float sim = SelfVoiceMatcher::cosine_similarity(embs[idx], cur_centroid);
        const std::string win_known_spk = resolve_known(embs[idx]);
        const bool same_known = !cur_known_spk.empty() && cur_known_spk == win_known_spk;
        const bool flipped = !cur_known_spk.empty() && !win_known_spk.empty() && cur_known_spk != win_known_spk;
        if (!same_known && (sim < change_thr || flipped)) {
            const std::vector<float>& ref_left = cur_centroid;
            std::vector<float> ref_right = embs[idx];
            if (idx + 1 < embs.size() &&
                SelfVoiceMatcher::cosine_similarity(embs[idx + 1], embs[idx]) >= 0.48f) {
                ref_right = SelfVoiceMatcher::average_normalized(embs[idx], embs[idx + 1]);
            }

            const size_t c_prev = centers[idx - 1];
            size_t lo = std::max(turn_start_sample + kMinTurnSamples, c_prev > 9600 ? (c_prev - 9600) : 0);
            size_t hi = std::min(total_len - kMinTurnSamples, centers[idx] + 4000);
            if (hi > lo) {
                for (int step = 0; step < 3; ++step) {
                    const size_t mid = (lo + hi) / 2;
                    const size_t w0 = (mid > kWinLen / 2) ? std::min(total_len - kWinLen, mid - kWinLen / 2) : 0;
                    const SpeakerExtractOut mid_out = extractor(pcm + w0, kWinLen);
                    if (!mid_out.ok || mid_out.embedding.empty()) break;
                    const std::vector<float> mid_emb = SelfVoiceMatcher::l2_normalize(mid_out.embedding);
                    const float sim_l = SelfVoiceMatcher::cosine_similarity(mid_emb, ref_left);
                    const float sim_r = SelfVoiceMatcher::cosine_similarity(mid_emb, ref_right);
                    if (sim_l >= sim_r) lo = mid;
                    else hi = mid;
                }
                const size_t est = (lo + hi) / 2;
                const size_t cut_pos = find_energy_valley(
                    pcm, total_len, est, turn_start_sample + kMinTurnSamples, total_len - kMinTurnSamples
                );
                if (cut_pos >= turn_start_sample + kMinTurnSamples && total_len - cut_pos >= kMinTurnSamples) {
                    const size_t right_end = std::min(total_len, cut_pos + 48000);
                    const SpeakerExtractOut left_out = extractor(pcm + turn_start_sample, cut_pos - turn_start_sample);
                    const SpeakerExtractOut right_out = extractor(pcm + cut_pos, right_end - cut_pos);
                    if (left_out.ok && right_out.ok && !left_out.embedding.empty() && !right_out.embedding.empty() &&
                        left_out.clean_duration_sec >= 0.70f && right_out.clean_duration_sec >= 0.50f) {
                        const std::vector<float> left_emb = SelfVoiceMatcher::l2_normalize(left_out.embedding);
                        const std::vector<float> right_emb = SelfVoiceMatcher::l2_normalize(right_out.embedding);
                        const float lr_cos = SelfVoiceMatcher::cosine_similarity(left_emb, right_emb);
                        const std::string left_spk = resolve_known(left_emb);
                        const std::string right_spk = resolve_known(right_emb);
                        const bool verified_same = !left_spk.empty() && left_spk == right_spk;
                        const bool verified_flip = !left_spk.empty() && !right_spk.empty() && left_spk != right_spk;
                        if (!verified_same && (lr_cos < verify_thr || verified_flip)) {
                            cut_samples.push_back(cut_pos);
                            turn_start_sample = cut_pos;
                            cur_centroid = right_emb;
                            cur_count = 1;
                            cur_known_spk = right_spk;
                            while (idx < centers.size() && centers[idx] < cut_pos + 8000) {
                                ++idx;
                            }
                            continue;
                        }
                    }
                }
            }
        }
        if (sim >= 0.55f && !flipped) {
            std::vector<float> next(cur_centroid.size(), 0.0f);
            for (size_t k = 0; k < cur_centroid.size(); ++k) {
                next[k] = cur_centroid[k] * static_cast<float>(cur_count) + embs[idx][k];
            }
            cur_centroid = SelfVoiceMatcher::l2_normalize(next);
            ++cur_count;
            if (cur_known_spk.empty()) cur_known_spk = resolve_known(cur_centroid);
        }
        ++idx;
    }

    if (cut_samples.empty()) return {seg};

    std::vector<size_t> bounds;
    bounds.push_back(0);
    for (size_t c : cut_samples) bounds.push_back(c);
    bounds.push_back(total_len);

    std::vector<SpeakerSegmentSlice> out_segs;
    int64_t cursor_ms = seg.start_ms;
    for (size_t i = 0; i + 1 < bounds.size(); ++i) {
        const size_t s = bounds[i];
        const size_t e = bounds[i + 1];
        const int64_t dur_ms = static_cast<int64_t>(std::llround((static_cast<double>(e - s) / kSampleRate) * 1000.0));
        const bool is_last = (i + 2 == bounds.size());
        const int64_t end_ms = is_last ? seg.end_ms : std::min(seg.end_ms, cursor_ms + dur_ms);
        SpeakerSegmentSlice part;
        part.segment_id = (i == 0) ? seg.segment_id : (seg.segment_id * 100 + static_cast<int>(i));
        part.start_ms = cursor_ms;
        part.end_ms = end_ms;
        part.samples.assign(pcm + s, pcm + e);
        part.cause = is_last ? seg.cause : "speakerSwitch";
        part.pause_tail = is_last ? seg.pause_tail : false;
        out_segs.push_back(std::move(part));
        cursor_ms = end_ms;
    }
    return out_segs;
}

std::vector<std::vector<float>> SpeakerSwitchAnalyzer::extract_bilingual_anchors(
    const float* pcm,
    size_t n_samples,
    const SpeakerExtractorFn& extractor
) {
    if (!extractor || !pcm || n_samples < static_cast<size_t>(kSampleRate)) {
        return {};
    }
    if (n_samples < static_cast<size_t>(kSampleRate * 4)) {
        const SpeakerExtractOut single = extractor(pcm, n_samples);
        if (single.ok && !single.embedding.empty()) return {single.embedding};
        return {};
    }
    const size_t mid = n_samples / 2;
    const SpeakerExtractOut first = extractor(pcm, mid);
    const SpeakerExtractOut second = extractor(pcm + mid, n_samples - mid);
    std::vector<std::vector<float>> anchors;
    if (first.ok && !first.embedding.empty()) anchors.push_back(first.embedding);
    if (second.ok && !second.embedding.empty()) anchors.push_back(second.embedding);
    return anchors;
}

}  // namespace offline_ai
