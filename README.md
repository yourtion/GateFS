# GateFS

GateFS lets the user choose which global agent Skills and configuration files are protected, shows what changed, and can keep or restore the original — with an optional auto-revert window.

## Policies

- **block** — changes to protected targets fail in the tool that writes them.
- **auto-revert** — the write succeeds, then GateFS restores the baseline after a deadline unless the user accepts the change.
- **manual** — the write succeeds and stays until the user accepts or restores it; there is no countdown.
- **monitor** — the write succeeds; GateFS only records what changed, with no restore action.

## Requirements

- macOS 26 or later
- Xcode 26 or later

## Build and test

```sh
swift build
swift test
```

## Status

This is PR1: contracts and pure state machine. It contains the shared contract types, the unit planner, the unit change tracker state machine, and a manual clock for tests. File watching, the protection engine, the service, and the CLI/UI are not implemented yet. See [Docs/PRD-v0.3.md](Docs/PRD-v0.3.md) for the design.
