# Mirror harmony-app to an ASCII shadow build directory (Hvigor forbids non-ASCII paths on Windows)
# and run devecocli build / check lint / run.
param(
    [ValidateSet("build", "lint", "run", "test")]
    [string]$Action = "build",
    [string]$Device = ""
)

$ErrorActionPreference = "Stop"
$devecoRoot = "C:\Program Files\Huawei\DevEco Studio"
if (Test-Path "$devecoRoot\jbr\bin\java.exe") {
    $env:JAVA_HOME = "$devecoRoot\jbr"
    $env:PATH = "$devecoRoot\jbr\bin;$env:PATH"
}
if (Test-Path "$devecoRoot\tools\hvigor\bin") {
    $env:PATH = "$devecoRoot\tools\node;$devecoRoot\tools\ohpm\bin;$devecoRoot\tools\hvigor\bin;$env:PATH"
    $env:DEVECO_SDK_HOME = "$devecoRoot\sdk"
}
$srcRoot = $PSScriptRoot
$shadow = "$env:USERPROFILE\.cache\offline-interpreter-harmony-build"
New-Item -ItemType Directory -Force -Path $shadow | Out-Null

# Fast mirror preserving cached oh_modules / .hvigor / build and local signing build-profile.json5
$shadowProfile = Join-Path $shadow "build-profile.json5"
$savedProfile = $null
if (Test-Path $shadowProfile) {
    $rawProfile = Get-Content $shadowProfile -Raw
    if ($rawProfile -match "signingConfigs") {
        $savedProfile = $rawProfile
    }
}
robocopy $srcRoot $shadow /MIR /XD .hvigor build oh_modules /NFL /NDL /NJH /NJS /NC /NS | Out-Null
if ($null -ne $savedProfile) {
    Set-Content -Path $shadowProfile -Value $savedProfile -Encoding UTF8 -NoNewline
}
# Copy prebuilt native libs if present
$srcLibs = Join-Path $srcRoot "entry\libs"
if (Test-Path $srcLibs) {
    $dstLibs = Join-Path $shadow "entry\libs"
    New-Item -ItemType Directory -Force -Path $dstLibs | Out-Null
    robocopy $srcLibs $dstLibs /E /NFL /NDL /NJH /NJS /NC /NS | Out-Null
}

Set-Location $shadow
switch ($Action) {
    "build" {
        devecocli build
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        $hapOut = Join-Path $shadow "entry\build\default\outputs\default"
        if (Test-Path $hapOut) {
            $dstOut = Join-Path $srcRoot "entry\build\default\outputs\default"
            New-Item -ItemType Directory -Force -Path $dstOut | Out-Null
            Copy-Item "$hapOut\*.hap" $dstOut -Force -ErrorAction SilentlyContinue
            Get-ChildItem "$dstOut\*.hap" | Select-Object Name, @{N="MB";E={[math]::Round($_.Length/1MB,2)}}
        }
    }
    "lint" {
        devecocli check lint
        exit $LASTEXITCODE
    }
    "run" {
        if ($Device -ne "") {
            devecocli run --device $Device
        } else {
            devecocli run
        }
        exit $LASTEXITCODE
    }
    "test" {
        $runPy = "$env:USERPROFILE\.gemini\config\skills\hmos-local-test\scripts\run_local_test.py"
        if (Test-Path $runPy) {
            python $runPy --project-path $shadow --module entry --no-coverage
            exit $LASTEXITCODE
        } else {
            Write-Output "run_local_test.py not found at $runPy"
            exit 1
        }
    }
}
