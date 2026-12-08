param(
    [string]$TargetLang = "zh",
    [int]$InputDevice = 1,
    [int]$OutputDevice = 6
)
$py = "$env:USERPROFILE\.venvs\offline-interpreter\Scripts\python.exe"
if (-not (Test-Path $py)) { $py = "python" }
Set-Location $PSScriptRoot
& $py main_realtime.py --backend llama_server --target-lang $TargetLang --input-device $InputDevice --output-device $OutputDevice
