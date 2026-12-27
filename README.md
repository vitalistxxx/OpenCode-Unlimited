# OpenCode-Unlimited

A small Windows-only helper for OpenCode's daily free-message limit. It uses the Arman VPN client to move your network exit, then restarts the OpenCode background service so the next request leaves from a fresh exit block.

Only the parts that are actually needed are kept:

- `bin/opencode-unlimited.cmd` and `bin/opencode-unlimited.ps1`: CLI, Arman VPN control, OpenCode service refresh, watcher lifecycle
- `lib/log-watch.js`: reads the OpenCode log for free-limit lines
- `install.ps1`: adds `bin` to the user PATH and checks the required files
- `tests/`: PowerShell and Node tests

What this does **not** do: it does not clear chat history, rewrite sessions, rotate device identities, run a proxy pool, install an OpenCode plugin, or register slash commands. None of those changed the server-side limit.

## How the limit works

The free budget is counted on the server per network exit block (`/32` IPv4, `/64` IPv6) per UTC day. Clearing local data, changing the OpenCode service environment, or reconnecting the same VPN location does not refill a spent block. Only a different exit block does.

The reliable fix is therefore to switch the VPN exit (or get a new one by rebooting/reconnecting) and restart OpenCode.

## Requirements

- Windows 10 or 11
- Windows PowerShell 5.1 or newer (PowerShell 7 also works)
- Node.js 22+ on `PATH` (needed by the log watcher)
- OpenCode CLI/desktop installed so `opencode service restart` works
- Arman VPN client installed, signed in, used at least once in TUN mode; its local API listens on `http://127.0.0.1:10820`

## Install

```powershell
git clone https://github.com/vitalistxxx/OpenCode-Unlimited.git
cd OpenCode-Unlimited
powershell -ExecutionPolicy Bypass -File .\install.ps1
```

Open a new terminal afterwards so `opencode-unlimited` is on `PATH`.

## Commands

| Command | What it does |
| --- | --- |
| `opencode-unlimited vpn on` (or `vpn auto`) | Turn Arman TUN on, clear stale proxy env from the OpenCode service, restart the OpenCode service, start the background watcher, install the Startup launcher |
| `opencode-unlimited vpn next [-Ping] [-NoRefresh] [-Tries N]` | Switch to the next Arman location by ping order, then restart the OpenCode service (`-NoRefresh` skips the restart) |
| `opencode-unlimited vpn status` | Show Arman state, exit IP, ping order, next pick, last move, watcher and autostart |
| `opencode-unlimited vpn list [-Ping]` | List Arman locations, fastest first (`-Ping` re-measures) |
| `opencode-unlimited vpn ping` | Re-measure Arman pings and print the list |
| `opencode-unlimited watch [-follow] [-auto] [-all]` | Scan the OpenCode log for free-limit lines. `-follow` keeps tailing; `-auto` rotates Arman and restarts OpenCode on a new limit line; `-all` rescans the whole file |
| `opencode-unlimited off` | Stop the watcher, remove Startup autostart, clear stale service proxy env (Arman VPN is left as it is) |
| `opencode-unlimited install` | Add this folder's `bin` to user PATH and remove stale path entries |
| `opencode-unlimited uninstall` | Stop watcher, remove autostart, delete legacy plugin/state files and config entries, clear service proxy env |
| `opencode-unlimited version` (or `--version`) | Tool version and detected OpenCode version |
| `opencode-unlimited help` | List commands |

### What happens on reboot

`vpn on` writes `OpenCodeUnlimitedWatch.vbs` into the Windows Startup folder. After a device restart it runs `opencode-unlimited vpn on` silently, which turns Arman TUN on, restarts OpenCode on the new exit, starts the watcher, and keeps the autostart in place.

## What is verified

- `vpn on` and `vpn next` against the real Arman local API and OpenCode service (Arman location switch, TUN state, exit IP, service restart).
- `lib/log-watch.js` against the real OpenCode log format (`Free usage limit reached` lines) and its Node test suite.
- `watch -auto` and `vpn on` end-to-end against the mock Arman API and fake `opencode` CLI in the test suite, including stale-run filtering and the 20-rotations-per-30-minutes local gate.

Not yet observed live: the watcher detecting a real limit line and rotating Arman automatically in the background. Treat `watch -follow -auto` as best-effort; if a limit lands and nothing moves, run `opencode-unlimited vpn next` manually or reboot.

## Files and state

The tool keeps its state in `%USERPROFILE%\.config\opencode`:

- `unlimited-vpn.json`: last moved location, exit IP, rotation timestamps
- `unlimited-watch.json`: log scanner byte offsets and counters
- `unlimited-watch.pid`, `unlimited-watch.log`: background watcher bookkeeping
- `unlimited-timeline.jsonl`: local event log (rotates to `.prev` at 4 MB)

It does not touch OpenCode's sessions, messages, or its own `identity.json`.

## Tests

```powershell
node --test tests/js/log-watch.test.mjs
powershell -NoProfile -ExecutionPolicy Bypass -File tests\ps\Run-Tests.ps1
```
