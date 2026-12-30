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

if grep -q 'createLinuxVaultBridge' "$JS"; then
	info "Wallet bridge is already enabled"
else
	info "Enabling the wallet save bridge"
	python3 - "$JS" <<'PY'
import sys
from pathlib import Path

p = Path(sys.argv[1])
text = p.read_text()
old = "\tconst { activity } = capabilities;\n"
if text.count(old) != 1:
    raise SystemExit("could not find the auth setup point")
new = "\tcreateLinuxVaultBridge(auth, apiBaseUrl);\n\tconst { activity } = capabilities;\n"
text = text.replace(old, new, 1)

marker = "export { __commonJSMin as n, __require as r, require_semver as t };\n"
if "createLinuxWalletShim" in text:
    assert text.endswith(marker), "unexpected end of main bundle"
    insert_at = len(text) - len(marker)
else:
    assert text.endswith(marker), "unexpected end of main bundle"
    insert_at = len(text) - len(marker)
bridge = r'''
function createLinuxVaultBridge(auth, apiBaseUrl) {
	const req = createRequire(import.meta.url);
	const fs = req("node:fs");
	const path = req("node:path");
	const crypto = req("node:crypto");
	const tokenFile = path.join(process.resourcesPath, "vault-bridge.token");
	let token = "";
	try {
		token = crypto.randomBytes(32).toString("hex");
		fs.writeFileSync(tokenFile, token, { mode: 384 });
		fs.chmodSync(tokenFile, 384);
	} catch {
		token = "";
	}
	const base = String(apiBaseUrl || "").replace(/\/+$/, "");
	function send(res, status, payload) {
		const body = JSON.stringify(payload);
		res.writeHead(status, { "Content-Type": "application/json", "Content-Length": Buffer.byteLength(body) });
		res.end(body);
	}
	function readJson(req) {
		return new Promise((resolve, reject) => {
			let size = 0;
			const chunks = [];
			req.on("data", (chunk) => {
				size += chunk.length;
				if (size > 262144) {
					reject(new Error("Request too large"));
					req.destroy();
				} else chunks.push(chunk);
			});
			req.on("end", () => {
				try {
					resolve(JSON.parse(Buffer.concat(chunks).toString("utf8") || "{}"));
				} catch {
					reject(new Error("Invalid JSON"));
				}
			});
			req.on("error", reject);
		});
	}
	const server = createServer(async (req, res) => {
		if (req.method !== "POST" || req.url !== "/save-secret") {
			send(res, 404, { ok: false, error: "not found" });
			return;
		}
		if (!token || req.headers["x-vault-token"] !== token) {
			send(res, 403, { ok: false, error: "forbidden" });
			return;
		}
		try {
			const input = await readJson(req);
			const label = String(input.label || "").trim().slice(0, 200);
			const value = typeof input.value === "string" ? input.value : "";
			const site = typeof input.site === "string" ? input.site.trim().slice(0, 253) : "";
			if (!label || !value) throw new Error("label and value are required");
			const snapshot = auth.getSnapshot();
			if (!snapshot || snapshot.kind !== "authenticated") throw new Error("Wabi is not signed in");
			const tokenValue = await auth.getToken(snapshot.binding);
			const headers = {
				"Authorization": `Bearer ${tokenValue}`,
				"Content-Type": "application/json",
				"X-Device-Type": "desktop",
				"X-App-Version": app.getVersion()
			};
			async function call(method, pathname, body) {
				const response = await fetch(base + pathname, {
					method,
					headers,
					signal: AbortSignal.timeout(2e4),
					...body === void 0 ? {} : { body: JSON.stringify(body) }
				});
				const text = await response.text();
				let data = null;
				try { data = text ? JSON.parse(text) : null; } catch {}
				if (!response.ok) throw new Error(data && (data.message || data.error_code) || `Wallet request failed: ${response.status}`);
				return data;
			}
			const listed = await call("GET", "/api/v1/wallet/items");
			const items = Array.isArray(listed && listed.items) ? listed.items : [];
			const existing = items.find((item) => item && item.kind === "secure_item" && item.category === "api_key" && String(item.label || "").toLowerCase() === label.toLowerCase());
			let handle = existing && existing.handle;
			const created = !handle;
			if (!handle) {
				const made = await call("POST", "/api/v1/wallet/items", { label, category: "api_key" });
				handle = made && made.item && made.item.handle;
			}
			if (!handle) throw new Error("Wallet did not return an item handle");
			const body = { values: { api_key: value } };
			if (site) body.site = site;
			await call("POST", `/api/v1/wallet/items/${encodeURIComponent(handle)}/fill`, body);
			send(res, 200, { ok: true, handle, label, updated: !created });
		} catch (error) {
			send(res, 400, { ok: false, error: String(error && error.message || error || "failed") });
		}
	});
	server.on("error", () => {});
	server.listen(8766, "127.0.0.1");
}
'''
p.write_text(text[:insert_at] + bridge + "\n" + text[insert_at:])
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
	systemctl --user enable wabi-terminal-mcp.service
	systemctl --user restart wabi-terminal-mcp.service
	info "Terminal MCP server is running on http://127.0.0.1:8765/mcp"
else
	info "Start the server by hand: python3 $OPT_DIR/wabi-terminal-mcp.py --port 8765"
fi

cat <<'MSG'

Done. Start Wabi again, then add the server:
  Settings -> Connectors -> Add MCP server -> http://127.0.0.1:8765/mcp
It should show as "Local" and connect on its own from then on.
MSG
