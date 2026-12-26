<#
.SYNOPSIS
    LuminaScale Phase 0 reproducible environment setup & health check (Windows + Android).
#>
param(
    [string]$ToolsRoot = "D:\tools"
)

$ErrorActionPreference = "Stop"

$FlutterBin = Join-Path $ToolsRoot "flutter\bin"
$JdkHome    = if (Test-Path (Join-Path $ToolsRoot "jdk\jdk-21.0.12.1+1")) { Join-Path $ToolsRoot "jdk\jdk-21.0.12.1+1" } else { Join-Path $ToolsRoot "jdk\temurin-17" }
$AndroidSdk = Join-Path $ToolsRoot "Android\Sdk"
$AndroidNdk = Join-Path $AndroidSdk "ndk\30.0.16248370"

Write-Host "=== LuminaScale Environment Verification ===" -ForegroundColor Cyan

# Prepend local toolchains for current session
$extraPaths = @(
    $FlutterBin,
    (Join-Path $AndroidSdk "cmdline-tools\latest\bin"),
    (Join-Path $AndroidSdk "platform-tools"),
    (Join-Path $AndroidSdk "cmake\3.31.6\bin")
) | Where-Object { Test-Path $_ }

$env:PATH = ($extraPaths -join ";") + ";" + $env:PATH
$env:ANDROID_HOME = $AndroidSdk
$env:ANDROID_SDK_ROOT = $AndroidSdk
if (Test-Path $AndroidNdk) {
    $env:ANDROID_NDK_HOME = $AndroidNdk
}
if (Test-Path $JdkHome) {
    $env:JAVA_HOME = $JdkHome
}

# Persist User-level environment variables (no admin needed)
[Environment]::SetEnvironmentVariable("ANDROID_HOME", $AndroidSdk, "User")
[Environment]::SetEnvironmentVariable("ANDROID_SDK_ROOT", $AndroidSdk, "User")
if (Test-Path $AndroidNdk) {
    [Environment]::SetEnvironmentVariable("ANDROID_NDK_HOME", $AndroidNdk, "User")
}
$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
foreach ($p in $extraPaths) {
    if ($userPath -notlike "*$p*") {
        $userPath = "$userPath;$p"
    }
}
[Environment]::SetEnvironmentVariable("Path", $userPath.Trim(";"), "User")

if (Test-Path (Join-Path $FlutterBin "flutter.bat")) {
    if (Test-Path $JdkHome) {
        & (Join-Path $FlutterBin "flutter.bat") config --jdk-dir="$JdkHome" --android-sdk="$AndroidSdk" --enable-windows-desktop
    }
    & (Join-Path $FlutterBin "flutter.bat") doctor -v
} else {
    Write-Warning "Flutter not found at $FlutterBin"
}

Write-Host "Installed Rust targets:" -ForegroundColor Green
rustup target list --installed
