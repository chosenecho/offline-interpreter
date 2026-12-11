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
constexpr int kSampleRate = 16000;

std::string resolve_known_speaker(const SpeakerClusterer& clusterer, const std::vector<float>& emb) {
    const ClusterMatchProbe p = clusterer.classify_embedding(emb);
    return (p.cluster_count >= 2 && !p.speaker_id.empty() && p.best_sim >= 0.54f && p.margin >= 0.09f)
               ? p.speaker_id : "";
}

size_t refine_switch_boundary(const float* pcm, size_t n_samples, size_t lo, size_t hi,
                              const std::vector<float>& ref_l, const std::vector<float>& ref_r,
                              const SpeakerExtractorFn& extractor) {
    constexpr size_t kWin = 16000;
    for (int step = 0; step < 5 && hi > lo && (hi - lo) > 2400; ++step) {
        const size_t mid = (lo + hi) / 2;
        const size_t w0 = (mid > kWin / 2) ? std::min(n_samples - kWin, mid - kWin / 2) : 0;
        const SpeakerExtractOut out = extractor(pcm + w0, kWin);
        if (!out.ok || out.embedding.empty()) break;
        const auto emb = SelfVoiceMatcher::l2_normalize(out.embedding);
        if (SelfVoiceMatcher::cosine_similarity(emb, ref_l) >= SelfVoiceMatcher::cosine_similarity(emb, ref_r))
            lo = mid;
        else hi = mid;
    }
    return (lo + hi) / 2;
}

}  // namespace

float SelfVoiceMatcher::cosine_similarity(const std::vector<float>& a, const std::vector<float>& b) {
    if (a.size() != b.size() || a.empty()) return 0.0f;
    double dot = 0.0, na = 0.0, nb = 0.0;
    for (size_t i = 0; i < a.size(); ++i) { dot += double(a[i]) * b[i]; na += double(a[i]) * a[i]; nb += double(b[i]) * b[i]; }
    const double d = std::sqrt(na) * std::sqrt(nb);
    return d <= 1e-8 ? 0.0f : static_cast<float>(dot / d);
}

std::optional<float> SelfVoiceMatcher::max_anchor_similarity(
    const std::vector<float>& emb, const std::vector<std::vector<float>>& anchors) {
    if (emb.empty() || anchors.empty()) return std::nullopt;
    float best = -2.0f;
    for (const auto& a : anchors) best = std::max(best, cosine_similarity(emb, a));
    return best > -1.0f ? std::optional<float>(best) : std::nullopt;
}

std::vector<float> SelfVoiceMatcher::l2_normalize(const std::vector<float>& vec) {
    double s = 0.0;
    for (float v : vec) s += double(v) * v;
    const double n = std::sqrt(s);
    if (n <= 1e-8) return vec;
    std::vector<float> out(vec.size());
    for (size_t i = 0; i < vec.size(); ++i) out[i] = static_cast<float>(vec[i] / n);
    return out;
}

std::vector<float> SelfVoiceMatcher::average_normalized(const std::vector<float>& a, const std::vector<float>& b) {
    const size_t len = std::min(a.size(), b.size());
    std::vector<float> out(len);
    for (size_t i = 0; i < len; ++i) out[i] = a[i] + b[i];
    return l2_normalize(out);
}

SpeakerClusterer::SpeakerClusterer(int max_speakers, float min_create_clean_sec,
                                   float match_threshold, float short_match_threshold)
    : max_speakers_(max_speakers), min_create_clean_sec_(min_create_clean_sec),
      match_threshold_(match_threshold), short_match_threshold_(short_match_threshold) {}

ClusterMatchProbe SpeakerClusterer::classify_embedding(const std::vector<float>& embedding) const {
    if (embedding.empty()) return {"", -1.0f, 0.0f, 0};
    const auto norm = SelfVoiceMatcher::l2_normalize(embedding);
    std::string best_id;
    float best = -1.0f, second = -1.0f;
    int matchable = 0;
    for (const auto& id : cluster_order_) {
        auto it = clusters_.find(id);
        if (it == clusters_.end() || it->second.centroid.size() != norm.size()) continue;
        ++matchable;
        const float sim = SelfVoiceMatcher::cosine_similarity(norm, it->second.centroid);
        if (sim > best) { second = best; best = sim; best_id = it->second.id; }
        else if (sim > second) second = sim;
    }
    return {best_id, best, second > -1.0f ? (best - second) : 0.0f, matchable};
}

