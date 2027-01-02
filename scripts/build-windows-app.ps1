#!/usr/bin/env pwsh
# 一键构建 v2 纯 Flutter/Dart Windows 客户端（零 Rust DLL 依赖）。
#
# 用法：
#   pwsh scripts/build-windows-app.ps1              # release
#   pwsh scripts/build-windows-app.ps1 -DebugBuild  # debug

[CmdletBinding()]
param(
    [switch]$DebugBuild
)

$ErrorActionPreference = "Stop"
$repo = Split-Path -Parent $PSScriptRoot
$profile = if ($DebugBuild) { "debug" } else { "release" }

function Step([string]$text) { Write-Host "`n=== $text ===" -ForegroundColor Cyan }

if (-not (Get-Command nuget -ErrorAction SilentlyContinue)) {
    throw @"
找不到 nuget.exe（flutter_inappwebview 的 Windows 构建依赖它）。

  winget install Microsoft.NuGet
  或手动下载 https://dist.nuget.org/win-x86-commandline/latest/nuget.exe
  放到 %LOCALAPPDATA%\Programs\nuget 并加入 PATH，然后重开终端。
"@
}

$releaseDir = Join-Path $repo "app/build/windows/x64/runner/$(if ($DebugBuild) { 'Debug' } else { 'Release' })"
Step "构建纯 Flutter/Dart Windows（$profile）"
Push-Location (Join-Path $repo "app")
try {
    $buildCommit = (git rev-parse --short HEAD 2>$null)
    if (-not $buildCommit) { $buildCommit = 'unknown' }
    $buildTime = Get-Date -Format 'MM-dd HH:mm'
    Step "构建标识：$buildCommit · $buildTime"
    flutter build windows --$profile --dart-define=BUILD_COMMIT=$buildCommit --dart-define=BUILD_TIME=$buildTime
    if ($LASTEXITCODE -ne 0) { throw "flutter build windows 失败" }
} finally { Pop-Location }

if (-not (Test-Path $releaseDir)) { throw "没有产物目录：$releaseDir" }

Write-Host "`n✅ 完成" -ForegroundColor Green
Write-Host "   产物：$releaseDir"
Write-Host "   启动：$releaseDir\yunong.exe"
