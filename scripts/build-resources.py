#!/usr/bin/env python3
"""Collects everything the engine and the settings UI read at run time.

    scripts/build-resources.py UPSTREAM OUTPUT

  profiles/            official Bambu presets (machine / process / filament JSON)
  printers/, info/, flush/   per-printer data the slicing core reads
  i18n/zh_CN.json      Chinese texts for options and slicer messages (from the .po)
  settings_layout.json order and grouping of the settings, parsed from Tab.cpp
"""
import json, os, re, shutil, sys

if len(sys.argv) != 3: sys.exit(__doc__)
UP, OUT = sys.argv[1:3]


def parse_po(path):
    """msgid -> (msgstr, [source references])"""
    out, refs, ident, text, target = {}, [], None, None, None

    def flush():
        if ident and text:
            out[ident] = (text, refs)

    for raw in open(path, encoding="utf-8"):
        line = raw.rstrip("\n")
        if line.startswith("#:"):
            if target == "str":
                flush(); refs, ident, text, target = [], None, None, None
            refs = refs + line[2:].split()
        elif line.startswith("#"):
            continue
        elif line.startswith("msgid_plural"):
            target = "skip"
        elif line.startswith("msgid "):
            if target == "str":
                flush(); refs = []
            ident, text, target = json.loads(line[6:], strict=False), None, "id"
        elif line.startswith("msgstr"):
            if line.startswith("msgstr[") and not line.startswith("msgstr[0]"):
                target = "skip"; continue
            text, target = json.loads(line[line.index('"'):], strict=False), "str"
        elif line.startswith('"'):
            part = json.loads(line, strict=False)
            if target == "id": ident += part
            elif target == "str": text += part
        elif not line.strip():
            if target == "str": flush()
            refs, ident, text, target = [], None, None, None
    if target == "str": flush()
    return out


def functions(source, names):
    """Bodies of the given member functions, in order."""
    for name in names:
        start = source.index(name)
        depth, i = 0, source.index("{", start)
        begin = i
        while True:
            if source[i] == "{": depth += 1
            elif source[i] == "}":
                depth -= 1
                if depth == 0: break
            i += 1
        yield source[begin + 1:i]


def strip_disabled(body):
    body = re.sub(r"#if 0.*?#endif", "", body, flags=re.S)
    body = re.sub(r"#ifdef HAS_PRESSURE_EQUALIZER.*?#endif[^\n]*", "", body, flags=re.S)
    return re.sub(r"(?m)^\s*//.*$", "", body)


STRING = r'"((?:[^"\\]|\\.)*)"'
TOKENS = re.compile(
    r'(?P<page>add_options_page\(\s*L\(' + STRING + r'\))'
    r'|(?P<group>new_optgroup\(\s*L\(' + STRING + r'\))'
    r'|(?P<line>(?:Line\s+\w+\s*=|\bline\s*=|\w+_line\s*=)\s*\{\s*L\(' + STRING + r'\))'
    r'|(?P<append>append_option\(\s*(?:\w+->get_option\(\s*' + STRING + r'))'
    r'|(?P<commit>append_line\()'
    r'|(?P<single>(?:append_single_option_line\(\s*|append_nozzle_scaled_option\(\s*\w+\s*,\s*|append_multi_nozzle_auto_line\(\s*\w+\s*,\s*|create_single_option_line\(\s*|get_option\(\s*)' + STRING + r')')


def layout(body, known):
    pages, page, group, line = [], None, None, None
    for m in TOKENS.finditer(strip_disabled(body)):
        kind = m.lastgroup
        value = next(v for v in m.groups()[1:] if v is not None and v != m.group(kind)) if kind != "commit" else None
        if kind == "page":
            page = {"title": value, "groups": []}; pages.append(page); group = line = None
        elif kind == "group":
            if page is None: page = {"title": "", "groups": []}; pages.append(page)
            group = {"title": value, "lines": []}; page["groups"].append(group); line = None
        elif kind == "line":
            line = {"title": value, "keys": []}
        elif kind == "append":
            if line is not None and value in known: line["keys"].append(value)
        elif kind == "commit":
            if group is not None and line and line["keys"]: group["lines"].append(line)
            line = None
        elif kind == "single" and group is not None and value in known:
            if not any(value in entry["keys"] for entry in group["lines"]):
                group["lines"].append({"keys": [value]})
    for page in pages:
        page["groups"] = [g for g in page["groups"] if g["lines"]]
    return [p for p in pages if p["groups"]]


