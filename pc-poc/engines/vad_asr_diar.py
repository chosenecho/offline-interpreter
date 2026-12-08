"""
sherpa-onnx 端侧语音前端模块：
1. Silero-VAD 整句端点检测（静音 >= 800ms / 最长 15s）
2. 阿里 SenseVoice-Small 多语种识别（中/英/日/韩/粤 + 自带 LID 与标点）
3. 阿里 3D-Speaker (CAM++) 声纹提取与“本人 vs 对方”联合判定
"""

from __future__ import annotations

from dataclasses import dataclass
from enum import Enum
import os
from pathlib import Path
from typing import Optional
import re
import numpy as np

from config import AppConfig, SpeakerConfig


def _c_path(p: Path) -> str:
    try:
        rel = os.path.relpath(str(p), os.getcwd())
        if not rel.startswith(".."):
            return rel.replace("\\", "/")
    except ValueError:
        pass
    return str(p)


class SpeakerRole(str, Enum):
    SELF = "self"
    OTHER = "other"


@dataclass
class AsrResult:
    text: str
    lang: str  # "zh" | "en" | "ja" | "ko" | "yue" | "unknown"
    raw_text: str = ""


@dataclass
class SpeakerDecision:
    role: SpeakerRole
    similarity: Optional[float]
    reason: str
    should_translate: bool


def cosine_similarity(a: np.ndarray, b: np.ndarray) -> float:
    denom = float(np.linalg.norm(a) * np.linalg.norm(b))
    if denom <= 1e-8:
        return 0.0
    return float(np.dot(a, b) / denom)


def decide_speaker(
    detected_lang: str,
    target_lang: str,
    duration_s: float,
    similarity: Optional[float],
    cfg: SpeakerConfig,
) -> SpeakerDecision:
    """
    严格实现 PRD 3.2 节的 CAM++ + LID 联合决策逻辑：
    - 若判定为本人：不翻译不播报，仅保留原文气泡。
    - 若判定为对方：触发 Hy-MT3 翻译与耳机播报。
    """
    # 1. 未注册声纹或关闭声纹过滤 -> 自动降级为 LID 语种过滤
    if not cfg.enabled or similarity is None:
        if detected_lang == target_lang:
            return SpeakerDecision(
                role=SpeakerRole.SELF,
                similarity=similarity,
                reason=f"LID降级判定({detected_lang}==目标语{target_lang})",
                should_translate=False,
            )
        return SpeakerDecision(
            role=SpeakerRole.OTHER,
            similarity=similarity,
            reason=f"LID降级判定({detected_lang}!=目标语{target_lang})",
            should_translate=True,
        )

    # 2. 极短填充词防误触发（< 0.8s 且未达到强异声特征）
    if duration_s < cfg.min_duration_for_sv_s and detected_lang == target_lang:
        return SpeakerDecision(
            role=SpeakerRole.SELF,
            similarity=similarity,
            reason=f"短句({duration_s:.2f}s)+目标语一致防误播",
            should_translate=False,
        )

    # 3. 高置信本人声纹
    if similarity >= cfg.high_threshold:
        return SpeakerDecision(
            role=SpeakerRole.SELF,
            similarity=similarity,
            reason=f"CAM++高置信本人(sim={similarity:.3f}>={cfg.high_threshold})",
            should_translate=False,
        )

    # 4. 灰区 [low, high)：联合 SenseVoice 语种标签裁决
    if similarity >= cfg.low_threshold:
        if detected_lang == target_lang:
            return SpeakerDecision(
                role=SpeakerRole.SELF,
                similarity=similarity,
                reason=f"灰区(sim={similarity:.3f})+LID一致判本人",
                should_translate=False,
            )
        return SpeakerDecision(
            role=SpeakerRole.OTHER,
            similarity=similarity,
            reason=f"灰区(sim={similarity:.3f})+外语({detected_lang})判对方",
            should_translate=True,
        )

    # 5. 低相似度：判定为对方；若对方说的正好就是目标听译语，无需翻译
    if detected_lang == target_lang:
        return SpeakerDecision(
            role=SpeakerRole.OTHER,
            similarity=similarity,
            reason=f"对方发言但语种已为目标语({target_lang})，无需翻译",
            should_translate=False,
        )

    return SpeakerDecision(
        role=SpeakerRole.OTHER,
        similarity=similarity,
        reason=f"CAM++判定对方(sim={similarity:.3f}<{cfg.low_threshold})",
        should_translate=True,
    )


_LANG_TAG_RE = re.compile(r"<\|(zh|en|ja|ko|yue)\|>", re.IGNORECASE)


def parse_sensevoice_output(text: str, lang_hint: str = "") -> AsrResult:
    """解析 sherpa-onnx SenseVoice 输出文本及语种标签。"""
    detected = (lang_hint or "").strip().lower()
    if detected.startswith("<|") and detected.endswith("|>"):
        detected = detected[2:-2]

    match = _LANG_TAG_RE.search(text)
    if match and not detected:
        detected = match.group(1).lower()

    cleaned = re.sub(r"<\|[^|]+\|>", "", text).strip()
    if not detected:
        detected = _heuristic_lang(cleaned)

    return AsrResult(text=cleaned, lang=detected, raw_text=text)


