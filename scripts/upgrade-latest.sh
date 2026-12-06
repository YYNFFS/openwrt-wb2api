#!/bin/sh
#
# 在 OpenWrt / ImmortalWrt 路由器上直接跑：从 GitHub Releases 拉最新版并安装。
# 自动识别包管理器：apk（25.12+）走 apk add，opkg（24.10 及更早）走 opkg install。
#
# 用法（路由器上）：
#   sh /tmp/upgrade-latest.sh            # 检查并升级到最新
#   sh /tmp/upgrade-latest.sh --check    # 只看有没有新版，不动系统
#   sh /tmp/upgrade-latest.sh --force    # 版本相同也重装
#
# 环境变量：
#   REPO=YYNFFS/openwrt-wb2api          仓库
#   ASSET_HOST=https://github.com       Releases 资源下载域名（换了 CDN/镜像时用）
#
# 依赖：curl、sha256sum（busybox 自带）、awk/sed
set -e

REPO=${REPO:-YYNFFS/openwrt-wb2api}
ASSET_HOST=${ASSET_HOST:-https://github.com}
CHECK=0
FORCE=0

for a in "$@"; do
	case "$a" in
	--check) CHECK=1 ;;
	--force) FORCE=1 ;;
	-h | --help)
		sed -n '2,18p' "$0"
		exit 0
		;;
	*)
		echo "未知参数：$a" >&2
		exit 2
		;;
	esac
done

say() { echo "== $*"; }
die() { echo "!! $*" >&2; exit 1; }

# ---------- 设备信息 ----------
[ -f /etc/openwrt_release ] || die "这不是 OpenWrt / ImmortalWrt 系统"
. /etc/openwrt_release
ARCH=${DISTRIB_ARCH:-}
REL=${DISTRIB_RELEASE:-0.0}
[ -n "$ARCH" ] || die "读不到 DISTRIB_ARCH"

if command -v apk >/dev/null 2>&1; then
	PKG=apk
else
	PKG=ipk
fi

MAJ=$(echo "$REL" | sed 's/[^0-9].*//')
MIN=$(echo "$REL" | cut -d. -f2 | sed 's/[^0-9].*//')
MAJ=${MAJ:-0}
MIN=${MIN:-0}
SUF=""
if [ "$PKG" = "ipk" ] && { [ "$MAJ" -lt 24 ] || { [ "$MAJ" -eq 24 ] && [ "$MIN" -lt 10 ]; }; }; then
	SUF="-legacy"
fi

say "系统 $DISTRIB_ID $REL ($ARCH)，包管理器 $PKG"

