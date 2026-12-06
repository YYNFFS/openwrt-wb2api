#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把预编译二进制 + 包内脚本打成 OpenWrt 25.12 的 apk（apk-tools 3 / APKv3 格式）。

OpenWrt 从 25.12 起把包管理器换成 apk（apk-tools 3.0.x），ipk 不再被识别。
APKv3 包是二进制 ADB 容器，不能像 ipk 那样手写 tar，因此这里直接调用 apk-tools
自带的 `apk mkpkg`（与 OpenWrt 打包链路同一套工具，字段名也照 package-pack.mk）。

用法：
    # 主程序包（按架构）
    python3 scripts/build-apk.py --arch aarch64_cortex-a53 \
        --binary prebuilt/wb2api-linux-arm64 --out dist

    # LuCI 界面包（arch: noarch，只需打一次）
    python3 scripts/build-apk.py --only luci --out dist

apk 二进制查找顺序：$APK_BIN > PATH 里的 apk > /tmp/apkst/sbin/apk.static。
"""

import argparse
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PKG_DIR = ROOT / "package"
MAIN_FILES = PKG_DIR / "workbuddy2api" / "files"
LUCI_ROOT = PKG_DIR / "luci-app-workbuddy2api" / "root"
PREBUILT = ROOT / "prebuilt"

VERFILE = ROOT / ".upstream-version"


def _resolve_version() -> str:
    v = os.environ.get("PKG_VERSION", "").strip()
    if not v and VERFILE.exists():
        v = VERFILE.read_text(encoding="utf-8").strip()
    return v or "1.15.0"


VERSION = _resolve_version()
RELEASE = (os.environ.get("PKG_RELEASE", "").strip() or "1")
MAINTAINER = "YG"
LICENSE = "MIT"
URL = "https://github.com/YYNFFS/openwrt-wb2api"
EPOCH = 1735689600  # 固定时间戳，保证可复现构建

CONFFILES = ["/etc/config/workbuddy2api", "/etc/workbuddy2api/config.default.json"]


_GIT_VER = re.compile(r"^(?P<base>[0-9][0-9.]*)\+git(?P<date>[0-9]{8})\.(?P<sha>[0-9a-fA-F]{7,40})$")


def apk_version(ver: str, release: str) -> str:
    """把仓库的 `1.15.0+git20261202.9d1d019` 转成 apk 认可的版本串。

    apk 版本语法只允许 number/letter/_suffix{~hash}-r#，`+` 与后缀后的点都非法：
    `1.15.0_git20261202.9d1d019` 会被判 invalid。合法写法是 `_git<日期>~<sha>`，
    `_git` 后缀排序高于裸版本号，`~hash` 只在同日期时打破平局 —— 正是「基础版本
    优先、同版本按提交日期、同日按 sha」的三层比较。
    """
    m = _GIT_VER.match(ver)
    if m:
        v = "%s_git%s~%s" % (m.group("base"), m.group("date"), m.group("sha"))
    else:
        v = ver.replace("+", "_")
    if not v.endswith("-r%s" % release):
        v = "%s-r%s" % (v, release)
    return v


def apk_filename_version(ver: str) -> str:
    """包文件名里把 `~` 换成 `.`。

    原因：GitHub Release 会把资产名里的 `~` 改写成 `.`，写成 `~` 的资产名在
    Releases 页面/下载 URL 上都对不上（实际 404）。apk 只要求「元数据版本」合法，
    不要求文件名与版本一致，所以文件名用点、元数据保持 `_git…~…`。
    """
    return apk_version(ver, RELEASE).replace("~", ".")


def find_apk() -> str:
    env = os.environ.get("APK_BIN", "").strip()
    if env:
        return env
    which = shutil.which("apk") or shutil.which("apk.static")
    if which:
        return which
    fallback = "/tmp/apkst/sbin/apk.static"
    if os.path.exists(fallback):
        return fallback
    sys.exit("找不到 apk-tools 3（设 APK_BIN=<apk 路径>）")


def put(dst: Path, src: Path, mode: int) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(str(src), str(dst))
    os.chmod(str(dst), mode)


def put_text(dst: Path, text: str, mode: int) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    dst.write_text(text, encoding="utf-8", newline="\n")
    os.chmod(str(dst), mode)


def write_bookkeeping(root: Path, name: str) -> None:
    """写 OpenWrt apk 兼容层要的三份记录（与 package-pack.mk 一致）。

    - lib/apk/packages/<name>.list           文件清单（sysupgrade 保文件用）
    - lib/apk/packages/<name>.conffiles      配置清单
    - lib/apk/packages/<name>.conffiles_static  配置 + sha256，升级时判「用户改过没」
    """
    pkg = root / "lib/apk/packages"
    pkg.mkdir(parents=True, exist_ok=True)

    entries = []
    for dirpath, _dirnames, filenames in os.walk(str(root)):
        for fn in sorted(filenames):
            full = Path(dirpath) / fn
            rel = full.relative_to(root).as_posix()
            if rel.startswith("lib/apk/packages/"):
                continue
            if full.is_symlink() or full.is_file():
                entries.append("/" + rel)
    def write_rec(fname, text):
        p = pkg / fname
        p.write_text(text, encoding="utf-8", newline="\n")
        os.chmod(str(p), 0o644)

    write_rec("%s.list" % name, "\n".join(sorted(entries)) + "\n")
    write_rec("%s.conffiles" % name, "\n".join(CONFFILES) + "\n")

    lines = []
    for cf in CONFFILES:
        p = root / cf.lstrip("/")
        if not p.exists():
            continue
        sha = hashlib.sha256(p.read_bytes()).hexdigest()
        lines.append("%s %s" % (cf, sha))
    write_rec("%s.conffiles_static" % name, "\n".join(lines) + "\n")


MAIN_POST_INSTALL = """#!/bin/sh
[ -n "$IPKG_INSTROOT" ] || {
\tchmod 700 /etc/workbuddy2api 2>/dev/null
\t# 自定义 postinst 覆盖了默认流程，uci-defaults 必须自己跑
\tif [ -x /etc/uci-defaults/90-workbuddy2api ]; then
\t\t( unset IPKG_INSTROOT; /etc/uci-defaults/90-workbuddy2api )
\t\trm -f /etc/uci-defaults/90-workbuddy2api
\tfi
\t/etc/init.d/workbuddy2api enable
\t/etc/init.d/workbuddy2api restart >/dev/null 2>&1
}
exit 0
"""

MAIN_POST_UPGRADE = """#!/bin/sh
export PKG_UPGRADE=1
[ -n "$IPKG_INSTROOT" ] || {
\tchmod 700 /etc/workbuddy2api 2>/dev/null
\t# 升级时不重跑 uci-defaults：防火墙规则与 config.json 已经存在
\trm -f /etc/uci-defaults/90-workbuddy2api
\t/etc/init.d/workbuddy2api enable
\t/etc/init.d/workbuddy2api restart >/dev/null 2>&1
}
exit 0
"""

MAIN_PRE_DEINSTALL = """#!/bin/sh
[ -n "$IPKG_INSTROOT" ] || {
\t/etc/init.d/workbuddy2api stop >/dev/null 2>&1
\t/etc/init.d/workbuddy2api disable
}
exit 0
"""

LUCI_POST_INSTALL = """#!/bin/sh
[ -n "$IPKG_INSTROOT" ] || {
\trm -f /tmp/luci-indexcache* 2>/dev/null
\t/etc/init.d/rpcd reload >/dev/null 2>&1
}
exit 0
"""


def sign_pkg(apk: str, path: Path) -> None:
    """有 APK_SIGN_KEY 就签名；签名后 apk add 不再需要 --allow-untrusted（前提是公钥已放进 /etc/apk/keys）。"""
    key = os.environ.get("APK_SIGN_KEY", "").strip()
    if not key:
        return
    if not os.path.exists(key):
        sys.exit("APK_SIGN_KEY 指向的文件不存在：%s" % key)
    print(">> 签名 %s" % path.name)
    subprocess.run(
        [apk, "--allow-untrusted", "adbsign", "--sign-key", key, "--reset-signatures", str(path)],
        check=True,
    )


def run_mkpkg(apk: str, out: Path, info: list, scripts: list, files: Path) -> None:
    cmd = [apk, "mkpkg"]
    for item in info:
        cmd += ["--info", item]
    for item in scripts:
        cmd += ["--script", item]
    cmd += ["--files", str(files), "--xattrs=no", "--output", str(out)]
    print(">> " + " ".join(("[%s]" % c) if c.startswith("--") else c for c in cmd))
    subprocess.run(cmd, check=True)


def build_main(arch: str, binary: Path, out_dir: Path) -> Path:
    staging = Path(tempfile.mkdtemp(prefix="wb2api-apk-main-"))
    scripts_dir = Path(tempfile.mkdtemp(prefix="wb2api-apk-scripts-"))
    try:
        put(staging / "usr/bin/wb2api", binary, 0o755)
        put(staging / "etc/init.d/workbuddy2api", MAIN_FILES / "workbuddy2api.init", 0o755)
        put(staging / "etc/config/workbuddy2api", MAIN_FILES / "workbuddy2api.config", 0o644)
        put(staging / "etc/workbuddy2api/config.default.json",
            MAIN_FILES / "config.default.json", 0o644)
        put(staging / "etc/uci-defaults/90-workbuddy2api",
            MAIN_FILES / "90-workbuddy2api", 0o755)
        put(staging / "etc/workbuddy2api/zoneinfo/Asia/Shanghai",
            MAIN_FILES / "zoneinfo" / "Asia" / "Shanghai", 0o644)
        (staging / "etc/workbuddy2api/auths").mkdir(parents=True, exist_ok=True)
        (staging / "etc/workbuddy2api/data").mkdir(parents=True, exist_ok=True)

        write_bookkeeping(staging, "workbuddy2api")

        put_text(scripts_dir / "post-install", MAIN_POST_INSTALL, 0o755)
        put_text(scripts_dir / "post-upgrade", MAIN_POST_UPGRADE, 0o755)
        put_text(scripts_dir / "pre-deinstall", MAIN_PRE_DEINSTALL, 0o755)

        ver = apk_version(VERSION, RELEASE)
        out = out_dir / ("workbuddy2api-%s.apk" % apk_filename_version(VERSION))
        out_dir.mkdir(parents=True, exist_ok=True)

        installed_kb = sum(
            f.stat().st_size for f in staging.rglob("*") if f.is_file()
        ) // 1024

        run_mkpkg(
            find_apk(),
            out,
            info=[
                "name:workbuddy2api",
                "version:%s" % ver,
                "description:WorkBuddy/CodeBuddy -> OpenAI compatible API gateway with web panel",
                "arch:%s" % arch,
                "license:%s" % LICENSE,
                "origin:package/workbuddy2api",
                "url:%s" % URL,
                "maintainer:%s" % MAINTAINER,
                "provides:wb2api",
                "build-time:%d" % EPOCH,
                "depends:libc",
            ],
            scripts=[
                "post-install:%s" % (scripts_dir / "post-install"),
                "post-upgrade:%s" % (scripts_dir / "post-upgrade"),
                "pre-deinstall:%s" % (scripts_dir / "pre-deinstall"),
            ],
            files=staging,
        )
        sign_pkg(find_apk(), out)
        return out
    finally:
        shutil.rmtree(str(staging), ignore_errors=True)
        shutil.rmtree(str(scripts_dir), ignore_errors=True)


def build_luci(out_dir: Path) -> Path:
    staging = Path(tempfile.mkdtemp(prefix="wb2api-apk-luci-"))
    scripts_dir = Path(tempfile.mkdtemp(prefix="wb2api-apk-luci-scripts-"))
    try:
        for dirpath, _dirnames, filenames in os.walk(str(LUCI_ROOT)):
            for fn in filenames:
                src = Path(dirpath) / fn
                rel = src.relative_to(LUCI_ROOT)
                mode = 0o755 if os.access(str(src), os.X_OK) else 0o644
                put(staging / rel, src, mode)

        write_bookkeeping(staging, "luci-app-workbuddy2api")
        put_text(scripts_dir / "post-install", LUCI_POST_INSTALL, 0o755)

        ver = apk_version(VERSION, RELEASE)
        out = out_dir / ("luci-app-workbuddy2api-%s.apk" % apk_filename_version(VERSION))
        out_dir.mkdir(parents=True, exist_ok=True)

        installed_kb = sum(
            f.stat().st_size for f in staging.rglob("*") if f.is_file()
        ) // 1024

        run_mkpkg(
            find_apk(),
            out,
            info=[
                "name:luci-app-workbuddy2api",
                "version:%s" % ver,
                "description:LuCI app for WorkBuddy2API",
                "arch:noarch",
                "license:%s" % LICENSE,
                "origin:package/luci-app-workbuddy2api",
                "url:%s" % URL,
                "maintainer:%s" % MAINTAINER,
                "build-time:%d" % EPOCH,
                "depends:luci-base workbuddy2api",
            ],
            scripts=["post-install:%s" % (scripts_dir / "post-install")],
            files=staging,
        )
        sign_pkg(find_apk(), out)
        return out
    finally:
        shutil.rmtree(str(staging), ignore_errors=True)
        shutil.rmtree(str(scripts_dir), ignore_errors=True)


def main() -> int:
    ap = argparse.ArgumentParser(description="Build OpenWrt 25.12 apk for workbuddy2api")
    ap.add_argument("--arch", help="OpenWrt 架构名，如 aarch64_cortex-a53")
    ap.add_argument("--binary", help="该架构的 wb2api 二进制路径")
    ap.add_argument("--out", default=str(ROOT / "dist"), help="输出目录")
    ap.add_argument("--only", choices=["main", "luci", "all"], default="main")
    ap.add_argument("--all", action="store_true", help="按 ARCH_MAP 打完所有架构")
    args = ap.parse_args()

    if args.all:
        args.only = "all"

    built = []
    if args.only in ("main", "all"):
        if not args.arch or not args.binary:
            ap.error("--only main 需要 --arch 与 --binary")
        b = Path(args.binary)
        if not b.exists():
            ap.error("二进制不存在: %s" % b)
        built.append(build_main(args.arch, b, Path(args.out)))
        print("built %s" % built[-1].name)

    if args.only in ("luci", "all"):
        built.append(build_luci(Path(args.out)))
        print("built %s" % built[-1].name)

    for p in built:
        print("%12d  %s" % (p.stat().st_size, p))
    return 0


if __name__ == "__main__":
    sys.exit(main())