SpeakerClusterOutcome SpeakerClusterer::assign_other_speaker(
    int64_t subtitle_id, const std::vector<float>& embedding, float clean_duration_sec,
    float overlap_ratio, bool low_quality, bool allow_centroid_update) {
    if (embedding.empty()) return {last_speaker_id_, {}, -2.0f, -2.0f};
    const auto norm = SelfVoiceMatcher::l2_normalize(embedding);
    if (!std::isfinite(norm[0]) || SelfVoiceMatcher::cosine_similarity(norm, norm) < 0.99f)
        return {"", {}, -2.0f, -2.0f};

    SpeakerClusterNode* best_c = nullptr;
    float best = -1.0f, second = -1.0f;
    int matchable = 0;
    for (const auto& id : cluster_order_) {
        auto it = clusters_.find(id);
        if (it == clusters_.end() || it->second.centroid.size() != norm.size()) continue;
        ++matchable;
        const float sim = SelfVoiceMatcher::cosine_similarity(norm, it->second.centroid);
        if (sim > best) { second = best; best = sim; best_c = &it->second; }
        else if (sim > second) second = sim;
    }
    const float margin = second > -1.0f ? (best - second) : 1.0f;

    if (low_quality || clean_duration_sec < min_create_clean_sec_ || overlap_ratio >= 0.35f) {
        if (best_c && best >= short_match_threshold_) {
            last_speaker_id_ = best_c->id;
            return {best_c->id, {}, best, second};
        }
        return {last_speaker_id_, {}, best, second};
    }

    std::string assigned;
    bool created = false;
    const bool high_purity = (clean_duration_sec >= 1.60f && overlap_ratio < 0.20f);
    const bool margin_match = (best_c && matchable >= 2 && best >= 0.48f && margin >= 0.15f);
    if (best_c && (best >= match_threshold_ || margin_match)) {
        assigned = best_c->id;
        if (allow_centroid_update && high_purity && best >= 0.66f && (matchable < 2 || margin >= 0.10f))
            update_centroid(*best_c, norm);
    } else if (matchable < max_speakers_) {
        assigned = create_new_cluster(norm).id;
        created = true;
    } else {
        last_speaker_id_.clear();
        return {"", {}, -2.0f, -2.0f};
    }

    last_speaker_id_ = assigned;
    std::vector<SpeakerRevision> revs;
    if (allow_centroid_update && high_purity) {
        history_pool_.push_back({subtitle_id, assigned, norm});
        while (history_pool_.size() > kMaxHistorySamples) history_pool_.erase(history_pool_.begin());
        ++high_quality_since_ahc_;
    }
    if (created || high_quality_since_ahc_ >= kAhcTriggerInterval) {
        high_quality_since_ahc_ = 0;
        revs = run_background_ahc_merge();
        for (const auto& r : revs) {
            if (assigned == r.from_id) assigned = r.into_id;
            if (last_speaker_id_ == r.from_id) last_speaker_id_ = r.into_id;
        }
    }
    return {assigned, std::move(revs), best, second};
}

std::vector<SpeakerRevision> SpeakerClusterer::run_background_ahc_merge() {
    std::vector<SpeakerRevision> merges;
    while (clusters_.size() >= 2) {
        std::vector<std::string> ids;
        for (const auto& id : cluster_order_) {
            auto it = clusters_.find(id);
            if (it != clusters_.end() && !it->second.centroid.empty()) ids.push_back(id);
        }
        std::string ba, bb;
        float best_avg = -1.0f;
        for (size_t i = 0; i < ids.size(); ++i)
            for (size_t j = i + 1; j < ids.size(); ++j)
                if (const float avg = compute_average_linkage_sim(ids[i], ids[j]); avg > best_avg) {
                    best_avg = avg; ba = ids[i]; bb = ids[j];
                }
        if (best_avg < kAhcMergeThreshold || ba.empty() || bb.empty()) break;
        const auto ia = clusters_.find(ba), ib = clusters_.find(bb);
        if (ia == clusters_.end() || ib == clusters_.end()) break;
        const bool b_wins = (ib->second.user_locked && !ia->second.user_locked) ||
                            (ia->second.user_locked == ib->second.user_locked && ib->second.sample_count > ia->second.sample_count);
        const std::string into = b_wins ? bb : ba, from = b_wins ? ba : bb;
        if (!merge_speakers(from, into)) break;
        merges.push_back({from, into});
    }
    return merges;
}

