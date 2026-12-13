# Build the locked SDK or install an explicitly supplied HAR for local integration.
[CmdletBinding(DefaultParameterSetName='Source')]
param(
    [ValidateSet('arm64-v8a','x86_64')][string[]]$Targets = @('arm64-v8a','x86_64'),
    [Parameter(ParameterSetName='Binary', Mandatory)][string]$HarPath,
    [Parameter(ParameterSetName='Source')][string]$EngineRoot = $env:OI_ENGINE_ROOT,
    [Parameter(ParameterSetName='Source')][switch]$KleidiAI,
    [Parameter(ParameterSetName='Source')][switch]$AdaptiveArm,
    [Parameter(ParameterSetName='Source')][switch]$EnableVulkan,
    [Parameter(ParameterSetName='Source')][string]$Python = 'python',
    [Parameter(ParameterSetName='Source')][string]$DevEcoRoot = 'C:\Program Files\Huawei\DevEco Studio',
    [Parameter(ParameterSetName='Source')][string]$CacheRoot = (Join-Path $env:USERPROFILE '.cache/offline-interpreter-native')
)
$ErrorActionPreference = 'Stop'
$dest = Join-Path $PSScriptRoot 'entry/libs/offline-interpreter.har'
if ($PSCmdlet.ParameterSetName -eq 'Source') {
    $options = @('--fetch')
    if ($EngineRoot) { $options += @('--root', $EngineRoot) }
    $root = & $Python -B "$PSScriptRoot/../tools/engine.py" @options
    if ($LASTEXITCODE -ne 0 -or !$root) { throw 'Could not resolve engine.lock.json' }
    Write-Output "Building SDK from $root"
    $dispatch = @{}
    if ($AdaptiveArm) { $dispatch.AdaptiveArm = $true }
    & "$root/harmony/build_native.ps1" @dispatch -Targets $Targets -DevEcoRoot $DevEcoRoot -CacheRoot $CacheRoot -EnableVulkan:$EnableVulkan -KleidiAI:$KleidiAI -Python $Python
    $HarPath = Join-Path $root 'harmony/build/offline-interpreter.har'
    & "$root/harmony/build_har.ps1" @dispatch -DevEcoRoot $DevEcoRoot -Targets $Targets -Destination $HarPath -Python $Python
}
$HarPath = (Resolve-Path -LiteralPath $HarPath).Path
& "$PSScriptRoot/check_har.ps1" -Path $HarPath -Targets $Targets
New-Item -ItemType Directory -Force (Split-Path $dest -Parent) | Out-Null
if ($HarPath -ne [IO.Path]::GetFullPath($dest)) {
    Copy-Item -LiteralPath $HarPath -Destination $dest -Force
}
Write-Output "Installed $dest"
