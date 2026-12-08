"""
Hy-MT3-1.8B 端侧翻译引擎封装（对齐 PRD 3.3 节与 ModelScope 官方规范）：
- 无默认 system_prompt，严格遵循 Hy-MT3 官方用户指令模板
- 维护最近 2 轮（<=260 字符、60 秒自动过期）滑动上下文窗口
- 支持 llama.cpp (INT4/低比特 GGUF)、Transformers (BF16/AngelSlim) 与 Mock 三种后端
"""

from __future__ import annotations

from collections import deque
from dataclasses import dataclass
import os
from pathlib import Path
import time
from typing import Deque, Optional

from config import HyMt3Config, SUPPORTED_LANGUAGES


def _c_path(p: Path) -> str:
    try:
        rel = os.path.relpath(str(p), os.getcwd())
        if not rel.startswith(".."):
            return rel.replace("\\", "/")
    except ValueError:
        pass
    return str(p)


@dataclass
class ContextTurn:
    source: str
    target: str
    timestamp: float


class HyMt3ContextWindow:
    """PRD 3.3 节：最近 2 轮、60 秒超期清空的轻量上下文窗口。"""

    def __init__(self, max_turns: int = 2, max_chars: int = 260, expire_s: float = 60.0):
        self.max_turns = max_turns
        self.max_chars = max_chars
        self.expire_s = expire_s
        self._turns: Deque[ContextTurn] = deque()

    def build_background(self, now: Optional[float] = None) -> str:
        ts = time.monotonic() if now is None else now
        if self._turns and (ts - self._turns[-1].timestamp) > self.expire_s:
            self._turns.clear()
            return ""
        lines: list[str] = []
        total_chars = 0
        for turn in self._turns:
            line = f"原文：{turn.source}\n译文：{turn.target}"
            if total_chars + len(line) > self.max_chars and lines:
                break
            lines.append(line)
            total_chars += len(line)
        return "\n".join(lines)

    def append(self, source: str, target: str, now: Optional[float] = None) -> None:
        ts = time.monotonic() if now is None else now
        self._turns.append(ContextTurn(source=source.strip(), target=target.strip(), timestamp=ts))
        while len(self._turns) > self.max_turns:
            self._turns.popleft()

    def clear(self) -> None:
        self._turns.clear()


def build_hymt3_prompt(source_text: str, target_lang: str, background_text: str = "") -> str:
    """
    构造 ModelScope Tencent-Hunyuan/Hy-MT3-1.8B 官方推荐翻译 Prompt。
    注意：Hy-MT3 无默认 system_prompt，直接放入 user message。
    """
    target_name = SUPPORTED_LANGUAGES.get(target_lang, target_lang)
    src = source_text.strip()
    bg = background_text.strip()
    if bg:
        return (
            f"【背景信息】\n{bg}\n\n"
            f"请结合背景信息将以下文本翻译为{target_name}，"
            f"注意只需要输出翻译后的结果，不要额外解释。\n\n"
            f"【待翻译文本】\n{src}"
        )
    return (
        f"将以下文本翻译为{target_name}，"
        f"注意只需要输出翻译后的结果，不要额外解释：\n\n"
        f"{src}"
    )


class HyMt3Translator:
    """统一翻译接口：屏蔽 llama.cpp / Transformers / Mock 底层差异。"""

    def __init__(self, cfg: HyMt3Config):
        self.cfg = cfg
        self.context = HyMt3ContextWindow(
            max_turns=cfg.max_context_turns,
            max_chars=cfg.max_context_chars,
            expire_s=cfg.context_expire_s,
        )
        self._llm = None
        self._tokenizer = None
        self._hf_model = None

        if cfg.backend == "llama_server":
            pass
        elif cfg.backend == "llama_cpp":
            self._init_llama_cpp()
        elif cfg.backend == "transformers":
            self._init_transformers()
        elif cfg.backend == "mock":
            pass
        else:
            raise ValueError(f"Unsupported translator backend: {cfg.backend}")

    def _init_llama_cpp(self) -> None:
        from llama_cpp import Llama

        if not self.cfg.gguf_path.exists():
            raise FileNotFoundError(
                f"未找到 Hy-MT3 GGUF 权重: {self.cfg.gguf_path}\n"
                "请先转换/下载 GGUF 权重，或使用 --backend mock 先验证音频与声纹链路。"
            )
        self._llm = Llama(
            model_path=_c_path(self.cfg.gguf_path),
            n_ctx=self.cfg.n_ctx,
            n_threads=self.cfg.n_threads,
            verbose=False,
        )

    def _init_transformers(self) -> None:
        import torch
        from transformers import AutoModelForCausalLM, AutoTokenizer

        model_dir = str(self.cfg.hf_model_dir)
        self._tokenizer = AutoTokenizer.from_pretrained(model_dir, trust_remote_code=True)
        dtype = torch.bfloat16 if torch.cuda.is_available() else torch.float32
        self._hf_model = AutoModelForCausalLM.from_pretrained(
            model_dir,
            dtype=dtype,
            device_map="auto" if torch.cuda.is_available() else None,
            trust_remote_code=True,
        )
        self._hf_model.eval()

    def translate(self, source_text: str, target_lang: str, use_context: bool = True) -> tuple[str, float]:
        """返回 (translated_text, latency_ms)。"""
        t0 = time.perf_counter()
        bg = self.context.build_background() if use_context else ""
        prompt = build_hymt3_prompt(source_text, target_lang, bg)

        if self.cfg.backend == "mock":
            target_name = SUPPORTED_LANGUAGES.get(target_lang, target_lang)
            result = f"[{target_name}译文] {source_text.strip()}"
        elif self.cfg.backend == "llama_server":
            import requests

            payload = {
                "messages": [{"role": "user", "content": prompt}],
                "temperature": self.cfg.temperature,
                "top_p": self.cfg.top_p,
                "top_k": self.cfg.top_k,
                "repeat_penalty": self.cfg.repeat_penalty,
                "max_tokens": self.cfg.max_new_tokens,
            }
            resp = requests.post(self.cfg.server_url, json=payload, timeout=30)
            resp.raise_for_status()
            result = resp.json()["choices"][0]["message"]["content"].strip()
        elif self.cfg.backend == "llama_cpp":
            resp = self._llm.create_chat_completion(
                messages=[{"role": "user", "content": prompt}],
                temperature=self.cfg.temperature,
                top_p=self.cfg.top_p,
                top_k=self.cfg.top_k,
                repeat_penalty=self.cfg.repeat_penalty,
                max_tokens=self.cfg.max_new_tokens,
            )
            result = resp["choices"][0]["message"]["content"].strip()
        else:
            import torch

            messages = [{"role": "user", "content": prompt}]
            inputs = self._tokenizer.apply_chat_template(
                messages, add_generation_prompt=True, return_tensors="pt"
            ).to(self._hf_model.device)
            with torch.no_grad():
                outputs = self._hf_model.generate(
                    **inputs,
                    max_new_tokens=self.cfg.max_new_tokens,
                    temperature=self.cfg.temperature,
                    top_p=self.cfg.top_p,
                    top_k=self.cfg.top_k,
                    repetition_penalty=self.cfg.repeat_penalty,
                    do_sample=self.cfg.temperature > 0,
                )
            gen_ids = outputs[0][inputs["input_ids"].shape[-1] :]
            result = self._tokenizer.decode(gen_ids, skip_special_tokens=True).strip()

        latency_ms = (time.perf_counter() - t0) * 1000.0
        if use_context and result:
            self.context.append(source_text, result)
        return result, latency_ms
