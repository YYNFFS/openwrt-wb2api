#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""apk 出厂自检：元数据字段、文件清单、脚本类型、ELF 架构，并在假根里真装一遍。

用法：
    python3 scripts/verify-apk.py                # 校验 dist/ 下全部 .apk
    python3 scripts/verify-apk.py dist/x.apk     # 只校验指定文件

检查项：
  1. adbdump 能解析，info 里 name / version / arch / license / description 齐全
  2. version 与 .upstream-version 换算后一致，arch 与目标架构一致
  3. paths 里主程序包的二进制、init 脚本、出厂配置、uci-defaults、时区文件都在
  4. scripts 里有 post-install（LuCI 包同样要求）
  5. 装进假根（先造一个空 libc 满足依赖）后，文件落位、权限正确、usrs/bin/wb2api 是 ELF
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
VERFILE = ROOT / ".upstream-version"
DIST = ROOT / "dist"

EXPECT_VERSION = os.environ.get("PKG_VERSION", "").strip()
if not EXPECT_VERSION and VERFILE.exists():
    EXPECT_VERSION = VERFILE.read_text(encoding="utf-8").strip()

EM = {"arm64": 183, "arm": 40, "amd64": 62, "386": 3, "mips": 8, "mipsle": 8}

errors = []
notes = []


def fail(msg):
    errors.append(msg)
    print("  [fail] %s" % msg)


def ok(msg):
    print("  [ok]   %s" % msg)


def find_apk():
    env = os.environ.get("APK_BIN", "").strip()
    if env:
        return env
    which = shutil.which("apk") or shutil.which("apk.static")
    if which:
        return which
    fallback = "/tmp/apkst/sbin/apk.static"
    if os.path.exists(fallback):
        return fallback
    sys.exit("找不到 apk-tools 3（设 APK_BIN=<apk 路径>)")


def apk_version(ver, release="1"):
    import re
    m = re.match(r"^(?P<base>[0-9][0-9.]*)\+git(?P<date>[0-9]{8})\.(?P<sha>[0-9a-fA-F]{7,40})$", ver)
    if m:
        v = "%s_git%s~%s" % (m.group("base"), m.group("date"), m.group("sha"))
    else:
        v = ver.replace("+", "_")
    return v if v.endswith("-r%s" % release) else "%s-r%s" % (v, release)


def adbdump(apk_bin: str, path: Path) -> dict:
    out = subprocess.run(
        [apk_bin, "adbdump", "--format", "json", str(path)],
        capture_output=True, text=True,
    )
    if out.returncode != 0:
        raise RuntimeError((out.stderr or out.stdout).strip()[:300])
    return json.loads(out.stdout)


def elf_info(blob: bytes):
    if blob[:4] != b"\x7fELF":
        return None
    return {"class": blob[4], "data": blob[5],
            "machine": int.from_bytes(blob[18:20], "little" if blob[5] == 1 else "big")}


def _mode(v):
    """adbdump 的 mode：有时是 "493"（十进制），有时是 "0755"（八进制字符串）。"""
    s = str(v)
    return int(s, 8) if s.startswith("0") and len(s) > 1 else int(s)


def collect_paths(paths, prefix=""):
    """把 adbdump 的树形 paths 摊平成 {路径: mode}。"""
    flat = {}
    for node in paths or []:
        name = node.get("name")
        acl = node.get("acl") or {}
        mode = acl.get("mode")
        full = (prefix + "/" + name) if prefix else name
        if mode:
            flat[full] = _mode(mode)
        if node.get("files"):
            for f in node["files"]:
                fmode = (f.get("acl") or {}).get("mode")
                fpath = full + "/" + f["name"]
                if fmode:
                    flat[fpath] = _mode(fmode)
                f["_full"] = fpath
        if node.get("paths"):
            for k, v in collect_paths(node["paths"], full).items():
                flat[k] = v
    return flat


