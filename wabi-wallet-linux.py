#!/usr/bin/python3
"""Linux stand-in for Wabi's macOS wallet/auth native module.

Used by the patched Wabi desktop app:
  wabi-wallet-linux.py import-chrome
Prints JSON: {"logins":[{"label","url","username","password"}],"skipped":N}
"""
import ctypes
import hashlib
import json
import os
import shutil
import sqlite3
import sys
import tempfile

try:
    from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
except Exception:
    Cipher = None


def keyring_password(app_names):
    """Read an app's Chrome Safe Storage password from the login keyring."""
    try:
        lib = ctypes.CDLL("libsecret-1.so.0")
    except Exception:
        return None
    lib.secret_schema_new.restype = ctypes.c_void_p
    lib.secret_schema_new.argtypes = [ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_void_p]
    lib.secret_password_lookup_sync.restype = ctypes.c_void_p
    lib.secret_password_lookup_sync.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p,
                                               ctypes.c_char_p, ctypes.c_char_p, ctypes.c_void_p]
    lib.secret_password_free.argtypes = [ctypes.c_void_p]
    schema = lib.secret_schema_new(b"chrome_libsecret_os_crypt_password_v2", 0, b"application", 0, None)
    if not schema:
        return None
    for name in app_names:
        p = lib.secret_password_lookup_sync(schema, None, None, b"application", name.encode(), None)
        if p:
            value = ctypes.string_at(p)
            lib.secret_password_free(p)
            if value:
                return value
    return None


def make_keys(app_names):
    keys = []
    pw = keyring_password(app_names)
    candidates = []
    if pw:
        candidates.append(pw)
    candidates.append(b"peanuts")
    for password in candidates:
        keys.append(hashlib.pbkdf2_hmac("sha1", password, b"saltysalt", 1, 16))
    return keys


def decrypt(enc, keys, origin):
    if Cipher is None or len(enc) < 3 or enc[:3] not in (b"v10", b"v11"):
        return None
    data = enc[3:]
    if not data or len(data) % 16:
        return None
    host_hash = hashlib.sha256(origin.encode("utf-8", "replace")).digest()
    for key in keys:
        try:
            dec = Cipher(algorithms.AES(key), modes.CBC(b" " * 16)).decryptor()
            out = dec.update(data) + dec.finalize()
        except Exception:
            continue
        pad = out[-1] if out else 0
        if pad < 1 or pad > 16 or out[-pad:] != bytes([pad]) * pad:
            continue
        out = out[:-pad]
        if len(out) > 32 and out[:32] == host_hash:
            out = out[32:]
        try:
            text = out.decode("utf-8")
        except Exception:
            continue
        return text
    return None


def read_profile_db(db_path):
    tmp = tempfile.mkdtemp(prefix="wabi-wallet-")
    try:
        copy_path = os.path.join(tmp, "Login Data")
        shutil.copy2(db_path, copy_path)
        for suffix in ("-wal", "-shm"):
            side = db_path + suffix
            if os.path.exists(side):
                shutil.copy2(side, copy_path + suffix)
        con = sqlite3.connect(copy_path)
        try:
            rows = con.execute(
                "select origin_url, username_value, password_value from logins "
                "where length(password_value) > 0"
            ).fetchall()
        except sqlite3.Error:
            rows = []
        finally:
            con.close()
        return rows
    except Exception:
        return []
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def import_chrome():
    home = os.path.expanduser("~")
    browsers = [
        (os.path.join(home, ".config", "chromium"), ("chromium", "chrome")),
        (os.path.join(home, ".config", "google-chrome"), ("chrome", "chromium")),
        (os.path.join(home, ".config", "BraveSoftware", "Brave-Browser"), ("brave", "chrome", "chromium")),
        (os.path.join(home, ".config", "microsoft-edge"), ("microsoft-edge", "chrome", "chromium")),
    ]
    logins = []
    seen = set()
    skipped = 0
    for base, key_names in browsers:
        if not os.path.isdir(base):
            continue
        keys = make_keys(key_names)
        for profile in sorted(os.listdir(base)):
            db_path = os.path.join(base, profile, "Login Data")
            if not os.path.isfile(db_path):
                continue
            for origin, username, enc in read_profile_db(db_path):
                origin = (origin or "").strip()
                username = username or ""
                if not origin:
                    skipped += 1
                    continue
                password = decrypt(bytes(enc), keys, origin)
                if password is None:
                    skipped += 1
                    continue
                key = (origin, username, password)
                if key in seen:
                    continue
                seen.add(key)
                logins.append({
                    "label": origin[:2048],
                    "url": origin[:16384],
                    "username": username[:16384],
                    "password": password[:16384],
                })
                if len(logins) >= 10000:
                    break
            if len(logins) >= 10000:
                break
        if len(logins) >= 10000:
            break
    return {"logins": logins, "skipped": skipped}


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    if mode == "import-chrome":
        print(json.dumps(import_chrome()))
        return 0
    if mode == "unlock":
        print(json.dumps({"kind": "unlocked"}))
        return 0
    print(json.dumps({"kind": "failed", "reason": "unavailable"}))
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
