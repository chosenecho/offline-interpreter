# Windows / MinGW. Use only the engine revision pinned by the application.
param([string]$EngineRoot = "$PSScriptRoot/../../../offline-interpreter-engine")
$ErrorActionPreference = 'Stop'
$revision = (Get-Content "$PSScriptRoot/../../engine.lock.json" -Raw | ConvertFrom-Json).revision
if ($revision -notmatch '^[0-9a-f]{40}$') { throw 'Invalid engine revision' }
node --disable-warning=ExperimentalWarning "$PSScriptRoot/logic.cjs"
if ($LASTEXITCODE) { throw 'Host logic checks failed' }

$work = Join-Path ([IO.Path]::GetTempPath()) ("ear-speakers-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null
$sources = @('src/sentence_committer.cpp','src/speaker_clusterer.cpp','src/transcript_assembler.cpp','src/text_processing.cpp')
git -C $EngineRoot archive -o "$work/engine.tar" $revision include @sources
if ($LASTEXITCODE) { throw 'Pinned engine sources unavailable' }
tar -xf "$work/engine.tar" -C $work
if ($LASTEXITCODE) { throw 'Failed to unpack engine sources' }
# POSIX mkdir takes a mode, the Windows CRT does not. No model paths are created by the test.
@"
#include <direct.h>
inline int mkdir(const char* path, int) { return _mkdir(path); }
"@ | Set-Content "$work/mingw.h" -Encoding ascii
$files = $sources | ForEach-Object { Join-Path $work $_ }
g++ -std=c++17 -include "$work/mingw.h" "-I$work/include" "$PSScriptRoot/speakers.cpp" @files -o "$work/speakers.exe"
if ($LASTEXITCODE) { throw 'Speaker test compilation failed' }
& "$work/speakers.exe"
if ($LASTEXITCODE) { throw 'Speaker test failed' }
Write-Output "Engine $revision, artifacts $work"
