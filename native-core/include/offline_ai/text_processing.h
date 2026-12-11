#pragma once

#include <optional>
#include <string>
#include <vector>

namespace offline_ai {

std::string detect_text_language(const std::string& text, const std::string& locked_lang = "auto");
std::string map_qwen3_language_to_code(const std::string& lang_name);
std::string language_display_name(const std::string& lang_code);
std::string normalize_source_lang_lock(const std::string& raw);

class TextNormalizer {
public:
    static std::string normalize(const std::string& text, const std::string& lang_code);
    static std::string read_number_zh(const std::string& num);
    static std::string read_integer_zh(const std::string& digits);
};

class ClauseSplitter {
public:
    static std::vector<std::string> split_for_streaming(const std::string& text, int min_chars = 6);
};

class HyMtPromptBuilder {
public:
    static std::string build_direct_prompt(const std::string& source_text, const std::string& target_lang_code);
    static bool has_echoed_prompt(const std::string& raw_output);
    static std::string sanitize_output(const std::string& raw_output);
};

enum class SpeakerRole { Self, Other };
enum class LanguageBasis { Manual, Model, Script, Tentative, Unknown };

struct SensitivityConfig {
    std::string id = "STANDARD";
    float high_threshold = 0.55f;
    float low_threshold = 0.40f;
    static SensitivityConfig from_id(const std::string& id);
};

struct RoutingDecision {
    SpeakerRole role = SpeakerRole::Other;
    std::optional<float> similarity;
    std::string reason;
    bool should_translate = true;
};

class RoutingPolicy {
public:
    static RoutingDecision decide(
        const std::string& detected_lang, LanguageBasis lang_basis, float clean_duration_sec,
        std::optional<float> self_similarity, const std::string& target_lang_code,
        bool voiceprint_active, const SensitivityConfig& sensitivity);
    static RoutingDecision decide_from_fields(
        const std::string& detected_lang, const std::string& target_lang_code, float clean_duration_sec,
        std::optional<float> similarity, bool voiceprint_enabled,
        const SensitivityConfig& sensitivity, bool language_trusted = true);
};

}  // namespace offline_ai
