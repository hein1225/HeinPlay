#!/usr/bin/env python3
"""从 README.md 的「更新日志」章节抽取指定版本的精简日志，生成 GitHub Release 正文。

用法：
    python3 tools/gen_release_notes.py 1.4.2 > release-notes.md

README 里每个版本是一个 <details> 块，块内以「### <版本>」标题开头，
下面是若干条 `- **小标题**：说明` 的 bullet。本脚本按版本号精确匹配，
输出格式参照历史 Release 正文：

    ## 更新内容

    - **小标题**：说明
    ...

    更新日志详见 CHANGELOG.md

退出码非 0 表示未找到对应版本段落。
"""

import re
import sys

README = "README.md"


def main() -> int:
    if len(sys.argv) < 2:
        print("用法: gen_release_notes.py <version>", file=sys.stderr)
        return 2
    version = sys.argv[1].strip()

    with open(README, encoding="utf-8") as fh:
        text = fh.read()

    # 定位「### <version>」标题
    pattern = re.compile(r"^###\s+" + re.escape(version) + r"\s*$", re.M)
    match = pattern.search(text)
    if not match:
        print(f"未在 {README} 中找到版本段落: {version}", file=sys.stderr)
        return 1

    # 从标题后取到下一个 "### " 或 "</details>" 为止
    rest = text[match.end():]
    stop = re.search(r"^###\s|</details>", rest, re.M)
    block = rest[: stop.start()] if stop else rest

    bullets = [ln.strip() for ln in block.splitlines() if ln.strip().startswith("- ")]
    if not bullets:
        print(f"版本段落没有条目: {version}", file=sys.stderr)
        return 1

    print("## 更新内容")
    print()
    for bullet in bullets:
        print(bullet)
    print()
    print("更新日志详见 CHANGELOG.md")
    return 0


if __name__ == "__main__":
    sys.exit(main())
