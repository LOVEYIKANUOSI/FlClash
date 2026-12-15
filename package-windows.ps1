# Dawn / FlClash Windows 安装包构建脚本（M2）
#
# 流程：flutter build（可跳过）→ 渲染 Inno 模板 → ISCC 编译 → 输出 sha256/file_size。
#
# 用法：
#   .\package-windows.ps1 -Version 0.9.4 -Code 2026120901          # 构建 + 打包
#   .\package-windows.ps1 -Version 0.9.4 -Code 2026120901 -NoClean # 增量构建
#   .\package-windows.ps1 -SkipBuild                               # 只打包现有 build 产物
#
# 说明：
# - 构建前必须关闭正在运行的 FlClash（exe 被占用会导致链接失败）。
# - 安装包沿用上游 AppId 728B3532-C74B-4870-9068-BE70FE12A3E6 与安装目录
#   C:\Program Files\FlClash，因此可以对上游 0.9.3 安装版直接覆盖升级，用户配置不丢。
# - 产物：dist\Dawn-<版本>-x64-setup.exe
# - 环境变量注入（SUBSCRIBE_ENC_KEY / PANEL_DEFAULT_URL）由 build-windows.ps1 处理。
param(
    [string]$Version = "",
    [int]$Code = 0,
    [switch]$SkipBuild,
    [switch]$NoClean,
    [string]$DisplayName = "Clash",         # 安装器显示名
    [string]$BuildBrand = "Clash",          # 产物文件名品牌前缀
    [string]$RustDeskExe = ""               # 随包分发的远程协助组件 exe（默认优先 RustDesk fork 构建）
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $MyInvocation.MyCommand.Path

if ([string]::IsNullOrWhiteSpace($Version)) {
    $m = Select-String -Path (Join-Path $root "pubspec.yaml") -Pattern '^version:\s*([0-9]+\.[0-9]+\.[0-9]+)\+([0-9]+)\s*$' |
        Select-Object -First 1
    if (-not $m) { throw "无法从 pubspec.yaml 解析 version（期望形如 0.9.4+2026120901）" }
    $Version = $m.Matches[0].Groups[1].Value
    if ($Code -le 0) { $Code = [int]$m.Matches[0].Groups[2].Value }
    Write-Host "从 pubspec 读取版本: $Version+$Code"
}
if ($Code -le 0) { throw "必须提供 -Code（构建号，客户端用它比较版本）" }

$iscc = "C:\v2node\flclash2\inno6\ISCC.exe"
if (-not (Test-Path $iscc)) { throw "找不到 ISCC.exe：$iscc（先安装 Inno Setup 6）" }

$releaseDir = Join-Path $root "build\windows\x64\runner\Release"
$distDir = Join-Path $root "dist"
$icon = Join-Path $root "windows\runner\resources\app_icon.ico"
$chineseIsl = Join-Path $root "windows\packaging\exe\ChineseSimplified.isl"
$template = Join-Path $root "windows\packaging\exe\dawn_setup.iss"

# risk190 / Dawn 0.9.25：远程协助组件 = RustDesk fork 无头版（C:\v2node\rustdesk-fork，分支 dawn/remote-assist）
# 旧的官方原版便携 exe 作为回退（仅当 fork 构建不存在时使用，会弹 RustDesk 窗口）。
if ([string]::IsNullOrWhiteSpace($RustDeskExe)) {
    $candidates = @(
        "C:\v2node\rustdesk-fork\target\release\rustdesk.exe",
        (Join-Path $root "tmp\rustdesk\rustdesk.exe"),
        "C:\v2node\wyx-v2board\tmp\rustdesk\rustdesk.exe"
    )
    $RustDeskExe = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
}
if ([string]::IsNullOrWhiteSpace($RustDeskExe) -or -not (Test-Path $RustDeskExe)) {
    throw "找不到远程协助组件（rustdesk.exe，RustDesk fork 构建）；请用 -RustDeskExe 指定路径"
}
$RustDeskExe = (Resolve-Path $RustDeskExe).Path
Write-Host "RustDesk 组件: $RustDeskExe ($((Get-Item $RustDeskExe).Length) bytes)"

if (-not $SkipBuild) {
    # 只阻塞「build 目录里」的进程（它们会占用即将被覆盖的 exe）；
    # 安装版（Program Files）或别的路径的客户端不阻塞构建。
    $running = Get-Process FlClash, FlClashCore, FlClashHelperService -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -and $_.Path.StartsWith($releaseDir, [System.StringComparison]::OrdinalIgnoreCase) }
    if ($running) {
        throw "检测到 build 目录下正在运行的 FlClash 进程（$($running[0].ProcessName)），请先退出/停止再构建"
    }
    & (Join-Path $root "build-windows.ps1") -Version $Version -Code $Code -NoClean:$NoClean
    if ($LASTEXITCODE -ne 0) { throw "flutter build 失败（exit $LASTEXITCODE）" }
}

if (-not (Test-Path (Join-Path $releaseDir "FlClash.exe"))) {
    throw "构建产物不存在：$releaseDir\FlClash.exe"
}

$outputBase = "$BuildBrand-$Version-x64-setup"
$issPath = Join-Path $root "build\windows\installer\dawn-$Version.iss"
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $issPath) | Out-Null
New-Item -ItemType Directory -Force -Path $distDir | Out-Null

$iss = Get-Content $template -Raw
$iss = $iss.Replace("@@APP_VERSION@@", $Version)
$iss = $iss.Replace("@@DISPLAY_NAME@@", $DisplayName)
$iss = $iss.Replace("@@OUTPUT_DIR@@", $distDir)
$iss = $iss.Replace("@@OUTPUT_BASE@@", $outputBase)
$iss = $iss.Replace("@@ICON@@", $icon)
$iss = $iss.Replace("@@CHINESE_ISL@@", $chineseIsl)
$iss = $iss.Replace("@@SOURCE_DIR@@", $releaseDir)
$iss = $iss.Replace("@@RUSTDESK_EXE@@", $RustDeskExe)
Set-Content -Path $issPath -Value $iss -Encoding UTF8

Write-Host "ISCC 编译: $issPath"
& $iscc "/Q" $issPath
if ($LASTEXITCODE -ne 0) { throw "ISCC 编译失败（exit $LASTEXITCODE）" }

$setupPath = Join-Path $distDir "$outputBase.exe"
if (-not (Test-Path $setupPath)) { throw "安装包未生成：$setupPath" }

$file = Get-Item $setupPath
$sha256 = (Get-FileHash -Path $setupPath -Algorithm SHA256).Hash.ToLower()
$size = $file.Length

# 供发布脚本解析
$manifest = [ordered]@{
    version_name = $Version
    version_code = $Code
    file_name    = $file.Name
    file_size    = $size
    sha256       = $sha256
    path         = $file.FullName
}
Write-Host ""
Write-Host "安装包完成: $($file.FullName)"
Write-Host "  size   = $size"
Write-Host "  sha256 = $sha256"
Write-Host "MANIFEST_JSON=" + ($manifest | ConvertTo-Json -Compress)
