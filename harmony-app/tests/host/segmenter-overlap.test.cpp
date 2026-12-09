// c++ -std=c++17 segmenter-overlap.test.cpp ../../entry/src/main/cpp/segmenter_engine.cpp -ldl -o /tmp/seg-test
#include "../../entry/src/main/cpp/segmenter_engine.h"
#include <algorithm>
#include <cassert>
#include <cmath>
#include <vector>
int main() {
    // Model's native 10s output, 100ms per frame. Speaker A is always talking;
    // one spurious B frame must vanish; a full second of real B must remain.
    for (int classes : {3, 7}) {
        for (int run : {1, 10}) {
            std::vector<float> logits(100 * classes, 0.0f);
            for (int f = 0; f < 100; ++f) {
                bool overlap = f >= 20 && f < 20 + run;
                if (classes == 7) logits[f * classes + (overlap ? 4 : 1)] = 1.0f;
                else {
                    logits[f * classes] = 1.0f;
                    logits[f * classes + 1] = overlap ? 1.0f : 0.0f;
                }
            }
            auto r = offline_ai::LocalSegmenterEngine::postprocess_logits(logits,100,classes,160000,16000,false);
            assert(r.error.empty() && r.turns.size() == 1);
            auto &turn = r.turns.front();
            assert(turn.local_speaker == 0 && turn.clean_mask.size() == 100);
            const int real = run == 1 ? 0 : run;
            assert(std::count(turn.clean_mask.begin(), turn.clean_mask.end(), 0) == real);
            assert(std::abs(turn.clean_duration_sec - (100-real)*0.1) < 1e-6);
            assert(std::abs(turn.overlap_ratio - real/100.0) < 1e-6);
        }
    }
}
