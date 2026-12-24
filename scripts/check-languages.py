#!/usr/bin/env python3
"""Compares the texts in the code with app/Languages/<language>.lproj/Localizable.strings.

    scripts/check-languages.py            reports what is missing or no longer used, exit 1 if so
    scripts/check-languages.py --list     prints every text of the code
    scripts/check-languages.py --source FILE   writes the table of the language in the code

The Chinese text is the key. An interpolation counts as a placeholder: %@ for text, %lld for
whole numbers; in the engine they are %1%, %2% ... already.
"""
import pathlib, re, sys

ROOT = pathlib.Path(__file__).resolve().parents[1] / "app"
CHINESE = re.compile("[\u4e00-\u9fff]")
PLACEHOLDER = re.compile(r"%(?:\d+\$)?(?:lld|@|lf)")


def literals(source):
    """String literals of Swift or C++ code outside comments; interpolations become \\0."""
    i, n = 0, len(source)
    while i < n:
        if source.startswith("//", i): i = source.find("\n", i) if "\n" in source[i:] else n
        elif source.startswith("/*", i): i = source.index("*/", i) + 2
        elif source.startswith('"""', i): i = source.index('"""', i + 3) + 3
        elif source.startswith("'\"'", i): i += 3
        elif source[i] == '"':
            text, i = "", i + 1
            while source[i] != '"':
                if source.startswith("\\(", i):
                    depth, start = 0, i + 1
                    i = start
                    while True:
                        if source[i] == '"':  # a literal inside the interpolation
                            i += 1
                            while source[i] != '"': i += 2 if source[i] == "\\" else 1
                        elif source[i] == "(": depth += 1
                        elif source[i] == ")":
                            depth -= 1
                            if depth == 0: break
                        i += 1
                    yield from literals(source[start:i])
                    text += "\0"; i += 1
                elif source[i] == "\\": text += {"n": "\n"}.get(source[i + 1], source[i + 1]); i += 2
                else: text += source[i]; i += 1
            i += 1
            yield text
        else: i += 1


def used():
    found = {}
    for path in sorted((ROOT / "Sources").rglob("*")):
        if path.suffix not in (".swift", ".cpp"): continue
        for text in literals(path.read_text(encoding="utf-8")):
            if CHINESE.search(text): found.setdefault(text, path.name)
    return found


def table(path):
    entries = re.findall(r'^"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)";$', path.read_text(encoding="utf-8"), re.M)
    return {re.sub(r"\\(.)", r"\1", key): value for key, value in entries}


def shape(key):
    """A key of the table in the form `literals` gives."""
    return PLACEHOLDER.sub("\0", key).replace("%%", "%")


def main():
    code = used()
    if "--list" in sys.argv:
        for text, name in code.items(): print(f"{name}\t" + text.replace("\0", "%@").replace("\n", "\\n"))
        return 0
    if "--source" in sys.argv:
        # Texts stand for themselves. Without this table iPadOS could show the English ones.
        english = (ROOT / "Languages/en.lproj/Localizable.strings").read_text(encoding="utf-8")
        with open(sys.argv[sys.argv.index("--source") + 1], "w", encoding="utf-8") as f:
            f.write(re.sub(r'^("(?:[^"\\]|\\.)*") = .*;$', r"\1 = \1;", english, flags=re.M))
        return 0
    problems = 0
    for path in sorted((ROOT / "Languages").glob("*.lproj/Localizable.strings")):
        language = path.parent.stem
        entries = table(path)
        shapes = {shape(key): key for key in entries}
        lines = sum(1 for line in path.read_text(encoding="utf-8").splitlines() if line.startswith('"'))
        report = [f"missing: {text!r} ({name})" for text, name in code.items() if text not in shapes]
        report += [f"unused: {key!r}" for form, key in shapes.items() if form not in code]
        report += [f"placeholders differ: {key!r}" for key, value in entries.items()
                   if sorted(re.sub(r"\d+\$", "", p) for p in PLACEHOLDER.findall(key) + re.findall(r"%\d%", key))
                   != sorted(re.sub(r"\d+\$", "", p) for p in PLACEHOLDER.findall(value) + re.findall(r"%\d%", value))]
        if lines != len(entries): report.append(f"{lines - len(entries)} lines are not valid or appear twice")
        print(f"{language}: {len(entries)} texts, {len(report)} problems")
        for line in report[:40]: print("  " + line)
        problems += len(report)
    return 1 if problems else 0


sys.exit(main())
