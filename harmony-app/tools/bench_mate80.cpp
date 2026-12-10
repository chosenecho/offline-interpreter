// Exercise the *same* engines (and prompt/cache implementation) as the HAP, not a second inference stack.
// Modes:
//   --probe
//   --qwen3asr encoder.onnx decoder.gguf sample.wav [...]
//   --qwen3asr-stream encoder.onnx decoder.gguf sample.wav [...]
//   --mt model.gguf
//   --campp model.onnx sample.wav
//   --qwen3tts <model_dir> <out_wav> <lang> <speaker> <text> [--greedy] [--talker FILE] [--cp FILE] [--decoder FILE] [--omc FILE]
//   --3llm <asr_enc> <asr_gguf> <mt_gguf> <tts_dir> <sample_16k_wav>
#include "offline_ai/qwen3asr_engine.h"
#include "offline_ai/qwen3tts_engine.h"
#include "offline_ai/translator_engine.h"
#include "offline_ai/campp_engine.h"
#include "offline_ai/platform_hooks.h"
#include "ohos_platform_hooks.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <exception>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

static void require(bool ok, const std::string& message) {
    if (!ok) throw std::runtime_error(message);
}
static uint32_t le32(const unsigned char* p) {
    return uint32_t(p[0]) | (uint32_t(p[1]) << 8) | (uint32_t(p[2]) << 16) | (uint32_t(p[3]) << 24);
}
static uint16_t le16(const unsigned char* p) {
    return static_cast<uint16_t>(p[0] | (uint16_t(p[1]) << 8));
}

static void write_wav_pcm16(const std::string& path, const std::vector<float>& pcm, int sr) {
    std::ofstream f(path, std::ios::binary);
    require(static_cast<bool>(f), "cannot open output wav: " + path);
    const uint32_t data_bytes = static_cast<uint32_t>(pcm.size() * 2);
    const uint32_t riff_size = 36u + data_bytes;
    const uint16_t audio_fmt = 1, channels = 1, block_align = 2, bits = 16;
    const uint32_t fmt_size = 16, sample_rate = static_cast<uint32_t>(sr), byte_rate = sample_rate * 2u;
    f.write("RIFF", 4);
    f.write(reinterpret_cast<const char*>(&riff_size), 4);
    f.write("WAVEfmt ", 8);
    f.write(reinterpret_cast<const char*>(&fmt_size), 4);
    f.write(reinterpret_cast<const char*>(&audio_fmt), 2);
    f.write(reinterpret_cast<const char*>(&channels), 2);
    f.write(reinterpret_cast<const char*>(&sample_rate), 4);
    f.write(reinterpret_cast<const char*>(&byte_rate), 4);
    f.write(reinterpret_cast<const char*>(&block_align), 2);
    f.write(reinterpret_cast<const char*>(&bits), 2);
    f.write("data", 4);
    f.write(reinterpret_cast<const char*>(&data_bytes), 4);
    std::vector<int16_t> s16(pcm.size());
    for (size_t i = 0; i < pcm.size(); ++i) {
        float v = std::max(-1.0f, std::min(1.0f, pcm[i])) * 32767.0f;
        s16[i] = static_cast<int16_t>(std::lrintf(v));
    }
    f.write(reinterpret_cast<const char*>(s16.data()), static_cast<std::streamsize>(data_bytes));
}

static std::vector<float> downsample_24k_to_16k(const std::vector<float>& pcm24) {
    if (pcm24.empty()) return {};
    const size_t n16 = static_cast<size_t>(std::llround(static_cast<double>(pcm24.size()) * 16000.0 / 24000.0));
    std::vector<float> out(n16, 0.0f);
    for (size_t i = 0; i < n16; ++i) {
        const double src_f = static_cast<double>(i) * 1.5;
        const size_t i0 = std::min(pcm24.size() - 1, static_cast<size_t>(src_f));
        const size_t i1 = std::min(pcm24.size() - 1, i0 + 1);
        const float frac = static_cast<float>(src_f - static_cast<double>(i0));
        out[i] = pcm24[i0] * (1.0f - frac) + pcm24[i1] * frac;
    }
    return out;
}

static void print_proc_mem(const char* label) {
    long long rss_kb = 0, swap_kb = 0, hwm_kb = 0;
    if (FILE* f = std::fopen("/proc/self/status", "r")) {
        char line[256];
        while (std::fgets(line, sizeof(line), f)) {
            if (std::strncmp(line, "VmRSS:", 6) == 0) std::sscanf(line + 6, "%lld", &rss_kb);
            else if (std::strncmp(line, "VmSwap:", 7) == 0) std::sscanf(line + 7, "%lld", &swap_kb);
            else if (std::strncmp(line, "VmHWM:", 6) == 0) std::sscanf(line + 6, "%lld", &hwm_kb);
        }
        std::fclose(f);
    }
    std::cout << "[mem:" << label << "] rss=" << (rss_kb / 1024)
              << "MB hwm=" << (hwm_kb / 1024)
              << "MB swap=" << (swap_kb / 1024) << "MB\n";
}