float SpeakerClusterer::compute_average_linkage_sim(const std::string& id_a, const std::string& id_b) const {
    std::vector<const std::vector<float>*> va, vb;
    for (const auto& e : history_pool_) {
        if (e.cluster_id == id_a) va.push_back(&e.embedding);
        else if (e.cluster_id == id_b) vb.push_back(&e.embedding);
    }
    auto fb = [&](const std::string& id, std::vector<const std::vector<float>*>& dst) {
        if (dst.empty()) {
            auto it = clusters_.find(id);
            if (it != clusters_.end() && !it->second.centroid.empty()) dst.push_back(&it->second.centroid);
        }
    };
    fb(id_a, va); fb(id_b, vb);
    if (va.empty() || vb.empty()) return -1.0f;
    double sum = 0.0;
    for (const auto* a : va) for (const auto* b : vb) sum += SelfVoiceMatcher::cosine_similarity(*a, *b);
    return static_cast<float>(sum / static_cast<double>(va.size() * vb.size()));
}

bool SpeakerClusterer::rename_speaker(const std::string& id, const std::string& name) {
    auto it = clusters_.find(id);
    if (it == clusters_.end()) return false;
    it->second.custom_name = utf8::trim(name);
    it->second.user_locked = !it->second.custom_name.empty();
    return true;
}

bool SpeakerClusterer::merge_speakers(const std::string& from_id, const std::string& into_id) {
    if (from_id == into_id) return false;
    auto is = clusters_.find(from_id), id = clusters_.find(into_id);
    if (is == clusters_.end() || id == clusters_.end()) return false;
    auto &src = is->second, &dst = id->second;
    if (dst.centroid.empty() && !src.centroid.empty()) {
        dst.centroid = src.centroid; dst.sample_count = src.sample_count;
    } else if (src.centroid.size() == dst.centroid.size() && !src.centroid.empty()) {
        const float tw = static_cast<float>(std::max(1, src.sample_count + dst.sample_count));
        std::vector<float> m(dst.centroid.size());
        for (size_t i = 0; i < m.size(); ++i) m[i] = (dst.centroid[i] * dst.sample_count + src.centroid[i] * src.sample_count) / tw;
        dst.centroid = SelfVoiceMatcher::l2_normalize(m);
        dst.sample_count += src.sample_count;
    }
    for (auto& e : history_pool_) if (e.cluster_id == from_id) e.cluster_id = into_id;
    clusters_.erase(from_id);
    cluster_order_.erase(std::remove(cluster_order_.begin(), cluster_order_.end(), from_id), cluster_order_.end());
    if (last_speaker_id_ == from_id) last_speaker_id_ = into_id;
    return true;
}

std::vector<SpeakerProfile> SpeakerClusterer::profile_list() const {
    std::vector<SpeakerProfile> out;
    out.reserve(cluster_order_.size());
    for (const auto& id : cluster_order_) {
        auto it = clusters_.find(id);
        if (it != clusters_.end()) {
            const auto& c = it->second;
            out.push_back({c.id, c.default_label, c.custom_name, c.color_index, c.sample_count});
        }
    }
    return out;
}

std::string SpeakerClusterer::display_name_for(const std::string& id) const {
    auto it = clusters_.find(id);
    return it == clusters_.end() ? "" : (!it->second.custom_name.empty() ? it->second.custom_name : it->second.default_label);
}

SpeakerClusterSnapshot SpeakerClusterer::snapshot() const {
    SpeakerClusterSnapshot snap{{}, last_speaker_id_, next_slot_index_};
    for (const auto& id : cluster_order_) if (auto it = clusters_.find(id); it != clusters_.end()) snap.clusters.push_back(it->second);
    return snap;
}

void SpeakerClusterer::restore(const SpeakerClusterSnapshot& snap) {
    reset();
    for (const auto& st : snap.clusters) { cluster_order_.push_back(st.id); clusters_[st.id] = st; }
    last_speaker_id_ = snap.last_speaker_id; next_slot_index_ = snap.next_slot_index;
}

void SpeakerClusterer::restore_profiles(const std::vector<SpeakerProfile>& profiles) {
    reset();
    for (const auto& p : profiles) {
        cluster_order_.push_back(p.id);
        clusters_[p.id] = {p.id, p.default_label, p.custom_name, p.color_index, {}, p.sample_count, !utf8::trim(p.custom_name).empty()};
    }
    next_slot_index_ = static_cast<int>(profiles.size());
}