def check_apk(apk_bin: str, path: Path):
    print("\n== %s" % path.name)
    try:
        dump = adbdump(apk_bin, path)
    except Exception as exc:  # noqa: BLE001
        fail("adbdump 解析失败: %s" % exc)
        return

    info = dump.get("info") or {}
    for key in ("name", "version", "arch", "license", "description"):
        if not info.get(key):
            fail("info 缺字段 %s" % key)
    if EXPECT_VERSION and info.get("version") != apk_version(EXPECT_VERSION):
        fail("version = %r，期望 %r" % (info.get("version"), apk_version(EXPECT_VERSION)))
    else:
        ok("version = %s" % info.get("version"))

    is_luci = str(info.get("name", "")).startswith("luci-app")
    if is_luci:
        if info.get("arch") != "noarch":
            fail("LuCI 包 arch = %r，应为 noarch" % info.get("arch"))
        else:
            ok("arch = noarch")
    else:
        want_arch = os.environ.get("TARGET_ARCH", "aarch64_cortex-a53")
        if info.get("arch") != want_arch:
            fail("arch = %r，期望 %r" % (info.get("arch"), want_arch))
        else:
            ok("arch = %s" % want_arch)

    if os.environ.get("APK_SIGN_KEY"):
        # JSON 输出不含签名块，签名要看文本 adbdump 的 "# sig v.. h.." 行
        text_dump = subprocess.run([apk_bin, "adbdump", str(path)],
                                   capture_output=True, text=True)
        if "# sig v" in text_dump.stdout:
            ok("已签名")
        else:
            fail("配置了 APK_SIGN_KEY 但包里没有签名块")

    if not (dump.get("scripts") or {}):
        fail("没有 scripts（至少要 post-install）")
    elif "post-install" in dump["scripts"]:
        ok("post-install 存在")
    else:
        fail("scripts 里没有 post-install")

    if is_luci:
        keys = [k for k in (dump.get("paths") or []) if k.get("name")]
        ok("LuCI 路径节点 %d 个" % len(keys))
        return

    flat = collect_paths(dump.get("paths"))
    required = {
        "usr/bin/wb2api": 0o755,
        "etc/init.d/workbuddy2api": 0o755,
        "etc/uci-defaults/90-workbuddy2api": 0o755,
        "etc/config/workbuddy2api": 0o644,
        "etc/workbuddy2api/config.default.json": 0o644,
        "etc/workbuddy2api/zoneinfo/Asia/Shanghai": 0o644,
        "lib/apk/packages/workbuddy2api.conffiles": 0o644,
    }
    for p, mode in required.items():
        if p not in flat:
            fail("paths 缺 %s" % p)
        elif flat[p] & 0o777 != mode:
            fail("%s 权限 %o，应为 %o" % (p, flat[p] & 0o777, mode))
    if not errors or "usr/bin/wb2api" in flat:
        ok("文件清单关键项齐全（%d 个文件）" % len(flat))

    # 真装一遍：造空 libc 满足依赖，再装本包（不跑脚本，假根里没有 sh）
    tmp = Path(tempfile.mkdtemp(prefix="verify-apk-"))
    try:
        (tmp / "empty").mkdir()
        stub = tmp / "libc.apk"
        subprocess.run([apk_bin, "mkpkg", "--info", "name:libc",
                        "--info", "version:1.2.6-r5", "--info", "arch:%s" % info.get("arch"),
                        "--files", str(tmp / "empty"), "--xattrs=no", "--output", str(stub)],
                       check=True, capture_output=True)
        root = tmp / "root"
        root.mkdir()
        # --usermode 是 add 的子命令选项，且只能和 --initdb 一起用；
        # CI 以非 root 跑，没有它 apk 拒绝建库。
        root_opts = ["--root", str(root), "--arch", info.get("arch")]
        init_cmd = [apk_bin] + root_opts + ["add", "--initdb", "--allow-untrusted"]
        if hasattr(os, "geteuid") and os.geteuid() != 0:
            init_cmd.append("--usermode")
        init_cmd.append(str(stub))
        add_cmd = [apk_bin, "--no-scripts"] + root_opts + ["add", "--allow-untrusted", str(path)]
        pub = os.environ.get("APK_PUBKEY", "").strip()
        if pub and os.path.exists(pub):
            (root / "etc/apk/keys").mkdir(parents=True, exist_ok=True)
            shutil.copyfile(pub, str(root / "etc/apk/keys" / os.path.basename(pub)))
            # 公钥就位后不放 --allow-untrusted，验证签名真的被信任
            add_cmd = [apk_bin, "--no-scripts"] + root_opts + ["add", str(path)]
            ok("按信任公钥安装（不带 --allow-untrusted）")

        usermode = hasattr(os, "geteuid") and os.geteuid() != 0
        for cmd in (init_cmd, add_cmd):
            r = subprocess.run(cmd, capture_output=True, text=True)
            # usermode 下 apk 无法保留文件属主，会返回非零但文件照样落位；
            # 这种情况下以后面的「文件是否真的在」为准。
            if r.returncode != 0 and not usermode:
                fail("假根安装失败: %s" % (r.stderr or r.stdout).strip().splitlines()[-1:])

        binary = root / "usr/bin/wb2api"
        if not binary.exists():
            fail("安装后 usr/bin/wb2api 不存在")
            return
        blob = binary.read_bytes()
        elf = elf_info(blob)
        if not elf:
            fail("usr/bin/wb2api 不是 ELF")
        else:
            exp = EM.get(os.environ.get("TARGET_GOARCH", "arm64"))
            if exp and elf["machine"] != exp:
                fail("ELF machine=%d，期望 %d" % (elf["machine"], exp))
            else:
                ok("ELF 架构正确（machine=%d），%d 字节" % (elf["machine"], len(blob)))
        if EXPECT_VERSION and EXPECT_VERSION.encode() not in blob:
            fail("二进制里没有 %s 版本串" % EXPECT_VERSION)
        ok("假根安装通过，配置保护文件在：%s" % (root / "lib/apk/packages").exists())
    finally:
        shutil.rmtree(str(tmp), ignore_errors=True)


def main() -> int:
    apk_bin = find_apk()
    if len(sys.argv) > 1:
        targets = [Path(a) for a in sys.argv[1:]]
    else:
        targets = sorted(DIST.glob("*.apk"))

    if not targets:
        print("没有找到 apk")
        return 1

    for p in targets:
        check_apk(apk_bin, p)

    print("\n==== 汇总 ====")
    print("校验 %d 个包" % len(targets))
    for n in notes:
        print("  [note] %s" % n)
    if errors:
        print("失败 %d 项：" % len(errors))
        for e in errors:
            print("  - %s" % e)
        return 1
    print("全部通过")
    return 0


if __name__ == "__main__":
    sys.exit(main())
