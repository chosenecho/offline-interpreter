# PC 端 Phase 0 全离线同传原型 (`pc-poc`)

用于在你当前 Windows 电脑上快速验证 PRD v1.1 的核心端侧链路：
**`Silero-VAD (≥800ms整句)` → `阿里 SenseVoice-Small (ASR+LID)` + `阿里 3D-Speaker CAM++ (声纹过滤)` → `Hy-MT3-1.8B` → `Kokoro-82M / VITS (TTS)`**。

---

## 1. 安装依赖（注意：Windows 下虚拟环境建议放在纯英文路径，避免 `_ssl` DLL 加载异常）

```powershell
$venv = "$env:USERPROFILE\.venvs\offline-interpreter"
uv venv $venv --python 3.12
uv pip install --python "$venv\Scripts\python.exe" -i https://pypi.tuna.tsinghua.edu.cn/simple -r requirements.txt
```

## 2. 一键从 ModelScope 高速下载离线模型

```powershell
# 下载语音全套：Silero-VAD + SenseVoice-Small (INT8) + 3D-Speaker CAM++ + Kokoro-82M (INT8)
& "$venv\Scripts\python.exe" download_models.py --only voice

# 下载腾讯官方 Hy-MT3-1.8B-Q4_K_M GGUF（1.28 GB，开箱即用）
& "$venv\Scripts\python.exe" download_models.py --only hymt3_gguf

# 可选：下载 Hy-MT3-1.8B 原始权重（用于 AngelSlim 1.25-bit 量化评测）
& "$venv\Scripts\python.exe" download_models.py --only hymt3_bf16
```

## 3. 5 秒本人声纹注册（可选，跳过则自动降级为 LID 语种过滤）

```powershell
python enroll_speaker.py
```

## 4. 启动实时听译（连上你的夹耳式蓝牙耳机）

先查看音频设备 ID，**输入选电脑/外置麦克风，输出选蓝牙耳机的 A2DP 立体声设备（不要选 Hands-Free）**：

```powershell
python main_realtime.py --list-devices
```

### 4.1 无翻译权重时先验音频+声纹+TTS 链路（Mock 模式）
```powershell
python main_realtime.py --backend mock --target-lang zh --input-device <MIC_ID> --output-device <BT_STEREO_ID>
```

### 4.2 接入 Hy-MT3-1.8B GGUF 权重完整运行
将转换后的 `Hy-MT3-1.8B-Q4_K_M.gguf`（或 AngelSlim 低比特转换权重）放入 `models/hy-mt3-1.8b/`：
```powershell
python main_realtime.py --backend llama_cpp --gguf models/hy-mt3-1.8b/Hy-MT3-1.8B-Q4_K_M.gguf --target-lang zh --input-device <MIC_ID> --output-device <BT_STEREO_ID>
```

## 5. `AngelSlim` 1.25-bit vs INT4 量化对比评测

```powershell
# 评测 INT4 (Q4_K_M)
python benchmark_quant.py --tag q4_k_m --backend llama_cpp --gguf models/hy-mt3-1.8b/Hy-MT3-1.8B-Q4_K_M.gguf

# 评测 AngelSlim 1.25-bit 导出权重
python benchmark_quant.py --tag angelslim_1.25bit --backend llama_cpp --gguf models/hy-mt3-1.8b/Hy-MT3-1.8B-1.25bit.gguf
```

评测输出保存在 `data/benchmark_results.jsonl`，可直接送入官方 `TransRubric` 自动打分。

## 6. 运行单元测试

```powershell
python -m unittest discover -s tests -v
```
