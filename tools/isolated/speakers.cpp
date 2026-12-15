#include "offline_ai/speaker_clusterer.h"
#include "offline_ai/transcript_assembler.h"
#include <cassert>
#include <iostream>

using namespace offline_ai;

int main() {
    SpeakerClusterer speakers(6, 1.2f, 0.58f, 0.44f);
    assert(speakers.assign_other_speaker(1, {1, 0, 0, 0}, 2.2f, 0, false).speaker_id == "A");
    assert(speakers.assign_other_speaker(2, {0, 1, 0, 0}, 2.2f, 0, false).speaker_id == "B");
    assert(speakers.rename_speaker("A", "Alex"));
    const auto before = speakers.snapshot();
    assert(!speakers.merge_speakers("Z", "A"));
    assert(speakers.speaker_count() == 2);
    assert(speakers.merge_speakers("B", "A"));
    assert(speakers.speaker_count() == 1);
    assert(speakers.display_name_for("A") == "Alex");

    TranscriptAssembler transcript;
    SubtitleCard first, second;
    first.id = 1;
    first.speaker_id = "B";
    first.original_text = "train";
    SubtitleSentence sentence;
    sentence.speaker_id = "B";
    sentence.source = first.original_text;
    first.sentences.push_back(sentence);
    second.id = 2;
    second.speaker_id = "A";
    transcript.load_records({first, second});
    assert(transcript.apply_speaker_revisions({{"B", "A"}}));
    const auto& rows = transcript.subtitles();
    assert(rows.at(0).speaker_id == "A");
    assert(rows.at(0).sentences.at(0).speaker_id == "A");
    assert(rows.at(0).sentences.at(0).source == "train");
    assert(rows.at(1).speaker_id == "A");
    assert(!transcript.apply_speaker_revisions({{"B", "A"}}));
    speakers.restore(before);
    assert(speakers.speaker_count() == 2);
    assert(speakers.display_name_for("A") == "Alex");
    std::cout << "PASS speaker merge, subtitle and sentence attribution, snapshot restore\n";
}
