# XPC discovery probe

Evidence for PRD section 4.1 ("verify service registration, discovery and peer
identity with a signed sample before relying on it"). The recorded run and its
conclusions are in [`Docs/probes/xpc-probe-macos-27.3.md`](../../../Docs/probes/xpc-probe-macos-27.3.md).

## What was tested

1. Whether a plain menu-bar app (no LaunchAgent, no mach service name) can hand
   its `NSXPCListener.anonymous()` endpoint to an independent CLI by archiving
   it to a file. **Result: not possible** — `NSXPCListenerEndpoint` may only be
   encoded by an `NSXPCCoder` (`NSCocoaErrorDomain 4866`).
2. `setCodeSigningRequirement` semantics under ad-hoc signing, using an
   embedded `XPCServices` bundle as the transport instead (the only XPC
   transport that worked from a plain app). **Result:** `identifier` is
   forgeable by any same-user process; `cdhash H"<40 hex>"` pins one binary;
   `anchor apple generic` rejects ad-hoc clients; the CLI must live inside the
   app bundle or the service lookup fails with 4099.
3. Which peer identity APIs are public. **Result:** no `auditToken`; use
   `processIdentifier` with `SecCodeCopyGuestWithAttributes(kSecGuestAttributePid)`.

## Files

- `Package.swift`, `Sources/ProbeProtocol`, `Sources/ProbeServer`,
  `Sources/ProbeClient` — the probe targets. `ProbeServer` reads the
  requirement to apply from `/tmp/gatefs-probe/xpc/probe-requirement`.
- `spoof-client.swift` — re-signed with the legitimate identifier to show
  `identifier` requirements do not authenticate.
- `archive-test.swift` — the minimal `NSKeyedArchiver` failure.
- `mach-listener-test.c` — a non-launchd `xpc_connection_create_mach_service`
  listener, which clients cannot reach.

## Reproduce

```sh
cd Scripts/probes/xpc-probe
swift build -c debug
# Build ProbeServer.app by hand from the report's section 5.1, embed
# ProbeService.xpc, copy the client variants into Contents/MacOS/, ad-hoc sign
# each, then run the rounds from the report's section 5.2 with
# PROBE_REQ written to /tmp/gatefs-probe/xpc/probe-requirement.
```

The bundle assembly was done ad hoc during the probe and is not scripted; the
report records the exact `codesign` commands and observed output per round.

## Consequence for GateFS

The first release keeps the Core inside the menu-bar app and exposes the
read-only `gatefs` CLI through a Unix domain socket under the state directory,
authenticating the peer by its PID's code signature against the cdhash of the
CLI embedded in the app bundle. A LaunchAgent with a named mach service (PRD
section 4.1) remains the path to a real XPC listener once a Developer ID
signature is available.
