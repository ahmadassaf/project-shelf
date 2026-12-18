#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release --disable-sandbox --manifest-cache none
bin="$(swift build -c release --show-bin-path)"
mkdir -p dist
stage="$(mktemp -d "$PWD/dist/.package.XXXXXX")"
trap 'if [[ -d "$stage" ]]; then /bin/rm -rf "$stage"; fi' EXIT
app="$stage/Project Shelf.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Packaging/Info.plist "$app/Contents/Info.plist"
cp "$bin/ProjectShelf" "$app/Contents/MacOS/ProjectShelf"
swift Packaging/Icon.swift .build/Shelf.iconset
iconutil -c icns .build/Shelf.iconset -o "$app/Contents/Resources/Shelf.icns"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
# Publish the signed bundle as one unit, including when an older build is running.
python3 - "$app" "$PWD/dist/Project Shelf.app" <<'PY'
import ctypes
import os
import sys

source, destination = map(os.fsencode, sys.argv[1:])
if os.path.exists(destination):
    libc = ctypes.CDLL(None, use_errno=True)
    rename_swap = 2  # RENAME_SWAP in Darwin's stdio.h
    if libc.renamex_np(source, destination, rename_swap) != 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code))
else:
    os.rename(source, destination)
print(os.fsdecode(destination))
PY
