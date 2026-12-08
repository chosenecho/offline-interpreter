"""Phase 0 PC 离线同声传译原型核心配置（对齐 PRD v1.1）。"""

from dataclasses import dataclass, field
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent
MODELS_DIR = BASE_DIR / "models"
DATA_DIR = BASE_DIR / "data"
VOICEPRINT_PATH = DATA_DIR / "user_voiceprint.npy"

# 支持语种（对齐 PRD：中/英/日/韩/粤）
SUPPORTED_LANGUAGES = {
    "zh": "中文",
    "en": "英语",
    "ja": "日语",
    "ko": "韩语",
    "yue": "粤语",
}


@dataclass
class VadConfig:
    sample_rate: int = 16000
    frame_ms: int = 32  # 512 samples @ 16kHz
    threshold: float = 0.5
    min_silence_duration_s: float = 0.80  # PRD: 整句精准切分，静音 >= 800ms 判句尾
    min_speech_duration_s: float = 0.40
    max_speech_duration_s: float = 15.0   # PRD: 单句上限 15s 防卡死强制切分


@dataclass
class SpeakerConfig:
    enabled: bool = True
    # PRD 3.2 节双阈值联合裁决
    high_threshold: float = 0.55  # >= 0.55 直接判为本人
    low_threshold: float = 0.40   # [0.40, 0.55) 灰区交由 LID 联合裁决
    min_duration_for_sv_s: float = 0.80  # < 0.8s 极短填充词优先降权避免误播


@dataclass
class HyMt3Config:
    # 推理后端: "llama_server" | "llama_cpp" | "transformers" | "mock"
    backend: str = "llama_server"
    # 本地 llama-server 地址（配合 winget 安装的 llama.cpp Vulkan 核显加速）
    server_url: str = "http://127.0.0.1:8080/v1/chat/completions"
    # 默认采用自量化已验证的 666 MB 2-bit imatrix 黄金甜蜜点权重
    gguf_path: Path = MODELS_DIR / "hy-mt3-1.8b" / "Hy-MT3-1.8B-imatrix-IQ2_M.gguf"
    # Transformers 目录（用于 BF16 基准或 AngelSlim 量化前源模型）
    hf_model_dir: Path = MODELS_DIR / "hy-mt3-1.8b-bf16"
    n_ctx: int = 2048
    n_threads: int = 6
    temperature: float = 0.2      # 同传默认偏确定性，可在 benchmark 中对比官方 0.7
    top_p: float = 0.6
    top_k: int = 20
    repeat_penalty: float = 1.05
    max_new_tokens: int = 256
    # 上下文滑动窗口（PRD 3.3 节）
    max_context_turns: int = 2
    max_context_chars: int = 260
    context_expire_s: float = 60.0


@dataclass
class ModelPaths:
    silero_vad: Path = MODELS_DIR / "silero-vad-v5" / "silero_vad.onnx"
    sensevoice_dir: Path = MODELS_DIR / "sensevoice-small"
    campp_onnx: Path = MODELS_DIR / "campp" / "3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx"
    melotts_dir: Path = MODELS_DIR / "vits-melo-tts-zh_en"         # 主力 TTS：MeloTTS (44.1kHz 中英混读)
    matcha_dir: Path = MODELS_DIR / "matcha-icefall-zh-baker"      # 高温/极速降级兜底：Matcha-TTS + Vocos (22kHz)


@dataclass
class AppConfig:
    target_lang: str = "zh"
    vad: VadConfig = field(default_factory=VadConfig)
    speaker: SpeakerConfig = field(default_factory=SpeakerConfig)
    translator: HyMt3Config = field(default_factory=HyMt3Config)
    paths: ModelPaths = field(default_factory=ModelPaths)
    num_threads: int = 4
    use_fallback_tts: bool = False
