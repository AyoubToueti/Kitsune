#!/usr/bin/env python3
"""Build the extension index from the compiled extensions.

usage: publish-extensions.py OUT_DIR BASE_URL [PREVIOUS_INDEX]

A version that is already published keeps its entry, so a file users may have
downloaded is never replaced. To ship a change, raise "version" in the
extension's manifest.json.
"""

import hashlib
import json
import pathlib
import shutil
import sys

root = pathlib.Path(__file__).resolve().parent.parent
out = pathlib.Path(sys.argv[1])
base = sys.argv[2].rstrip("/")
previous = {}
if len(sys.argv) > 3 and pathlib.Path(sys.argv[3]).is_file():
    for entry in json.loads(pathlib.Path(sys.argv[3]).read_text())["extensions"]:
        previous[entry["manifest"]["id"]] = entry

out.mkdir(parents=True, exist_ok=True)
entries = []
for path in sorted(root.glob("extensions/*/manifest.json")):
    manifest = json.loads(path.read_text())
    ident, version = manifest["id"], manifest["version"]
    old = previous.get(ident)
    if old and old["manifest"]["version"] == version:
        print(f"{ident} {version}: already published, unchanged")
        entries.append(old)
        continue
    release = path.parent / "target/wasm32-unknown-unknown/release"
    (wasm,) = release.glob("*.wasm")
    name = f"{ident}-{version}.wasm"
    shutil.copy(wasm, out / name)
    digest = hashlib.sha256(wasm.read_bytes()).hexdigest()
    entries.append({"manifest": manifest, "url": f"{base}/{name}", "sha256": digest})
    print(f"{ident} {version}: new")

(out / "index.json").write_text(json.dumps({"extensions": entries}, indent=2) + "\n")
