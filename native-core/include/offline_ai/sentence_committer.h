#pragma once

#include <string>
#include <unordered_map>
#include <vector>

namespace offline_ai {

struct CommittedSentence {
    int turn_id = 0, sentence_idx = 0;
    std::string text;
    double start_sec = 0.0, end_sec = 0.0;
};

struct SentenceCommitUpdate {
    std::vector<CommittedSentence> committed;
    std::string committed_full_text, uncommitted_text;
};

struct SoftResetHint {
    double est_boundary_sec = 0.0, min_search_sec = 0.0, max_search_sec = 0.0;
};

class SentenceCommitter {
public:
    explicit SentenceCommitter(int turn_id = 0) : turn_id_(turn_id) {}

    int turn_id() const { return turn_id_; }
    const std::string& committed_text() const { return committed_text_; }
    std::string native_committed_prefix() const { return stripped_echo_prefix_ + committed_text_; }
    int committed_count() const { return next_sentence_idx_; }
    double last_committed_end_sec() const { return last_committed_end_sec_; }
    double base_time_sec() const { return base_time_sec_; }
    int soft_reset_count() const { return soft_reset_count_; }
    bool last_commit_was_terminal() const { return last_commit_was_terminal_; }

    static bool is_tail_syntactically_incomplete(const std::string& text);
    static bool has_internal_sentence_boundary(const std::string& tail);

    SoftResetHint get_soft_reset_hint() const;
    void rebase_after_soft_reset(double new_base_sec, const std::string& last_committed_sentence = "");
    void seed_boundary_echo(const std::string& last_committed_sentence);
    std::string extract_live_preview_tail(const std::string& raw_live_text) const;

    SentenceCommitUpdate on_partial(const std::string& raw_live_text, double stream_audio_sec);
    SentenceCommitUpdate flush_final(const std::string& raw_final_text, double final_audio_sec);

private:
    struct PunctObservation { double first_seen_sec = 0.0, prev_step_sec = 0.0, est_boundary_sec = 0.0; };
    struct EchoStripResult { std::string stripped_prefix, cleaned_text; };

    EchoStripResult strip_soft_reset_boundary_echo(const std::string& text) const;
    EchoStripResult resolve_echo_prefix(const std::string& trimmed_start) const;

    int turn_id_ = 0, next_sentence_idx_ = 0, soft_reset_count_ = 0;
    double base_time_sec_ = 0.0, last_committed_end_sec_ = 0.0;
    double last_committed_boundary_est_sec_ = 0.0, last_committed_boundary_min_sec_ = 0.0, prev_live_audio_sec_ = 0.0;
    bool last_commit_was_terminal_ = false;
    std::string committed_text_, stripped_echo_prefix_, prev_live_text_;
    std::vector<std::string> soft_reset_tail_words_;
    std::unordered_map<size_t, PunctObservation> first_seen_punct_map_;
};

}  // namespace offline_ai