void SpeakerClusterer::reset() {
    cluster_order_.clear(); clusters_.clear(); history_pool_.clear();
    high_quality_since_ahc_ = 0; last_speaker_id_.clear(); next_slot_index_ = 0;
}

SpeakerClusterNode& SpeakerClusterer::create_new_cluster(const std::vector<float>& norm_emb) {
    std::string letter;
    int idx = 0;
    do {
        idx = next_slot_index_++;
        letter.clear();
        for (int v = idx + 1; v > 0; v /= 26) { --v; letter.insert(letter.begin(), static_cast<char>('A' + (v % 26))); }
    } while (clusters_.count(letter));
    cluster_order_.push_back(letter);
    return clusters_[letter] = {letter, "说话人 " + letter, "", idx % 6, norm_emb, 1, false};
}

void SpeakerClusterer::update_centroid(SpeakerClusterNode& c, const std::vector<float>& norm_emb) {
    if (c.centroid.size() != norm_emb.size()) return;
    const float w = static_cast<float>(std::max(2, std::min(10, c.sample_count + 1)));
    std::vector<float> u(norm_emb.size());
    for (size_t i = 0; i < u.size(); ++i) u[i] = (c.centroid[i] * w + norm_emb[i]) / (w + 1.0f);
    c.centroid = SelfVoiceMatcher::l2_normalize(u);
    ++c.sample_count;
}

bool SpeakerSwitchAnalyzer::should_split_sentence_card(
    bool multi, const SpeakerClusterer& cl, const std::string& cur_spk, const SpeakerAnalysis& a) {
    if (!multi || cur_spk.empty() || a.embedding.empty() || a.low_quality || a.clean_sec < 0.65f) return false;
    const ClusterMatchProbe p = cl.classify_embedding(a.embedding);
    if (p.cluster_count >= 2) {
        if (!p.speaker_id.empty() && p.speaker_id != cur_spk)
            return (a.clean_sec >= 1.20f && p.best_sim >= 0.45f && p.margin >= 0.08f) ||
                   (a.clean_sec >= 0.85f && p.best_sim >= 0.45f && p.margin >= 0.10f) ||
                   (a.clean_sec >= 0.65f && p.best_sim >= 0.50f && p.margin >= 0.18f);
        return a.clean_sec >= 1.40f && p.best_sim < 0.42f;
    }
    return p.cluster_count == 1 && ((a.clean_sec >= 1.40f && p.best_sim < 0.46f) || (a.clean_sec >= 0.85f && p.best_sim < 0.32f));
}

float SpeakerSwitchAnalyzer::window_rms(const float* pcm, size_t n, size_t center, size_t half) {
    if (!pcm || n == 0) return 0.0f;
    const size_t c = std::min(center, n), s0 = c > half ? (c - half) : 0, s1 = std::min(n, c + half);
    if (s1 <= s0) return 0.0f;
    double e = 0.0;
    for (size_t i = s0; i < s1; ++i) e += double(pcm[i]) * pcm[i];
    return static_cast<float>(std::sqrt(e / static_cast<double>(s1 - s0)));
}

size_t SpeakerSwitchAnalyzer::find_energy_valley(const float* pcm, size_t n, size_t center, size_t min_s, size_t max_s) {
    if (!pcm || n == 0) return 0;
    const size_t cmin = std::min(min_s, n), cmax = std::min(std::max(cmin, max_s), n);
    const bool xtalk = window_rms(pcm, n, center, 800) >= 0.015f;
    const size_t lo = center > (xtalk ? 7200u : 4800u) ? std::max(cmin, center - (xtalk ? 7200u : 4800u)) : cmin;
    const size_t hi = std::min(cmax, center + (xtalk ? 2400u : 4800u));
    if (hi <= lo) return std::max(cmin, std::min(cmax, center));
    size_t best_p = std::max(lo, std::min(hi, center));
    double best_e = std::numeric_limits<double>::infinity();
    for (size_t p = lo; p <= hi; p += 320) {
        const double r = window_rms(pcm, n, p, 800);
        if (r * r < best_e) { best_e = r * r; best_p = p; }
    }
    return best_p;
}

