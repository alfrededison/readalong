#!/usr/bin/env python3
"""Copy readalong.koplugin to a KOReader install, with the API keys from .env.

    python3 install.py                       # Android device over adb
    python3 install.py --serial 6C1E1848     # pick one of several adb devices
    python3 install.py --dest /Volumes/KOBOeReader/.adds/koreader   # mounted reader

Only the *_API_KEY variables the plugin knows (see .env.example) are copied, as
keys.env inside the plugin folder. The plugin files them per provider on
KOReader's next start and deletes keys.env.
"""
import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.abspath(__file__))
PLUGIN = os.path.join(ROOT, "readalong.koplugin")
ADB_KOREADER = "/sdcard/koreader"
PACKAGE = "org.koreader.launcher"
IGNORE = shutil.ignore_patterns("__pycache__", "*.pyc", ".DS_Store", "keys.env")


def known_vars():
    """The variable names of Settings.KEY_VARS in settings.lua, in order."""
    with open(os.path.join(PLUGIN, "readalong", "settings.lua"), encoding="utf-8") as f:
        names = re.findall(r"^\s*([A-Z0-9_]+_API_KEY)\s*=", f.read(), re.M)
    if not names:
        sys.exit("No *_API_KEY names found in Settings.KEY_VARS (settings.lua); update known_vars().")
    return names


def parse_value(raw):
    """Same rules as Settings.parseEnvValue in settings.lua."""
    if raw and raw[0] in "\"'":
        end = raw.find(raw[0], 1)
        if end > 0:
            return raw[1:end]
    return re.sub(r"\s+#.*$", "", raw)


def read_keys(env_path):
    names, keys = set(known_vars()), {}
    with open(env_path, encoding="utf-8-sig") as f:
        for line in f:
            m = re.match(r"\s*(?:export\s+)?([A-Za-z0-9_]+)\s*=\s*(.*?)\s*$", line)
            if not m or m.group(1) not in names:
                continue
            value = parse_value(m.group(2))
            if not value:
                continue
            if re.search(r"[\s\"'#]", value):
                print(f"Skipping {m.group(1)}: an API key has no spaces, quotes or '#'.")
                continue
            keys[m.group(1)] = value
    return keys


def stage(tmp, keys):
    """Plugin copy to install, without local junk, plus keys.env when there are keys."""
    staged = os.path.join(tmp, "readalong.koplugin")
    shutil.copytree(PLUGIN, staged, ignore=IGNORE)
    if keys:
        path = os.path.join(staged, "keys.env")
        fd = os.open(path, os.O_WRONLY | os.O_CREAT, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.writelines(f"{k}={v}\n" for k, v in sorted(keys.items()))
    return staged


def adb(serial, *args, check=True):
    cmd = ["adb"] + (["-s", serial] if serial else []) + list(args)
    return subprocess.run(cmd, check=check, capture_output=True, text=True)


def install_adb(serial, staged):
    devices = [l.split()[0] for l in adb(None, "devices").stdout.splitlines()[1:]
               if l.strip().endswith("device")]
    if serial is None:
        if len(devices) != 1:
            sys.exit(f"Found {len(devices)} adb devices {devices}; pick one with --serial.")
        serial = devices[0]
    elif serial not in devices:
        sys.exit(f"adb device {serial} not connected (connected: {devices}).")
    plugins = f"{ADB_KOREADER}/plugins"
    dest, new = f"{plugins}/readalong.koplugin", f"{plugins}/readalong.koplugin.new"
    # Push next to the old copy first, so a failed push leaves the old plugin in place.
    adb(serial, "shell", f"rm -rf '{new}' && mkdir -p '{plugins}'")
    adb(serial, "push", staged, new)
    adb(serial, "shell", f"rm -rf '{dest}' && mv '{new}' '{dest}'")
    print(f"Copied the plugin to {serial}:{dest}")
    if adb(serial, "shell", f"pidof {PACKAGE}", check=False).stdout.strip():
        print("KOReader is running: exit it from its menu and open it again to load the plugin.")


def install_dir(koreader_dir, staged):
    plugins = os.path.join(koreader_dir, "plugins")
    if not os.path.isdir(plugins):
        sys.exit(f"{koreader_dir} is not a KOReader folder (no plugins/ inside).")
    dest = os.path.join(plugins, "readalong.koplugin")
    new = dest + ".new"
    shutil.rmtree(new, ignore_errors=True)
    shutil.copytree(staged, new)
    if os.path.exists(dest):
        shutil.rmtree(dest)
    os.rename(new, dest)
    print(f"Copied the plugin to {dest}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--env", default=os.path.join(ROOT, ".env"), help="file with the API keys (default: .env)")
    ap.add_argument("--serial", help="adb device serial")
    ap.add_argument("--dest", help="KOReader folder on a mounted reader, instead of adb")
    args = ap.parse_args()

    keys = read_keys(args.env) if os.path.exists(args.env) else {}
    print("Keys: " + (", ".join(sorted(keys)) if keys else f"none found in {args.env}"))
    with tempfile.TemporaryDirectory() as tmp:
        staged = stage(tmp, keys)
        try:
            if args.dest:
                install_dir(args.dest, staged)
            else:
                install_adb(args.serial, staged)
        except FileNotFoundError as e:
            if e.filename == "adb":
                sys.exit("adb not found: install Android platform-tools, or use --dest.")
            raise
        except subprocess.CalledProcessError as e:
            sys.exit(f"{' '.join(e.cmd[:4])} failed: {(e.stderr or e.stdout or '').strip()}")


if __name__ == "__main__":
    main()
