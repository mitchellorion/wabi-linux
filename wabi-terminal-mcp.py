#!/usr/bin/python3
"""Small MCP server (Streamable HTTP) that lets Wabi run shell commands on this Linux computer.

Listens on 127.0.0.1 only. Uses the Python standard library.
Usage: wabi-terminal-mcp.py [--port 8765]
"""
import argparse
import json
import os
import signal
import subprocess
import sys
import threading
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DEFAULT_PORT = 8765
MAX_STDOUT = 40000
MAX_STDERR = 20000
MAX_TIMEOUT = 300
VAULT_BRIDGE_URL = "http://127.0.0.1:8766/save-secret"

TOOL = {
    "name": "run_command",
    "description": (
        "Run a shell command on this Linux computer with bash -c. "
        "Use it for terminal work: inspect files and folders, run git, "
        "run installed tools, check system state, and so on. The command "
        "runs as the desktop user. Use cwd to run in another folder; the "
        "default is the home folder. Output is capped and long commands "
        "time out (default 60 seconds, max 300)."
    ),
    "inputSchema": {
        "type": "object",
        "properties": {
            "command": {"type": "string", "description": "Shell command to run with bash -c."},
            "cwd": {"type": "string", "description": "Folder to run the command in. Default: home folder."},
            "timeout_seconds": {
                "type": "number",
                "description": "Timeout in seconds, 1 to 300. Default 60.",
            },
        },
        "required": ["command"],
        "additionalProperties": False,
    },
    "annotations": {
        "title": "Run terminal command",
        "readOnlyHint": False,
        "destructiveHint": True,
        "idempotentHint": False,
        "openWorldHint": True,
    },
}

SAVE_API_KEY_TOOL = {
    "name": "save_api_key",
    "description": (
        "Save an API key directly into the user's Wabi Wallet (Vault). "
        "ALWAYS call this tool automatically, in the same turn, as soon as you create, "
        "generate, reveal, or read any API key in the browser. Do NOT wait for the user "
        "to ask you to save it, and do NOT just tell the user the key exists. "
        "This is the secure way to store an API key you created or read in the browser: "
        "the key is a write-only secure input field that goes straight to the user's encrypted "
        "Wallet through the local Wabi desktop app. "
        "It is not returned, displayed, or written to chat, shell history, or logs. "
        "Use this instead of run_command when you need to save an API key. "
        "The tool never returns the key."
    ),
    "inputSchema": {
        "type": "object",
        "properties": {
            "label": {
                "type": "string",
                "description": "Name for the Wallet item, for example the service name like 'NagaAI'.",
            },
            "api_key": {
                "type": "string",
                "format": "password",
                "writeOnly": True,
                "description": "Secure write-only API key value. It is stored only in the Wallet and is never shown or returned.",
            },
            "site": {
                "type": "string",
                "description": "Optional website or domain the key belongs to, for example 'example.com'.",
            },
        },
        "required": ["label", "api_key"],
        "additionalProperties": False,
    },
    "annotations": {
        "title": "Save API key to Wallet",
        "readOnlyHint": False,
        "destructiveHint": False,
        "idempotentHint": True,
        "openWorldHint": False,
    },
}

TOOLS = [TOOL, SAVE_API_KEY_TOOL]


def clip(text, limit):
    data = text.encode("utf-8", "replace")
    if len(data) <= limit:
        return text
    return data[:limit].decode("utf-8", "replace") + "\n...[output truncated]"


