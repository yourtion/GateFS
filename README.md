# GateFS

**A macOS menu bar guard for your AI agents' global Skills and config files.**

AI coding tools increasingly install Skills, edit settings and register hooks on their own. GateFS lets you pick which of those files and directories are protected, shows you exactly what changed, and lets you keep the change or restore the original — optionally rolling it back automatically after a deadline.

[![CI](https://github.com/yourtion/GateFS/actions/workflows/ci.yml/badge.svg)](https://github.com/yourtion/GateFS/actions/workflows/ci.yml)

## Why

GateFS is built around three everyday situations:

1. **An unfamiliar Skill appears** in your global skills directory after installing a tool. You want to see everything it brought in, and remove it in one step rather than file by file.
2. **An agent edits your config.** You want a precise diff, then a choice: keep the edit or restore the original.
3. **Some configs launch commands** (hooks, MCP servers). You don't want them to take effect before you decide — a failed save in the tool is preferable.

GateFS only protects paths you add explicitly. It targets unexpected writes from well-behaved tools (bulk installs, scripted overwrites, atomic saves). It is **not** a defense against a same-user process that deliberately tears down protection, an administrator, or an attacker who already controls the system.

## Policies

Each protected path gets one of four policies:

| Policy | The writing tool sees | What GateFS does | Your options |
|---|---|---|---|
| **block** | The write fails | Locks the target with `UF_IMMUTABLE` | Unlock in the UI, then re-enable |
| **auto-revert** | The write succeeds | Keeps the baseline and restores it at the deadline (default 30 s) | Keep, restore now, or let it expire |
| **manual** | The write succeeds | Keeps the baseline, no countdown | Keep or restore |
| **monitor** | The write succeeds | Records what changed | View history only |

> **Restoring is not the same as blocking.** Even a quick restore cannot undo a config that was already loaded, a process that was already started or a command that already ran. For Skills, hooks and MCP launch entries that must never take effect, even once, use **block**.

Typical choices:

| Path | Suggested policy |
|---|---|
| `~/.agents/skills/`, `~/.claude/skills/` | auto-revert (30 s) or manual — each top-level subdirectory is one Skill |
| `~/.claude/settings.json` | block if it contains risky hooks (other preference saves will fail too) |
| `$CODEX_HOME/config.toml` | manual; block if it has risky launch entries |
| `$CODEX_HOME/hooks.json` and the scripts it references | block — add each separately |
| Anything you just want to watch | monitor |

Avoid protecting a tool's entire home directory; it usually mixes in tokens, caches and session databases.

## Requirements

- macOS 26 or later (Apple silicon; macOS 26.0 itself and Intel Macs are not yet verified — see [Testing.md §4](Docs/Testing.md))
- Xcode 26 or later (Swift tools 6.2+, Swift 6 language mode) to build from source

## Quick start

```sh
git clone https://github.com/yourtion/GateFS.git
cd GateFS
./Scripts/package_app.sh
open GateFS.app
```

`package_app.sh` does a release build, assembles `GateFS.app`, embeds the read-only `gatefs` CLI, signs it, and runs a smoke test (snapshot rendering, a headless service and a query through the embedded CLI).

Signing is chosen automatically:

- **Developer ID Application certificate in the keychain** — hardened-runtime signature with timestamp and entitlements. Force a specific identity with `SIGN_ID="Developer ID Application: …" ./Scripts/package_app.sh`. Notarize before sharing.
- **No certificate** — ad-hoc signature. Runs on this Mac only; other Macs will report the app as damaged.

## Using the app

GateFS lives in the menu bar:

- **Protected** — your rules, their policies, countdowns and health; add rules with a wizard that shows the resolved absolute path before you confirm.
- **Changes** — pending changes grouped by Skill or file, with diffs and **Keep** / **Restore** actions.
- **Settings** — open at login, the state directory, the version, and releasing the locks GateFS applied.

Closing the window keeps protection running. Quitting pauses watching and auto-revert (GateFS asks first if changes are pending or block rules are active); `UF_IMMUTABLE` locks applied by **block** stay in place.

## Read-only CLI

The app embeds a query-only CLI at `GateFS.app/Contents/MacOS/gatefs`. It talks to the running app over a Unix socket; keep, restore, unlock and rule changes are UI-only by design.

```sh
gatefs=GateFS.app/Contents/MacOS/gatefs

$gatefs --version
$gatefs --state-dir <dir> status --json
$gatefs --state-dir <dir> changes --json
$gatefs --state-dir <dir> diff <changeID> --json
$gatefs --state-dir <dir> text-diff <changeID> --json
```

- Without `--json`, output is one plain-text line per record. With `--json`, stdout is pure JSON and diagnostics go to stderr.
- Write commands (`accept`, `revert`, `add`, `remove`, `unlock`) do not exist and exit 2.
- The app (or `GateFSApp --headless`) must be running; otherwise the CLI exits 3.

| Exit code | Meaning |
|---|---|
| 0 | Success (including an empty result) |
| 2 | Invalid arguments or unknown command |
| 3 | Service unavailable (app not running) |
| 4 | Unauthorized (peer identity or CLI signature not trusted) |
| 5 | Revision conflict |
| 6 | IO or storage failure |
| 7 | Wait timeout |

## Uninstall

```sh
bash Scripts/uninstall.sh [--remove-app]
```

The script stops GateFS, releases only the `UF_IMMUTABLE` locks GateFS itself applied (identity-checked — flags you set yourself are untouched), unregisters the login item, and removes the state directory **only after every lock is released**. If any lock remains, it exits 6 and deletes nothing, so you can repair item by item. It never runs `chflags -R nouchg`.

Override the defaults with `GATEFS_APP` (default `./GateFS.app`) and `GATEFS_STATE_DIR` (default `~/Library/Application Support/GateFS`).

## Development

### Build and test

```sh
swift build
swift test                    # unit and integration tests (Swift Testing)
bash Scripts/e2e/run-all.sh   # 16 end-to-end scenarios with real FSEvents and a manual clock
```

The end-to-end scripts run in temporary directories through the `gatefs-lab` CLI and never touch a production state directory. CI runs the full suite on macOS 26 and macOS 27. Coverage by layer, the T01–T16 / U1–U4 scenario mapping and the OS matrix are in [Docs/Testing.md](Docs/Testing.md).

### Project layout

| Module | Responsibility |
|---|---|
| `GateFSContracts` | Shared types: rules, policies, manifests, errors, JSON codec |
| `GateFSCore` | Pure logic: unit planning, change tracking, restore planning, text diff |
| `GateFSLocal` | File system access: FSEvents, scanning, stable reads, locking, preflight |
| `GateFSStore` | SQLite records and the immutable content store |
| `GateFSEngine` | The protection actor that ties everything together, plus restore execution |
| `GateFSIPC` | Unix socket framing and peer identity checks |
| `GateFSApp` | SwiftUI menu bar app, notifications, the service and headless mode |
| `gatefs` | Read-only CLI shipped inside the app |
| `gatefs-lab` | Development-only CLI for tests and CI; never shipped |

The app is the single writer: one process owns the engine, the database and the watchers.

### Lab CLI

`gatefs-lab` drives an isolated temporary root and state directory with a controllable clock. `package_app.sh` fails if any `*lab*` file ends up in `GateFS.app`.

```sh
swift build
session="$(.build/debug/gatefs-lab start --clock manual)"
lab() { .build/debug/gatefs-lab --session "$session" "$@"; }

root="$(lab root)"
mkdir -p "$root/skills"
lab add skills --kind skills --mode auto-revert --delay 30
lab wait --state ready --timeout 10

mkdir -p "$root/skills/demo"
printf 'draft\n' > "$root/skills/demo/SKILL.md"
lab wait --unit demo --state pending --added 1 --timeout 10

lab advance 29
lab advance 1
lab wait --unit demo --state reverted --timeout 10
lab stop
```

`start` prints a session token; every other subcommand except `list` and `--help` requires `--session <token>`. Subcommands include `add`, `wait`, `changes`, `diff`, `accept`, `revert`, `advance`, `restart`, `status`, `events`, `history`, `locks`, `unlock`, `reconcile`, `wake`, `repair`, `recheck` and `fault` (`fail-next-revert <msg>`, `crash-after-step <N>`, `clear`, `show`). See [PRD §7.2](Docs/PRD-v0.3.md) for the design.

## Known limitations

- **block** relies on `UF_IMMUTABLE` (`uchg`). Write handles opened before the lock, existing writable mappings, moving the parent directory, or the file owner clearing the flag all bypass it. It stops accidental writes, not a same-user process determined to get around it.
- Paths containing a symlinked component are rejected (use `/private/tmp`, not `/tmp`); the app resolves the real path before registering a rule.
- Deleting an empty Skill directory is not detected, because manifests have no entries for empty directories.
- The app trusts the cdhash of the `gatefs` binary inside its own bundle. Under ad-hoc signing, a same-user process able to write to `GateFS.app/Contents/MacOS/` could replace it. Since the service only exposes read-only queries, this is defense in depth rather than a security boundary.
- UI snapshot tests use `ImageRenderer` with stand-ins for AppKit controls; they verify view logic and rough layout, not pixel-accurate rendering.

The full list is in [Testing.md §5](Docs/Testing.md).

## Documentation

- [Docs/PRD-v0.3.md](Docs/PRD-v0.3.md) — product requirements, architecture and delivery plan (Chinese)
- [Docs/Testing.md](Docs/Testing.md) — test layers, scenario coverage, OS matrix and known limitations (Chinese)
- Probe reports from macOS 27.3.1:
  - [lock-probe](Docs/probes/lock-probe-macos-27.3.md) — boundaries of `UF_IMMUTABLE` protection
  - [xpc-probe](Docs/probes/xpc-probe-macos-27.3.md) — XPC feasibility with anonymous endpoints
  - [peerid-probe](Docs/probes/peerid-probe-macos-27.3.md) — peer identity and signature verification
