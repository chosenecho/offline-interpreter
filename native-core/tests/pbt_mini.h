#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <functional>
#include <iostream>
#include <sstream>
#include <stdexcept>
#include <string>
#include <vector>

namespace pbt {

// Deterministic SplitMix64 PRNG for reproducible property-based testing.
class Rng {
public:
    explicit Rng(uint64_t seed) : state_(seed) {}

    uint64_t next_u64() {
        uint64_t z = (state_ += 0x9e3779b97f4a7c15ULL);
        z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ULL;
        z = (z ^ (z >> 27)) * 0x94d049bb133111ebULL;
        return z ^ (z >> 31);
    }

    bool coin(double p_true = 0.5) {
        return next_double(0.0, 1.0) < p_true;
    }

    int next_int(int lo, int hi) {
        if (hi <= lo) return lo;
        const uint64_t span = static_cast<uint64_t>(hi - lo) + 1ULL;
        return lo + static_cast<int>(next_u64() % span);
    }

    size_t next_size(size_t lo, size_t hi) {
        if (hi <= lo) return lo;
        const uint64_t span = static_cast<uint64_t>(hi - lo) + 1ULL;
        return lo + static_cast<size_t>(next_u64() % span);
    }

    double next_double(double lo, double hi) {
        const double u = static_cast<double>(next_u64() >> 11) * (1.0 / 9007199254740992.0);
        return lo + u * (hi - lo);
    }

    float next_float(float lo, float hi) {
        return static_cast<float>(next_double(static_cast<double>(lo), static_cast<double>(hi)));
    }

    template <typename T>
    const T& pick(const std::vector<T>& items) {
        return items[next_size(0, items.size() - 1)];
    }

    std::vector<float> unit_vector(size_t dim) {
        std::vector<float> v(dim, 0.0f);
        double sq = 0.0;
        for (size_t i = 0; i < dim; ++i) {
            v[i] = next_float(-1.0f, 1.0f);
            sq += static_cast<double>(v[i]) * v[i];
        }
        if (sq < 1e-12) {
            v[0] = 1.0f;
            return v;
        }
        const double inv = 1.0 / std::sqrt(sq);
        for (float& x : v) x = static_cast<float>(x * inv);
        return v;
    }

    std::vector<float> perturbed_unit_vector(const std::vector<float>& base, float noise_scale) {
        std::vector<float> v = base;
        double sq = 0.0;
        for (float& x : v) {
            x += next_float(-noise_scale, noise_scale);
            sq += static_cast<double>(x) * x;
        }
        const double inv = (sq > 1e-12) ? (1.0 / std::sqrt(sq)) : 1.0;
        for (float& x : v) x = static_cast<float>(x * inv);
        return v;
    }

    // Generate valid mixed UTF-8 (ASCII + Chinese + Japanese + Emoji + punctuation)
    std::string mixed_utf8(size_t min_cps, size_t max_cps) {
        static const std::vector<std::string> kPool = {
            "a", "b", "c", "x", "y", "z", "A", "E", " ", "0", "3", "5", "9",
            ".", ",", "?", "!", "%", "-", "'", ":",
            "\xE4\xBD\xA0", "\xE5\xA5\xBD", "\xE4\xB8\xAD", "\xE6\x96\x87",
            "\xE6\xB5\x8B", "\xE8\xAF\x95", "\xE3\x80\x82", "\xEF\xBC\x8C",
            "\xEF\xBC\x9F", "\xEF\xBC\x81", "\xE3\x81\x82", "\xE3\x82\xA2",
            "\xF0\x9F\x98\x80", "\xF0\x9F\x8E\x99"
        };
        const size_t n = next_size(min_cps, max_cps);
        std::string out;
        out.reserve(n * 3);
        for (size_t i = 0; i < n; ++i) {
            out += pick(kPool);
        }
        return out;
    }

    std::string raw_bytes(size_t min_len, size_t max_len) {
        const size_t n = next_size(min_len, max_len);
        std::string out(n, '\0');
        for (size_t i = 0; i < n; ++i) {
            out[i] = static_cast<char>(next_int(0, 255));
        }
        return out;
    }

private:
    uint64_t state_;
};

struct PropertyFailure : public std::runtime_error {
    explicit PropertyFailure(const std::string& msg) : std::runtime_error(msg) {}
};

inline uint64_t resolve_base_seed() {
    if (const char* env = std::getenv("PBT_SEED")) {
        if (env[0] != '\0') {
            return static_cast<uint64_t>(std::strtoull(env, nullptr, 10));
        }
    }
    return 0x5EED20261211ULL;
}

inline int resolve_scale_trials(int default_trials) {
    if (const char* env = std::getenv("PBT_TRIALS")) {
        const int v = std::atoi(env);
        if (v > 0) return v;
    }
    return default_trials;
}

// ddmin-style sequence shrinker: reduces a failing vector<T> to a minimal failing subsequence.
template <typename T, typename Pred>
std::vector<T> shrink_sequence(const std::vector<T>& failing, Pred fails) {
    std::vector<T> cur = failing;
    size_t chunk = std::max<size_t>(1, cur.size() / 2);
    while (!cur.empty() && chunk > 0) {
        bool shrunk = false;
        for (size_t i = 0; i < cur.size(); i += chunk) {
            std::vector<T> cand;
            cand.reserve(cur.size());
            const size_t end = std::min(cur.size(), i + chunk);
            cand.insert(cand.end(), cur.begin(), cur.begin() + static_cast<ptrdiff_t>(i));
            cand.insert(cand.end(), cur.begin() + static_cast<ptrdiff_t>(end), cur.end());
            if (fails(cand)) {
                cur = std::move(cand);
                shrunk = true;
                break;
            }
        }
        if (!shrunk) {
            if (chunk == 1) break;
            chunk /= 2;
        } else {
            chunk = std::min(chunk, std::max<size_t>(1, cur.size() / 2));
        }
    }
    return cur;
}

inline void check_prop(bool cond, const char* expr, const std::string& detail = "") {
    if (!cond) {
        std::ostringstream oss;
        oss << "Property violated: " << expr;
        if (!detail.empty()) oss << " | " << detail;
        throw PropertyFailure(oss.str());
    }
}

#define PBT_CHECK(cond) ::pbt::check_prop((cond), #cond)
#define PBT_CHECK_MSG(cond, msg) ::pbt::check_prop((cond), #cond, (msg))

inline void run_property(
    const char* name,
    int default_trials,
    const std::function<void(Rng&, int trial)>& prop_fn
) {
    const uint64_t base_seed = resolve_base_seed();
    const int trials = resolve_scale_trials(default_trials);
    // Mix property name hash into seed so each property explores independent space.
    uint64_t name_hash = 1469598103934665603ULL;
    for (const char* p = name; *p; ++p) {
        name_hash ^= static_cast<unsigned char>(*p);
        name_hash *= 1099511628211ULL;
    }
    for (int t = 0; t < trials; ++t) {
        const uint64_t trial_seed = base_seed ^ name_hash ^ (static_cast<uint64_t>(t) * 0x9e3779b97f4a7c15ULL);
        Rng rng(trial_seed);
        try {
            prop_fn(rng, t);
        } catch (const std::exception& e) {
            std::cerr << "[FAIL] " << name << " (trial=" << t
                      << ", PBT_SEED=" << base_seed
                      << ", trial_seed=" << trial_seed << "): " << e.what() << "\n";
            std::exit(1);
        }
    }
    std::cout << "[PASS] " << name << " (" << trials << " trials, seed=" << base_seed << ")" << std::endl;
}

}  // namespace pbt
