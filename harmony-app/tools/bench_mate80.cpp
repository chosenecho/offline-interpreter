// Exercise the *same* engines (and prompt/cache implementation) as the HAP, not a second inference stack.
// --probe | --qwen3asr encoder.onnx decoder.gguf sample.wav [...] | --qwen3asr-stream ... | --mt model.gguf | --campp model.onnx sample.wav
#include "offline_ai/qwen3asr_engine.h"
#include "offline_ai/translator_engine.h"
#include "offline_ai/campp_engine.h"
#include "ohos_platform_hooks.h"

#include <cstdint>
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
        require(argc >= 2, "expected --probe, --qwen3asr, --qwen3asr-stream, --mt or --campp");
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
            if (!mt.init(argv[2],4,6,1024,error)) throw std::runtime_error("MT init: "+error);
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
        } else {
            throw std::runtime_error("usage: --probe | --qwen3asr encoder.onnx decoder.gguf sample.wav [...] | --qwen3asr-stream encoder.onnx decoder.gguf sample.wav [...] | --mt model.gguf | --campp model.onnx sample.wav");
        }
        std::cout << "BENCH_OK " << mode << '\n';
        return 0;
    } catch (const std::exception& e) {
        std::cerr << "BENCH_FAILED: " << e.what() << '\n';
        return 1;
    }
}
