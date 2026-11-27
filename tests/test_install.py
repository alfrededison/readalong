"""Tests for install.py.

    python3 tests/test_install.py

The parser parity test runs Settings.parseEnvValue from the plugin (needs
lupa, like run_tests.py) on the same values as install.parse_value.
"""
import os
import re
import stat
import sys
import tempfile
import unittest

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
sys.path.insert(0, ROOT)
import install  # noqa: E402

from test_server import lua_runtime  # noqa: E402


def plugin_settings():
    lua = lua_runtime()
    lua.execute('package.loaded["datastorage"] = {} package.loaded["luasettings"] = {}')
    return lua.eval('require("readalong/settings")')


class Parsing(unittest.TestCase):
    VALUES = ['abc', '"abc"', "'abc'", '"a b" # note', 'abc # note', 'abc#x', '"abc', "'\"abc\"'",
              '', '""', 'a=b', '#abc']

    def test_same_value_rules_as_the_plugin(self):
        settings = plugin_settings()
        for raw in self.VALUES:
            self.assertEqual(install.parse_value(raw), settings.parseEnvValue(raw), raw)

    def test_names_match_the_plugin_and_env_example(self):
        settings = plugin_settings()
        lua_names = sorted(settings.KEY_VARS.keys())
        self.assertEqual(sorted(install.known_vars()), lua_names)
        with open(os.path.join(ROOT, ".env.example"), encoding="utf-8") as f:
            example = re.findall(r"^([A-Z0-9_]+)=", f.read(), re.M)
        self.assertEqual(sorted(example), lua_names)

    def test_read_keys(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = os.path.join(tmp, ".env")
            with open(env, "wb") as f:
                f.write("﻿GEMINI_API_KEY=g1 # mine\r\n".encode("utf-8"))
                f.write(b"export OPENROUTER_API_KEY='or-1'\r\nOTHER=x\nOPENAI_API_KEY=\n"
                        b"DEEPSEEK_API_KEY=\"two words\"\n")
            self.assertEqual(install.read_keys(env), {"GEMINI_API_KEY": "g1", "OPENROUTER_API_KEY": "or-1"})


class Installing(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def test_stage_skips_junk_and_writes_private_keys(self):
        stale = os.path.join(install.PLUGIN, "keys.env")
        self.assertFalse(os.path.exists(stale))
        with open(stale, "w") as f:
            f.write("GEMINI_API_KEY=stale\n")
        self.addCleanup(os.remove, stale)
        staged = install.stage(self.tmp.name, {"GEMINI_API_KEY": "g1"})
        with open(os.path.join(staged, "keys.env")) as f:
            self.assertEqual(f.read(), "GEMINI_API_KEY=g1\n")
        self.assertEqual(stat.S_IMODE(os.stat(os.path.join(staged, "keys.env")).st_mode), 0o600)
        self.assertFalse(os.path.exists(install.stage(os.path.join(self.tmp.name, "b"), {}) + "/keys.env"))

    def test_install_dir_replaces_the_old_copy(self):
        koreader = os.path.join(self.tmp.name, "koreader")
        old = os.path.join(koreader, "plugins", "readalong.koplugin")
        os.makedirs(old)
        open(os.path.join(old, "removed.lua"), "w").close()
        staged = install.stage(os.path.join(self.tmp.name, "stage"), {"GEMINI_API_KEY": "g1"})
        install.install_dir(koreader, staged)
        self.assertEqual(sorted(os.listdir(os.path.join(koreader, "plugins"))), ["readalong.koplugin"])
        self.assertFalse(os.path.exists(os.path.join(old, "removed.lua")))
        self.assertTrue(os.path.exists(os.path.join(old, "main.lua")))
        self.assertTrue(os.path.exists(os.path.join(old, "keys.env")))

    def test_install_dir_needs_a_koreader_folder(self):
        with self.assertRaises(SystemExit):
            install.install_dir(self.tmp.name, install.stage(self.tmp.name, {}))


if __name__ == "__main__":
    unittest.main()
