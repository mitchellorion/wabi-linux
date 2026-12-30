<p align="center">
  <img src="assets/logo.png" alt="Wabi logo" width="160">
</p>

# Wabi on Linux

Run the [Wabi](https://wabi.ai) desktop app on Linux. The app icon is in
[`assets/wabi.png`](assets/wabi.png) (the macOS `.icns` form is
[`assets/wabi.icns`](assets/wabi.icns)).

> If this seems like too much work you can download [Freebuff](https://freebuff.com/?ref=ref-4cb1fdf8-7c7d-4227-8b35-01abd591e7d5&via=rewards_link) using my referral link and ask him to install it for you, FOR FREE.

Wabi's desktop client (`ai.wabi.desktop`) is published only for macOS and Windows.
It is an Electron app, and the packaged app code already has Linux branches.
The native modules are optional: on non-macOS the main process logs
`Native integrations are off` and keeps going.

So the macOS build can run on Linux with the Linux Electron runtime of the same
version, and the `ai.wabi.app://` link scheme can be registered with a desktop entry.

Tested with Wabi 0.1.52, Electron 45.8.2, Linux Mint 22.3 (Ubuntu 24.04 base),
x86_64, X11 / XFCE. It has not been tested on Wayland or other distros.

## Why it works

- `Wabi.app/Contents/Resources/app.asar` holds the whole app: main process,
  preload, renderer.
- `Wabi.app/Contents/Resources/native/` holds `wabi_native.node` and
  `wabi_notifications.node`. These are macOS-only and are loaded only when
  `process.platform === "darwin"`. Everywhere else the app treats them as
  unavailable.
- On Linux and Windows the app handles `ai.wabi.app://` links from the command
  line (`second-instance`), so a URL passed by `xdg-open` reaches the running
  window. This is what the "Open Wabi" button after Google sign-in needs.
- The app calls `app.setAsDefaultProtocolClient("ai.wabi.app")` itself, but on
  Linux that does not help unless a `.desktop` file with the scheme handler
  exists. Registering one by hand fixes the sign-in callback.

## Install

### Automated

```
git clone https://github.com/mitchellorion/wabi-linux
cd wabi-linux
sh install.sh
```

`install.sh` checks the tools, downloads the Wabi DMG, reads the Electron
version from it, downloads the matching Linux Electron, installs everything
under `~/.local/opt/wabi` and registers the `ai.wabi.app://` handler. It needs
no root. Quit Wabi before you run it. To use an already downloaded DMG, set
`WABI_DMG=/path/to/Wabi-mac-arm64.dmg`. To skip version detection, set
`ELECTRON_VERSION=45.8.2`.

### Manual

1. Download the macOS build (either arch works; only `app.asar` is used):

   ```
   https://desktop-updates.wabi.ai/download/Wabi-mac-arm64.dmg
   ```

   You can also get the version from `https://desktop-updates.wabi.ai/latest-mac.yml`.

2. Extract `app.asar` from the DMG (needs `7z`, package `p7zip-full`):

   ```
   7z e Wabi-mac-arm64.dmg "Wabi/Wabi.app/Contents/Resources/app.asar" -o. -y
   ```

3. Find the Electron version the app was built with. Read
   `Wabi.app/Contents/Frameworks/Electron Framework.framework/Versions/A/Resources/Info.plist`
   (`CFBundleVersion`) or `7z x` the DMG, or run it once and read the
   `[main] Started { electron: '...' }` line. For 0.1.52 it is `45.8.2`.

4. Download the matching Linux x64 Electron and unpack it to
   `~/.local/opt/wabi`:

   ```
   curl -L -o electron.zip https://github.com/electron/electron/releases/download/v45.8.2/electron-v45.8.2-linux-x64.zip
   mkdir -p ~/.local/opt/wabi
   unzip -q electron.zip -d ~/.local/opt/wabi
   ```

5. Put the app in place:

   ```
   cp app.asar ~/.local/opt/wabi/resources/app.asar
   ```

6. Install the launcher (`wabi` in this repo) to `~/.local/bin/wabi` and make it
   executable:

   ```
   install -m755 wabi ~/.local/bin/wabi
   ```

   `--no-sandbox` is needed because the unpacked `chrome-sandbox` is not setuid
   root. If you prefer, keep the sandbox by running
   `sudo chown root:root ~/.local/opt/wabi/chrome-sandbox && sudo chmod 4755 ~/.local/opt/wabi/chrome-sandbox`
   and drop the flag.

7. Install the desktop entry (`wabi.desktop` in this repo) to
   `~/.local/share/applications/wabi.desktop`. It must declare:

   ```
   Exec=wabi %u
   MimeType=x-scheme-handler/ai.wabi.app;
   ```

   Adjust `Exec` if `wabi` is not in `PATH` (use the full path). Put the icon
   from this repo at `~/.local/share/icons/wabi.png`
   (`cp assets/wabi.png ~/.local/share/icons/wabi.png`) and set `Icon=wabi.png`,
   or use `assets/wabi.icns` at `~/.local/share/icons/wabi.icns`.

8. Register the scheme handler and refresh the desktop database:

   ```
   update-desktop-database ~/.local/share/applications
   xdg-mime default wabi.desktop x-scheme-handler/ai.wabi.app
   ```

   Check it with:

   ```
   xdg-mime query default x-scheme-handler/ai.wabi.app
   ```

9. Start Wabi with `wabi` (or from the app menu) and sign in. After Google
   sign-in in the browser, click "Open Wabi". The browser hands
   `ai.wabi.app://google-connected?...` to `xdg-open`, which starts or signals
   the app. Allow the prompt in Firefox if it asks what to open the link with.

   Test with a fake callback to see that the link arrives:

   ```
   xdg-open 'ai.wabi.app://google-connected?code=test&state=test'
   ```

   The log (`~/.local/opt/wabi/wabi.log` if started from a terminal) shows
   `Dropped a link Wabi does not open` only for unknown hosts; a valid host is
   passed to the renderer.

## Wallet on Linux (optional)

The app turns the wallet capability off on Linux because it expects native
passkeys (macOS or Windows Hello). `patch-wallet.sh` changes `app.asar` so the
capability is granted and adds a small JavaScript stand-in for the wallet
bridge. It also installs `wabi-wallet-linux.py`, a helper that reads saved
logins from Chromium (also Chrome, Brave, Edge) and decrypts them with the
login keyring.

```
sh patch-wallet.sh
```

Quit Wabi first. The script needs `node`/`npx` (it uses `asar` to unpack and
pack `app.asar`), `python3`, and the helper needs the `cryptography` Python
package and `libsecret` (both normally present with GNOME Keyring). It keeps
a copy of the original app file at `~/.local/opt/wabi/resources/app.asar.orig`.
Copy that file back over `app.asar` to undo the patch. A fresh `install.sh`
run also removes the patch.

What works and what does not:

- The wallet opens and `unlock` returns unlocked at once. There is no
  fingerprint or system prompt.
- "Import from Chrome" imports saved logins from Chromium-based browsers on
  this machine, including usernames and passwords.
- Passkeys are not supported: register and sign-in with a passkey return
  `unavailable`.
- Revealed passwords go to the normal clipboard and are cleared after 60
  seconds.
- Wabi updates can replace `app.asar`; run `patch-wallet.sh` again after an
  update.

## Terminal and MCP servers on Linux (optional)

On a Mac, Wabi can use MCP servers that run on the computer itself. The app
turns that off on Linux with two checks: one in the main process hides local
MCP servers, and one in the page hides the device ID that tells Wabi about
them. `patch-mcp.sh` removes both checks, adds a local wallet bridge for
saving API keys, then installs a small terminal MCP server and a user service
for it.

```
sh patch-mcp.sh
```

Quit Wabi first. This needs `npx` (Node.js) and `python3`, as with the wallet
patch, and uses `systemd --user` for the service. It keeps the wallet patch
and the original `app.asar.orig` backup. The service starts at login and runs
`wabi-terminal-mcp.py` on `127.0.0.1:8765`.

After you start Wabi again, add the server once:

```
Settings -> Connectors -> Add MCP server -> http://127.0.0.1:8765/mcp
```

It shows as "Local" with the tools `run_command` and `save_api_key`, and
connects on each start.

`run_command` runs `bash -c` as your desktop user, in your home folder by
default. It takes `command`, `cwd`, and `timeout_seconds` (default 60, max
300), caps the output, and returns the exit code, stdout, and stderr. The
server listens on loopback only and has no password, so any program running
as your user can call it. Wabi marks the tool as destructive and shows a
"Run command" button to approve each call; that prompt is the only guard.
Treat it like giving Wabi a terminal on this computer. On start, Wabi connects
to the server and reports its tools to your Wabi account, so the chat can use
them.

`save_api_key` saves an API key from Wabi into the Wallet without putting the
key in the chat or a shell command. The tool description tells Wabi to call
it automatically in the same turn as soon as it creates, reveals, or reads an
API key, so you do not need a separate `save the key` chat message. It takes
`label`, `api_key`, and optional `site`. The `api_key` property is marked `writeOnly` in the tool schema, so
Wabi shows it as `[write-only]` in the tool call and asks you to approve with
"Save it to Wallet". The key goes from Wabi to the local Wabi app over a
loopback bridge (`127.0.0.1:8766`) and then to the Wallet API; the tool
returns only success or failure, never the key. If a Wallet item with the
same label and API key category already exists, it is updated instead of
creating a duplicate. The bridge uses a random token that Wabi writes to
`~/.local/opt/wabi/resources/vault-bridge.token` (mode 600) at startup, and it
can only add or update API keys, not read them.

To undo: quit Wabi, copy `~/.local/opt/wabi/resources/app.asar.orig` back to
`app.asar`, run `systemctl --user disable --now wabi-terminal-mcp`, and remove
the "Local" server in Wabi. The same limits apply as the wallet patch: a
fresh `install.sh` run removes the patch, and you must run it again after an
app update.

## Notes and limits

- The DMG architecture does not matter; only `app.asar` is used. The Electron
  build must match the app's Electron version, and the Linux Electron must match
  your machine's architecture.
- macOS-only features are off: native window effects, the notifications native
  module, Touch ID / Windows Hello, and other system integrations. The app
  reports this itself.
- Auto-update is not useful: the update feed serves macOS and Windows
  installers. Keep the version pinned or update `app.asar` by hand.
- The app has no Linux build and no Linux installer URL. This setup is not
  supported by Wabi.
- Disk use: about 350 MB (Electron + `app.asar`).
- `safeStorage` on Linux uses the OS keyring when available. If no keyring is
  running, the app reports secure storage as unavailable.
