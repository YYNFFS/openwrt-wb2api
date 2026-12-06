#!/bin/sh
# 校验 dist/ 下的包：按 target.env 的 TARGET_PKG 分派到 verify-apk.py / verify-ipk.py。
#
# 用法：bash scripts/verify-dist.sh
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

if [ -f "$ROOT/scripts/target.env" ]; then
	. "$ROOT/scripts/target.env"
fi
TARGET_PKG="${TARGET_PKG:-apk}"

ls dist/ || true

if [ "$TARGET_PKG" = "apk" ]; then
	APK_BIN="${APK_BIN:-$ROOT/.toolchain/apk.static}"
	export APK_BIN
	n=$(ls dist/*.apk 2>/dev/null | wc -l)
	# 只发目标架构：主程序 + LuCI 两个包，多了说明有旧产物没清干净
	[ "$n" -eq 2 ] || { echo "dist 里不是 2 个 apk（主程序 + LuCI）"; exit 1; }
	exec python3 scripts/verify-apk.py dist/*.apk
else
	n=$(ls dist/*.ipk 2>/dev/null | wc -l)
	[ "$n" -eq 2 ] || { echo "dist 里不是 2 个 ipk（主程序 + LuCI）"; exit 1; }
	exec python3 scripts/verify-ipk.py dist/*.ipk
fi
