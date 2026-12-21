#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

chmod +x "$ROOT/zigcc.sh"
DIST="$ROOT/dist"
mkdir -p "$DIST"
rm -f "$DIST"/*

CC_FLAGS=(
  "--clang.exe:$ROOT/zigcc.sh"
  "--clang.linkerexe:$ROOT/zigcc.sh"
)

echo "==> Building Windows x64 -> dist/nimecho-windows-x64.exe"
nim c -d:release "${CC_FLAGS[@]}" --os:windows --cpu:amd64 --app:gui --passL:-Wl,--subsystem,windows --nimcache:nimcache/win64 -o:dist/nimecho-windows-x64.exe src/nimecho.nim

echo "==> Building macOS ARM64 -> dist/nimecho-macos-arm64"
nim c -d:release "${CC_FLAGS[@]}" --os:macosx --cpu:arm64 --nimcache:nimcache/macos-arm64 -o:dist/nimecho-macos-arm64 src/nimecho.nim

echo "==> Building Linux x86_64 -> dist/nimecho-linux-x64"
nim c -d:release "${CC_FLAGS[@]}" --os:linux --cpu:amd64 --passL:-s --nimcache:nimcache/linux-x64 -o:dist/nimecho-linux-x64 src/nimecho.nim

echo "==> Building Linux ARM64 -> dist/nimecho-linux-arm64"
nim c -d:release "${CC_FLAGS[@]}" --os:linux --cpu:arm64 --passL:-s --nimcache:nimcache/linux-arm64 -o:dist/nimecho-linux-arm64 src/nimecho.nim

echo "==> Generating SHA256SUMS.txt"
(
  cd "$DIST"
  sha256sum nimecho-windows-x64.exe nimecho-macos-arm64 nimecho-linux-x64 nimecho-linux-arm64 > SHA256SUMS.txt
)
rm -f "$DIST"/*.pdb

echo ""
echo "All 4 binaries built successfully in dist/:"
ls -lh "$DIST"
