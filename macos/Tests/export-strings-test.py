#!/usr/bin/env python3
"""Tests scripts/export-strings.py with made-up sources, in a new folder."""
import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
SCRIPT = Path(__file__).resolve().parents[2] / "scripts/export-strings.py"
spec = importlib.util.spec_from_file_location("export_strings", SCRIPT)
script = importlib.util.module_from_spec(spec)
spec.loader.exec_module(script)

RUST = '''
            Language::En => "en",
            Language::De => "de",
            Language::ZhHant => "zh-hant",
        Language::En => return key,
        Language::De => DE,
        Language::ZhHant => ZH_HANT,
static DE: &[(&str, &str)] = &[
    ("Open", "Öffnen"),
    ("Open...", "Öffnen..."),
    (
        "Say \\"%@\\"",
        "\\"%@\\" sagen",
    ),
    ("%@ of %@", "nur %@"),
];
static ZH_HANT: &[(&str, &str)] = &[
    ("Close", "關閉"),
];
'''


class ExportTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.write("crates/rustyrar-native/src/i18n.rs", RUST)
        self.write("macos/Sources/FinderShared/MenuModel.swift", 'item(L("Open")); item(L("Open…"))')
        self.write("macos/Sources/RustyRAR/MainMenu.swift", 'L("Open"), L("Close")')
        self.write("macos/Sources/RustyRAR/Other.swift", 'fill(L("Say \\"%@\\""), x) + L("%@ of %@") + NSURL("Not a key")')
        self.lines = []

    def write(self, path, text):
        file = self.root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text, "utf-8")

    def export(self, **options):
        return script.export(self.root, out=self.lines.append, **options)

    def strings(self, code):
        return (self.root / f"macos/Resources/{code}.lproj/Localizable.strings").read_text("utf-8")

    def languages(self):
        return sorted(folder.name for folder in (self.root / "macos/Resources").iterdir())

    def test_english_has_every_key(self):
        self.assertEqual(self.export(), 0)
        self.assertEqual(self.languages(), ["en.lproj"])
        self.assertEqual(self.strings("en").splitlines()[1:], [
            '"%@ of %@" = "%@ of %@";', '"Close" = "Close";', '"Open" = "Open";', '"Open…" = "Open…";', '"Say \\"%@\\"" = "Say \\"%@\\"";'])

    def test_only_equal_texts_with_the_same_placeholders(self):
        self.export(include=["de"])
        # Neither "Open..." for "Open…", nor the text that has lost a placeholder.
        self.assertEqual(self.strings("de").splitlines()[1:], ['"Open" = "Öffnen";', '"Say \\"%@\\"" = "\\"%@\\" sagen";'])

    def test_enough_for_the_finder_menu_or_the_menu_bar(self):
        self.write("macos/Sources/FinderShared/MenuModel.swift", 'L("Open")')
        self.export()
        self.assertEqual(self.languages(), ["de.lproj", "en.lproj"])
        self.write("macos/Sources/RustyRAR/MainMenu.swift", 'L("Close")')
        self.export()
        self.assertEqual(self.languages(), ["de.lproj", "en.lproj", "zh-Hant.lproj"])

    def test_check_writes_nothing(self):
        self.assertEqual(self.export(check=True), 1)
        self.assertFalse((self.root / "macos/Resources").exists())
        self.export()
        self.assertEqual(self.export(check=True), 0)
        self.write("macos/Sources/RustyRAR/Other.swift", 'L("New")')
        self.assertEqual(self.export(check=True), 1)

    def test_a_language_that_is_left_out_now(self):
        self.export(include=["de"])
        self.assertEqual(self.export(), 1)
        self.assertTrue(any("de.lproj" in line for line in self.lines if "any more" in line))

    def test_check_knows_the_chosen_languages(self):
        # As the build does it after somebody has added a language in the script.
        self.addCleanup(setattr, script, "INCLUDED", script.INCLUDED)
        script.INCLUDED = ("de",)
        self.assertEqual(self.export(), 0)
        self.assertEqual(self.languages(), ["de.lproj", "en.lproj"])
        self.assertEqual(self.export(check=True), 0)

    def test_an_unknown_language(self):
        with self.assertRaises(script.Problem):
            self.export(include=["fi"])


if __name__ == "__main__":
    unittest.main()
