#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 README 里的版本说明同步成当前 `.upstream-*` 记录。

为什么需要它：`scripts/sync-upstream.sh` 每次跟随上游都会改包版本、commit、日期、
提交摘要，README 顶部那段如果靠手改，必然越拖越旧（上一轮就停在 1.14.0/24e59f8）。
现在这段由锚点包起来，同步脚本写完记录文件后立刻调用本脚本重写：

    <!-- upstream-version:start -->
    ... 自动生成的内容 ...
    <!-- upstream-version:end -->

同时把「当前基础版本是 **X**」那行改成新的基础版本。

用法：
    python3 scripts/update-readme-version.py          # 写入
    python3 scripts/update-readme-version.py --check  # 只检查，不一致退出 1

退出码：0 = 一致/已更新；1 = README 缺锚点或 --check 下不一致；2 = 记录文件缺失。
"""

import argparse
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
README = ROOT / "README.md"
UPSTREAM_REPO = "misakano7545/workbuddy2api-panel"

START = "<!-- upstream-version:start -->"
END = "<!-- upstream-version:end -->"


def read_text(path: Path) -> str:
    return path.read_text(encoding="utf-8")


def load_records() -> dict:
    files = {
        "version": ROOT / ".upstream-version",
        "commit": ROOT / ".upstream-commit",
        "date": ROOT / ".upstream-date",
        "subject": ROOT / ".upstream-subject",
    }
    data = {}
    missing = []
    for key, path in files.items():
        if not path.exists():
            missing.append(path.name)
            continue
        data[key] = read_text(path).strip()
    if missing:
        print("缺记录文件：%s（先跑 scripts/sync-upstream.sh）" % ", ".join(missing), file=sys.stderr)
        sys.exit(2)
    if not re.fullmatch(r"[0-9a-f]{40}", data["commit"]):
        print(".upstream-commit 不是 40 位 sha：%r" % data["commit"], file=sys.stderr)
        sys.exit(2)
    return data


def load_target_device() -> str:
    env = ROOT / "scripts" / "target.env"
    if env.exists():
        m = re.search(r'TARGET_DEVICE:=\s*"?([^"\n}]+)"?', read_text(env))
        if m:
            return m.group(1).strip()
    return "aarch64_cortex-a53"


def render_block(rec: dict, device: str) -> str:
    short = rec["commit"][:7]
    base = rec["version"].split("+", 1)[0]
    url = "https://github.com/%s/commit/%s" % (UPSTREAM_REPO, rec["commit"])
    return "\n".join([
        START,
        "> 本版对应上游提交 [`%s`](%s)（%s）：" % (short, url, rec["date"]),
        "> %s" % rec["subject"],
        ">",
        "> 包版本 `%s`；只构建 **%s**。" % (rec["version"], device),
        END,
    ])


def main() -> int:
    ap = argparse.ArgumentParser(description="同步 README 的版本说明")
    ap.add_argument("--check", action="store_true", help="只检查，不写文件")
    args = ap.parse_args()

    if not README.exists():
        print("找不到 README.md", file=sys.stderr)
        return 2

    rec = load_records()
    device = load_target_device()
    text = read_text(README)

    if START not in text or END not in text:
        print("README 缺少版本锚点 %s / %s" % (START, END), file=sys.stderr)
        return 1

    block = render_block(rec, device)
    new_text = re.sub(
        re.escape(START) + r".*?" + re.escape(END),
        lambda _m: block,
        text,
        count=1,
        flags=re.S,
    )

    # 「当前基础版本是 **1.15.0**（上一轮是 1.14.0）」这行只换加粗的那个版本
    base = rec["version"].split("+", 1)[0]
    new_text = re.sub(
        r"当前基础版本是 \*\*[^*]+\*\*",
        "当前基础版本是 **%s**" % base,
        new_text,
        count=1,
    )

    if args.check:
        if new_text != text:
            print("README 版本说明与 .upstream-* 不一致（跑 scripts/update-readme-version.py 修）")
            return 1
        print("README 版本说明一致：%s" % rec["version"])
        return 0

    if new_text == text:
        print("README 已是 %s，无需改动" % rec["version"])
        return 0

    README.write_text(new_text, encoding="utf-8", newline="\n")
    print("README 已更新：%s（%s）" % (rec["version"], rec["commit"][:7]))
    return 0


if __name__ == "__main__":
    sys.exit(main())