// Single-channel 16-bit PCM at 16 kHz only. Never benchmark a partial read or silently resample/stereo-strip.
static std::vector<float> read_pcm(const std::string& path) {
    std::ifstream f(path, std::ios::binary | std::ios::ate);
    const auto size = f.tellg();
    const std::string reason = "invalid/truncated 16k mono PCM16 WAV: " + path;
    require(f && size >= 12, reason);
    f.seekg(0);
    unsigned char h[12];
    require(static_cast<bool>(f.read(reinterpret_cast<char*>(h), 12)) &&
            !std::memcmp(h, "RIFF", 4) && !std::memcmp(h+8, "WAVE", 4), reason);
    const uint64_t end = uint64_t(le32(h+4)) + 8;
    require(end <= static_cast<uint64_t>(size) && end >= 12, reason);
    bool supported_format = false;
    uint64_t pos = 12;
    while (pos+8 <= end) {
        require(static_cast<bool>(f.read(reinterpret_cast<char*>(h), 8)), reason);
        pos += 8;
        const uint32_t bytes = le32(h+4);
        const uint64_t padded = uint64_t(bytes)+(bytes%2);
        require(padded <= end-pos, reason);
        if (!std::memcmp(h,"fmt ",4)) {
            unsigned char fmt[16];
            require(bytes >= 16 && static_cast<bool>(f.read(reinterpret_cast<char*>(fmt), 16)), reason);
            supported_format = le16(fmt)==1 && le16(fmt+2)==1 && le32(fmt+4)==16000 &&
                               le16(fmt+12)==2 && le16(fmt+14)==16;
        } else if (!std::memcmp(h,"data",4)) {
            require(supported_format && bytes >= 2 && bytes%2 == 0 && bytes <= 128u*1024*1024, reason);
            std::vector<unsigned char> raw(bytes);
            require(static_cast<bool>(f.read(reinterpret_cast<char*>(raw.data()), bytes)), reason);
            std::vector<float> pcm(bytes/2);
            for (size_t i=0; i<pcm.size(); ++i) {
                const int v=le16(raw.data()+2*i);
                pcm[i]=static_cast<float>(v >= 32768 ? v-65536 : v)/32768.0f;
            }
            return pcm;
        }
        pos += padded;
        f.seekg(static_cast<std::streamoff>(pos));
    }
    throw std::runtime_error(reason);
}

