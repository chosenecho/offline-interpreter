<#
.SYNOPSIS
    一键拉取 Android 原生编译依赖：
    1. 克隆 llama.cpp 到 app/src/main/cpp/third_party/llama.cpp（用于编译真机 Hy-MT3-1.8B IQ2_M JNI 引擎）
    2. 指引/下载 sherpa-onnx Android AAR 到 app/libs/
#>
$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot

$llamaDst = "app\src\main\cpp\third_party\llama.cpp"
if (-not (Test-Path "$llamaDst\CMakeLists.txt")) {
    Write-Host "[1/2] 正在浅克隆 llama.cpp 到 $llamaDst ..." -ForegroundColor Cyan
    New-Item -ItemType Directory -Force -Path "app\src\main\cpp\third_party" | Out-Null
    git clone --depth 1 https://github.com/ggml-org/llama.cpp.git $llamaDst
} else {
    Write-Host "[1/2] llama.cpp 已存在，跳过克隆。" -ForegroundColor Green
}

New-Item -ItemType Directory -Force -Path "app\libs" | Out-Null
$aarFiles = Get-ChildItem "app\libs\sherpa-onnx*.aar" -ErrorAction SilentlyContinue
if (-not $aarFiles) {
    Write-Host "[2/2] 请从 https://github.com/k2-fsa/sherpa-onnx/releases 下载最新 sherpa-onnx-v*.aar 并放入 app\libs\" -ForegroundColor Yellow
    Write-Host "      放入后在 Android Studio 点击 Sync Now 即可自动启用 Silero-VAD + SenseVoice + CAM++ + MeloTTS 真实引擎！" -ForegroundColor Yellow
} else {
    Write-Host "[2/2] 已检测到 sherpa-onnx AAR: $($aarFiles[0].Name)" -ForegroundColor Green
}

Write-Host "`n完成！现在可用 Android Studio 打开 $PSScriptRoot 编译安装到 12GB+ 安卓真机。" -ForegroundColor Green
