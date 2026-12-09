# build-hap.ps1 — AHCL HAP 构建入口（T079 最小化重写）
#
# AMCL 的 MC 门禁链（渲染栈/JDK/触摸回归/产物审计等）已随 MC 构建体系
# 移除；本脚本只保留：产品/编译模式解析（config/products.json 的 defaultBuildMode）、
# Hvigor assembleHap 调用与产物定位。签名配置由 amcl-build-menu.bat 菜单链
# （scripts/invoke-build-menu.ps1 + scripts/build-menu-signing.mjs）负责临时切换。
#
# 用法：
#   .\build-hap.ps1                          # default 产品，BuildMode 取 products.json 默认
#   .\build-hap.ps1 -Product desktop -BuildMode release
#   .\build-hap.ps1 -HapKind unsigned        # 审计未签名包
#   .\build-hap.ps1 -Product store -Fresh    # 清理该产品构建目录后全量构建

[CmdletBinding()]
param(
    [ValidateSet('default', 'desktop', 'store', 'sideload')]
    [string]$Product = 'default',

    [ValidateSet('signed', 'unsigned')]
    [string]$HapKind = 'signed',

    [ValidateSet('auto', 'debug', 'release')]
    [string]$BuildMode = 'auto',

    # 菜单链兼容参数：AMCL 的 full/quick 门禁档已移除，仅接受不再区分。
    [ValidateSet('full', 'quick')]
    [string]$ValidationProfile = 'full',

    [switch]$Fresh,

    # 兼容旧调用：MC 发行门禁（clean checkout / 输入闭包双扫）已随 MC 链移除。
    [switch]$Release,
    [switch]$DeepAudit
)

$ErrorActionPreference = 'Stop'
$ProjectRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location -LiteralPath $ProjectRoot

if ($BuildMode -eq 'auto') {
    $registry = Get-Content -LiteralPath (Join-Path $ProjectRoot 'config/products.json') -Raw | ConvertFrom-Json
    $resolved = $registry.products.$Product.defaultBuildMode
    if (-not $resolved) { throw "config/products.json 缺少 products.$Product.defaultBuildMode" }
    $BuildMode = [string]$resolved
}

# Hvigorw 定位：环境变量优先，其次本机常见安装路径。
# DEVECO_HOME 是 DevEco Studio / devecocli 共用的安装根（devecocli 构建即经它
# 找 hvigor），AMCL_HVIGORW 保留为显式覆盖口。
$hvigorCandidates = @(
    $env:AMCL_HVIGORW,
    $env:AMCL_HVIGORW_MOBILE,
    (Join-Path $env:DEVECO_HOME 'tools\hvigor\bin\hvigorw.bat'),
    'D:\Huawei\command-line-tools\bin\hvigorw.bat',
    'D:\Huawei\DevEco Studio\tools\hvigor\bin\hvigorw.bat',
    'C:\Program Files\DevEco Studio\tools\hvigor\bin\hvigorw.bat',
    'D:\Program Files\DevEco Studio\tools\hvigor\bin\hvigorw.bat'
) | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) }
if (-not $hvigorCandidates) {
    throw '未找到 hvigorw.bat。请设置 AMCL_HVIGORW 指向 DevEco 的 hvigorw.bat。'
}
$Hvigorw = [System.IO.Path]::GetFullPath(@($hvigorCandidates)[0])
Write-Host "hvigorw: $Hvigorw"

# DEVECO_SDK_HOME 注入：hvigorw 要求它指向 DevEco 安装根（sdk/ 在其下）。
# devecocli 构建走同一约定（hvigorw.js + DEVECO_SDK_HOME=<根>）；裸调
# hvigorw.bat 时若环境变量为空/失效会报 00303217 Configuration Error。
# 标准布局下 hvigorw 位于 <根>\tools\hvigor\bin\，向上三级即安装根；
# 推导结果不存在 sdk\ 子目录（自定义 AMCL_HVIGORW 位置）则不注入。
$devEcoRoot = [System.IO.Path]::GetFullPath((Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $Hvigorw)))) '.'))
if (-not $env:DEVECO_SDK_HOME -or -not (Test-Path -LiteralPath $env:DEVECO_SDK_HOME -PathType Container)) {
    if (Test-Path -LiteralPath (Join-Path $devEcoRoot 'sdk') -PathType Container) {
        $env:DEVECO_SDK_HOME = $devEcoRoot
        Write-Host "DEVECO_SDK_HOME: $devEcoRoot（自动注入）"
    }
}

$productBuildDir = Join-Path $ProjectRoot "entry\build\$Product"
if ($Fresh -and (Test-Path -LiteralPath $productBuildDir)) {
    Write-Host "Fresh: 清理 $productBuildDir"
    Remove-Item -LiteralPath $productBuildDir -Recurse -Force
}

Write-Host "=== assembleHap: product=$Product buildMode=$BuildMode hapKind=$HapKind ===" -ForegroundColor Cyan
& $Hvigorw assembleHap --mode module -p "product=$Product" -p "buildMode=$BuildMode" --no-daemon
if ($LASTEXITCODE -ne 0) { throw "hvigor assembleHap failed (exit $LASTEXITCODE)" }

$OutputDirectory = Join-Path $productBuildDir "outputs\$Product"
$Hap = Join-Path $OutputDirectory "entry-$Product-$HapKind.hap"
if (-not (Test-Path -LiteralPath $Hap -PathType Leaf)) {
    # 回退：项目未配置 signingConfigs 时（模板留空，DevEco 面板导入证书前），
    # hvigor 跳过 SignHap 只产出 unsigned 包。此时按实际产物回退并告警，
    # 不让构建链路在无签名材料的机器上硬失败。
    $fallbackKind = if ($HapKind -eq 'signed') { 'unsigned' } else { 'signed' }
    $fallbackHap = Join-Path $OutputDirectory "entry-$Product-$fallbackKind.hap"
    if (Test-Path -LiteralPath $fallbackHap -PathType Leaf) {
        Write-Warning "未找到 entry-$Product-$HapKind.hap，回退到 $fallbackKind 产物（项目 signingConfigs 未配置或签名被跳过）。"
        $Hap = $fallbackHap
        $HapKind = $fallbackKind
    } else {
        $present = @(Get-ChildItem -LiteralPath $OutputDirectory -Filter '*.hap' -ErrorAction SilentlyContinue) |
            ForEach-Object { $_.Name }
        throw "未找到预期产物 $Hap（目录内现有: $($present -join ', ')）"
    }
}

$hapItem = Get-Item -LiteralPath $Hap
$sha256 = (Get-FileHash -LiteralPath $Hap -Algorithm SHA256).Hash.ToLowerInvariant()
Write-Host ''
Write-Host '=== 构建成功 ===' -ForegroundColor Green
Write-Host "HAP: $($hapItem.FullName) ($($hapItem.Length) bytes)"
Write-Host "SHA-256: $sha256"
exit 0
