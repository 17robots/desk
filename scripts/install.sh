#!/usr/bin/env bash
set -euo pipefail

REPO="17robots/desk"
BIN_DIR="${DESK_INSTALL_DIR:-$HOME/.local/bin}"
VERSION="${DESK_VERSION:-latest}"

OS="$(uname -s)"
ARCH="$(uname -m)"
case "$OS-$ARCH" in
  Linux-x86_64)  LABEL="linux-x86_64" ;;
  Darwin-arm64)  LABEL="macos-aarch64" ;;
  *) echo "Unsupported platform: $OS-$ARCH" >&2; exit 1 ;;
esac

if [ "$VERSION" = "latest" ]; then
  TAG="$(curl -fsSL "https://api.github.com/repos/$REPO/releases/latest" | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | head -n1)"
else
  TAG="v${VERSION#v}"
fi
VER="${TAG#v}"
URL="https://github.com/$REPO/releases/download/$TAG/desk-$VER-$LABEL.tar.gz"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
echo "Downloading desk $TAG ($LABEL)..."
curl -fsSL "$URL" -o "$TMP/desk.tar.gz"
tar -xzf "$TMP/desk.tar.gz" -C "$TMP"
mkdir -p "$BIN_DIR"
install -m 755 "$TMP/desk-$VER-$LABEL/bin/desk" "$BIN_DIR/desk"
echo "Installed desk $TAG -> $BIN_DIR/desk"
"$BIN_DIR/desk" version
