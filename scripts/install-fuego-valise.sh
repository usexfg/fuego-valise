#!/usr/bin/env bash
# Fuego Valise - Linux bundle installer.
#
# The CI artifact is the raw bundle (one "fuego-valise" binary, the backends,
# lib/, data/, the desktop entry and the icon), so GitHub's artifact zip is the
# only archive: unzip once, then run
#
#   bash install-fuego-valise.sh [bundle-dir]
#
# bundle-dir defaults to this script's directory. The script installs exactly
# one "Fuego Valise" desktop entry, its icon, and a ~/.local/bin/fuego-valise
# launcher. Artifact zips do not keep executable bits, so it restores them.

set -euo pipefail

SRC="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
APP_ID="fuego-valise"
APP_DIR="$HOME/.local/share/$APP_ID"
BIN_DIR="$HOME/.local/bin"
DESKTOP_DIR="$HOME/.local/share/applications"
ICON_DIR="$HOME/.local/share/icons/hicolor"

if [ ! -d "$SRC" ]; then
  echo "install-fuego-valise.sh: source directory not found: $SRC" >&2
  exit 1
fi

for f in fuego-valise xfg-wallet.desktop fuego.png; do
  if [ ! -e "$SRC/$f" ]; then
    echo "install-fuego-valise.sh: missing $SRC/$f" >&2
    exit 1
  fi
done

mkdir -p "$BIN_DIR" "$DESKTOP_DIR" "$ICON_DIR/512x512/apps"

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR"
cp -a "$SRC"/. "$APP_DIR"/

# Artifact downloads lose the executable bit.
chmod +x "$APP_DIR/fuego-valise"
for b in fuego_walletd fuegod xfg-swapd unified; do
  if [ -f "$APP_DIR/$b" ]; then
    chmod +x "$APP_DIR/$b"
  fi
done

ln -sfn "$APP_DIR/fuego-valise" "$BIN_DIR/$APP_ID"

sed "s|^Exec=.*|Exec=$HOME/.local/bin/$APP_ID|" \
  "$SRC/xfg-wallet.desktop" > "$DESKTOP_DIR/$APP_ID.desktop"

cp "$SRC/fuego.png" "$ICON_DIR/512x512/apps/fuego.png"

update-desktop-database "$DESKTOP_DIR" >/dev/null 2>&1 || true
gtk-update-icon-cache -f -t "$HOME/.local/share/icons/hicolor" >/dev/null 2>&1 || true

echo "Fuego Valise installed to $APP_DIR"
echo "Desktop entry: $DESKTOP_DIR/$APP_ID.desktop"
echo "Icon:          $ICON_DIR/512x512/apps/fuego.png"
echo "Launch via:    $BIN_DIR/$APP_ID"
