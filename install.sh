#!/bin/sh
# NimEcho installer for Linux (x86_64 / ARM64) and macOS (Apple Silicon)
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/Fruffel/nimecho/main/install.sh | sh
#   curl -fsSL https://raw.githubusercontent.com/Fruffel/nimecho/main/install.sh | sh -s -- --autostart

set -eu

REPO="Fruffel/nimecho"
INSTALL_DIR="${NIMECHO_INSTALL_DIR:-$HOME/.local/bin}"
ENABLE_AUTOSTART=0

for arg in "$@"; do
  case "$arg" in
    --autostart) ENABLE_AUTOSTART=1 ;;
    -h|--help)
      echo "Usage: install.sh [--autostart]"
      echo "Env:   NIMECHO_INSTALL_DIR (default: ~/.local/bin), NIMECHO_VERSION (default: latest)"
      exit 0
      ;;
  esac
done

OS="$(uname -s)"
ARCH="$(uname -m)"

case "$OS" in
  Linux)
    case "$ARCH" in
      x86_64|amd64)  ASSET="nimecho-linux-x64" ;;
      aarch64|arm64) ASSET="nimecho-linux-arm64" ;;
      *) echo "Error: Unsupported Linux architecture: $ARCH" >&2; exit 1 ;;
    esac
    ;;
  Darwin)
    case "$ARCH" in
      arm64|aarch64) ASSET="nimecho-macos-arm64" ;;
      *) echo "Error: Unsupported macOS architecture: $ARCH (Apple Silicon arm64 required)" >&2; exit 1 ;;
    esac
    ;;
  *)
    echo "Error: Unsupported OS: $OS (use install.ps1 on Windows)" >&2
    exit 1
    ;;
esac

if [ -n "${NIMECHO_VERSION:-}" ]; then
  BASE_URL="https://github.com/$REPO/releases/download/$NIMECHO_VERSION"
else
  BASE_URL="https://github.com/$REPO/releases/latest/download"
fi

TMPDIR_WORK="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_WORK"' EXIT

echo "==> Downloading $ASSET..."
curl -fsSL -o "$TMPDIR_WORK/$ASSET" "$BASE_URL/$ASSET"
curl -fsSL -o "$TMPDIR_WORK/SHA256SUMS.txt" "$BASE_URL/SHA256SUMS.txt"

EXPECTED="$(awk -v name="$ASSET" '$2 == name { print $1 }' "$TMPDIR_WORK/SHA256SUMS.txt")"
if [ -n "$EXPECTED" ]; then
  if command -v sha256sum >/dev/null 2>&1; then
    ACTUAL="$(sha256sum "$TMPDIR_WORK/$ASSET" | awk '{ print $1 }')"
  elif command -v shasum >/dev/null 2>&1; then
    ACTUAL="$(shasum -a 256 "$TMPDIR_WORK/$ASSET" | awk '{ print $1 }')"
  else
    ACTUAL=""
  fi
  if [ -n "$ACTUAL" ] && [ "$ACTUAL" != "$EXPECTED" ]; then
    echo "Error: SHA-256 checksum mismatch!" >&2
    echo "  Expected: $EXPECTED" >&2
    echo "  Actual:   $ACTUAL" >&2
    exit 1
  fi
  echo "==> SHA-256 verified."
fi

mkdir -p "$INSTALL_DIR"
TARGET="$INSTALL_DIR/nimecho"

# Restart systemd user service cleanly if it's already active on Linux
WAS_RUNNING=0
if [ "$OS" = "Linux" ] && command -v systemctl >/dev/null 2>&1; then
  if systemctl --user is-active --quiet nimecho.service 2>/dev/null; then
    WAS_RUNNING=1
    systemctl --user stop nimecho.service || true
  fi
fi

install -m 0755 "$TMPDIR_WORK/$ASSET" "$TARGET"
echo "==> Installed NimEcho to $TARGET ($("$TARGET" --version))"

if [ "$OS" = "Linux" ] && [ "$ENABLE_AUTOSTART" -eq 1 ]; then
  "$TARGET" --enable-autostart
  if command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
    systemctl --user start nimecho.service || true
    echo "==> Enabled and started nimecho.service."
  fi
elif [ "$WAS_RUNNING" -eq 1 ]; then
  systemctl --user start nimecho.service || true
  echo "==> Restarted nimecho.service."
fi

case ":$PATH:" in
  *":$INSTALL_DIR:"*) ;;
  *)
    echo ""
    echo "Note: Add $INSTALL_DIR to your PATH:"
    echo "  export PATH=\"$INSTALL_DIR:\$PATH\""
    ;;
esac

echo ""
if [ "$OS" = "Linux" ]; then
  echo "Run 'nimecho' to start in your system tray (or 'nimecho --pick' to pick devices in the terminal)."
else
  echo "Run 'nimecho --pick' to select your Main Output and Mirror Target(s)."
fi
