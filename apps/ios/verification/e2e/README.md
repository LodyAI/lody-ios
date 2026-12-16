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
  --scenario chat-roundtrip --reset-app
```

With `--reset-app`, the Rust round trip requires an email sign-in. Home must
announce one online device. New chats use `sample-repo`. Pass `--session-id` to
send into a specific existing session. Each run generates a fresh `[MARK:…]`
prompt. The user bubble and exact scripted Echo must belong to one turn, and
`/__state` must return both texts in the same session. After a successful
`simctl terminate`, the driver reopens that session by ID and checks the same
turn under a new PID. Both processes must independently pass the Rust gates.

For a second run, POST to `/__reset` on the same local server, record its
`resetMs`, then repeat the command with `--no-rebuild`. Compare the two
`report.json` files, the daemon's scripted ACP prompt markers and the HTTP
statuses in the server access log. Keep the ready file and raw artifacts private.

### 3. Scripted ACP controls and recovery

```sh
pnpm e2e:selfhost -- --ready-file "$READY" --engine rust --scenario plaintext
pnpm e2e:selfhost -- --ready-file "$READY" --engine rust --scenario permission-recovery
```

`plaintext` implies `--reset-app`. It signs in by email, checks a fresh Echo
against the server, reopens the turn in a new process, sends HOLD, taps Stop,
checks the exact ACP cancellation marker and sends a new turn.
`permission-recovery` checks Allow once in the UI, the Rust reply and the ACP
event. It then deliberately exits **only the scripted test agent** with CRASH,
requires a new failure card, and checks a fresh Echo in the same session.
Run only against a disposable local test account, daemon and Simulator.

### 4. Three listeners and encrypted workspaces

Use a Rust-linked Debug app. On the same Mac, set the paths below in both
shells. Start the server in the Lody checkout with its local certificates and
Rust binaries installed. Use a private empty directory for each server.
The observer is a Node preload scoped to that server command.

```sh
export IOS=/absolute/path/to/lody-ios
export LODY_E2E_AUDIT="$(mktemp -d)"
export READY="$LODY_E2E_AUDIT/ready.json"
NODE_OPTIONS="--import=$IOS/apps/ios/verification/e2e/observe-selfhost.mjs" \
  pnpm dev:mobile-selfhost -- --ready-file "$READY" --split-origins --no-seed-e2ee
```

In the iOS checkout use the same READY and LODY_E2E_AUDIT paths. Keep the
server running. Use a single Simulator lease for the sequence, or pass the
same caller-owned `--udid` each time. The CLI passed via `--pair-cli` must
target an isolated test daemon configured for these origins, account, CA and
test data directory. A wrapper may set this environment and exec the real
Rust CLI. The driver passes the offer on stdin and never runs the installer
from the clipboard. Have the paired daemon serve the sample-repo project with
the scripted ACP registered in the encrypted workspace. If its events or
checkout differ from the server defaults, pass `--acp-log` and `--project-dir`.

```sh
selfhost() {
  pnpm e2e:selfhost -- --engine rust --ready-file "$READY" --split-origins "$@"
}
selfhost --scenario plaintext
selfhost --scenario e2ee-create --pair-cli "$TEST_CLI"
selfhost --scenario e2ee-chat
selfhost --scenario e2ee-today
selfhost --scenario e2ee-files --session-id "$ENCRYPTED_SESSION_ID"
```

- `--split-origins` checks three distinct HTTPS ports and successful requests on each during the run. Site must have zero E2EE or Convex calls and zero 403/410 responses. Each Rust process must report linked=1, forbidWebView=1, webViews=0 and workspace Ready.
- `e2ee-create` requires an unseeded backend. It creates the workspace through the UI, exports a disposable recovery file, checks encrypted activation, waits for the CLI claim, taps Approve and waits for the daemon. Use a local Files destination on the test Simulator.
- `e2ee-chat` uses the active encrypted workspace and checks the scripted Echo, encrypted session append, and a cold replay. Use the resulting session ID in the report for `e2ee-files`. The server's plaintext session list cannot prove this turn.
- `e2ee-today` appends a unique note, requires a write to the encrypted date stream and reads the exact note after a cold restart. A WriterNotBound log fails the run.
- `e2ee-files` sends a 39-byte file, checks the 55-byte ciphertext digest in both directions and reads the original text in the preview. It creates and removes one random file in the test checkout and requires its Project Files row plus encrypted RPC request and response traffic. An e2ee_attachment_unavailable or upstream_unavailable log fails the run.

The three data scenarios scan Riverrun and mailbox SQLite files (including
WAL and SHM when present), captured encrypted HTTP bodies and the access log
for their random canaries. They also check the server's violation list. The
observer sees local HTTPS requests on the direct listeners. It cannot inspect
WebSocket frames. Use HTTP Streams for these checks. Missing stream writes,
files or logs fail the test. Keep the ready file, captures, recovery export
and app artifacts private. Dispose of the test environment after verification.

Use `--dry-run` with the same arguments to check parsing, credentials and
origin configuration without building, launching or making network requests.
This does not verify the test environment or execute a scenario.

### 5. Read an existing scripted ACP turn through Rust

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
- `--help` lists all supported scenarios. The default is `login-smoke` with WebView.
- `--udid <udid>`: Run against a caller-owned Simulator instead of leasing a warm pool Simulator.