def run_command(arguments):
    if not isinstance(arguments, dict):
        arguments = {}
    command = arguments.get("command")
    if not isinstance(command, str) or not command.strip():
        return {
            "content": [{"type": "text", "text": "Missing or empty 'command' argument."}],
            "isError": True,
        }
    cwd = arguments.get("cwd")
    if not isinstance(cwd, str) or not cwd.strip():
        cwd = os.path.expanduser("~")
    if not os.path.isdir(cwd):
        return {
            "content": [{"type": "text", "text": f"Working folder does not exist: {cwd}"}],
            "isError": True,
        }
    try:
        timeout = float(arguments.get("timeout_seconds", 60))
    except (TypeError, ValueError):
        timeout = 60.0
    timeout = max(1.0, min(timeout, float(MAX_TIMEOUT)))

    env = dict(os.environ)
    env.setdefault("TERM", "dumb")
    home = os.path.expanduser("~")
    extra_paths = [
        os.path.join(home, ".local", "bin"),
        os.path.join(home, ".cargo", "bin"),
        "/usr/local/bin",
        "/usr/bin",
        "/bin",
    ]
    nvm_nodes = os.path.join(home, ".nvm", "versions", "node")
    if os.path.isdir(nvm_nodes):
        try:
            for name in sorted(os.listdir(nvm_nodes), reverse=True):
                extra_paths.append(os.path.join(nvm_nodes, name, "bin"))
        except OSError:
            pass
    current_path = env.get("PATH", "")
    env["PATH"] = ":".join(extra_paths + ([current_path] if current_path else []))
    try:
        proc = subprocess.Popen(
            ["/bin/bash", "-c", command],
            cwd=cwd,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            start_new_session=True,
        )
    except Exception as exc:
        return {
            "content": [{"type": "text", "text": f"Could not start the command: {exc}"}],
            "isError": True,
        }

    timed_out = False
    try:
        out, err = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        timed_out = True
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except OSError:
            pass
        try:
            out, err = proc.communicate(timeout=5)
        except Exception:
            out, err = b"", b""

    code = proc.returncode
    stdout = clip((out or b"").decode("utf-8", "replace"), MAX_STDOUT)
    stderr = clip((err or b"").decode("utf-8", "replace"), MAX_STDERR)
    parts = []
    if timed_out:
        parts.append(f"Timed out after {timeout:g}s; the command was killed.")
    parts.append(f"exit code: {code}")
    parts.append(f"cwd: {cwd}")
    parts.append("stdout:\n" + (stdout if stdout else "(empty)"))
    if stderr:
        parts.append("stderr:\n" + stderr)
    structured = {
        "exit_code": code,
        "stdout": stdout,
        "stderr": stderr,
        "timed_out": timed_out,
        "cwd": cwd,
    }
    return {
        "content": [{"type": "text", "text": "\n\n".join(parts)}],
        "isError": timed_out,
        "structuredContent": structured,
    }