size_t SpeakerSwitchAnalyzer::probe_mid_stream_speaker_switch(
    bool multi, const SpeakerClusterer& cl, const float* pcm, size_t n, const SpeakerExtractorFn& ext) {
    if (!multi || !ext || !pcm || n < 64000) return 0;
    const auto ho = ext(pcm, 24000), to = ext(pcm + (n - 24000), 24000);
    if (!ho.ok || !to.ok || ho.embedding.empty() || to.embedding.empty() ||
        ho.clean_duration_sec < 0.50f || to.clean_duration_sec < 0.50f) return 0;
    const auto he = SelfVoiceMatcher::l2_normalize(ho.embedding), te = SelfVoiceMatcher::l2_normalize(to.embedding);
    const std::string hs = resolve_known_speaker(cl, he), ts = resolve_known_speaker(cl, te);
    if (!hs.empty() && hs == ts) return 0;
    const bool has_m = cl.speaker_count() >= 2, flipped = !hs.empty() && !ts.empty() && hs != ts;
    if (!flipped && SelfVoiceMatcher::cosine_similarity(he, te) >= (has_m ? 0.36f : 0.38f)) return 0;

    const size_t est = refine_switch_boundary(pcm, n, 24000, n - 19200, he, te, ext);
    const size_t cut = find_energy_valley(pcm, n, est, 24000, n - 19200);
    if (cut < 24000 || n - cut < 19200) return 0;
    const auto lo = ext(pcm, cut), ro = ext(pcm + cut, n - cut);
    if (!lo.ok || !ro.ok || lo.embedding.empty() || ro.embedding.empty() ||
        lo.clean_duration_sec < 0.90f || ro.clean_duration_sec < 0.65f) return 0;
    const auto le = SelfVoiceMatcher::l2_normalize(lo.embedding), re = SelfVoiceMatcher::l2_normalize(ro.embedding);
    const std::string ls = resolve_known_speaker(cl, le), rs = resolve_known_speaker(cl, re);
    if (!ls.empty() && ls == rs) return 0;
    const bool vflip = !ls.empty() && !rs.empty() && ls != rs;
    return (vflip || SelfVoiceMatcher::cosine_similarity(le, re) < (has_m ? 0.40f : 0.42f)) ? cut : 0;
}