def _heuristic_lang(text: str) -> str:
    if not text:
        return "unknown"
    if re.search(r"[\u3040-\u30ff]", text):
        return "ja"
    if re.search(r"[\uac00-\ud7af]", text):
        return "ko"
    if re.search(r"[\u4e00-\u9fff]", text):
        return "zh"
    if re.search(r"[A-Za-z]", text):
        return "en"
    return "unknown"


class SherpaFrontend:
    """基于 sherpa-onnx 的 Silero-VAD + SenseVoice-Small + CAM++ 一体化前端。"""

    def __init__(self, cfg: AppConfig, user_voiceprint: Optional[np.ndarray] = None):
        import sherpa_onnx  # 延迟导入，便于无原生库环境运行单元测试

        self._sherpa = sherpa_onnx
        self.cfg = cfg
        self.user_voiceprint = user_voiceprint

        # 1. Silero-VAD
        vad_cfg = sherpa_onnx.VadModelConfig()
        vad_cfg.silero_vad.model = _c_path(cfg.paths.silero_vad)
        vad_cfg.silero_vad.threshold = cfg.vad.threshold
        vad_cfg.silero_vad.min_silence_duration = cfg.vad.min_silence_duration_s
        vad_cfg.silero_vad.min_speech_duration = cfg.vad.min_speech_duration_s
        vad_cfg.silero_vad.max_speech_duration = cfg.vad.max_speech_duration_s
        vad_cfg.sample_rate = cfg.vad.sample_rate
        self.vad = sherpa_onnx.VoiceActivityDetector(vad_cfg, buffer_size_in_seconds=30)

        # 2. SenseVoice-Small (INT8 优先)
        sv_dir = cfg.paths.sensevoice_dir
        model_file = sv_dir / "model.int8.onnx"
        if not model_file.exists():
            model_file = sv_dir / "model.onnx"
        self.recognizer = sherpa_onnx.OfflineRecognizer.from_sense_voice(
            model=_c_path(model_file),
            tokens=_c_path(sv_dir / "tokens.txt"),
            num_threads=cfg.num_threads,
            use_itn=True,
            language="auto",
        )

        # 3. 阿里 3D-Speaker CAM++ 声纹提取器
        self.extractor = None
        if cfg.paths.campp_onnx.exists():
            ext_cfg = sherpa_onnx.SpeakerEmbeddingExtractorConfig(
                model=_c_path(cfg.paths.campp_onnx),
                num_threads=max(1, cfg.num_threads // 2),
                debug=False,
                provider="cpu",
            )
            self.extractor = sherpa_onnx.SpeakerEmbeddingExtractor(ext_cfg)

    def accept_waveform(self, samples: np.ndarray) -> list[np.ndarray]:
        """送入 16kHz float32 音频块，返回已切出的整句列表。"""
        self.vad.accept_waveform(samples.astype(np.float32))
        segments: list[np.ndarray] = []
        while not self.vad.empty():
            seg = np.array(self.vad.front.samples, dtype=np.float32)
            self.vad.pop()
            if seg.size > 0:
                segments.append(seg)
        return segments

    def flush(self) -> list[np.ndarray]:
        self.vad.flush()
        segments: list[np.ndarray] = []
        while not self.vad.empty():
            seg = np.array(self.vad.front.samples, dtype=np.float32)
            self.vad.pop()
            if seg.size > 0:
                segments.append(seg)
        return segments

    def extract_embedding(self, samples: np.ndarray) -> Optional[np.ndarray]:
        if self.extractor is None or samples.size < int(self.cfg.vad.sample_rate * 0.4):
            return None
        # 取前 4 秒即可稳定提取声纹，控制延迟
        clipped = samples[: int(self.cfg.vad.sample_rate * 4.0)]
        stream = self.extractor.create_stream()
        stream.accept_waveform(self.cfg.vad.sample_rate, clipped.tolist())
        stream.input_finished()
        if not self.extractor.is_ready(stream):
            return None
        return np.array(self.extractor.compute(stream), dtype=np.float32)

    def recognize_and_verify(self, samples: np.ndarray) -> tuple[AsrResult, SpeakerDecision]:
        duration_s = samples.size / float(self.cfg.vad.sample_rate)

        # 1. SenseVoice 整句识别
        stream = self.recognizer.create_stream()
        stream.accept_waveform(self.cfg.vad.sample_rate, samples.tolist())
        self.recognizer.decode_stream(stream)
        res = stream.result
        asr = parse_sensevoice_output(getattr(res, "text", ""), getattr(res, "lang", ""))

        # 2. CAM++ 声纹比对
        sim: Optional[float] = None
        if self.user_voiceprint is not None and self.cfg.speaker.enabled:
            emb = self.extract_embedding(samples)
            if emb is not None:
                sim = cosine_similarity(emb, self.user_voiceprint)

        decision = decide_speaker(
            detected_lang=asr.lang,
            target_lang=self.cfg.target_lang,
            duration_s=duration_s,
            similarity=sim,
            cfg=self.cfg.speaker,
        )
        return asr, decision


def load_voiceprint(path: Path) -> Optional[np.ndarray]:
    if path.exists():
        return np.load(str(path)).astype(np.float32)
    return None
