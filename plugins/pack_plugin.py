#!/usr/bin/env python3
"""Packages a third-party plugin directory under plugins/<name>/ into
plugins/dist/<plugin_id>.univoxplugin (standard zip archive).

Usage:
    python3 plugins/pack_plugin.py bilibili
"""

import json
import os
import sys
import zipfile


def pack(plugin_name: str) -> str:
    root = os.path.dirname(os.path.abspath(__file__))
    src_dir = os.path.join(root, plugin_name)
    manifest_path = os.path.join(src_dir, "manifest.json")
    if not os.path.isfile(manifest_path):
        raise SystemExit(f"Missing manifest.json in {src_dir}")

    with open(manifest_path, "r", encoding="utf-8") as f:
        manifest = json.load(f)
    plugin_id = manifest["id"]

    dist_dir = os.path.join(root, "dist")
    os.makedirs(dist_dir, exist_ok=True)
    out_path = os.path.join(dist_dir, f"{plugin_id}.univoxplugin")

    with zipfile.ZipFile(out_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for dirpath, _dirnames, filenames in os.walk(src_dir):
            for name in sorted(filenames):
                if name.endswith(".md") or name.startswith("."):
                    continue
                full = os.path.join(dirpath, name)
                rel = os.path.relpath(full, src_dir).replace(os.sep, "/")
                zf.write(full, rel)

    print(f"Packed {out_path}")
    return out_path


if __name__ == "__main__":
    target = sys.argv[1] if len(sys.argv) > 1 else "bilibili"
    pack(target)