std::vector<SpeakerSegmentSlice> SpeakerSwitchAnalyzer::split_by_speaker_change(
    bool multi, const SpeakerClusterer& cl, const SpeakerSegmentSlice& seg, const SpeakerExtractorFn& ext) {
    if (!multi || !ext || seg.samples.size() < 48000) return {seg};
    const float* pcm = seg.samples.data();
    const size_t tot = seg.samples.size();
    const bool has_m = cl.speaker_count() >= 2;
    const float chg_thr = has_m ? 0.38f : 0.40f, ver_thr = has_m ? 0.42f : 0.44f;

    std::vector<size_t> starts;
    for (size_t s = 0; s + 24000 <= tot; s += 21600) starts.push_back(s);
    if (!starts.empty() && tot - 24000 >= starts.back() + 5600) starts.push_back(tot - 24000);
    std::vector<std::vector<float>> embs;
    std::vector<size_t> centers;
    for (size_t s : starts) {
        const auto o = ext(pcm + s, 24000);
        if (o.ok && !o.embedding.empty() && o.clean_duration_sec >= 0.45f) {
            embs.push_back(SelfVoiceMatcher::l2_normalize(o.embedding));
            centers.push_back(s + 12000);
        }
    }
    if (embs.size() < 2) return {seg};

    std::vector<size_t> cuts;
    std::vector<float> cur_c = embs[0];
    int cur_n = 1;
    std::string cur_spk = resolve_known_speaker(cl, cur_c);
    size_t turn_s = 0;
    for (size_t i = 1; i < embs.size();) {
        const float sim = SelfVoiceMatcher::cosine_similarity(embs[i], cur_c);
        const std::string wspk = resolve_known_speaker(cl, embs[i]);
        const bool same = !cur_spk.empty() && cur_spk == wspk;
        const bool flip = !cur_spk.empty() && !wspk.empty() && cur_spk != wspk;
        if (!same && (sim < chg_thr || flip)) {
            auto ref_r = (i + 1 < embs.size() && SelfVoiceMatcher::cosine_similarity(embs[i + 1], embs[i]) >= 0.48f)
                             ? SelfVoiceMatcher::average_normalized(embs[i], embs[i + 1]) : embs[i];
            const size_t lo = std::max(turn_s + 19200, centers[i - 1] > 9600 ? (centers[i - 1] - 9600) : 0);
            const size_t hi = std::min(tot - 19200, centers[i] + 4000);
            if (hi > lo) {
                const size_t est = refine_switch_boundary(pcm, tot, lo, hi, cur_c, ref_r, ext);
                const size_t cut = find_energy_valley(pcm, tot, est, turn_s + 19200, tot - 19200);
                if (cut >= turn_s + 19200 && tot - cut >= 19200) {
                    const auto lout = ext(pcm + turn_s, cut - turn_s);
                    const auto rout = ext(pcm + cut, std::min(tot, cut + 48000) - cut);
                    if (lout.ok && rout.ok && !lout.embedding.empty() && !rout.embedding.empty() &&
                        lout.clean_duration_sec >= 0.70f && rout.clean_duration_sec >= 0.50f) {
                        const auto le = SelfVoiceMatcher::l2_normalize(lout.embedding), re = SelfVoiceMatcher::l2_normalize(rout.embedding);
                        const std::string ls = resolve_known_speaker(cl, le), rs = resolve_known_speaker(cl, re);
                        if (!(!ls.empty() && ls == rs) &&
                            (SelfVoiceMatcher::cosine_similarity(le, re) < ver_thr || (!ls.empty() && !rs.empty() && ls != rs))) {
                            cuts.push_back(cut); turn_s = cut; cur_c = re; cur_n = 1; cur_spk = rs;
                            while (i < centers.size() && centers[i] < cut + 8000) ++i;
                            continue;
                        }
                    }
                }
            }
        }
        if (sim >= 0.55f && !flip) {
            std::vector<float> nxt(cur_c.size());
            for (size_t k = 0; k < nxt.size(); ++k) nxt[k] = cur_c[k] * static_cast<float>(cur_n) + embs[i][k];
            cur_c = SelfVoiceMatcher::l2_normalize(nxt);
            ++cur_n;
            if (cur_spk.empty()) cur_spk = resolve_known_speaker(cl, cur_c);
        }
        ++i;
    }
    if (cuts.empty()) return {seg};

    std::vector<size_t> b{0};
    b.insert(b.end(), cuts.begin(), cuts.end());
    b.push_back(tot);
    std::vector<SpeakerSegmentSlice> out;
    int64_t cms = seg.start_ms;
    for (size_t i = 0; i + 1 < b.size(); ++i) {
        const size_t s = b[i], e = b[i + 1];
        const bool last = (i + 2 == b.size());
        const int64_t dms = static_cast<int64_t>(std::llround((static_cast<double>(e - s) / kSampleRate) * 1000.0));
        const int64_t ems = last ? seg.end_ms : std::min(seg.end_ms, cms + dms);
        const size_t ov = (i > 0 && s >= b[i - 1] + 24000 && s >= 5600 && window_rms(pcm, tot, s, 800) >= 0.015f) ? 5600 : 0;
        out.push_back({i == 0 ? seg.segment_id : (seg.segment_id * 100 + static_cast<int>(i)),
                       cms, ems, std::vector<float>(pcm + (s - ov), pcm + e),
                       last ? seg.cause : "speakerSwitch", last ? seg.pause_tail : false, ov});
        cms = ems;
    }
    return out;
}

std::vector<std::vector<float>> SpeakerSwitchAnalyzer::extract_bilingual_anchors(
    const float* pcm, size_t n, const SpeakerExtractorFn& ext) {
    if (!ext || !pcm || n < static_cast<size_t>(kSampleRate)) return {};
    if (n < static_cast<size_t>(kSampleRate * 4)) {
        const auto s = ext(pcm, n);
        return (s.ok && !s.embedding.empty()) ? std::vector<std::vector<float>>{s.embedding} : std::vector<std::vector<float>>{};
    }
    const size_t mid = n / 2;
    const auto a = ext(pcm, mid), b = ext(pcm + mid, n - mid);
    std::vector<std::vector<float>> out;
    if (a.ok && !a.embedding.empty()) out.push_back(a.embedding);
    if (b.ok && !b.embedding.empty()) out.push_back(b.embedding);
    if (out.size() == 2) out.push_back(SelfVoiceMatcher::average_normalized(out[0], out[1]));
    return out;
}

}  // namespace offline_ai
