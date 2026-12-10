#!/usr/bin/env python3
"""Validate the bundled Rime YAML and shortcode dictionary (requires PyYAML)."""

import ctypes
import os
import re
import shutil
import string
import subprocess
import tempfile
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

    def test_half_width_and_raw_return_defaults(self):
        schema = read_yaml(RIME / f"{SCHEMA}.schema.yaml")
        default = read_yaml(RIME / "default.custom.yaml")["patch"]
        full_shape = next(switch for switch in schema["switches"] if switch["name"] == "full_shape")
        self.assertEqual(full_shape["reset"], 0)
        self.assertNotIn("full_shape", default["switcher"]["save_options"])
        bindings = schema["key_binder"]["bindings"]
        self.assertEqual(
            [binding for binding in bindings if binding["accept"] == "Shift+space"],
            [{"when": "always", "accept": "Shift+space", "send": "space"}],
        )
        self.assertEqual(schema["editor"]["bindings"]["Return"], "commit_raw_input")


@unittest.skipUnless(os.environ.get("TYPEFLOW_TEST_LIBRIME"), "set TYPEFLOW_TEST_LIBRIME to run deployment tests")
class RimeRuntimeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        scratch = tempfile.TemporaryDirectory()
        cls.addClassCleanup(scratch.cleanup)
        root = Path(scratch.name)
        shared, user, logs = (root / name for name in ("shared", "user", "logs"))
        for directory in (shared, user, logs):
            directory.mkdir()
        for source in RIME.glob("*.yaml"):
            shutil.copy(source, user if source.name.endswith(".custom.yaml") else shared)
        # Model the conflicting upstream shortcut without depending on external dictionary downloads.
        (shared / "default.yaml").write_text(yaml.safe_dump({
            "config_version": "1.0",
            "key_binder": {"bindings": [{"when": "always", "accept": "Shift+space", "toggle": "full_shape"}]},
            "punctuator": {"half_shape": {".": {"commit": "。"}, ",": {"commit": "，"}}},
            "recognizer": {"patterns": {}},
        }, allow_unicode=True), encoding="utf-8")
        for dictionary, entries in (("rime_ice", "你\tni\t100\n"), ("melt_eng", "localhost\tlocalhost\t100\n")):
            (shared / f"{dictionary}.dict.yaml").write_text(
                f"---\nname: {dictionary}\nversion: '1.0'\n...\n{entries}", encoding="utf-8"
            )
        (shared / "melt_eng.schema.yaml").write_text(
            "schema:\n  schema_id: melt_eng\n  name: English fixture\ntranslator:\n  dictionary: melt_eng\n",
            encoding="utf-8",
        )

        source = RIME.parent / "Sources" / "CRimeShim"
        shim = root / "shim.dylib"
        subprocess.run([
            "clang", "-std=c11", "-dynamiclib", "-I", str(source / "include"), str(source / "rime_shim.c"), "-o", str(shim),
        ], check=True)
        library = ctypes.CDLL(str(shim))

        def bind(name, result, *arguments):
            function = getattr(library, f"tf_rime_{name}")
            function.restype = result
            function.argtypes = arguments
            return function

        c_bytes, c_session = ctypes.c_char_p, ctypes.c_size_t
        load = bind("load", ctypes.c_bool, c_bytes, c_bytes, ctypes.c_size_t)
        error = ctypes.create_string_buffer(512)
        if not load(os.fsencode(os.environ["TYPEFLOW_TEST_LIBRIME"]), error, len(error)):
            raise RuntimeError(error.value.decode())
        initialize = bind("initialize", ctypes.c_bool, c_bytes, c_bytes, c_bytes, c_bytes)
        if not initialize(os.fsencode(shared), os.fsencode(user), os.fsencode(logs), b"test"):
            raise RuntimeError("Rime initialization failed")
        cls.addClassCleanup(bind("finalize", None))
        cls.create_session = bind("create_session", c_session)
        cls.destroy_session = bind("destroy_session", None, c_session)
        cls.process_key = bind("process_key", ctypes.c_bool, c_session, ctypes.c_int, ctypes.c_int)
        cls.get_option = bind("get_option", ctypes.c_bool, c_session, c_bytes)
        cls.copy_input = bind("copy_input", ctypes.c_void_p, c_session)
        cls.clear_composition = bind("clear_composition", None, c_session)
        cls.take_commit = bind("take_commit", ctypes.c_void_p, c_session)
        cls.free_string = bind("free_string", None, ctypes.c_void_p)

    def setUp(self):
        self.session = self.create_session()
        self.assertNotEqual(self.session, 0)
        self.addCleanup(self.destroy_session, self.session)

    def text(self, read):
        address = read(self.session)
        if not address:
            return None
        try:
            return ctypes.string_at(address).decode()
        finally:
            self.free_string(address)

    def type(self, keys):
        for key in keys:
            self.assertTrue(self.process_key(self.session, ord(key), 0), key)

    def test_shift_space_does_not_toggle_full_shape(self):
        self.assertFalse(self.get_option(self.session, b"full_shape"))
        self.process_key(self.session, ord(" "), 1)
        self.assertFalse(self.get_option(self.session, b"full_shape"))
        self.assertIsNone(self.text(self.take_commit))
        self.type("d")
        self.assertTrue(self.process_key(self.session, ord(" "), 1))
        self.assertEqual(self.text(self.take_commit), "的")
        self.assertFalse(self.get_option(self.session, b"full_shape"))

    def test_raw_input_and_empty_return(self):
        self.assertFalse(self.process_key(self.session, 0xFF0D, 0))
        self.type("localhost")
        self.assertEqual(self.text(self.copy_input), "localhost")
        self.assertTrue(self.process_key(self.session, 0xFF0D, 0))
        self.assertEqual(self.text(self.take_commit), "localhost")
        self.assertEqual(self.text(self.copy_input), "")

    def test_copy_and_clear_raw_prefix_without_rime_commit(self):
        self.type("ni'hao")
        self.assertEqual(self.text(self.copy_input), "ni'hao")
        self.clear_composition(self.session)
        self.assertEqual(self.text(self.copy_input), "")
        self.assertIsNone(self.text(self.take_commit))


if __name__ == "__main__":
    unittest.main()
