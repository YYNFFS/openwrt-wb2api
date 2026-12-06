#!/bin/sh
# 下载 apk-tools 3 的静态二进制（Alpine 的 apk-tools-static 包）到 .toolchain/
#
# 为什么要它：OpenWrt 25.12 的包是 APKv3（ADB 容器），只能用 apk-tools 自带的
# `apk mkpkg` 生成；这里取 Alpine 的静态构建，不依赖目标机或 SDK。
#
# 用法：
#   bash scripts/fetch-apk-tools.sh                  # 装到 <repo>/.toolchain/apk.static
#   bash scripts/fetch-apk-tools.sh /some/dir        # 装到指定目录
#
# 镜像按顺序尝试：清华 → 阿里云 → 官方 CDN。
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT_DIR="${1:-$ROOT/.toolchain}"
mkdir -p "$OUT_DIR"

case "$(uname -m)" in
	x86_64 | amd64) AARCH=x86_64 ;;
	aarch64 | arm64) AARCH=aarch64 ;;
	*) echo "不支持的构建机架构：$(uname -m)" >&2; exit 1 ;;
esac

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fetch() {
	base="$1"
	page="$TMP/index.html"
	curl -fsSL -m 60 "$base/alpine/edge/main/$AARCH/" -o "$page" || return 1
	file=$(grep -oE 'apk-tools-static-[0-9][^"]*\.apk' "$page" | sort -u | tail -1)
	[ -n "$file" ] || return 1
	curl -fsSL -m 180 "$base/alpine/edge/main/$AARCH/$file" -o "$TMP/apk-static.apk" || return 1
	echo "   取到 $file"
	return 0
}

echo "== 构建机 $AARCH，目标目录 $OUT_DIR"
ok=0
for base in "https://mirrors.tuna.tsinghua.edu.cn" "https://mirrors.aliyun.com" "https://dl-cdn.alpinelinux.org"; do
	echo "== 尝试 $base"
	if fetch "$base"; then ok=1; break; fi
done
[ "$ok" = 1 ] || { echo "所有镜像都取不到 apk-tools-static" >&2; exit 1; }

tar -xzf "$TMP/apk-static.apk" -C "$TMP" sbin/apk.static
install -m 0755 "$TMP/sbin/apk.static" "$OUT_DIR/apk.static"
echo "== 版本：$("$OUT_DIR/apk.static" --version 2>&1 | head -1)"
echo "== 已安装 $OUT_DIR/apk.static"
