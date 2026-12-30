#!/bin/sh
# Enables local MCP servers on a Linux Wabi install, so Wabi can use tools
# that run on this computer (for example a terminal server).
# Usage: sh patch-mcp.sh      Quit Wabi first. Uses npx (Node.js) to unpack app.asar.
set -eu

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
info() { printf '==> %s\n' "$*"; }

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
OPT_DIR="$HOME/.local/opt/wabi"
RES="$OPT_DIR/resources"
ASAR="$RES/app.asar"

[ -f "$ASAR" ] || die "Wabi is not installed at $OPT_DIR. Run install.sh first."
command -v npx >/dev/null 2>&1 || die "npx is needed (install Node.js)"
command -v python3 >/dev/null 2>&1 || die "python3 is needed"

if pgrep -f "$OPT_DIR/electron" >/dev/null 2>&1; then
	die "Wabi is running. Quit it, then run this script again."
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

info "Unpacking app.asar"
npx --yes asar extract "$ASAR" "$TMP/app" >/dev/null || die "could not unpack app.asar"

JS="$TMP/app/out/main/index.js"
[ -f "$JS" ] || die "unexpected app layout: out/main/index.js not found"

if grep -A1 'function mcpServers(cipher, window, showApplication) {' "$JS" | grep -q 'const mcp = createMcpServers' 2>/dev/null; then
	info "MCP support is already enabled"
else
	info "Enabling MCP on Linux"
	python3 - "$JS" <<'PY'
import sys
from pathlib import Path

p = Path(sys.argv[1])
text = p.read_text()
old = 'function mcpServers(cipher, window, showApplication) {\n\tif (process.platform !== "darwin") return void 0;\n\tconst mcp = createMcpServers({'
new = 'function mcpServers(cipher, window, showApplication) {\n\tconst mcp = createMcpServers({'
if old not in text:
    raise SystemExit("could not find the mcpServers platform check")
p.write_text(text.replace(old, new, 1))
PY
fi

info "Patching the page code"
python3 - "$TMP/app/out/renderer/assets" <<'PY'
import sys
from pathlib import Path

base = Path(sys.argv[1])
old = "deviceId:i.platform===`darwin`?i.deviceId:void 0"
new = "deviceId:i.deviceId"
marker = "canImportChrome:i.platform===`darwin`,deviceId:i.deviceId,"
changed = False
already = False
for p in base.glob("*.js"):
    text = p.read_text(errors="ignore")
    if old in text:
        p.write_text(text.replace(old, new))
        changed = True
    elif marker in text:
        already = True
if not changed and not already:
    raise SystemExit("could not find the page's desktop device id check")
PY

info "Packing app.asar"
npx --yes asar pack "$TMP/app" "$TMP/app.asar" >/dev/null || die "could not pack app.asar"

[ -f "$RES/app.asar.orig" ] || cp "$ASAR" "$RES/app.asar.orig"
cp "$TMP/app.asar" "$ASAR"

info "Installing the terminal MCP server"
cp "$SCRIPT_DIR/wabi-terminal-mcp.py" "$OPT_DIR/wabi-terminal-mcp.py"
chmod +x "$OPT_DIR/wabi-terminal-mcp.py"

if command -v systemctl >/dev/null 2>&1; then
	mkdir -p "$HOME/.config/systemd/user"
	cp "$SCRIPT_DIR/wabi-terminal-mcp.service" "$HOME/.config/systemd/user/wabi-terminal-mcp.service"
	systemctl --user daemon-reload
	systemctl --user enable --now wabi-terminal-mcp.service
	info "Terminal MCP server is running on http://127.0.0.1:8765/mcp"
else
	info "Start the server by hand: python3 $OPT_DIR/wabi-terminal-mcp.py --port 8765"
fi

cat <<'MSG'

Done. Start Wabi again, then add the server:
  Settings -> Connectors -> Add MCP server -> http://127.0.0.1:8765/mcp
It should show as "Local" and connect on its own from then on.
MSG
