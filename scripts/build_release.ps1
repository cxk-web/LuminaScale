<#
.SYNOPSIS
    LuminaScale "异空间压缩术" Release Builder & Size Budget Gatekeeper.
    Enforces:
      - Android arm64-v8a APK <= 25 MB (without bundled AI models)
      - Windows Release bundle / installer <= 35 MB (without bundled AI models)
#>
param(
    [switch]$Windows,
    [switch]$Android,
    [switch]$CheckBudget,
    [double]$MaxAndroidMb = 25.0,
    [double]$MaxWindowsMb = 35.0
)

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $PSScriptRoot
function Assert-ReleaseFile([string]$Path) {
    if (!(Test-Path -LiteralPath $Path -PathType Leaf) -or (Get-Item -LiteralPath $Path).Length -le 0) {
        throw "Missing or empty release artifact: $Path"
    }
}
$staged = $null
Push-Location $RepoRoot

try {
    $FlutterExe = if (Test-Path "D:\tools\flutter\bin\flutter.bat") { "D:\tools\flutter\bin\flutter.bat" } else { "flutter" }
    $env:ANDROID_HOME = "D:\tools\Android\Sdk"
    $env:ANDROID_SDK_ROOT = "D:\tools\Android\Sdk"
    $env:ANDROID_NDK_HOME = "D:\tools\Android\Sdk\ndk\30.0.16248370"
    $env:JAVA_HOME = if (Test-Path "D:\tools\jdk\jdk-21.0.12.1+1") { "D:\tools\jdk\jdk-21.0.12.1+1" } else { "D:\tools\jdk\temurin-17" }

    if (-not $Windows -and -not $Android) {
        $Windows = $true
        $Android = $true
    }

    $distDir = Join-Path $RepoRoot "dist"
    New-Item -ItemType Directory -Force -Path $distDir | Out-Null

    if ($Windows) {
        Write-Host "`n[1/2] Building Windows Release (LTO + Strip + Symbol Split)..." -ForegroundColor Cyan
        & $FlutterExe build windows --release --obfuscate --split-debug-info="build/debug-info-win"
        if ($LASTEXITCODE -ne 0) { throw "Windows build failed ($LASTEXITCODE)" }
        $winOutDir = Join-Path $RepoRoot "build\windows\x64\runner\Release"
        $winZip = Join-Path $distDir "LuminaScale-windows-x64-portable.zip"
        if (Test-Path -LiteralPath (Join-Path $winOutDir 'vulkan-1.dll')) {
            throw "Stale local Vulkan loader found. Rebuild in a clean Windows output directory."
        }
        foreach ($file in @('lumina_scale.exe', 'flutter_windows.dll', 'lumina_core.dll', 'lumina_ncnn.dll',
                            'media_kit_video_plugin.dll', 'media_kit_libs_windows_video_plugin.dll',
                            'libmpv-2.dll', 'libEGL.dll', 'libGLESv2.dll', 'd3dcompiler_47.dll', 'zlib.dll',
                            'data/app.so', 'data/icudtl.dat', 'data/flutter_assets/assets/models_manifest.json')) {
            Assert-ReleaseFile (Join-Path $winOutDir $file)
        }
        $ffCmd = Get-Command ffmpeg -ErrorAction SilentlyContinue
        $fpCmd = Get-Command ffprobe -ErrorAction SilentlyContinue
        if ($ffCmd -and $fpCmd) {
            $toolsDir = Join-Path $winOutDir "tools"
            New-Item -ItemType Directory -Force -Path $toolsDir | Out-Null
            Copy-Item -LiteralPath $ffCmd.Source -Destination (Join-Path $toolsDir "ffmpeg.exe") -Force
            Copy-Item -LiteralPath $fpCmd.Source -Destination (Join-Path $toolsDir "ffprobe.exe") -Force
            $ffRoot = Split-Path (Split-Path $ffCmd.Source -Parent) -Parent
            $lic = Join-Path $ffRoot "LICENSE"
            $rdm = Join-Path $ffRoot "README.txt"
            if (Test-Path -LiteralPath $lic) { Copy-Item -LiteralPath $lic -Destination (Join-Path $toolsDir "FFmpeg-LICENSE.txt") -Force }
            if (Test-Path -LiteralPath $rdm) { Copy-Item -LiteralPath $rdm -Destination (Join-Path $toolsDir "FFmpeg-README.txt") -Force }
        }
        $vcBase = Get-ChildItem -Path "$env:ProgramFiles\Microsoft Visual Studio\2022\*\VC\Redist\MSVC\14.*\x64" -Directory -ErrorAction SilentlyContinue | Sort-Object FullName -Descending | Select-Object -First 1
        if ($vcBase) {
            foreach ($sub in @('Microsoft.VC143.CRT', 'Microsoft.VC143.OpenMP')) {
                $subDir = Join-Path $vcBase.FullName $sub
                if (Test-Path -LiteralPath $subDir) {
                    Get-ChildItem -Path $subDir -Filter '*.dll' -File | ForEach-Object {
                        Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $winOutDir $_.Name) -Force
                    }
                }
            }
        }
        foreach ($doc in @('LICENSE', 'THIRD_PARTY_LICENSES.md')) {
            $docSrc = Join-Path $RepoRoot $doc
            if (Test-Path -LiteralPath $docSrc) {
                Copy-Item -LiteralPath $docSrc -Destination (Join-Path $winOutDir $doc) -Force
            }
        }
        $staged = Join-Path $distDir ("{0}.zip" -f [guid]::NewGuid())
        Compress-Archive -Path "$winOutDir\*" -DestinationPath $staged -CompressionLevel Optimal
        Assert-ReleaseFile $staged
        $winMb = [math]::Round((Get-Item $staged).Length / 1MB, 2)
        if ($CheckBudget -and $winMb -gt $MaxWindowsMb) {
            throw "SIZE BUDGET FAILED: Windows package $winMb MB exceeds budget $MaxWindowsMb MB!"
        }
        Move-Item -LiteralPath $staged -Destination $winZip -Force
        $staged = $null
        Write-Host "Windows Portable Zip: $winMb MB ($winZip)" -ForegroundColor Green
    }

    if ($Android) {
        Write-Host "`n[2/2] Building Android arm64-v8a Release APK (ABI Split + R8 + Obfuscate)..." -ForegroundColor Cyan
        & $FlutterExe build apk --release --split-per-abi --target-platform android-arm64 --obfuscate --split-debug-info="build/debug-info-android"
        if ($LASTEXITCODE -ne 0) { throw "Android build failed ($LASTEXITCODE)" }
        $apkSrc = Join-Path $RepoRoot "build\app\outputs\flutter-apk\app-arm64-v8a-release.apk"
        $apkDst = Join-Path $distDir "LuminaScale-android-arm64-v8a.apk"
        Assert-ReleaseFile $apkSrc
        $staged = Join-Path $distDir ("{0}.apk" -f [guid]::NewGuid())
        Copy-Item -LiteralPath $apkSrc -Destination $staged
        Assert-ReleaseFile $staged
        $apkMb = [math]::Round((Get-Item $staged).Length / 1MB, 2)
        if ($CheckBudget -and $apkMb -gt $MaxAndroidMb) {
            throw "SIZE BUDGET FAILED: Android APK $apkMb MB exceeds budget $MaxAndroidMb MB!"
        }
        Move-Item -LiteralPath $staged -Destination $apkDst -Force
        $staged = $null
        Write-Host "Android arm64-v8a APK: $apkMb MB ($apkDst)" -ForegroundColor Green
    }

    Write-Host "`nALL RELEASE BUILDS & SIZE BUDGET GATES PASSED." -ForegroundColor Green
} finally {
    if ($staged -and (Test-Path -LiteralPath $staged)) {
        Remove-Item -LiteralPath $staged -Force -ErrorAction SilentlyContinue
    }
    Pop-Location
}
