"""
端侧离线 TTS 模块（基于实测听感与速度定型）：
- 主力：MeloTTS (vits-melo-tts-zh_en, FP32 44.1kHz) —— 中文断句自然、温润不刺耳、原生中英混读
  + 子句流式合成（按标点切分，首短句 ~400-600ms 即出声，后台无缝续播后续子句）
- 兜底：Matcha-TTS (zh-baker) + Vocos-22kHz (FP32) —— 极速低功耗（RTF ~0.04），用于高温/高并发降级
"""

from __future__ import annotations

import os
from pathlib import Path
import re
import time
from typing import Iterator, Optional
import numpy as np

from config import AppConfig


def _c_path(p: Path) -> str:
    try:
        rel = os.path.relpath(str(p), os.getcwd())
        if not rel.startswith(".."):
            return rel.replace("\\", "/")
    except ValueError:
        pass
    return str(p)


_CLAUSE_SPLIT_RE = re.compile(r"(?<=[，。！？；,;!?、\n])")


def split_clauses_for_streaming(text: str, min_chars: int = 6) -> list[str]:
    """
    将整句按中英文标点切分为短子句用于流式边合边播：
    - 避免把极短的 1–3 字单独拆开导致韵律碎裂
    - 确保首子句足够短（通常 6–14 字），显著降低首音延迟（TTFA）
    """
    raw = [seg.strip() for seg in _CLAUSE_SPLIT_RE.split(text.strip()) if seg.strip()]
    if not raw:
        return []
    merged: list[str] = []
    for seg in raw:
        if merged and len(merged[-1]) < min_chars:
            merged[-1] += seg
        else:
            merged.append(seg)
    if len(merged) > 1 and len(merged[-1]) < 4:
        merged[-2] += merged.pop()
    return merged


class SherpaTtsEngine:
    """MeloTTS (44.1kHz) 主力 + Matcha-TTS/Vocos (22kHz) 极速兜底。"""

    def __init__(self, cfg: AppConfig):
        import sherpa_onnx

        self._sherpa = sherpa_onnx
        self.cfg = cfg
        self.melotts = self._load_melotts()
        self.matcha_fallback = self._load_matcha_fallback()

    def _load_melotts(self):
        d = self.cfg.paths.melotts_dir
        model = d / "model.onnx"
        tokens = d / "tokens.txt"
        lexicon = d / "lexicon.txt"
        if not (model.exists() and tokens.exists()):
            return None

        rule_fsts = [
            _c_path(p)
            for p in [d / "phone.fst", d / "date.fst", d / "number.fst", d / "new_heteronym.fst"]
            if p.exists()
        ]
        tts_cfg = self._sherpa.OfflineTtsConfig(
            model=self._sherpa.OfflineTtsModelConfig(
                vits=self._sherpa.OfflineTtsVitsModelConfig(
                    model=_c_path(model),
                    lexicon=_c_path(lexicon) if lexicon.exists() else "",
                    tokens=_c_path(tokens),
                ),
                provider="cpu",
                debug=False,
                num_threads=max(self.cfg.num_threads, 6),
            ),
            rule_fsts=",".join(rule_fsts),
            max_num_sentences=1,
        )
        if not tts_cfg.validate():
            return None
        return self._sherpa.OfflineTts(tts_cfg)

    def _load_matcha_fallback(self):
        d = self.cfg.paths.matcha_dir
        acoustic = d / "model-steps-3.onnx"
        vocoder = d / "vocos-22khz-univ.onnx"
        tokens = d / "tokens.txt"
        lexicon = d / "lexicon.txt"
        if not (acoustic.exists() and vocoder.exists() and tokens.exists()):
            return None

        rule_fsts = [
            _c_path(p)
            for p in [d / "phone.fst", d / "date.fst", d / "number.fst"]
            if p.exists()
        ]
        tts_cfg = self._sherpa.OfflineTtsConfig(
            model=self._sherpa.OfflineTtsModelConfig(
                matcha=self._sherpa.OfflineTtsMatchaModelConfig(
                    acoustic_model=_c_path(acoustic),
                    vocoder=_c_path(vocoder),
                    lexicon=_c_path(lexicon) if lexicon.exists() else "",
                    tokens=_c_path(tokens),
                ),
                provider="cpu",
                debug=False,
                num_threads=self.cfg.num_threads,
            ),
            rule_fsts=",".join(rule_fsts),
            max_num_sentences=1,
        )
        if not tts_cfg.validate():
            return None
        return self._sherpa.OfflineTts(tts_cfg)

    def _pick_engine(self, force_fallback: bool):
        use_fallback = force_fallback or self.cfg.use_fallback_tts
        engine = self.matcha_fallback if use_fallback else self.melotts
        return engine or self.melotts or self.matcha_fallback

    def synthesize(
        self, text: str, lang: str = "zh", force_fallback: bool = False, speed: float = 1.05
    ) -> tuple[Optional[np.ndarray], int, float]:
        """整句一次性合成，返回 (samples_float32, sample_rate, latency_ms)。"""
        t0 = time.perf_counter()
        engine = self._pick_engine(force_fallback)
        if engine is None or not text.strip():
            return None, 44100, 0.0
        audio = engine.generate(text.strip(), sid=0, speed=speed)
        latency_ms = (time.perf_counter() - t0) * 1000.0
        return np.array(audio.samples, dtype=np.float32), int(audio.sample_rate), latency_ms

    def synthesize_stream(
        self, text: str, lang: str = "zh", force_fallback: bool = False, speed: float = 1.05
    ) -> Iterator[tuple[np.ndarray, int, float, str]]:
        """
        子句流式生成器：逐短句产出 (samples, sample_rate, chunk_latency_ms, clause_text)，
        首短句产出后即可立即送入播放队列，大幅压低端到端首音延迟（TTFA）。
        """
        engine = self._pick_engine(force_fallback)
        if engine is None:
            return
        for clause in split_clauses_for_streaming(text):
            t0 = time.perf_counter()
            audio = engine.generate(clause, sid=0, speed=speed)
            ms = (time.perf_counter() - t0) * 1000.0
            samples = np.array(audio.samples, dtype=np.float32)
            if samples.size > 0:
                yield samples, int(audio.sample_rate), ms, clause
