"""PC Phase 0 核心逻辑单元测试（无需下载大模型，纯 Python 即可运行）。"""

from __future__ import annotations

from pathlib import Path
import sys
import unittest
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from config import HyMt3Config, SpeakerConfig
from engines.translator import HyMt3ContextWindow, HyMt3Translator, build_hymt3_prompt
from engines.tts import split_clauses_for_streaming
from engines.vad_asr_diar import (
    SpeakerRole,
    cosine_similarity,
    decide_speaker,
    parse_sensevoice_output,
)


class TestSpeakerDecision(unittest.TestCase):
    def setUp(self) -> None:
        self.cfg = SpeakerConfig(enabled=True, high_threshold=0.55, low_threshold=0.40, min_duration_for_sv_s=0.80)

    def test_high_confidence_self_skips_translation(self) -> None:
        dec = decide_speaker("en", "zh", 2.5, similarity=0.72, cfg=self.cfg)
        self.assertEqual(dec.role, SpeakerRole.SELF)
        self.assertFalse(dec.should_translate)

    def test_gray_zone_uses_lid_to_resolve(self) -> None:
        dec_self = decide_speaker("zh", "zh", 2.0, similarity=0.48, cfg=self.cfg)
        self.assertEqual(dec_self.role, SpeakerRole.SELF)
        self.assertFalse(dec_self.should_translate)

        dec_other = decide_speaker("en", "zh", 2.0, similarity=0.48, cfg=self.cfg)
        self.assertEqual(dec_other.role, SpeakerRole.OTHER)
        self.assertTrue(dec_other.should_translate)

    def test_low_similarity_foreign_translates(self) -> None:
        dec = decide_speaker("ja", "zh", 3.0, similarity=0.18, cfg=self.cfg)
        self.assertEqual(dec.role, SpeakerRole.OTHER)
        self.assertTrue(dec.should_translate)

    def test_low_similarity_same_language_skips(self) -> None:
        dec = decide_speaker("zh", "zh", 3.0, similarity=0.18, cfg=self.cfg)
        self.assertEqual(dec.role, SpeakerRole.OTHER)
        self.assertFalse(dec.should_translate)

    def test_fallback_lid_when_unregistered(self) -> None:
        dec_self = decide_speaker("zh", "zh", 2.0, similarity=None, cfg=self.cfg)
        self.assertFalse(dec_self.should_translate)
        dec_other = decide_speaker("en", "zh", 2.0, similarity=None, cfg=self.cfg)
        self.assertTrue(dec_other.should_translate)

    def test_cosine_similarity(self) -> None:
        v1 = np.array([1.0, 0.0, 0.0], dtype=np.float32)
        v2 = np.array([1.0, 0.0, 0.0], dtype=np.float32)
        v3 = np.array([0.0, 1.0, 0.0], dtype=np.float32)
        self.assertAlmostEqual(cosine_similarity(v1, v2), 1.0, places=5)
        self.assertAlmostEqual(cosine_similarity(v1, v3), 0.0, places=5)


class TestSenseVoiceAndHyMt3(unittest.TestCase):
    def test_parse_sensevoice_tags(self) -> None:
        res = parse_sensevoice_output("<|en|><|NEUTRAL|><|Speech|>Hello world!")
        self.assertEqual(res.lang, "en")
        self.assertEqual(res.text, "Hello world!")

    def test_hymt3_official_prompt_and_context_expiry(self) -> None:
        p0 = build_hymt3_prompt("Hello", "zh")
        self.assertIn("将以下文本翻译为中文", p0)
        self.assertNotIn("【背景信息】", p0)

        ctx = HyMt3ContextWindow(max_turns=2, max_chars=260, expire_s=60.0)
        ctx.append("Hi", "你好", now=100.0)
        bg = ctx.build_background(now=120.0)
        self.assertIn("原文：Hi", bg)
        p1 = build_hymt3_prompt("How are you?", "zh", bg)
        self.assertIn("【背景信息】", p1)
        self.assertIn("【待翻译文本】", p1)

        # 超过 60 秒自动清空上下文
        self.assertEqual(ctx.build_background(now=165.0), "")

    def test_mock_translator_pipeline(self) -> None:
        tr = HyMt3Translator(HyMt3Config(backend="mock"))
        out, ms = tr.translate("Good morning", "zh")
        self.assertIn("Good morning", out)
        self.assertGreaterEqual(ms, 0.0)

    def test_clause_splitter_merges_short_fragments(self) -> None:
        clauses = split_clauses_for_streaming("大家好，这款离线同声传译软件完全在您的设备上运行，既保护隐私，又不需要联网。")
        self.assertGreaterEqual(len(clauses), 2)
        self.assertTrue(all(len(c) >= 4 for c in clauses))
        self.assertEqual("".join(clauses), "大家好，这款离线同声传译软件完全在您的设备上运行，既保护隐私，又不需要联网。")


if __name__ == "__main__":
    unittest.main()
