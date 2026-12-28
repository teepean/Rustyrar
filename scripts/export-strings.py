#!/usr/bin/env python3
"""Writes the texts of the Mac app to macos/Resources/<language>.lproj/Localizable.strings.

    export-strings.py                 writes the files, and shows how much each language covers
    export-strings.py --check         changes nothing; fails if a file is not as it would be written

The keys are the English texts in L("...") in macos/Sources. Translations come from
crates/rustyrar-native/src/i18n.rs, only where the English text is exactly the same. What is missing
shows in English.

A window that is half translated looks broken. So a language is written only if it has the whole Finder menu,
or most of the commands in the menu bar, or is in INCLUDED below.
"""
import argparse
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FINDER_MENU = "FinderShared/MenuModel.swift"
MENU_BAR = "RustyRAR/MainMenu.swift"
# Of the commands in the menu bar.
LIMIT = 0.8
# Languages to write whatever they cover, such as ("de",). It is kept here, as the build checks the files too.
INCLUDED = ()

LITERAL = r'"((?:[^"\\]|\\.)*)"'


class Problem(Exception):
    pass


def unescape(text):
    """The text of a simple literal, of Swift or of Rust."""
    known = {"\\": "\\", '"': '"', "'": "'", "n": "\n", "t": "\t"}

    def replace(match):
        if match[1]:
            return chr(int(match[1], 16))
        if match[2] not in known:
            raise Problem(f"unknown escape \\{match[2]} in: {text}")
        return known[match[2]]

    return re.sub(r"\\(?:u\{([0-9A-Fa-f]+)\}|(.))", replace, text, flags=re.S)


def keys_in(source):
    return {unescape(key) for key in re.findall(r"\bL\(" + LITERAL, source)}


def app_keys(sources):
    """The keys of each file, by its path."""
    return {str(file.relative_to(sources)): keys_in(file.read_text("utf-8")) for file in sorted(sources.rglob("*.swift"))}


def translations(source):
    """{"zh-Hant": {english: translated}} from i18n.rs."""
    codes = dict(re.findall(r'Language::(\w+) => "([a-z-]+)"', source))
    tables = dict(re.findall(r"Language::(\w+) => ([A-Z_]+),", source))
    result = {}
    for language, name in tables.items():
        body = re.search(rf"static {name}: &\[\(&str, &str\)\] = &\[(.*?)\n\];", source, re.S)
        if not body:
            raise Problem(f"no table {name} in i18n.rs")
        pairs = re.findall(r"\(\s*" + LITERAL + r",\s*" + LITERAL + r",?\s*\)", body[1])
        # As macOS writes it: zh-Hant.
        code = re.sub("-(.)", lambda match: "-" + match[1].upper(), codes[language])
        result[code] = {unescape(english): unescape(translated) for english, translated in pairs}
    if not result:
        raise Problem("no languages in i18n.rs")
    return result


def usable(keys, table):
    """The translations for these keys. One with other placeholders than the English text would show nonsense."""
    return {key: table[key] for key in keys if key in table and table[key].count("%@") == key.count("%@")}


def is_included(found, finder, commands):
    return finder <= found.keys() or len(commands & found.keys()) >= LIMIT * len(commands)


def strings_file(texts):
    def quoted(text):
        return '"' + text.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\t", "\\t") + '"'

    lines = [f"{quoted(key)} = {quoted(texts[key])};" for key in sorted(texts)]
    return "/* Written by scripts/export-strings.py. Do not edit. */\n" + "\n".join(lines) + "\n"


def export(root, include=None, check=False, out=print):
    """Returns the exit status."""
    include = INCLUDED if include is None else include
    by_file = app_keys(root / "macos/Sources")
    keys = set().union(*by_file.values())
    finder, commands = by_file[FINDER_MENU], by_file[MENU_BAR]
    tables = translations((root / "crates/rustyrar-native/src/i18n.rs").read_text("utf-8"))
    unknown = set(include) - tables.keys()
    if unknown:
        raise Problem("not in i18n.rs: " + ", ".join(sorted(unknown)))

    out(f"{'':8} {'all texts':>12} {'Finder menu':>12} {'menu bar':>12}")
    files = {"en": {key: key for key in keys}}
    for code, table in sorted(tables.items()):
        found = usable(keys, table)
        chosen = code in include or is_included(found, finder, commands)
        if chosen:
            files[code] = found
        counts = [f"{len(part & found.keys())} of {len(part)}" for part in (keys, finder, commands)]
        out(f"{code:8} {counts[0]:>12} {counts[1]:>12} {counts[2]:>12}  {'included' if chosen else 'left out'}")

    resources, status = root / "macos/Resources", 0
    for code, texts in files.items():
        file, text = resources / f"{code}.lproj/Localizable.strings", strings_file(texts)
        if file.exists() and file.read_text("utf-8") == text:
            continue
        if check:
            out(f"not up to date: {file}")
            status = 1
        else:
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text(text, "utf-8")
            out(f"written: {file}")
    for folder in sorted(resources.glob("*.lproj")):
        if folder.name.removesuffix(".lproj") not in files:
            out(f"should not be there any more: {folder}")
            status = 1
    return status


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--check", action="store_true")
    arguments = parser.parse_args()
    try:
        return export(ROOT, check=arguments.check)
    except Problem as problem:
        print(f"export-strings.py: {problem}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
