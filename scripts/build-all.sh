#!/bin/sh
#
# 交叉编译目标路由器的 wb2api 二进制，并打成对应格式的包（Linux / macOS / CI 用）。
#
# 只构建 scripts/target.env 里那一台设备：默认 Cudy TR3000 v1 (ubootmod) +
# ImmortalWrt 25.12-SNAPSHOT（aarch64_cortex-a53 + linux/arm64 + apk 格式）。
# 一次构建只有 1 个二进制、2 个包（主程序 + LuCI）。
#
# 格式由 TARGET_PKG 决定：
#   apk = OpenWrt 25.12+（apk-tools 3，ADB 容器）
#   ipk = OpenWrt 24.10 及更早（opkg；tgz 容器 = 24.10+，ar = 22.03/23.05，用 TARGET_FORMAT 选）
#
# 版本号来源：$PKG_VERSION > 仓库根 .upstream-version > Makefile 里的 PKG_VERSION。
# 输出：prebuilt/wb2api-linux-<goarch>（1 个）+ dist/（2 个包）
#
# 用法：
#   ./scripts/build-all.sh                 # 按 target.env 构建
#   ./scripts/build-all.sh --skip-pack     # 只编二进制
#   TARGET_PKG=ipk ./scripts/build-all.sh  # 临时回到 ipk
set -e

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

SRC="package/workbuddy2api/src"
OUT="$ROOT/prebuilt"
DIST="$ROOT/dist"
SKIP_PACK=0
[ "${1:-}" = "--skip-pack" ] && SKIP_PACK=1

# 目标平台单一来源；环境变量优先于文件里的默认值
if [ -f "$ROOT/scripts/target.env" ]; then
	. "$ROOT/scripts/target.env"
fi
TARGET_ARCH="${TARGET_ARCH:-aarch64_cortex-a53}"
TARGET_GOARCH="${TARGET_GOARCH:-arm64}"
TARGET_PKG="${TARGET_PKG:-apk}"
TARGET_FORMAT="${TARGET_FORMAT:-tgz}"

if [ -z "${PKG_VERSION:-}" ]; then
	if [ -f .upstream-version ]; then
		PKG_VERSION=$(cat .upstream-version)
	else
		PKG_VERSION=$(sed -n 's/^PKG_VERSION:=\([0-9][0-9.]*\).*/\1/p' package/workbuddy2api/Makefile | head -1)
	fi
fi
[ -n "$PKG_VERSION" ] || { echo "拿不到版本号，用 PKG_VERSION= 指定" >&2; exit 1; }

echo "== 版本 $PKG_VERSION"
echo "== 目标 $TARGET_ARCH（linux/$TARGET_GOARCH，$TARGET_PKG 包）"
echo "== go $(go version 2>/dev/null || echo '(未找到 go)')"

# python 挑选：打包脚本与 patches/apply.py 都只要标准库
PY="${PYTHON:-}"
if [ -z "$PY" ]; then
	for c in python3 python; do
		if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import sys' >/dev/null 2>&1; then
			PY="$c"
			break
		fi
	done
fi
[ -n "$PY" ] || { echo "no usable python found; set PYTHON=<interpreter>" >&2; exit 1; }
echo "== python: $PY"

# 打上本仓库对上游源码的改动（幂等）。sync-upstream.sh 用 rsync --delete 覆盖 src，
# 补丁挂在同步/构建链路上才不会丢；锚点变了脚本会非零退出，宁可构建失败也不发没打补丁的包。
if [ -f package/workbuddy2api/patches/apply.py ]; then
	"$PY" package/workbuddy2api/patches/apply.py
fi

mkdir -p "$OUT" "$DIST"

# 只编一个 GOARCH
echo ">> linux/$TARGET_GOARCH -> wb2api-linux-$TARGET_GOARCH"
(
	cd "$SRC" && env CGO_ENABLED=0 GOOS=linux GOARCH="$TARGET_GOARCH" GOTOOLCHAIN=auto \
		GOFLAGS=-mod=vendor \
		go build -trimpath -buildvcs=false \
		-ldflags "-s -w -X main.appVersion=$PKG_VERSION" \
		-o "$OUT/wb2api-linux-$TARGET_GOARCH" ./cmd/server
)

echo
echo "== prebuilt"
ls -l "$OUT"

if [ "$SKIP_PACK" = "1" ]; then
	exit 0
fi

# 清掉上一次的产物，避免旧架构 / 旧格式的包混进 dist 被一起发布
rm -f "$DIST"/workbuddy2api_*.ipk "$DIST"/luci-app-workbuddy2api_*.ipk \
	"$DIST"/workbuddy2api-*.apk "$DIST"/luci-app-workbuddy2api-*.apk "$DIST"/SHA256SUMS.txt

BIN="$OUT/wb2api-linux-$TARGET_GOARCH"

if [ "$TARGET_PKG" = "apk" ]; then
	APK_BIN="${APK_BIN:-$ROOT/.toolchain/apk.static}"
	if [ ! -x "$APK_BIN" ]; then
		echo "== 没有 apk-tools，先下载"
		bash scripts/fetch-apk-tools.sh "$ROOT/.toolchain"
		APK_BIN="$ROOT/.toolchain/apk.static"
	fi
	export APK_BIN
	# 有签名私钥就签：.toolchain/apk-sign.pem（CI 从 Secret 落盘到这里）
	if [ -z "${APK_SIGN_KEY:-}" ] && [ -f "$ROOT/.toolchain/apk-sign.pem" ]; then
		APK_SIGN_KEY="$ROOT/.toolchain/apk-sign.pem"
	fi
	if [ -n "${APK_SIGN_KEY:-}" ]; then
		export APK_SIGN_KEY
		openssl rsa -in "$APK_SIGN_KEY" -pubout -out "$DIST/apk-key.pub" 2>/dev/null
		export APK_PUBKEY="$DIST/apk-key.pub"
		echo "== 将用 $APK_SIGN_KEY 签名，公钥 $DIST/apk-key.pub"
	fi
	"$PY" scripts/build-apk.py --arch "$TARGET_ARCH" --binary "$BIN" --out "$DIST"
	"$PY" scripts/build-apk.py --only luci --out "$DIST"
else
	"$PY" scripts/build-ipk.py --arch "$TARGET_ARCH" --binary "$BIN" \
		--format "$TARGET_FORMAT" --out "$DIST"
	"$PY" scripts/build-ipk.py --only luci \
		--format "$TARGET_FORMAT" --out "$DIST"
fi

echo
echo "== dist"
ls -l "$DIST"