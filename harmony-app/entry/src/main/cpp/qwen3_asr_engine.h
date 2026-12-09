#pragma once

#include <atomic>
#include <cstddef>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

namespace offline_ai {
struct QwenAsrResult {
    std::string text;
    std::string language;
    std::string error;
};

class QwenAsrSession;
class QwenAsrEngine {
public:
    static std::shared_ptr<QwenAsrEngine> load(const std::string& model, const std::string& projector,
                                              std::string& error);
    ~QwenAsrEngine();
    void cancel() { cancelled_.store(true); }
private:
    friend class QwenAsrSession;
    QwenAsrEngine();
    struct Impl;
    std::unique_ptr<Impl> impl_;
    std::atomic<bool> cancelled_{false};
};

class QwenAsrSession {
public:
    static std::shared_ptr<QwenAsrSession> start(std::shared_ptr<QwenAsrEngine> engine,
                                                 const std::string& language, const std::string& context);
    // N-API reserves an operation on the calling thread, rejecting overtaking feed/finish calls.
    bool reserve() { return !busy_.exchange(true); }
    void unreserve() { busy_.store(false); }
    void cancel() { cancelled_.store(true); }
    std::vector<QwenAsrResult> feed(const std::vector<float>& input);
    QwenAsrResult finish();
private:
    QwenAsrSession(std::shared_ptr<QwenAsrEngine>, const std::string&, const std::string&);
    bool cancelled() const;
    QwenAsrResult step(size_t sample_count, bool tail);
    std::shared_ptr<QwenAsrEngine> engine_;
    std::atomic<bool> busy_{false}, cancelled_{false};
    std::string language_, context_, raw_;
    std::vector<float> audio_;
    size_t evaluated_ = 0;
    size_t chunk_id_ = 0;
    bool finished_ = false;
    QwenAsrResult last_;
};
} // namespace offline_ai
