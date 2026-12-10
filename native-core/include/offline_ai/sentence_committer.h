#pragma once

#include <string>
#include <unordered_map>
#include <vector>

namespace offline_ai {

struct CommittedSentence {
    int turn_id = 0;
    int sentence_idx = 0;
    std::string text;
    double start_sec = 0.0;
    double end_sec = 0.0;
};

struct SentenceCommitUpdate {
    std::vector<CommittedSentence> committed;
    std::string committed_full_text;
    std::string uncommitted_text;
};

struct SoftResetHint {
    double est_boundary_sec = 0.0;
    double min_search_sec = 0.0;
    double max_search_sec = 0.0;
};

// 1:1 C++17 port of SentenceCommitter.ets:
// LocalAgreement-2 + strict sentence-end punctuation + abbreviation/decimal/dangling guards +
// first-seen punctuation timestamps + P3 soft-reset rebase & boundary echo stripping.
class SentenceCommitter {
public:
    explicit SentenceCommitter(int turn_id = 0);

    int turn_id() const { return turn_id_; }
    const std::string& committed_text() const { return committed_text_; }
    std::string native_committed_prefix() const { return stripped_echo_prefix_ + committed_text_; }
    int committed_count() const { return next_sentence_idx_; }
    double last_committed_end_sec() const { return last_committed_end_sec_; }
    double base_time_sec() const { return base_time_sec_; }
    int soft_reset_count() const { return soft_reset_count_; }

    SoftResetHint get_soft_reset_hint() const;
    void rebase_after_soft_reset(double new_base_sec, const std::string& last_committed_sentence = "");
    std::string extract_live_preview_tail(const std::string& raw_live_text) const;

    SentenceCommitUpdate on_partial(const std::string& raw_live_text, double stream_audio_sec);
    SentenceCommitUpdate flush_final(const std::string& raw_final_text, double final_audio_sec);

private:
    struct PunctObservation {
        double first_seen_sec = 0.0;
        double prev_step_sec = 0.0;
        double est_boundary_sec = 0.0;
    };

    struct EchoStripResult {
        std::string stripped_prefix;
        std::string cleaned_text;
    };

    EchoStripResult strip_soft_reset_boundary_echo(const std::string& text) const;
    std::string remove_boundary_echo_prefix(const std::string& trimmed_start, bool update_stored);
    std::string remove_boundary_echo_prefix_const(const std::string& trimmed_start) const;

    int turn_id_ = 0;
    double base_time_sec_ = 0.0;
    std::string committed_text_;
    std::string stripped_echo_prefix_;
    double last_committed_end_sec_ = 0.0;
    double last_committed_boundary_est_sec_ = 0.0;
    double last_committed_boundary_min_sec_ = 0.0;
    int next_sentence_idx_ = 0;
    std::string prev_live_text_;
    double prev_live_audio_sec_ = 0.0;
    std::vector<std::string> soft_reset_tail_words_;
    int soft_reset_count_ = 0;
    std::unordered_map<size_t, PunctObservation> first_seen_punct_map_;
};

}  // namespace offline_ai
