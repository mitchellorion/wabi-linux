#!/bin/sh
# Install the Wabi desktop client for the current user. No root needed.
# Usage: sh install.sh
# Optional:
#   WABI_DMG=/path/to/Wabi-mac-arm64.dmg   use a local DMG instead of downloading
#   ELECTRON_VERSION=45.8.2                skip version detection from the DMG
set -eu

WABI_DMG_URL="${WABI_DMG_URL:-https://desktop-updates.wabi.ai/download/Wabi-mac-arm64.dmg}"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
info() { printf '==> %s\n' "$*"; }

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
OPT_DIR="$HOME/.local/opt/wabi"
BIN_DIR="$HOME/.local/bin"
DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}"
APP_DIR="$DATA_DIR/applications"
ICON_DIR="$DATA_DIR/icons"
DESKTOP_ID="wabi.desktop"
SCHEME="ai.wabi.app"

# Check the tools we need.
missing=""
for cmd in 7z curl unzip python3 xdg-mime pgrep; do
	command -v "$cmd" >/dev/null 2>&1 || missing="$missing $cmd"
done
[ -z "$missing" ] || die "missing commands:$missing (install p7zip-full, curl, unzip, python3, xdg-utils)"
command -v update-desktop-database >/dev/null 2>&1 || die "missing command: update-desktop-database (install desktop-file-utils)"

# Pick the Electron build for this CPU.
case "$(uname -m)" in
	x86_64|amd64) ARCH="x64" ;;
	aarch64|arm64) ARCH="arm64" ;;
	*) die "unsupported CPU architecture: $(uname -m)" ;;
esac

# Do not overwrite files under a running copy.
if pgrep -f "$OPT_DIR/electron" >/dev/null 2>&1; then
	die "Wabi is running. Quit it, then run this script again."
fi

# Rough free space check: the download and unpacking need about 400 MB.
avail_kb=$(df -Pk "$HOME" | awk 'NR==2 {print $4}')
if [ "${avail_kb:-0}" -lt 409600 ]; then
	printf 'warning: only %s MB free in %s; about 400 MB is needed\n' "$((avail_kb / 1024))" "$HOME" >&2
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# 1. Get the DMG (only app.asar, the icon and the Electron version are used).
if [ -n "${WABI_DMG:-}" ]; then
	[ -f "$WABI_DMG" ] || die "WABI_DMG file not found: $WABI_DMG"
	DMG="$WABI_DMG"
else
	DMG="$TMP/Wabi.dmg"
	info "Downloading the Wabi macOS build"
	curl -fL --retry 3 -o "$DMG" "$WABI_DMG_URL" || die "could not download $WABI_DMG_URL"
fi

# 2. Unpack the files we need from the DMG.
info "Extracting app.asar, icon and Electron version"
7z e -y "$DMG" \
	"Wabi/Wabi.app/Contents/Resources/app.asar" \
	"Wabi/Wabi.app/Contents/Resources/icon.icns" \
	"Wabi/Wabi.app/Contents/Frameworks/Electron Framework.framework/Versions/A/Resources/Info.plist" \
	-o"$TMP" >/dev/null || die "could not extract files from $DMG (is it a Wabi DMG?)"
[ -s "$TMP/app.asar" ] || die "app.asar was not found in $DMG"

# 3. Find the Electron version the app was built with.
if [ -z "${ELECTRON_VERSION:-}" ]; then
	ELECTRON_VERSION=$(python3 -c '
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    print(plistlib.load(f)["CFBundleVersion"])
' "$TMP/Info.plist" 2>/dev/null) || true
fi
[ -n "${ELECTRON_VERSION:-}" ] || die "could not read the Electron version; set ELECTRON_VERSION=..."
info "Electron version: $ELECTRON_VERSION"

# 4. Download the matching Linux Electron runtime.
info "Downloading Electron $ELECTRON_VERSION (linux-$ARCH)"
ELECTRON_URL="https://github.com/electron/electron/releases/download/v$ELECTRON_VERSION/electron-v$ELECTRON_VERSION-linux-$ARCH.zip"
curl -fL --retry 3 -o "$TMP/electron.zip" "$ELECTRON_URL" || die "could not download $ELECTRON_URL"
mkdir "$TMP/electron"
unzip -q "$TMP/electron.zip" -d "$TMP/electron" || die "could not unzip Electron"
[ -x "$TMP/electron/electron" ] || die "Electron archive has no electron binary"

# 5. Install Electron and the app under ~/.local/opt/wabi.
info "Installing to $OPT_DIR"
mkdir -p "$OPT_DIR" "$BIN_DIR" "$APP_DIR" "$ICON_DIR"
rm -rf "$OPT_DIR"
mv "$TMP/electron" "$OPT_DIR"
cp "$TMP/app.asar" "$OPT_DIR/resources/app.asar"
cp "$TMP/icon.icns" "$ICON_DIR/wabi.icns"
if [ -f "$SCRIPT_DIR/assets/wabi.png" ]; then
	cp "$SCRIPT_DIR/assets/wabi.png" "$ICON_DIR/wabi.png"
fi

# 6. Install the launcher and the desktop entry with this install path baked in.
install -m 755 "$SCRIPT_DIR/wabi" "$BIN_DIR/wabi"
sed -e "s|^Exec=.*|Exec=$BIN_DIR/wabi %u|" \
    -e "s|^Icon=.*|Icon=$ICON_DIR/wabi.png|" \
    "$SCRIPT_DIR/wabi.desktop" > "$APP_DIR/$DESKTOP_ID"

# 7. Register the ai.wabi.app:// handler so sign-in callbacks reach the app.
info "Registering the $SCHEME:// link handler"
update-desktop-database "$APP_DIR" >/dev/null 2>&1 || true
xdg-mime default "$DESKTOP_ID" "x-scheme-handler/$SCHEME" || die "xdg-mime could not set the handler"
handler=$(xdg-mime query default "x-scheme-handler/$SCHEME" 2>/dev/null || true)
[ "$handler" = "$DESKTOP_ID" ] || die "handler is '$handler', expected '$DESKTOP_ID'"

info "Done. Start Wabi with: $BIN_DIR/wabi"
info "After Google sign-in in the browser, click \"Open Wabi\"."
