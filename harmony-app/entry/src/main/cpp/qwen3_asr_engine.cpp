// Port of QwenLM/Qwen3-ASR 7c6daf77, inference/{qwen3_asr,utils}.py.
// The stream is cumulative re-inference, not an MTMD live-audio transducer.
#include "qwen3_asr_engine.h"
#include "llama_shared.h"

#include <algorithm>
#include <cctype>
#include <climits>
#include <cstdint>
#include <exception>
#include <stdexcept>
#include <thread>
#include <utility>

#ifdef ENABLE_LLAMA_CPP
#include "mtmd.h"
#include "mtmd-helper.h"
#endif

namespace offline_ai {
namespace {
constexpr size_t kChunk = 2 * 16000;
constexpr int kMaxNewTokens = 4096; // Qwen3ASRModel.LLM default, temperature=0
constexpr char kTag[] = "<asr_text>";

std::string lower(std::string s) {
    for (char& c : s) if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
    return s;
}
std::string canonical(std::string s) {
    s = lower(trim_ascii_ws(s));
    if (!s.empty() && s[0] >= 'a' && s[0] <= 'z') s[0] -= 'a' - 'A';
    return s;
}
bool known_language(const std::string& s) {
    static constexpr const char* values[] = {
        "Chinese", "English", "Cantonese", "Arabic", "German", "French", "Spanish", "Portuguese",
        "Indonesian", "Italian", "Korean", "Russian", "Thai", "Vietnamese", "Japanese", "Turkish",
        "Hindi", "Malay", "Dutch", "Swedish", "Danish", "Finnish", "Polish", "Czech", "Filipino",
        "Persian", "Greek", "Romanian", "Hungarian", "Macedonian"
    };
    return s.empty() || std::find(std::begin(values), std::end(values), s) != std::end(values);
}

// BPE tokens may end in a partial UTF-8 sequence. Decode with replacement as the
// official tokenizer does (normal chunk rollback explicitly looks for U+FFFD).
std::u32string unicode(const std::string& bytes) {
    std::u32string out;
    for (size_t i = 0; i < bytes.size();) {
        const uint8_t b = static_cast<uint8_t>(bytes[i++]);
        if (b < 0x80) { out += b; continue; }
        const unsigned n = b >= 0xC2 && b <= 0xDF ? 2 : b >= 0xE0 && b <= 0xEF ? 3 :
                           b >= 0xF0 && b <= 0xF4 ? 4 : 0;
        if (!n) { out += 0xFFFD; continue; }
        char32_t cp = b & ((1u << (7 - n)) - 1);
        unsigned consumed = 1;
        while (consumed < n && i < bytes.size()) {
            const uint8_t t = static_cast<uint8_t>(bytes[i]);
            if ((t & 0xC0) != 0x80 || (consumed == 1 &&
                ((b == 0xE0 && t < 0xA0) || (b == 0xED && t >= 0xA0) ||
                 (b == 0xF0 && t < 0x90) || (b == 0xF4 && t >= 0x90)))) break;
            cp = (cp << 6) | (t & 0x3F);
            ++consumed;
            ++i;
        }
        out += consumed == n ? cp : 0xFFFD;
    }
    return out;
}
std::string utf8(const std::u32string& in) {
    std::string out;
    for (char32_t cp : in) {
        if (cp < 0x80) out += static_cast<char>(cp);
        else {
            const int n = cp <= 0x7FF ? 2 : cp <= 0xFFFF ? 3 : 4;
            out += static_cast<char>((n == 2 ? 0xC0 : n == 3 ? 0xE0 : 0xF0) | (cp >> (6 * (n - 1))));
            for (int i = n - 2; i >= 0; --i) out += static_cast<char>(0x80 | ((cp >> (6 * i)) & 63));
        }
    }
    return out;
}
bool space(char32_t c) {
    return c == 32 || (c >= 9 && c <= 13) || (c >= 0x1C && c <= 0x1F) || c == 0x85 ||
           c == 0xA0 || c == 0x1680 || (c >= 0x2000 && c <= 0x200A) || c == 0x2028 ||
           c == 0x2029 || c == 0x202F || c == 0x205F || c == 0x3000;
}
std::u32string strip(const std::u32string& s) {
    size_t first = 0, end = s.size();
    while (first < end && space(s[first])) ++first;
    while (end > first && space(s[end-1])) --end;
    return s.substr(first, end-first);
}
// utils.detect_and_fix_repetitions operates on Unicode characters, not UTF-8 bytes.
std::u32string fix_repetitions(const std::u32string& u) {
    std::u32string s, out;
    for (size_t i = 0; i < u.size();) {
        size_t end = i + 1;
        while (end < u.size() && u[end] == u[i]) ++end;
        s.append(u, i, end - i > 20 ? 1 : end-i);
        i = end;
    }
    size_t i = 0;
    while (s.size() - i >= 40) {
        bool found = false;
        for (size_t k = 1; k <= 20 && 20*k <= s.size()-i; ++k) {
            size_t end = i + k;
            while (end + k <= s.size() && s.compare(i,k,s,end,k) == 0) end += k;
            if (end-i < 20*k) continue;
            out.append(s,i,k);
            i = end;
            found = true;
            break;
        }
        if (!found) out += s[i++];
    }
    out.append(s,i,std::u32string::npos);
    return out;
}
QwenAsrResult parse(const std::string& raw, const std::string& forced) {
    const std::string text = utf8(fix_repetitions(strip(unicode(raw))));
    if (text.empty()) return {};
    if (!forced.empty()) return {text, forced, {}};
    const auto pos = text.find(kTag);
    if (pos == std::string::npos) return {text, {}, {}};
    const std::string meta = text.substr(0,pos);
    QwenAsrResult result{utf8(strip(unicode(text.substr(pos + sizeof(kTag)-1)))), {}, {}};
    if (lower(meta).find("language none") != std::string::npos) return result;
    for (size_t i = 0; i < meta.size();) {
        const auto end = meta.find_first_of("\r\n",i);
        std::string line = utf8(strip(unicode(meta.substr(i,end-i))));
        if (lower(line).compare(0,9,"language ") == 0) {
            result.language = canonical(line.substr(9));
            break;
        }
        if (end == std::string::npos) break;
        i = end+1;
    }
    return result;
}
QwenAsrResult failed(std::string error) { return {{}, {}, std::move(error)}; }

#ifdef ENABLE_LLAMA_CPP
template<class T, void(*F)(T*)> using Owned = std::unique_ptr<T, decltype(F)>;
std::vector<llama_token> tokenize(const llama_vocab* vocab, const std::string& s) {
    if (s.empty()) return {};
    if (s.size() >= INT_MAX) throw std::runtime_error("ASR text exceeds tokenizer capacity");
    const int n = llama_tokenize(vocab,s.data(),static_cast<int>(s.size()),nullptr,0,false,true);
    if (n >= 0 || n == INT_MIN) throw std::runtime_error("Qwen tokenizer unavailable");
    std::vector<llama_token> tokens(-n);
    const int size = llama_tokenize(vocab,s.data(),static_cast<int>(s.size()),tokens.data(),-n,false,true);
    if (size != -n) throw std::runtime_error("Qwen text tokenization failed");
    return tokens;
}
std::string token_bytes(const llama_vocab* vocab, llama_token token, bool special) {
    char small[128];
    int n = llama_token_to_piece(vocab,token,small,sizeof(small),0,special);
    if (n >= 0) return std::string(small,static_cast<size_t>(n));
    if (n == INT_MIN) throw std::runtime_error("Qwen token piece is too large");
    std::string bytes(static_cast<size_t>(-n),'\0');
    if (llama_token_to_piece(vocab,token,bytes.data(),-n,0,special) != -n)
        throw std::runtime_error("Qwen token decoding failed");
    return bytes;
}
std::string rollback(const llama_vocab* vocab,const std::string& raw,bool tail) {
    auto ids = tokenize(vocab,raw);
    size_t n = ids.size() > 5 ? ids.size()-5 : tail && !ids.empty() ? 1 : 0;
    std::string bytes;
    std::vector<size_t> ends{0};
    for (size_t i = 0; i < n; ++i) {
        bytes += token_bytes(vocab,ids[i],true);
        ends.push_back(bytes.size());
    }
    for (;;) {
        auto u = unicode(bytes);
        if (tail || u.find(0xFFFD) == std::u32string::npos || !n) return utf8(u);
        bytes.resize(ends[--n]);
    }
}
#endif
} // namespace

struct QwenAsrEngine::Impl {
#ifdef ENABLE_LLAMA_CPP
    // Destruction is reverse declaration order: contexts before the shared model.
    Owned<llama_model,llama_model_free> model{nullptr,llama_model_free};
    Owned<mtmd_context,mtmd_free> projector{nullptr,mtmd_free};
    Owned<llama_context,llama_free> decoder{nullptr,llama_free};
    llama_token asr_tag = LLAMA_TOKEN_NULL;
#endif
};

QwenAsrEngine::QwenAsrEngine() : impl_(std::make_unique<Impl>()) {}
QwenAsrEngine::~QwenAsrEngine() = default;

std::shared_ptr<QwenAsrEngine> QwenAsrEngine::load(const std::string& model,const std::string& projector,
                                                   std::string& error) {
    try {
#ifdef ENABLE_LLAMA_CPP
        if (!file_exists(model)) throw std::runtime_error("Qwen3-ASR decoder GGUF is missing");
        if (!file_exists(projector)) throw std::runtime_error("Qwen3-ASR audio projector GGUF is missing");
        std::lock_guard<std::mutex> execution(llama_exec_mu());
        ensure_llama_backend_init();
        std::shared_ptr<QwenAsrEngine> e(new QwenAsrEngine());
        auto& rt = *e->impl_;
        auto mp = llama_model_default_params();
        mp.n_gpu_layers = 0;
        rt.model.reset(llama_model_load_from_file(model.c_str(),mp));
        if (!rt.model) throw std::runtime_error("Cannot load Qwen3-ASR decoder GGUF");
        const auto tag_tokens = tokenize(llama_model_get_vocab(rt.model.get()),kTag);
        if (tag_tokens.size() != 1) throw std::runtime_error("Decoder does not provide Qwen3-ASR <asr_text> token");
        rt.asr_tag = tag_tokens[0];
        const int threads = static_cast<int>(std::max(1u,std::min(4u,std::thread::hardware_concurrency())));
        auto ap = mtmd_context_params_default();
        ap.use_gpu = false;
        ap.n_threads = threads;
        ap.warmup = false;
        rt.projector.reset(mtmd_init_from_file(projector.c_str(),rt.model.get(),ap));
        if (!rt.projector || !mtmd_support_audio(rt.projector.get()) ||
            mtmd_get_audio_sample_rate(rt.projector.get()) != 16000)
            throw std::runtime_error("Cannot load a compatible Qwen3-ASR 16 kHz audio projector");
        auto cp = llama_context_default_params();
        // Bounded decoder allocation for the mobile CPU; never silently truncate audio or prompts.
        cp.n_ctx = static_cast<uint32_t>(std::min(8192,llama_model_n_ctx_train(rt.model.get())));
        cp.n_batch = 512;
        cp.n_ubatch = 256;
        cp.n_threads = cp.n_threads_batch = threads;
        rt.decoder.reset(llama_init_from_model(rt.model.get(),cp));
        if (!rt.decoder) throw std::runtime_error("Cannot allocate Qwen3-ASR decoder context");
        return e;
#else
        (void)model; (void)projector;
        throw std::runtime_error("Qwen3-ASR requires the llama.cpp + mtmd native build");
#endif
    } catch (const std::exception& ex) { error = ex.what(); return {}; }
}

QwenAsrSession::QwenAsrSession(std::shared_ptr<QwenAsrEngine> e,const std::string& lang,const std::string& ctx)
    : engine_(std::move(e)), language_(lang), context_(ctx) {}
std::shared_ptr<QwenAsrSession> QwenAsrSession::start(std::shared_ptr<QwenAsrEngine> engine,
                                                     const std::string& language,const std::string& context) {
    const std::string name = canonical(language);
    if (!engine || engine->cancelled_.load() || !known_language(name)) return {};
    return std::shared_ptr<QwenAsrSession>(new QwenAsrSession(std::move(engine),name,context));
}
bool QwenAsrSession::cancelled() const { return cancelled_.load() || engine_->cancelled_.load(); }

QwenAsrResult QwenAsrSession::step(size_t samples,bool tail) {
#ifdef ENABLE_LLAMA_CPP
    // The CPU execution lock also guards the non-thread-safe projector and shared decoder context.
    std::lock_guard<std::mutex> execution(llama_exec_mu());
    if (cancelled()) throw std::runtime_error("Qwen3-ASR session released");
    auto& rt = *engine_->impl_;
    auto* decoder = rt.decoder.get();
    auto* proj = rt.projector.get();
    auto* vocab = llama_model_get_vocab(rt.model.get());
    const std::string prefix = chunk_id_ < 2 ? "" : rollback(vocab,raw_,tail);
    // Exactly Qwen's system + audio user + assistant generation template. mtmd inserts both
    // audio sentinels for QWEN3A. Typed parts distinguish real media from literal text.
    const std::string head = "<|im_start|>system\n" + context_ + "<|im_end|>\n<|im_start|>user\n";
    const std::string suffix = "<|im_end|>\n<|im_start|>assistant\n" +
        (language_.empty() ? std::string() : "language " + language_ + kTag) + prefix;
    mtmd_input_text before{head.data(),head.size(),false,true};
    mtmd_input_text after{suffix.data(),suffix.size(),false,true};
    if (!samples || samples > static_cast<size_t>(INT_MAX-400))
        throw std::runtime_error("Qwen3-ASR audio exceeds projector capacity");
    Owned<mtmd_bitmap,mtmd_bitmap_free> audio(mtmd_bitmap_init_from_audio(samples,audio_.data()),mtmd_bitmap_free);
    Owned<mtmd_input_chunks,mtmd_input_chunks_free> chunks(mtmd_input_chunks_init(),mtmd_input_chunks_free);
    if (!audio || !chunks) throw std::runtime_error("Cannot allocate Qwen3-ASR input");
    const mtmd_input_part pre{&before,nullptr}, clip{nullptr,audio.get()}, post{&after,nullptr};
    const mtmd_input_part* parts[] = {&pre,&clip,&post};
    if (mtmd_tokenize_from_parts(proj,chunks.get(),parts,3,false) != 0)
        throw std::runtime_error("Qwen3-ASR audio preprocessing/tokenization failed");
    const size_t used = mtmd_helper_get_n_tokens(chunks.get());
    const size_t capacity = llama_n_ctx(decoder);
    if (!used || used >= capacity) throw std::runtime_error("Qwen3-ASR prompt exceeds the native context capacity");
    // Re-feed the entire waveform from this utterance and no audio from another utterance.
    llama_memory_clear(llama_get_memory(decoder),true);
    llama_set_abort_callback(decoder, [](void* data) { return static_cast<QwenAsrSession*>(data)->cancelled(); },this);
    struct ClearAbort {
        llama_context* ctx;
        ~ClearAbort() { llama_set_abort_callback(ctx,nullptr,nullptr); }
    } clear_abort{decoder};
    llama_pos next = 0;
    if (mtmd_helper_eval_chunks(proj,decoder,chunks.get(),0,0,static_cast<int>(llama_n_batch(decoder)),true,&next) != 0)
        throw std::runtime_error(cancelled() ? "Qwen3-ASR session released" : "Qwen3-ASR audio encoder/prefill failed");
    Owned<llama_sampler,llama_sampler_free> greedy(llama_sampler_init_greedy(),llama_sampler_free);
    if (!greedy) throw std::runtime_error("Cannot allocate Qwen3-ASR sampler");
    std::string output;
    for (int i = 0; i < kMaxNewTokens; ++i) {
        if (cancelled()) throw std::runtime_error("Qwen3-ASR session released");
        llama_token t = llama_sampler_sample(greedy.get(),decoder,-1);
        if (t == LLAMA_TOKEN_NULL) throw std::runtime_error("Qwen3-ASR sampling failed");
        if (llama_vocab_is_eog(vocab,t)) break;
        // Official HF marks <asr_text> as a normal added token, not a skipped special.
        output += t == rt.asr_tag ? kTag : token_bytes(vocab,t,false);
        if (i+1 == kMaxNewTokens) break;
        if (used + static_cast<size_t>(i) >= capacity-1)
            throw std::runtime_error("Qwen3-ASR output exceeds the native context capacity");
        auto batch = llama_batch_get_one(&t,1);
        if (llama_decode(decoder,batch) != 0)
            throw std::runtime_error(cancelled() ? "Qwen3-ASR session released" : "Qwen3-ASR token decode failed");
    }
    if (cancelled()) throw std::runtime_error("Qwen3-ASR session released");
    raw_ = prefix + utf8(unicode(output));
    ++chunk_id_;
    evaluated_ = samples;
    return parse(raw_,language_);
#else
    (void)samples; (void)tail;
    throw std::runtime_error("Qwen3-ASR backend not built");
#endif
}

std::vector<QwenAsrResult> QwenAsrSession::feed(const std::vector<float>& input) {
    std::vector<QwenAsrResult> updates;
    try {
        if (cancelled()) throw std::runtime_error("Qwen3-ASR session released");
        if (!last_.error.empty()) return {last_};
        if (finished_) throw std::runtime_error("Qwen3-ASR session already finished");
        audio_.insert(audio_.end(),input.begin(),input.end());
        while (audio_.size() - evaluated_ >= kChunk) {
            last_ = step(evaluated_ + kChunk,false);
            updates.push_back(last_);
        }
    } catch (const std::exception& ex) {
        last_ = failed(ex.what());
        updates.push_back(last_);
    }
    return updates;
}
QwenAsrResult QwenAsrSession::finish() {
    try {
        if (cancelled()) throw std::runtime_error("Qwen3-ASR session released");
        if (!last_.error.empty() || finished_) return last_;
        if (audio_.size() > evaluated_) last_ = step(audio_.size(),true);
        finished_ = true;
    } catch (const std::exception& ex) { last_ = failed(ex.what()); }
    return last_;
}
} // namespace offline_ai
