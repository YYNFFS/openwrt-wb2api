#!/usr/bin/env bash
#
# 把上游 workbuddy2api-panel 的最新 HEAD 同步进本仓库的包内源码，并重算版本号。
#
# 做什么：
#   1. 浅克隆上游（默认 misakano7545/workbuddy2api-panel）
#   2. rsync 覆盖 package/workbuddy2api/src（--delete，删掉上游已移除的文件）
#   3. go mod vendor（OpenWrt SDK 离线编译需要 vendor/）
#   4. 重新生成 files/config.default.json（上游 config.example.json 的 OpenWrt 口径）
#   5. 版本号 = 基础版本 +git<YYYYMMDD>.<sha7>，写进两个 Makefile 与 .upstream-version
#   6. 记录 .upstream-commit / .upstream-date / .upstream-subject 供工作流判断是否变更
#   7. 用 scripts/update-readme-version.py 重写 README 顶部的版本说明（锚点块 + 基础版本）
#
# 用法：
#   bash scripts/sync-upstream.sh                 # 正常同步
#   UPSTREAM_URL=... bash scripts/sync-upstream.sh
#
# 退出码：0 = 同步完成（不代表有文件变化，变化与否由调用方看 git status）
set -euo pipefail

UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/misakano7545/workbuddy2api-panel.git}"
UPSTREAM_BRANCH="${UPSTREAM_BRANCH:-}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

SRC="package/workbuddy2api/src"
MAIN_MK="package/workbuddy2api/Makefile"
LUCI_MK="package/luci-app-workbuddy2api/Makefile"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# python 挑选（gen-default-config.py 与 patches/apply.py 都只要标准库）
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

echo "== 克隆上游 $UPSTREAM_URL"
if [ -n "$UPSTREAM_BRANCH" ]; then
	git clone --quiet --depth 1 --branch "$UPSTREAM_BRANCH" "$UPSTREAM_URL" "$TMP/up"
else
	git clone --quiet --depth 1 "$UPSTREAM_URL" "$TMP/up"
fi

SHA="$(git -C "$TMP/up" rev-parse HEAD)"
SHORT="$(git -C "$TMP/up" rev-parse --short=7 HEAD)"
UDATE="$(git -C "$TMP/up" log -1 --format=%cs)"
SUBJ="$(git -C "$TMP/up" log -1 --format=%s)"
echo "   上游 HEAD = $SHA"
echo "   时间 = $UDATE"
echo "   摘要 = $SUBJ"

echo "== 同步源码 -> $SRC"
mkdir -p "$SRC"
# 排除 git 元数据与 GitHub 模板：包内只需要能编译的东西
if command -v rsync >/dev/null 2>&1; then
	rsync -a --delete \
		--exclude '.git/' \
		--exclude '.github/' \
		--exclude '.gitattributes' \
		--exclude '.gitignore' \
		"$TMP/up/" "$SRC/"
else
	# 没装 rsync（比如纯净 Windows）：清空后整份复制，vendor 反正要重建
	echo "   (没有 rsync，改用 tar 复制)"
	find "$SRC" -mindepth 1 -delete 2>/dev/null || true
	mkdir -p "$SRC"
	( cd "$TMP/up" && tar -cf - --exclude .git --exclude .github --exclude .gitattributes --exclude .gitignore . ) \
		| ( cd "$SRC" && tar -xf - )
fi

echo "== 清掉上游的 .gitignore"
# 上游仓库有 `*.md` 这类忽略规则，internal/prompt/defaultprompt.md 被 go:embed 依赖，
# 留着这些规则会导致同步后提交漏文件（CI 里表现为 pattern ...: no matching files found）。
find "$SRC" -name '.gitignore' -type f -delete 2>/dev/null || true

echo "== 打本仓库的改动补丁"
# src 是 rsync --delete 覆盖过来的，面板更新器与仓库指向的改动都在 patches/ 里，
# 每次同步后重新打一遍（幂等）。锚点对不上会非零退出，让 CI 直接红。
if [ -f package/workbuddy2api/patches/apply.py ]; then
	"$PY" package/workbuddy2api/patches/apply.py
else
	echo "!! 找不到 package/workbuddy2api/patches/apply.py" >&2
	exit 1
fi

echo "== go mod vendor"
(
	cd "$SRC"
	GOFLAGS= GOTOOLCHAIN=auto go mod vendor
)

echo "== 重新生成 config.default.json"
"$PY" scripts/gen-default-config.py

echo "== 计算版本号"
BASE="$(sed -n 's/^PKG_VERSION:=\([0-9][0-9.]*\).*/\1/p' "$MAIN_MK" | head -1)"
[ -n "$BASE" ] || BASE="1.14.0"
STAMP="${UDATE//-/}"
VERSION="${BASE}+git${STAMP}.${SHORT}"
echo "   基础版本 = $BASE"
echo "   本次版本 = $VERSION"

# Makefile 里写 apk 版本语法（25.12 的 apk 不接受 "+"，SDK 编译要用这个）；
# 预编译打包仍读 .upstream-version 的 "+git" 形式，打包脚本自己换算。
APK_VERSION="${BASE}_git${STAMP}~${SHORT}"
sed -i "s|^PKG_VERSION:=.*|PKG_VERSION:=${APK_VERSION}|" "$MAIN_MK"
sed -i "s|^PKG_RELEASE:=.*|PKG_RELEASE:=1|" "$MAIN_MK"
sed -i "s|^PKG_VERSION:=.*|PKG_VERSION:=${APK_VERSION}|" "$LUCI_MK"
sed -i "s|^PKG_RELEASE:=.*|PKG_RELEASE:=1|" "$LUCI_MK"

printf '%s\n' "$SHA"   > .upstream-commit
printf '%s\n' "$VERSION" > .upstream-version
printf '%s\n' "$UDATE" > .upstream-date
printf '%s\n' "$SUBJ"  > .upstream-subject

echo "== 同步 README 版本说明"
# README 顶部那段由锚点包着，版本/commit/日期/摘要每次同步后重写，避免文档落后于包
"$PY" scripts/update-readme-version.py

echo "== 结果"
grep -h '^PKG_VERSION:' "$MAIN_MK" "$LUCI_MK" | sed 's/^/   /'
echo "   $(cat .upstream-commit)  $(cat .upstream-date)"
