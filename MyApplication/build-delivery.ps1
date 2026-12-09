# build-delivery.ps1 — AHCL 交付产物打包（T062 / US12，与 T016 合并语义）
#
# 解耦后（US0）的交付形态只有一个：desktop 产品（2in1）HAP。
# 本脚本在 build-hap.ps1 之上做「交付命名 + 校验伴生」两件事：
#   1. 产物按对外约定命名为 AHCL-desktop-{version}.hap（version 取
#      AppScope/app.json5 的 versionName，与 commons Constants.ets 的
#      APP_VERSION 同源——升级链路的 minAmclVersion 校验读的就是它）；
#   2. 生成 .sha256 伴生校验文件（sha256sum 文本格式，`<hash>  <文件名>`），
#      与 stack 包的 manifest SHA256 校验体系配套：分发渠道上的每个产物
#      都能被 `sha256sum -c` 一条命令核对。
#
# 用法：
#   .\build-delivery.ps1                    # 构建 desktop 产品并打包交付产物
#   .\build-delivery.ps1 -SkipBuild         # 复用上次构建产物，只重命名+出校验
#   .\build-delivery.ps1 -HapKind unsigned  # 审计未签名包
#
# 产物落 artifacts\delivery\（已在 .gitignore 内，不进版本库）。

[CmdletBinding()]
param(
    [ValidateSet('desktop')]
    [string]$Product = 'desktop',

    [ValidateSet('signed', 'unsigned')]
    [string]$HapKind = 'signed',

    # 复用 entry\build\{Product}\ 下的既有产物，跳过 hvigor 构建（快速重打包）。
    [switch]$SkipBuild
)

$ErrorActionPreference = 'Stop'
$ProjectRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location -LiteralPath $ProjectRoot

# ---- 版本号：与 AppScope/app.json5 同源 ----
# 不从 Constants.ets 里抠字符串——app.json5 是构建侧唯一权威，ArkTS 常量
# 由 T080 的版本线任务保证与它一致；两处读法在这里收敛为一个。
$appJsonPath = Join-Path $ProjectRoot 'AppScope\app.json5'
if (-not (Test-Path -LiteralPath $appJsonPath -PathType Leaf)) {
    throw "未找到 AppScope/app.json5：$appJsonPath"
}
$appJson = Get-Content -LiteralPath $appJsonPath -Raw | ConvertFrom-Json
$VersionName = [string]$appJson.app.versionName
if ([string]::IsNullOrWhiteSpace($VersionName)) {
    throw 'AppScope/app.json5 缺少 app.versionName，无法生成交付产物名。'
}
Write-Host "AHCL 版本：$VersionName（desktop 产品 / 2in1）"

# ---- 构建（可跳过） ----
if (-not $SkipBuild) {
    & (Join-Path $ProjectRoot 'build-hap.ps1') -Product $Product -HapKind $HapKind
    if ($LASTEXITCODE -ne 0) {
        throw "build-hap.ps1 失败（exit $LASTEXITCODE），交付打包中止。"
    }
}

# ---- 定位 hvigor 产物 ----
$OutputDirectory = Join-Path $ProjectRoot "entry\build\$Product\outputs\$Product"
$Hap = Join-Path $OutputDirectory "entry-$Product-$HapKind.hap"
if (-not (Test-Path -LiteralPath $Hap -PathType Leaf)) {
    # 回退：与 build-hap.ps1 同规则——signingConfigs 未配置时 hvigor 只产出
    # unsigned 包，按实际产物回退并告警；交付命名不含 signed/unsigned 字样，
    # 两种产物走同一交付名（有签名材料的机器产出签名包，无则未签名包）。
    $fallbackKind = if ($HapKind -eq 'signed') { 'unsigned' } else { 'signed' }
    $fallbackHap = Join-Path $OutputDirectory "entry-$Product-$fallbackKind.hap"
    if (Test-Path -LiteralPath $fallbackHap -PathType Leaf) {
        Write-Warning "未找到 entry-$Product-$HapKind.hap，回退到 $fallbackKind 产物（项目 signingConfigs 未配置或签名被跳过）。"
        $Hap = $fallbackHap
        $HapKind = $fallbackKind
    } else {
        $present = @(Get-ChildItem -LiteralPath $OutputDirectory -Filter '*.hap' -ErrorAction SilentlyContinue) |
            ForEach-Object { $_.Name }
        throw "未找到预期构建产物 $Hap（目录内现有: $($present -join ', ')）。" +
            '先去掉 -SkipBuild 完整构建一次。'
    }
}

# ---- 交付命名 + 校验伴生 ----
$DeliveryDir = Join-Path $ProjectRoot 'artifacts\delivery'
New-Item -ItemType Directory -Path $DeliveryDir -Force | Out-Null
$DeliveryName = "AHCL-$Product-$VersionName.hap"
$DeliveryHap = Join-Path $DeliveryDir $DeliveryName
Copy-Item -LiteralPath $Hap -Destination $DeliveryHap -Force

$sha256 = (Get-FileHash -LiteralPath $DeliveryHap -Algorithm SHA256).Hash.ToLowerInvariant()
# sha256sum 兼容格式：两个空格分隔哈希与文件名，`sha256sum -c` 直接可用。
$ChecksumFile = "$DeliveryHap.sha256"
Set-Content -LiteralPath $ChecksumFile -Value "$sha256  $DeliveryName" -NoNewline -Encoding ascii

$hapItem = Get-Item -LiteralPath $DeliveryHap
Write-Host ''
Write-Host '=== 交付产物就绪 ===' -ForegroundColor Green
Write-Host "HAP:    $($hapItem.FullName) ($($hapItem.Length) bytes)"
Write-Host "SHA256: $ChecksumFile"
Write-Host "摘要:   $sha256"
Write-Host ''
Write-Host '上传网盘时保持 .hap 与 .sha256 同目录；stack 包按版本目录另放（见 docs/ayakaleaf-deploy-guide.md）。'
exit 0