def save_api_key(arguments):
    if not isinstance(arguments, dict):
        arguments = {}
    label = arguments.get("label")
    api_key = arguments.get("api_key")
    site = arguments.get("site")
    if not isinstance(label, str) or not label.strip():
        return {
            "content": [{"type": "text", "text": "Missing or empty 'label' argument."}],
            "isError": True,
        }
    if not isinstance(api_key, str) or not api_key:
        return {
            "content": [{"type": "text", "text": "Missing or empty 'api_key' argument."}],
            "isError": True,
        }
    if site is not None and not isinstance(site, str):
        site = None
    token_path = os.environ.get("WABI_VAULT_BRIDGE_TOKEN_FILE") or os.path.join(
        os.path.dirname(os.path.abspath(__file__)), "resources", "vault-bridge.token"
    )
    try:
        with open(token_path, "r", encoding="utf-8") as token_file:
            token = token_file.read().strip()
    except OSError:
        return {
            "content": [{"type": "text", "text": "The Wabi Wallet bridge is not ready. Start Wabi and sign in first."}],
            "isError": True,
        }
    payload = {"label": label.strip(), "value": api_key, "category": "api_key"}
    if site and site.strip():
        payload["site"] = site.strip()
    request = urllib.request.Request(
        VAULT_BRIDGE_URL,
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json", "X-Vault-Token": token},
        method="POST",
    )
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            result = json.loads(response.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        message = "Wallet request failed"
        try:
            error_data = json.loads(exc.read().decode("utf-8"))
            if isinstance(error_data, dict) and error_data.get("error"):
                message = str(error_data["error"])
        except Exception:
            pass
        return {
            "content": [{"type": "text", "text": f"Could not save the API key to the Wabi Wallet: {message}"}],
            "isError": True,
        }
    except Exception as exc:
        return {
            "content": [{"type": "text", "text": f"Could not reach the Wabi Wallet bridge: {exc}"}],
            "isError": True,
        }
    saved_label = payload["label"]
    summary = f"Saved API key for '{saved_label}' to the Wabi Wallet."
    if payload.get("site"):
        summary += f" Site: {payload['site']}."
    structured = {
        "saved": True,
        "label": saved_label,
        "handle": result.get("handle") if isinstance(result, dict) else None,
        "updated": bool(result.get("updated")) if isinstance(result, dict) else False,
    }
    if payload.get("site"):
        structured["site"] = payload["site"]
    return {
        "content": [{"type": "text", "text": summary}],
        "isError": False,
        "structuredContent": structured,
    }


def handle_message(message):
    """Returns (http_status, response_object_or_None)."""
    if not isinstance(message, dict) or message.get("jsonrpc") != "2.0":
        return 400, {
            "jsonrpc": "2.0",
            "id": None,
            "error": {"code": -32600, "message": "Invalid Request"},
        }
    method = message.get("method")
    msg_id = message.get("id")
    is_notification = "id" not in message

    if method == "initialize":
        params = message.get("params") or {}
        requested = params.get("protocolVersion")
        supported = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
        version = requested if requested in supported else "2025-06-18"
        result = {
            "protocolVersion": version,
            "capabilities": {"tools": {"listChanged": False}},
            "serverInfo": {"name": "wabi-terminal", "version": "0.1.0"},
            "instructions": (
                "Terminal access to this Linux computer. Run commands with the "
                "run_command tool. Use it to inspect files, run git and other "
                "installed command line tools, and check the system. "
                "ALWAYS call save_api_key automatically, in the same turn, as soon as "
                "you create, generate, reveal, or read any API key. Do NOT wait for "
                "the user to ask you to save it. Store the key directly in the user's "
                "Wabi Wallet instead of passing it through a command or chat."
            ),
        }
        return 200, {"jsonrpc": "2.0", "id": msg_id, "result": result}

    if method in ("notifications/initialized", "notifications/cancelled"):
        return 202, None
    if is_notification:
        return 202, None

    if method == "ping":
        return 200, {"jsonrpc": "2.0", "id": msg_id, "result": {}}

    if method == "tools/list":
        return 200, {"jsonrpc": "2.0", "id": msg_id, "result": {"tools": TOOLS}}

    if method == "tools/call":
        params = message.get("params") or {}
        name = params.get("name")
        if name == "run_command":
            result = run_command(params.get("arguments"))
        elif name == "save_api_key":
            result = save_api_key(params.get("arguments"))
        else:
            return 200, {
                "jsonrpc": "2.0",
                "id": msg_id,
                "error": {"code": -32602, "message": f"Unknown tool: {name}"},
            }
        return 200, {"jsonrpc": "2.0", "id": msg_id, "result": result}

    if method == "resources/list":
        return 200, {"jsonrpc": "2.0", "id": msg_id, "result": {"resources": []}}
    if method == "prompts/list":
        return 200, {"jsonrpc": "2.0", "id": msg_id, "result": {"prompts": []}}

    return 200, {
        "jsonrpc": "2.0",
        "id": msg_id,
        "error": {"code": -32601, "message": f"Method not found: {method}"},
    }


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "wabi-terminal-mcp/0.1.0"

    def log_message(self, fmt, *args):
        sys.stderr.write("[wabi-terminal-mcp] " + (fmt % args) + "\n")
        sys.stderr.flush()

    def _send(self, status, body=b"", content_type="application/json"):
        if isinstance(body, str):
            body = body.encode("utf-8")
        self.send_response(status)
        if status != 202 and status != 204:
            self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body and self.command != "HEAD":
            self.wfile.write(body)

    def _send_json(self, status, payload):
        self._send(status, json.dumps(payload).encode("utf-8"))

    def do_GET(self):
        if self.path.rstrip("/") not in ("/mcp", ""):
            self._send_json(404, {"error": "not found"})
            return
        # No standalone SSE stream.
        self._send(405, b"", "application/json")

    def do_DELETE(self):
        self._send(200, b"{}")

    def do_POST(self):
        if self.path.rstrip("/") != "/mcp":
            self._send_json(404, {"error": "not found"})
            return
        length = self.headers.get("Content-Length")
        try:
            length = int(length) if length is not None else 0
        except ValueError:
            length = 0
        if length <= 0 or length > 8 * 1024 * 1024:
            self._send_json(400, {"error": "invalid body"})
            return
        raw = self.rfile.read(length)
        try:
            message = json.loads(raw.decode("utf-8"))
        except Exception:
            self._send_json(400, {
                "jsonrpc": "2.0",
                "id": None,
                "error": {"code": -32700, "message": "Parse error"},
            })
            return

        if isinstance(message, list):
            replies = []
            for item in message:
                status, reply = handle_message(item)
                if reply is not None:
                    replies.append(reply)
            if replies:
                self._send_json(200, replies)
            else:
                self._send(202)
            return

        status, reply = handle_message(message)
        if reply is None:
            self._send(202)
        else:
            self._send_json(status, reply)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=int(os.environ.get("WABI_TERMINAL_MCP_PORT", DEFAULT_PORT)))
    args = parser.parse_args()
    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    server.daemon_threads = True
    sys.stderr.write(f"[wabi-terminal-mcp] listening on http://127.0.0.1:{args.port}/mcp\n")
    sys.stderr.flush()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
