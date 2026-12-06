<#
  交叉编译目标路由器的 wb2api 二进制，然后打成 ipk（Windows 版）。

  只构建 scripts/target.env 里那一台设备（默认 Cudy TR3000 v1 (ubootmod) +
  ImmortalWrt 25.12：aarch64_cortex-a53 + linux/arm64 + apk），不再全架构出货。

  apk 格式需要 apk-tools 3 的二进制（本机没有就用 -ApkBin 指定，或先跑
  scripts/fetch-apk-tools.sh；Windows 上建议用 WSL 里下好再传路径）。

  用法：
    powershell -ExecutionPolicy Bypass -File scripts\build-all.ps1
    powershell -ExecutionPolicy Bypass -File scripts\build-all.ps1 -Version 1.15.0+git20261201.47e040e -GoRoot D:\go
    powershell -ExecutionPolicy Bypass -File scripts\build-all.ps1 -SkipPack   # 只编二进制

  版本号来源：-Version > 仓库根 .upstream-version > 主 Makefile 的 PKG_VERSION。
#>
param(
	[string]$GoRoot = $env:GOROOT,
	[string]$Python = "python",
	[string]$Version = "",
	[string]$ApkBin = $env:APK_BIN,
	[switch]$SkipPack
)

$ErrorActionPreference = 'Stop'

$Root = Split-Path -Parent $PSScriptRoot
$Src  = Join-Path $Root 'package\workbuddy2api\src'
$Out  = Join-Path $Root 'prebuilt'
$Dist = Join-Path $Root 'dist'

# 目标平台单一来源：scripts\target.env（环境变量优先）
$cfg = @{ TARGET_ARCH = 'aarch64_cortex-a53'; TARGET_GOARCH = 'arm64'; TARGET_PKG = 'apk'; TARGET_FORMAT = 'tgz' }
$targetFile = Join-Path $Root 'scripts\target.env'
if (Test-Path $targetFile) {
	foreach ($line in Get-Content $targetFile -Encoding UTF8) {
		if ($line -match '^\s*:\s*"\$\{(?<k>TARGET_[A-Z_]+):=(?<v>[^}"]*)\}"') {
			$cfg[$Matches.k] = $Matches.v.Trim()
		}
	}
}
foreach ($k in @('TARGET_ARCH', 'TARGET_GOARCH', 'TARGET_PKG', 'TARGET_FORMAT')) {
	$envVal = [Environment]::GetEnvironmentVariable($k)
	if ($envVal) { $cfg[$k] = $envVal }
}
$Arch    = $cfg['TARGET_ARCH']
$GoArch  = $cfg['TARGET_GOARCH']
$Pkg     = $cfg['TARGET_PKG']
$Format  = $cfg['TARGET_FORMAT']

if (-not $Version) {
	$stampFile = Join-Path $Root '.upstream-version'
	if (Test-Path $stampFile) {
		$Version = (Get-Content $stampFile -Raw -Encoding UTF8).Trim()
	}
}
if (-not $Version) {
	$mk = Get-Content (Join-Path $Root 'package\workbuddy2api\Makefile') -Encoding UTF8 |
		Where-Object { $_ -match '^PKG_VERSION:=' } | Select-Object -First 1
	$Version = ($mk -split ':=', 2)[1].Trim()
}
if (-not $Version) { throw "拿不到版本号，用 -Version 指定" }
Write-Host "== 版本 $Version"
Write-Host "== 目标 $Arch（linux/$GoArch，$Pkg 包）"

if (-not $GoRoot -or -not (Test-Path (Join-Path $GoRoot 'bin\go.exe'))) {
	$cmd = Get-Command go -ErrorAction SilentlyContinue
	if ($cmd) { $GoRoot = Split-Path -Parent (Split-Path -Parent $cmd.Source) }
	else { throw "找不到 go，请用 -GoRoot 指定 Go 安装目录" }
}

$env:GOROOT = $GoRoot
$env:PATH = "$GoRoot\bin;$env:PATH"
$env:GOTOOLCHAIN = 'auto'     # go.mod 要求 1.26.10，本地 1.23 会自动拉工具链
$env:CGO_ENABLED = '0'        # 静态链接，不依赖路由器 libc 版本
$env:GOOS = 'linux'
$env:GOFLAGS = '-mod=vendor'  # 离线编译

New-Item -ItemType Directory -Force -Path $Out, $Dist | Out-Null

# 打上本仓库对上游源码的改动（幂等）。sync-upstream.sh 用 rsync --delete 覆盖 src，
# 补丁挂在同步/构建链路上才不会丢；锚点变了脚本非零退出，宁可构建失败也不发没打补丁的包。
$patcher = Join-Path $Root 'package\workbuddy2api\patches\apply.py'
if (Test-Path $patcher) {
	& $Python $patcher
	if ($LASTEXITCODE -ne 0) { throw "patches/apply.py 失败：上游结构可能变了，先看上面的报告" }
}

$LdFlags = "-s -w -X main.appVersion=$Version"

Push-Location $Src
try {
	$env:GOARCH = $GoArch
	Remove-Item env:GOMIPS, env:GOARM -ErrorAction SilentlyContinue
	Write-Host ">> linux/$GoArch -> wb2api-linux-$GoArch"
	$dst = Join-Path $Out "wb2api-linux-$GoArch"
	& go build -trimpath -buildvcs=false -ldflags $LdFlags -o $dst ./cmd/server
	if ($LASTEXITCODE -ne 0) { throw "build $GoArch failed" }
}
finally {
	Pop-Location
	Remove-Item env:GOMIPS, env:GOARM, env:GOFLAGS -ErrorAction SilentlyContinue
}

if ($SkipPack) {
	Write-Host "`n== prebuilt =="
	Get-ChildItem $Out | Select-Object Name, Length
	return
}

# 清掉上一次的产物，避免旧架构 / 旧格式的包混进 dist
Get-ChildItem $Dist -Include '*.ipk','*.apk' -ErrorAction SilentlyContinue | Remove-Item -Force
Remove-Item (Join-Path $Dist 'SHA256SUMS.txt') -ErrorAction SilentlyContinue

$Bin = Join-Path $Out "wb2api-linux-$GoArch"

if ($Pkg -eq 'apk') {
	if (-not $ApkBin -or -not (Test-Path $ApkBin)) {
		throw "apk 格式需要 apk-tools 3：用 -ApkBin 指定 apk.static，或先跑 scripts/fetch-apk-tools.sh（WSL/Linux）"
	}
	$env:APK_BIN = $ApkBin
	& $Python (Join-Path $Root 'scripts\build-apk.py') --arch $Arch --binary $Bin --out $Dist
	if ($LASTEXITCODE -ne 0) { throw "build-apk.py (main) failed" }
	& $Python (Join-Path $Root 'scripts\build-apk.py') --only luci --out $Dist
	if ($LASTEXITCODE -ne 0) { throw "build-apk.py (luci) failed" }
} else {
	& $Python (Join-Path $Root 'scripts\build-ipk.py') --arch $Arch --binary $Bin --format $Format --out $Dist
	if ($LASTEXITCODE -ne 0) { throw "build-ipk.py (main) failed" }
	& $Python (Join-Path $Root 'scripts\build-ipk.py') --only luci --format $Format --out $Dist
	if ($LASTEXITCODE -ne 0) { throw "build-ipk.py (luci) failed" }
}

Write-Host "`n== dist =="
Get-ChildItem $Dist | Select-Object Name, Length