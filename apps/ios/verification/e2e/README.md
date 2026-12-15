# iOS Self-Host E2E Driver

Real-Simulator end-to-end verification against a local HTTPS self-host backend.

Key guarantees:

- **Zero test theater**: Launches the real `Lody.app` **without** `--ui-verify`. Rust runs set `SIMCTL_CHILD_LODY_E2E_REQUIRE_RUST_LINKED=1` and `SIMCTL_CHILD_LODY_E2E_FORBID_WEBVIEW=1`. The app aborts on missing UniFFI linkage or WebView construction. The `rust_startup` step requires both gates, a zero construction count and workspace Ready in the app log. Verify the token response separately in the server access log because Rust can defer token minting.
- **Fast iteration**: Reuses a warm `Lody Selfhost E2E Verify` Simulator, caches trusted Root CA hashes across runs (no repeated reboots), uses APFS `cp -cR` snapshots for `<50ms` app container resets, enables Xcode 26/27 `COMPILATION_CACHE_ENABLE_CACHING=YES`, and batches AXe 1.8 interactions.
- **Diagnostics-first**: Emits structured `report.json`, per-step timings, screenshots, Simulator unified logs (`simulator.log`), and backend `/__state` snapshots under `.artifacts/e2e-selfhost/<run-id>/`.

## Usage

### 1. Explicit backend parameters

```sh
pnpm e2e:selfhost -- \
  --backend https://127.0.0.1:18443 \
  --ca /path/to/rootCA.pem \
  --email e2e@lody.local \
  --password 'secret' \
  --engine webview \
  --scenario login-smoke
```

### 2. Zero-copy integration with `mobile-selfhost-server.mts --ready-file`

```sh
pnpm e2e:selfhost -- \
  --ready-file /tmp/selfhost-ready.json \
  --engine rust \
  --scenario chat-roundtrip
```

### 3. Read an existing scripted ACP turn through Rust

Use a completed daemon session with a unique prompt and a matching `Echo: <prompt>` reply.
Confirm the title in Meta and read back both turns from the workspace's Roost
`{ws}:sh:{sid}` stream before launching. The Loro message count in `/__state`
does not establish Roost history.

```sh
pnpm e2e:selfhost -- \
  --ready-file /tmp/lody-s2-ready.json --reset-app \
  --engine rust --scenario rust-history --session-id "$SESSION_ID" --nonce "$PROMPT"
```

The driver taps the session row on Home, checks both AX identifiers against the
same turn, captures `06-history.png` and returns to Home. The Debug build also
queries `sessionLiveStatus` after opening. The driver checks the launch PID's log
for the open, decoded session, status and close. Check HTTP statuses in the
server access log separately. Keep raw logs, AX trees and credentials private.

### Useful flags

- `--no-rebuild`: Skip `prebuild` / `verify:build` and reuse the already-built `Lody.app` from DerivedData (or `--app <path>`).
- `--reset-app`: Restore the clean App data container via APFS `cp -cR` before launching.
- `--engine webview|rust`: Select `SIMCTL_CHILD_LODY_USE_RUST_RUNTIME=0|1`.
- `--scenario login-smoke|chat-roundtrip|rust-history`: Sign in to Home, send and verify a new turn across relaunch, or open an existing scripted turn.
- `--udid <udid>`: Run against a caller-owned Simulator instead of leasing a warm pool Simulator.
