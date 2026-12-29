# GateFS

GateFS lets the user choose which global agent Skills and configuration files are protected, shows what changed, and can keep or restore the original — with an optional auto-revert window.

## Policies

- **block** — changes to protected targets fail in the tool that writes them.
- **auto-revert** — the write succeeds, then GateFS restores the baseline after a deadline unless the user accepts the change.
- **manual** — the write succeeds and stays until the user accepts or restores it; there is no countdown.
- **monitor** — the write succeeds; GateFS only records what changed, with no restore action.

## Requirements

- macOS 26 or later
- Xcode 26 or later (Swift tools 6.2+, Swift 6 language mode)

macOS 26.0 (the minimum deployment target) and Intel Macs are not verified — see [Docs/Testing.md](Docs/Testing.md) section 4.

## Build and test

```sh
swift build
swift test                    # 241 tests, Swift Testing
bash Scripts/e2e/run-all.sh   # 16 end-to-end scripts: real FSEvents + manual clock
```

The end-to-end scripts drive the engine through the `gatefs-lab` development CLI in temporary directories and never touch a production state directory. Layer-by-layer coverage, the T01–T16 and U1–U4 mapping, and the OS version matrix are in [Docs/Testing.md](Docs/Testing.md).

## Package and run

```sh
./Scripts/package_app.sh
open GateFS.app
```

`package_app.sh` does a release build, assembles `GateFS.app`, embeds the read-only `gatefs` CLI at `GateFS.app/Contents/MacOS/gatefs`, signs the CLI before the app (the app trusts the CLI's cdhash), and runs a smoke test: snapshot rendering, a headless service, and a query through the embedded CLI.

Signing tiers, chosen automatically:

- **Developer ID Application certificate** in the keychain — hardened-runtime signature with timestamp and entitlements. Use `SIGN_ID="Developer ID Application: …" ./Scripts/package_app.sh` to force a specific identity. Gatekeeper still requires notarization before sharing.
- **No certificate** — ad-hoc signature. Runs on this Mac only; other Macs will report that the app is damaged.

The menu bar app has a **Protected** tab (rules, policies, add-rule wizard), a **Changes** tab (pending changes, diffs, keep / restore), and a **Settings** window. The embedded CLI is at `GateFS.app/Contents/MacOS/gatefs`.

## Read-only CLI

The embedded CLI talks to the running app over a Unix socket. It is read-only: keep, restore, unlock and rule changes require the UI.

```sh
GateFS.app/Contents/MacOS/gatefs --version
GateFS.app/Contents/MacOS/gatefs --state-dir <dir> status --json
GateFS.app/Contents/MacOS/gatefs --state-dir <dir> changes --json
GateFS.app/Contents/MacOS/gatefs --state-dir <dir> diff <changeID> --json
GateFS.app/Contents/MacOS/gatefs --state-dir <dir> text-diff <changeID> --json
```

`--help` prints usage. Each query command accepts `--json`; without it, output is one plain-text line per record or file. With `--json`, stdout contains only JSON and diagnostics go to stderr. There are no write commands — `accept`, `revert`, `add`, `remove` and `unlock` exit 2 with `unknown command`. The CLI works only while the app (or `GateFSApp --headless`) is running; otherwise it exits 3.

| Exit code | Meaning |
|---|---|
| 0 | Success (an empty result is still 0) |
| 2 | Invalid arguments or unknown command |
| 3 | Service unavailable (app not running) |
| 4 | Unauthorized (peer identity / CLI signature not trusted) |
| 5 | Revision conflict |
| 6 | IO or storage failure |
| 7 | Wait timeout |

## Lab CLI (development only)

`gatefs-lab` drives an isolated temporary root and state directory; it is never shipped in the release bundle (`package_app.sh` fails if any `*lab*` file ends up in `GateFS.app`).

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

`start` prints the session token; every subcommand except `start`, `list` and `--help` requires `--session <token>`. Available subcommands include `add`, `wait`, `changes`, `diff`, `accept`, `revert`, `advance`, `restart`, `status`, `events`, `history`, `locks`, `unlock`, `reconcile`, `wake`, `repair`, `recheck`, and `fault` (`fault fail-next-revert <msg>`, `fault crash-after-step <N>`, `fault clear`, `fault show`). See section 7.2 of [Docs/PRD-v0.3.md](Docs/PRD-v0.3.md) for the design.

## Uninstall

```sh
bash Scripts/uninstall.sh [--remove-app]
```

Stops a running GateFS, releases only the `UF_IMMUTABLE` locks GateFS itself applied (identity-checked; flags you set yourself are left alone), unregisters the login item, and removes the state directory only after every lock was released. With residual locks it exits 6 and deletes nothing, leaving the lock records in the database for item-by-item repair. `GATEFS_APP` and `GATEFS_STATE_DIR` override the defaults (`./GateFS.app` and `~/Library/Application Support/GateFS`). It never runs `chflags -R nouchg`.

## Documentation

- [Docs/PRD-v0.3.md](Docs/PRD-v0.3.md) — product requirements, architecture and delivery plan.
- [Docs/Testing.md](Docs/Testing.md) — test layers, T01–T16 and U1–U4 coverage, OS version matrix, known limitations (in Chinese).
- `Docs/probes/` — three machine probe reports on macOS 27.3.1:
  - [lock-probe-macos-27.3.md](Docs/probes/lock-probe-macos-27.3.md) — `UF_IMMUTABLE` protection boundaries.
  - [xpc-probe-macos-27.3.md](Docs/probes/xpc-probe-macos-27.3.md) — XPC feasibility with anonymous endpoints.
  - [peerid-probe-macos-27.3.md](Docs/probes/peerid-probe-macos-27.3.md) — peer identity and signature verification.

## Known limitations

- UI snapshots are rendered with `ImageRenderer` using stand-ins for AppKit controls: they check that view logic does not crash and the rough layout, not pixel-accurate control rendering.
- Preflight rejects any symlinked path component (use `/private/tmp`, not `/tmp`); the app resolves realpath before registering a rule.
- Deleting an empty Skill directory cannot be detected, because manifests contain no empty-directory entries.
- **block** is built on `UF_IMMUTABLE` (`uchg`): write handles opened before the lock, pre-existing writable mappings, moving the parent directory and clearing the flag as the file owner all bypass it. It guards against accidental writes, not against a same-user process that intends to bypass it.
- The app trusts the cdhash of the `gatefs` binary currently inside its bundle; under ad-hoc signing, a same-user process that can write to `GateFS.app/Contents/MacOS/` could replace it. The service exposes only read-only queries, so this is defense in depth, not a security boundary.

See section 5 of [Docs/Testing.md](Docs/Testing.md) for the full list.
