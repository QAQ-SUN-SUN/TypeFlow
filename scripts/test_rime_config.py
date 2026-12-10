#!/usr/bin/env python3
"""Validate the bundled Rime YAML and shortcode dictionary (requires PyYAML)."""

import re
import string
import unittest
from pathlib import Path

import yaml


RIME = Path(__file__).resolve().parents[1] / "rime"
SCHEMA = "typeflow_pinyin"
SHORTCODES = "typeflow_shortcodes"


def read_yaml(path):
    source = path.read_text(encoding="utf-8")
    if path.name.endswith(".dict.yaml"):
        header, _, entries = source.partition("\n...\n")
        return yaml.safe_load(header), entries
    return yaml.safe_load(source)


class RimeConfigTests(unittest.TestCase):
    def test_all_yaml_files_parse(self):
        for path in sorted(RIME.glob("*.yaml")):
            with self.subTest(file=path.name):
                data = read_yaml(path)
                self.assertIsInstance(data[0] if isinstance(data, tuple) else data, dict)

    def test_shortcode_dictionary(self):
        header, rows = read_yaml(RIME / f"{SHORTCODES}.dict.yaml")
        self.assertEqual(header["name"], SHORTCODES)
        self.assertIs(header["use_preset_vocabulary"], False)
        codes = {}
        characters = set()
        for row in rows.splitlines():
            with self.subTest(row=row):
                self.assertRegex(row, r"^[\u4e00-\u9fff]\t[a-z]\t[1-9][0-9]*$")
                character, code, _ = row.split("\t")
                self.assertNotIn(code, codes)
                self.assertNotIn(character, characters)
                codes[code] = character
                characters.add(character)
        self.assertEqual(set(codes), set(string.ascii_lowercase))
        self.assertEqual(
            {code: codes[code] for code in "dwsblz"},
            dict(d="的", w="我", s="是", b="不", l="了", z="在"),
        )

    def test_schema_wires_shortcodes_and_native_punctuation(self):
        schema = read_yaml(RIME / f"{SCHEMA}.schema.yaml")
        default = read_yaml(RIME / "default.custom.yaml")
        self.assertEqual(schema["schema"]["schema_id"], SCHEMA)
        self.assertIn({"schema": SCHEMA}, default["patch"]["schema_list"])
        self.assertNotIn({"schema": SHORTCODES}, default["patch"]["schema_list"])
        self.assertIn(SHORTCODES, schema["schema"]["dependencies"])
        dependency = read_yaml(RIME / f"{SHORTCODES}.schema.yaml")
        self.assertEqual(dependency["schema"]["schema_id"], SHORTCODES)
        self.assertEqual(dependency["translator"]["dictionary"], SHORTCODES)
        translators = schema["engine"]["translators"]
        self.assertLess(
            translators.index(f"table_translator@{SHORTCODES}"),
            translators.index("script_translator"),
        )
        config = schema[SHORTCODES]
        self.assertEqual(config["dictionary"], SHORTCODES)
        for option in ("enable_completion", "enable_sentence", "enable_user_dict"):
            self.assertIs(config[option], False)
        self.assertIn("abc_segmentor", schema["engine"]["segmentors"])
        for field in ("alphabet", "initials"):
            self.assertLessEqual(set(string.ascii_lowercase), set(schema["speller"][field]))
        for pattern in schema["recognizer"]["patterns"].values():
            self.assertFalse(any(re.search(pattern, code) for code in string.ascii_lowercase))
        self.assertEqual(schema["punctuator"]["import_preset"], "default")
        self.assertCountEqual(schema["punctuator"]["digit_separators"], ".,:")
        self.assertIn("punctuator", schema["engine"]["processors"])
        self.assertIn("punct_segmentor", schema["engine"]["segmentors"])
        self.assertIn("punct_translator", translators)


if __name__ == "__main__":
    unittest.main()