def main():
    os.makedirs(OUT, exist_ok=True)
    res = os.path.join(UP, "resources")
    shutil.rmtree(os.path.join(OUT, "profiles"), ignore_errors=True)
    os.makedirs(os.path.join(OUT, "profiles"))
    shutil.copy(os.path.join(res, "profiles", "BBL.json"), os.path.join(OUT, "profiles", "BBL.json"))
    shutil.copytree(os.path.join(res, "profiles", "BBL"), os.path.join(OUT, "profiles", "BBL"),
                    ignore=shutil.ignore_patterns("*hotend*.stl", "*.svg"))
    for name in ("printers", "info", "flush"):
        shutil.rmtree(os.path.join(OUT, name), ignore_errors=True)
        if os.path.isdir(os.path.join(res, name)):
            shutil.copytree(os.path.join(res, name), os.path.join(OUT, name))

    source = open(os.path.join(UP, "src/slic3r/GUI/Tab.cpp"), encoding="utf-8").read()
    config = open(os.path.join(UP, "src/libslic3r/PrintConfig.cpp"), encoding="utf-8").read()
    known = set(re.findall(r'this->add(?:_nullable)?\(\s*"([a-z0-9_]+)"', config)) | set(re.findall(r'"([a-z0-9_]+)"', config))
    filament_pages = list(functions(source, ["void TabFilament::build_filament_page(", "void TabFilament::build()"]))
    result = {
        "print": [p for b in functions(source, ["void TabPrint::build()"]) for p in layout(b, known)],
        "filament": layout('add_options_page(L("Filament"))' + filament_pages[0] + filament_pages[1].replace('add_options_page(L("Filament"), "spool")', ""), known),
        "printer": [p for b in functions(source, ["void TabPrinter::build_fff()", "void TabPrinter::build_unregular_pages("]) for p in layout(b, known)],
    }

    table = parse_po(os.path.join(UP, "bbl/i18n/zh_CN/BambuStudio_zh_CN.po"))
    # The .po carries no source references, so keep what the engine and the settings pages mention.
    used = set()
    literal = re.compile(r'"((?:[^"\\\n]|\\.)*)"(?:\s*"((?:[^"\\\n]|\\.)*)")*')
    folders = [os.path.join(UP, "src/libslic3r")]
    files = [os.path.join(UP, "src/slic3r/GUI", n) for n in ("Tab.cpp", "GCodeViewer.cpp", "OptionsGroup.cpp", "Plater.cpp")]
    for folder in folders:
        for base, _, names in os.walk(folder):
            files += [os.path.join(base, n) for n in names if n.endswith((".cpp", ".hpp"))]
    for path in files:
        for m in literal.finditer(open(path, encoding="utf-8", errors="replace").read()):
            text = "".join(re.findall(r'"((?:[^"\\\n]|\\.)*)"', m.group(0)))
            try: used.add(json.loads('"' + text.replace("\\'", "'") + '"', strict=False))
            except ValueError: pass
    keep = {ident: text for ident, (text, _) in table.items() if ident in used}
    os.makedirs(os.path.join(OUT, "i18n"), exist_ok=True)
    json.dump(keep, open(os.path.join(OUT, "i18n", "zh_CN.json"), "w", encoding="utf-8"), ensure_ascii=False, sort_keys=True, indent=0)

    def translate(node):
        if isinstance(node, dict):
            if node.get("title"): node["title"] = table.get(node["title"], (node["title"],))[0]
            for value in node.values(): translate(value)
        elif isinstance(node, list):
            for value in node: translate(value)
    translate(result)
    json.dump(result, open(os.path.join(OUT, "settings_layout.json"), "w", encoding="utf-8"), ensure_ascii=False, indent=1)
    for name, pages in result.items():
        print(name, [(p["title"], sum(len(l["keys"]) for g in p["groups"] for l in g["lines"])) for p in pages])
    print("translations:", len(keep))


main()