# ---------- 已装版本 ----------
if [ "$PKG" = "apk" ]; then
	INSTALLED=$(apk info -v workbuddy2api 2>/dev/null | head -1)
	LUCI_INSTALLED=$(apk info -v luci-app-workbuddy2api 2>/dev/null | head -1)
	INSTALLED_VER=${INSTALLED#workbuddy2api-}
	LUCI_VER=${LUCI_INSTALLED#luci-app-workbuddy2api-}
else
	INSTALLED=$(opkg list-installed 2>/dev/null | awk '$1=="workbuddy2api"{print $3}')
	LUCI_INSTALLED=$(opkg list-installed 2>/dev/null | awk '$1=="luci-app-workbuddy2api"{print $3}')
	# opkg 版本形如 <上游版本>-1，比较时去掉 -<release>
	INSTALLED_VER=$(echo "$INSTALLED" | sed 's/-[0-9]*$//')
	LUCI_VER=$(echo "$LUCI_INSTALLED" | sed 's/-[0-9]*$//')
fi
say "已装：workbuddy2api=${INSTALLED:-未装}  luci=${LUCI_INSTALLED:-未装}"

# ---------- 查最新版本 ----------
TAG=$(curl -fsSI -o /dev/null -w '%{redirect_url}' "$ASSET_HOST/$REPO/releases/latest" 2>/dev/null | sed 's#.*/tag/##')
if [ -z "$TAG" ]; then
	# 退一步用 API（有 60 次/小时匿名限额）
	TAG=$(curl -fsSL "https://api.github.com/repos/$REPO/releases/latest" 2>/dev/null |
		sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | head -1)
fi
[ -n "$TAG" ] || die "取不到最新版本号（网络不通或被限流），可稍后重试"
VER=${TAG#v}
say "最新：$VER"

if [ "$FORCE" != 1 ] && [ -n "$INSTALLED_VER" ] && [ "$INSTALLED_VER" = "$VER" ] && [ "$LUCI_VER" = "$VER" ]; then
	say "已是最新，无需升级"
	exit 0
fi

# ---------- 资产文件名 ----------
if [ "$PKG" = "apk" ]; then
	# apk 包名里的版本是 apk 语法（1.15.0_git20261202~9d1d019-r1），与 tag 不同，
	# 优先从 Release 资产列表取真实名字；API 被限流时按同一规则换算兜底。
	ASSETS=$(curl -fsSL "https://api.github.com/repos/$REPO/releases/tags/$TAG" 2>/dev/null || true)
	MAIN=$(echo "$ASSETS" | grep -oE '"name": *"workbuddy2api-[^"]*\.apk"' | head -1 | sed 's/.*"name": *"//;s/"$//')
	LUCI=$(echo "$ASSETS" | grep -oE '"name": *"luci-app-workbuddy2api-[^"]*\.apk"' | head -1 | sed 's/.*"name": *"//;s/"$//')
	if [ -z "$MAIN" ] || [ -z "$LUCI" ]; then
		# 资产名用点（GitHub 会把 ~ 改写成 .），包内版本仍是 _git…~…
		APKVER=$(echo "$VER" | sed -r 's/^([0-9][0-9.]*)\+git([0-9]{8})\.([0-9a-f]{7,40})$/\1_git\2~\3-r1/' | tr '~' '.')
		MAIN="workbuddy2api-${APKVER}.apk"
		LUCI="luci-app-workbuddy2api-${APKVER}.apk"
	fi
else
	MAIN="workbuddy2api_${VER}-1_${ARCH}${SUF}.ipk"
	LUCI="luci-app-workbuddy2api_${VER}-1_all${SUF}.ipk"
fi
say "将安装：$MAIN"
say "        $LUCI"

if [ "$CHECK" = 1 ]; then
	say "--check 模式，到此为止"
	exit 0
fi

# ---------- 下载 ----------
mkdir -p /tmp/wb2api-update
cd /tmp/wb2api-update
# GitHub 直连在国内经常被截断（下到一半就断，sha256 必错），
# 失败或校验不过时自动换加速站重下。
MIRROR=${MIRROR:-https://ghproxy.felicity.land/https://github.com}
KEYFILE=apk-key.pub
for f in "$MAIN" "$LUCI" SHA256SUMS.txt "$KEYFILE"; do
	say "下载 $f"
	if ! curl -fsSL -m 300 -o "$f" "$ASSET_HOST/$REPO/releases/download/$TAG/$f"; then
		[ "$f" = "$KEYFILE" ] && { echo "   没有 $f（未签名发布），跳过"; continue; }
		say "直连失败，改用镜像 $MIRROR"
		curl -fsSL -m 300 -o "$f" "$MIRROR/$REPO/releases/download/$TAG/$f" || {
			[ "$f" = "$KEYFILE" ] && continue
			die "下载失败：$f"
		}
	fi
done

say "校验 SHA256"
for f in "$MAIN" "$LUCI"; do
	want=$(awk -v n="$f" '$2==n{print $1}' SHA256SUMS.txt)
	[ -n "$want" ] || die "SHA256SUMS.txt 里没有 $f"
	got=$(sha256sum "$f" | awk '{print $1}')
	if [ "$want" != "$got" ]; then
		say "$f 校验不符（直连可能被截断），改用镜像重下"
		curl -fsSL -m 300 -o "$f" "$MIRROR/$REPO/releases/download/$TAG/$f" || die "镜像下载失败：$f"
		got=$(sha256sum "$f" | awk '{print $1}')
	fi
	[ "$want" = "$got" ] || die "$f 校验不符：期望 $want 实得 $got（可设 ASSET_HOST / MIRROR 换源）"
	echo "   ok  $f"
done

# ---------- 公钥 ----------
TRUST="--allow-untrusted"
if [ "$PKG" = "apk" ] && [ -s "$KEYFILE" ]; then
	mkdir -p /etc/apk/keys
	cp "$KEYFILE" /etc/apk/keys/
	TRUST=""
	say "已安装签名公钥 /etc/apk/keys/$KEYFILE"
fi

# ---------- 安装 ----------
if [ "$PKG" = "apk" ]; then
	say "安装主程序（apk add --allow-untrusted）"
	apk add $TRUST "/tmp/wb2api-update/$MAIN" 2>&1 | tail -6
	if [ -z "$LUCI_INSTALLED" ] || [ "$LUCI_VER" != "$(apk info -v luci-app-workbuddy2api 2>/dev/null | head -1 | sed 's/^luci-app-workbuddy2api-//')" ]; then
		say "安装 LuCI 界面"
		apk add $TRUST "/tmp/wb2api-update/$LUCI" 2>&1 | tail -4
	else
		say "LuCI 界面已是最新，跳过"
	fi
else
	say "安装主程序"
	opkg install "/tmp/wb2api-update/$MAIN" 2>&1 | tail -4
	if [ -z "$LUCI_INSTALLED" ]; then
		say "安装 LuCI 界面"
		opkg install "/tmp/wb2api-update/$LUCI" 2>&1 | tail -4
	elif [ "$LUCI_VER" != "$VER" ]; then
		say "升级 LuCI 界面"
		opkg install "/tmp/wb2api-update/$LUCI" 2>&1 | tail -4
	else
		say "LuCI 界面已是 $VER，跳过"
	fi
fi

rm -rf /tmp/wb2api-update

# ---------- 验证 ----------
say "重启服务"
/etc/init.d/workbuddy2api restart >/dev/null 2>&1 || true
sleep 3
/etc/init.d/workbuddy2api running && echo "   服务 RUNNING" || echo "   服务 STOPPED"

H=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:7863/healthz)
P=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:7863/panel/)
say "healthz=$H panel=$P"
[ "$H" = "200" ] && [ "$P" = "200" ] || die "升级完成但服务没起来，看 logread -e workbuddy2api"

if [ "$PKG" = "apk" ]; then
	say "当前版本：$(apk info -v workbuddy2api 2>/dev/null | head -1)"
else
	say "当前版本：$(opkg list-installed 2>/dev/null | awk '$1=="workbuddy2api"{print $3}')"
fi
say "完成"
