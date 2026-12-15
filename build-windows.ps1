# Dawn / FlClash Windows 构建脚本
#
# 两个值不能写进仓库源码，构建时用环境变量注入（S-34 / 订阅加密）：
#
#   $env:SUBSCRIBE_ENC_KEY = "<64 位 hex>"          # 与服务端 config('v2board.subscribe_enc_key') 一致
#   $env:PANEL_DEFAULT_URL = "https://你的面板域名"   # 登录页默认回填的面板地址，可选
#   .\build-windows.ps1
#
# 未注入 SUBSCRIBE_ENC_KEY 时构建仍可完成，但专属订阅无法解密（面板未开启 enc 时无影响）。
# 未注入 PANEL_DEFAULT_URL 时会从 C:\v2node\wyx-v2board\.local-env.md 的
# PANEL_DEFAULT_URL= 行读取；两处都没有则登录页面板地址为空（源码不内置生产入口）。
param(
    [switch]$NoClean,  # 跳过 flutter clean（增量构建更快，但改过 Go core 时不要用）
    [string]$Version = "",  # 覆盖版本名（对应 pubspec version 的 + 前面）
    [int]$Code = 0          # 覆盖构建号（对应 + 后面，客户端用它比较版本）
)

$ErrorActionPreference = "Stop"

$defineArgs = @()

$key = $env:SUBSCRIBE_ENC_KEY
if ([string]::IsNullOrWhiteSpace($key)) {
    # 未注入时从面板仓库的 .local-env.md 本地读取，密钥值不进对话/命令行。
    $localEnv = "C:\v2node\wyx-v2board\.local-env.md"
    if (Test-Path $localEnv) {
        $m = Select-String -Path $localEnv -Pattern '^SUBSCRIBE_ENC_KEY=([0-9a-fA-F]{64})\s*$' |
            Select-Object -First 1
        if ($m) { $key = $m.Matches[0].Groups[1].Value }
    }
}
if ([string]::IsNullOrWhiteSpace($key)) {
    Write-Warning "未设置 SUBSCRIBE_ENC_KEY，本次构建的专属订阅将无法解密。"
} elseif ($key.Length -ne 64) {
    Write-Error "SUBSCRIBE_ENC_KEY 必须是 64 位 hex，当前长度 $($key.Length)"
    exit 1
} else {
    $defineArgs += "--dart-define=SUBSCRIBE_ENC_KEY=$key"
}

$panelUrl = $env:PANEL_DEFAULT_URL
if ([string]::IsNullOrWhiteSpace($panelUrl)) {
    # 未注入时从面板仓库的 .local-env.md 本地读取（与 SUBSCRIBE_ENC_KEY 同法），
    # 生产入口不写进仓库源码（S-34），值不进对话/命令行。
    $localEnv = "C:\v2node\wyx-v2board\.local-env.md"
    if (Test-Path $localEnv) {
        $m = Select-String -Path $localEnv -Pattern '^PANEL_DEFAULT_URL=(\S+)\s*$' |
            Select-Object -First 1
        if ($m) { $panelUrl = $m.Matches[0].Groups[1].Value }
    }
}
if ([string]::IsNullOrWhiteSpace($panelUrl)) {
    Write-Warning "未设置 PANEL_DEFAULT_URL，登录页不会预填面板地址（用户需自己填）。"
} else {
    $defineArgs += "--dart-define=PANEL_DEFAULT_URL=$panelUrl"
}

$flutter = if (Test-Path "C:\v2node\flclash2\flutter\bin\flutter.bat") {
    "C:\v2node\flclash2\flutter\bin\flutter.bat"
} else {
    "flutter"
}

if (-not $NoClean) {
    & $flutter clean
    & $flutter pub get
}

$buildArgs = @()
if (-not [string]::IsNullOrWhiteSpace($Version)) {
    $buildArgs += "--build-name=$Version"
}
if ($Code -gt 0) {
    $buildArgs += "--build-number=$Code"
}

# 🔴 Windows 的 --build-name/--build-number 不会写进产物：
# generated_config.cmake 的 FLUTTER_VERSION、exe 的 FileVersion/ProductVersion、
# package_info_plus 都取 pubspec.yaml 的 version。2026-12-14 实测 0.9.19/0.9.20
# 构建产物仍是 pubspec 的 0.9.3+2026110401，导致客户端把自己当 0.9.3，
# 更新检查永远认为「有新版本」每次登录都提示。
# 构建前临时改 pubspec 的 version 行，构建后立即还原（失败也还原）。
$pubspec = Join-Path $PSScriptRoot "pubspec.yaml"
$pubspecBackup = ""
if (-not [string]::IsNullOrWhiteSpace($Version)) {
    $verLine = if ($Code -gt 0) { "$Version+$Code" } else { "$Version+0" }
    $pubspecBackup = Join-Path $env:TEMP "dawn-pubspec-backup.yaml"
    Copy-Item $pubspec $pubspecBackup -Force
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $content = [System.IO.File]::ReadAllText($pubspec, $utf8NoBom)
    $content = [regex]::Replace($content, '(?m)^version:.*$', "version: $verLine")
    [System.IO.File]::WriteAllText($pubspec, $content, $utf8NoBom)
    Write-Host "pubspec 版本临时改为: $verLine"
}

& $flutter build windows --release @defineArgs @buildArgs
$buildOk = ($LASTEXITCODE -eq 0)

if ($pubspecBackup -and (Test-Path $pubspecBackup)) {
    Copy-Item $pubspecBackup $pubspec -Force
    Remove-Item $pubspecBackup -Force
    Write-Host "pubspec 版本已还原"
}
if (-not $buildOk) {
    Write-Error "构建失败（pubspec 版本已还原）"
    exit 1
}

Write-Host ""
Write-Host "构建完成: build\windows\x64\runner\Release\FlClash.exe"
if ($buildArgs.Count -gt 0) {
    Write-Host "版本覆盖: version=$Version code=$Code"
}
