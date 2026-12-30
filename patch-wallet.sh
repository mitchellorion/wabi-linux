#!/bin/sh
# Enables the wallet on a Linux Wabi install (patches app.asar and adds the helper).
# Usage: sh patch-wallet.sh      Quit Wabi first. Uses npx (Node.js) to unpack app.asar.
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

if grep -q 'createLinuxWalletShim' "$JS" >/dev/null 2>&1; then
	info "Main code is already patched"
else
	info "Patching main code"
	python3 - "$JS" <<'PY'
import sys
from pathlib import Path

p = Path(sys.argv[1])
text = p.read_text()
old_line = "\t\tpasskeys: native ?? windows?.authenticator,\n"
assert text.count(old_line) == 1, "could not find the passkeys capability line"
text = text.replace(old_line, "\t\tpasskeys: native ?? windows?.authenticator ?? createLinuxWalletShim(),\n")

marker = "export { __commonJSMin as n, __require as r, require_semver as t };\n"
assert text.endswith(marker), "unexpected end of main bundle"
shim = r'''
function createLinuxWalletShim() {
	const req = createRequire(import.meta.url);
	const cp = req("node:child_process");
	function importChrome() {
		const script = join(process.resourcesPath, "wabi-wallet-linux.py");
		for (const py of ["/usr/bin/python3", "python3"]) {
			try {
				const done = cp.spawnSync(py, [script, "import-chrome"], {
					encoding: "utf8",
					timeout: 3e4,
					maxBuffer: 8388608
				});
				if (done.status !== 0 || !done.stdout) continue;
				const data = JSON.parse(done.stdout.trim().split("\n").pop());
				if (data && Array.isArray(data.logins)) return {
					logins: data.logins,
					skipped: Number.isFinite(data.skipped) ? data.skipped : 0
				};
			} catch {}
		}
		return { logins: [], skipped: 0 };
	}
	return {
		async walletAuthentication(payload) {
			let operation;
			try {
				operation = JSON.parse(payload);
			} catch {
				return JSON.stringify({ kind: "failed", reason: "failed" });
			}
			switch (operation?.kind) {
				case "unlock": return JSON.stringify({ kind: "unlocked" });
				case "import-chrome":
					try {
						const result = importChrome();
						return JSON.stringify({
							kind: "passwords",
							logins: result.logins,
							skipped: result.skipped
						});
					} catch {
						return JSON.stringify({ kind: "failed", reason: "failed" });
					}
				default: return JSON.stringify({ kind: "failed", reason: "unavailable" });
			}
		},
		cancelWalletAuthentication() {},
		forgetPasskey() {}
	};
}
'''
p.write_text(text[:-len(marker)] + shim + "\n" + marker)
PY
fi

info "Installing helper"
cp "$SCRIPT_DIR/wabi-wallet-linux.py" "$RES/wabi-wallet-linux.py"

info "Packing app.asar"
npx --yes asar pack "$TMP/app" "$TMP/app.asar" >/dev/null || die "could not pack app.asar"

[ -f "$RES/app.asar.orig" ] || cp "$ASAR" "$RES/app.asar.orig"
cp "$TMP/app.asar" "$RES/app.asar"

info "Done. Start Wabi again. Backup of the old app.asar is $RES/app.asar.orig"
