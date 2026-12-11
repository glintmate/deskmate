#!/usr/bin/env python3
"""生成界面文字译文表：Sources/SoketCore/Localization/Catalog_<lang>.swift。

用法（在 mac-app 目录下）：
    python3 scripts/l10n/generate.py           # 生成
    python3 scripts/l10n/generate.py --check   # 只检查：代码里的 L("...") 是否都有译文、占位符是否一致

源文字是简体中文（代码里的 L("...")），译文写在 strings_a.py / strings_b.py。
繁体中文不需要译文表：运行时由系统 ICU 简→繁转换，再替换成台湾用语。
"""
import json
import pathlib
import re
import sys

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent.parent
sys.path.insert(0, str(HERE))
from strings_a import ROWS as A  # noqa: E402
from strings_b import ROWS as B  # noqa: E402

LANGS = ["en", "ja", "ko", "fr", "de", "es"]
OUT = ROOT / "Sources/SoketCore/Localization"
PLACEHOLDER = re.compile(r"%(\d+\$)?[-+ 0#]*\d*(\.\d+)?(l{0,2})[@dfsuxX]")


def code_keys():
    lit = re.compile(r'\bL\(("(?:[^"\\\n]|\\.)*")')
    keys = set()
    for p in (ROOT / "Sources").rglob("*.swift"):
        if "Localization" in p.parts:
            continue
        for m in lit.finditer(p.read_text()):
            keys.add(json.loads(m.group(1)))
    return keys


def swift_string(s):
    return json.dumps(s, ensure_ascii=False)


def main():
    rows = A + B
    problems = []
    table = {}
    for row in rows:
        if len(row) != 1 + len(LANGS):
            problems.append(f"列数不对：{row[0]!r}")
            continue
        key = row[0]
        if key in table:
            problems.append(f"重复的源文字：{key!r}")
        table[key] = dict(zip(LANGS, row[1:]))
        want = sorted(m.group(0) for m in PLACEHOLDER.finditer(key))
        for lang, text in table[key].items():
            got = sorted(m.group(0) for m in PLACEHOLDER.finditer(text))
            if got != want:
                problems.append(f"占位符不一致 [{lang}] {key!r} → {text!r}")

    used = code_keys()
    missing = sorted(used - table.keys())
    unused = sorted(table.keys() - used)
    for k in missing:
        problems.append(f"缺少译文：{k!r}")
    for k in unused:
        print(f"提示：译文表里有、代码里没用到：{k!r}")

    if problems:
        print("\n".join(problems))
        sys.exit(1)
    if "--check" in sys.argv:
        print(f"OK：{len(used)} 条界面文字 × {len(LANGS)} 种语言")
        return

    for lang in LANGS:
        lines = [
            "// 由 scripts/l10n/generate.py 生成，不要手改。改译文请编辑 scripts/l10n/strings_*.py。",
            "",
            "extension L10nCatalog {",
            f"    static let {lang}: [String: String] = [",
        ]
        for key in sorted(table):
            if key in used:
                lines.append(f"        {swift_string(key)}: {swift_string(table[key][lang])},")
        lines += ["    ]", "}", ""]
        (OUT / f"Catalog_{lang}.swift").write_text("\n".join(lines))
    print(f"已生成 {len(LANGS)} 个译文表，每个 {len(used)} 条")


if __name__ == "__main__":
    main()
