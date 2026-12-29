# Peer identity probe

Evidence for the CLI transport decision recorded in
`Docs/probes/peerid-probe-macos-27.3.md`: a Unix domain socket server can
identify the code signature of the process on the other end, which is what
lets the read-only `gatefs` CLI talk to the app without XPC.

## What it establishes

- `getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, ...)` returns the peer's
  32-byte `audit_token_t` at accept time (`SOL_SOCKET` fails with
  `ENOPROTOOPT`).
- `SecCodeCopyGuestWithAttributes` with `kSecGuestAttributeAudit` yields the
  peer's signing information; its cdhash equals `codesign -dvvv`'s `CDHash`.
- `SecStaticCodeCreateWithPath` computes the same cdhash for a binary on
  disk, so the app can build its allow-list from the CLI it ships instead
  of hard-coding a hash.
- A re-signed copy of the client presents a different cdhash and is
  distinguishable.
- The lookup must happen while the connection is alive; once the peer has
  exited both lookups fail with `100003`.

## Reproduce

```sh
cd Scripts/probes/peerid-probe
swift build
.build/debug/PeerServer &         # accepts three connections, then exits
.build/debug/PeerClient           # prints its pid, waits for the server
cp .build/debug/PeerClient PeerClientOther
codesign --force -s - --identifier com.example.other PeerClientOther
./PeerClientOther
.build/debug/PeerClient --exit-immediately   # for the pid-reuse window check
wait
```

The server prints one JSON line per connection with the pid, the audit
token, the signing information looked up by pid and by audit token, and the
self-computed cdhash of the client binary.