int main(int argc, char** argv) {
    try {
        offline_ai::register_ohos_platform_hooks();
        require(argc >= 2, "expected --probe, --qwen3asr, --qwen3asr-stream, --mt, --campp, --qwen3tts, or --3llm");
        const std::string mode(argv[1]);
        std::string error;
        if (mode == "--probe" && argc == 2) {
            auto dev = offline_ai::NnrtOmcRunner::probe_hiai_device();
            std::cout << "NNRt=" << (dev.available ? dev.device_name : "unavailable")
                      << " ORT=" << offline_ai::OrtDynRunner::is_library_available() << '\n';
        } else if (mode == "--qwen3asr" && argc >= 5) {
            offline_ai::Qwen3AsrEngine asr;
            if (!asr.init(argv[2], argv[3], 4, 4, error)) throw std::runtime_error("Qwen3-ASR init: " + error);
            for (int i = 4; i < argc; ++i) {
                const auto pcm = read_pcm(argv[i]);
                const auto r = asr.recognize(pcm.data(), pcm.size(), "auto", "", {});
                require(r.error.empty() && !r.text.empty(),
                        "Qwen3-ASR produced no transcript for " + std::string(argv[i]) + ": " + r.error);
                std::cout << "qwen3asr wav=" << argv[i] << " samples=" << pcm.size() << " backend=" << r.backend
                          << " encoder_ms=" << r.encoder_ms << " prefill_ms=" << r.prefill_ms
                          << " decode_ms=" << r.decode_ms << " gen_tokens=" << r.gen_tokens
                          << " total_ms=" << r.latency_ms << " lang=" << r.language
                          << " text=" << r.text << '\n';
            }
        } else if (mode == "--qwen3asr-stream" && argc >= 5) {
            offline_ai::Qwen3AsrEngine asr;
            if (!asr.init(argv[2], argv[3], 4, 4, error)) throw std::runtime_error("Qwen3-ASR init: " + error);
            for (int i = 4; i < argc; ++i) {
                const auto pcm = read_pcm(argv[i]);
                const auto steps = asr.benchmark_streaming_sim(pcm.data(), pcm.size(), "auto", "", 2.0, 2, 5);
                require(!steps.empty() && steps.back().error.empty() && !steps.back().full_text.empty(),
                        "Qwen3-ASR stream produced no transcript for " + std::string(argv[i]));
                for (const auto& s : steps) {
                    std::cout << "qwen3asr_stream wav=" << argv[i] << " step=" << s.step_index
                              << " audio_s=" << s.audio_sec << " cached_aud_tok=" << s.cached_audio_tokens
                              << " cached_kv=" << s.cached_kv_tokens << " enc_ms=" << s.encoder_ms
                              << " pf_ms=" << s.prefill_ms << " dec_ms=" << s.decode_ms
                              << " total_ms=" << s.total_ms << " lang=" << s.language
                              << " stable=\"" << s.stable_text << "\" unstable=\"" << s.unstable_text << "\"\n";
                }
            }
        } else if (mode == "--mt" && argc == 3) {
            offline_ai::TranslatorEngine mt;
            if (!mt.init(argv[2],4,4,1024,error)) throw std::runtime_error("MT init: "+error);
            const auto r = mt.translate("Translate into Chinese, returning only the translation: Good morning everyone.",0,128,{});
            require(r.error.empty() && !r.text.empty(), "MT produced no translation: "+r.error);
            std::cout << "mt backend=" << r.backend << " prefill_ms=" << r.prefill_ms << " decode_ms=" << r.decode_ms
                      << " gen_tokens=" << r.gen_tokens << " total_ms=" << r.total_ms << " text=" << r.text << '\n';
        } else if (mode == "--campp" && argc == 4) {
            const auto pcm = read_pcm(argv[3]);
            offline_ai::CamppEngine speaker;
            if (!speaker.init(argv[2],"",false,2,error)) throw std::runtime_error("CAM++ init: "+error);
            const int hop=160;
            std::vector<uint8_t> clean((pcm.size()+hop-1)/hop, 1);
            const auto r=speaker.extract_masked(pcm.data(),pcm.size(),clean.data(),clean.size(),hop,16000);
            require(r.error.empty() && !r.embedding.empty(), "CAM++ produced no embedding: "+r.error);
            std::cout << "campp backend=" << r.backend << " latency_ms=" << r.latency_ms << " embedding_dim=" << r.embedding.size() << '\n';
        } else if (mode == "--qwen3tts" && argc >= 7) {
            const std::string dir = argv[2];
            const std::string out_wav = argv[3];
            const std::string lang = argv[4];
            const std::string speaker = argv[5];
            const std::string text = argv[6];
            std::string talker_file = "qwen3_tts_talker_q4_k_m.gguf";
            std::string cp_file = "qwen3_tts_cp_q4_k_m.gguf";
            std::string dec_file = "qwen3_tts_decoder_dyn.onnx";
            std::string omc_file = "";
            int threads = 4;
            offline_ai::Qwen3TtsOptions opts;
            for (int i = 7; i < argc; ++i) {
                const std::string a = argv[i];
                if (a == "--greedy") { opts.do_sample = false; opts.subtalker_do_sample = false; }
                else if (a == "--talker" && i + 1 < argc) talker_file = argv[++i];
                else if (a == "--cp" && i + 1 < argc) cp_file = argv[++i];
                else if (a == "--decoder" && i + 1 < argc) dec_file = argv[++i];
                else if (a == "--omc" && i + 1 < argc) omc_file = argv[++i];
                else if (a == "--threads" && i + 1 < argc) threads = std::stoi(argv[++i]);
                else if (a == "--max-frames" && i + 1 < argc) opts.max_frames = std::stoi(argv[++i]);
            }
            print_proc_mem("before_tts_init");
            const auto ti0 = std::chrono::steady_clock::now();
            offline_ai::Qwen3TtsEngine tts;
            const bool ok = tts.init(
                dir + "/" + talker_file,
                dir + "/" + cp_file,
                dir + "/qwen3_tts_tables.bin",
                dir + "/" + dec_file,
                dir + "/vocab.json",
                dir + "/merges.txt",
                threads, threads, threads,
                error,
                omc_file.empty() ? "" : (dir + "/" + omc_file)
            );
            require(ok, "Qwen3-TTS init: " + error);
            const int64_t init_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                std::chrono::steady_clock::now() - ti0
            ).count();
            print_proc_mem("after_tts_init");

            std::vector<float> all_pcm;
            int chunk_count = 0;
            const auto r = tts.synthesize_stream(
                text, lang, speaker, opts,
                [&](const float* pcm, size_t n, int cidx, bool is_final) -> bool {
                    if (pcm && n > 0) {
                        all_pcm.insert(all_pcm.end(), pcm, pcm + n);
                        ++chunk_count;
                    }
                    (void)cidx; (void)is_final;
                    return true;
                },
                nullptr,
                true
            );
            require(r.error.empty() && !all_pcm.empty(), "Qwen3-TTS synth failed: " + r.error);
            print_proc_mem("after_tts_synth");

            write_wav_pcm16(out_wav, all_pcm, 24000);
            const auto pcm16k = downsample_24k_to_16k(all_pcm);
            write_wav_pcm16(out_wav + ".16k.wav", pcm16k, 16000);

            const double audio_s = static_cast<double>(all_pcm.size()) / 24000.0;
            const double rtf = audio_s > 0.0 ? (static_cast<double>(r.total_ms) / 1000.0) / audio_s : 0.0;
            std::cout << "qwen3tts backend=\"" << r.backend << "\" init_ms=" << init_ms
                      << " text_tok=" << r.text_tokens << " frames=" << r.num_frames
                      << " chunks=" << chunk_count << " audio_s=" << audio_s
                      << " ttfa_ms=" << r.first_chunk_ms
                      << " pf_ms=" << r.prefill_ms << " talker_ms=" << r.talker_ms
                      << " cp_ms=" << r.code_predictor_ms << " dec_ms=" << r.decoder_ms
                      << " total_ms=" << r.total_ms << " rtf=" << rtf << "\n";
            if (r.codes.size() >= 64) {
                std::cout << "first4_c0=[" << r.codes[0] << "," << r.codes[16]
                          << "," << r.codes[32] << "," << r.codes[48] << "]\n";
            }
        } else if (mode == "--3llm" && argc >= 7) {
            const std::string asr_enc = argv[2];
            const std::string asr_gguf = argv[3];
            const std::string mt_gguf = argv[4];
            const std::string tts_dir = argv[5];
            const std::string sample_wav = argv[6];

            print_proc_mem("start");
            offline_ai::Qwen3AsrEngine asr;
            require(asr.init(asr_enc, asr_gguf, 4, 4, error), "ASR init: " + error);
            print_proc_mem("after_asr");

            offline_ai::TranslatorEngine mt;
            require(mt.init(mt_gguf, 4, 4, 512, error), "MT init: " + error);
            print_proc_mem("after_asr_mt");

            offline_ai::Qwen3TtsEngine tts;
            require(tts.init(
                tts_dir + "/qwen3_tts_talker_q4_k_m.gguf",
                tts_dir + "/qwen3_tts_cp_q4_k_m.gguf",
                tts_dir + "/qwen3_tts_tables.bin",
                tts_dir + "/qwen3_tts_decoder_dyn.onnx",
                tts_dir + "/vocab.json",
                tts_dir + "/merges.txt",
                4, 4, 4, error
            ), "TTS init: " + error);
            print_proc_mem("after_3llm_loaded");

            // End-to-end ASR -> MT -> TTS test
            const auto pcm = read_pcm(sample_wav);
            const auto ar = asr.recognize(pcm.data(), pcm.size(), "auto", "", {});
            require(ar.error.empty() && !ar.text.empty(), "3LLM ASR failed: " + ar.error);
            std::cout << "[3llm:asr] total_ms=" << ar.latency_ms << " text=" << ar.text << "\n";

            const auto mr = mt.translate("Translate into Chinese, returning only the translation: " + ar.text, 0, 128, {});
            require(mr.error.empty() && !mr.text.empty(), "3LLM MT failed: " + mr.error);
            std::cout << "[3llm:mt] total_ms=" << mr.total_ms << " text=" << mr.text << "\n";

            offline_ai::Qwen3TtsOptions opts;
            opts.do_sample = false;
            opts.subtalker_do_sample = false;
            const auto tr = tts.synthesize_stream(mr.text, "chinese", "vivian", opts, nullptr);
            require(tr.error.empty() && !tr.pcm.empty(), "3LLM TTS failed: " + tr.error);
            const double audio_s = static_cast<double>(tr.pcm.size()) / 24000.0;
            std::cout << "[3llm:tts] frames=" << tr.num_frames << " audio_s=" << audio_s
                      << " ttfa_ms=" << tr.first_chunk_ms << " total_ms=" << tr.total_ms
                      << " rtf=" << ((tr.total_ms / 1000.0) / std::max(0.01, audio_s)) << "\n";
            print_proc_mem("after_3llm_e2e");
        } else {
            throw std::runtime_error("usage: --probe | --qwen3asr ... | --qwen3asr-stream ... | --mt ... | --campp ... | --qwen3tts ... | --3llm ...");
        }
        std::cout << "BENCH_OK " << mode << '\n';
        return 0;
    } catch (const std::exception& e) {
        std::cerr << "BENCH_FAILED: " << e.what() << '\n';
        return 1;
    }
}
