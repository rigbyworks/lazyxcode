#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
version_source=Sources/LazyXcode/BuildVersion.swift
backup="$(mktemp)"
cp "$version_source" "$backup"
trap 'cp "$backup" "$version_source"; rm -f "$backup"' EXIT
python3 - <<'PY'
import os
import pathlib
import re
version = os.environ.get("VERSION", "dev")
if not re.fullmatch(r"[A-Za-z0-9.+-]+", version):
    raise SystemExit("VERSION must contain only letters, numbers, dots, plus signs, and hyphens")
pathlib.Path("Sources/LazyXcode/BuildVersion.swift").write_text(
    'enum BuildVersion {\n    static let value = "' + version + '"\n}\n'
)
PY
# Homebrew builds with CC=clang and its compiler shims first on PATH. SwiftPM's swiftbuild build system, the default
# in Xcode 27.3, runs the C compiler with a reset environment, where the shim refuses to run, so C targets fail to
# compile without a diagnostic. Use the selected Xcode's clang directly.
PATH="$(printf '%s' "$PATH" | tr ':' '\n' | grep -v '/Homebrew/shims/' | paste -sd ':' -)"
CC="$(xcrun --find clang)"
CXX="$(xcrun --find clang++)"
export PATH CC CXX
swift build --disable-sandbox -c release --product lazyxcode
binary_dir="$(swift build --disable-sandbox -c release --show-bin-path)"
install -m 755 "$binary_dir/lazyxcode" lazyxcode
