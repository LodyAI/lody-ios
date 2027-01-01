# Tier 2 on a local self-host

Run the signed Simulator app without `--ui-verify`. The driver uses the real
Lody CLI daemon, scripted ACP agent, HTTPS listeners and Riverrun store. Reserve
[offline UIKit smokes](../ui/README.md) for geometry, gestures and transitions.

## Start an isolated run

Use a Mac with Xcode, AXe, mkcert, the iOS dependencies, and a linked Rust
Simulator build. The companion Lody checkout needs its installed dependencies,
Node 24, the connected dev-custody CLI and `lody-scripted-acp` in
`apps/cli-rs/target/debug` (or overridden via `LODY_RUST_CLI_BIN`,
`LODY_SCRIPTED_ACP_BIN`, or `CARGO_TARGET_DIR`). Use a version of `mobile-selfhost-server.mts` with
`--split-origins`, `--no-seed-e2ee` and the canary audit endpoint.

From the iOS repository, set `LODY_ROOT` to that checkout's absolute path.
Run one scenario at a time per backend. Create a fresh backend for each
encrypted run. Keep the terminal open until the driver exits.

```sh
umask 077
IOS=$PWD
RUN=$(mktemp -d)
echo "$RUN"
cd "$LODY_ROOT"
LODY_E2E_ACCESS_LOG="$RUN/http.jsonl" node --no-use-env-proxy \
  --require "$IOS/apps/ios/verification/e2e/observe.cjs" \
  --import ./apps/electron/scripts/node-test-ts-resolve.mjs \
  ./apps/cli-rs/parity-e2e/mobile-selfhost-server.mts \
  --split-origins --no-seed-e2ee --port 0 \
  --cert-dir "$RUN/certs" --ready-file "$RUN/ready.json"
```

To exercise separate Worker and Streams services, add `--split-streams` to
the server command alongside `--split-origins`. The driver reads the fourth
HTTPS origin from `ready.json`. This requires a companion checkout with
`--split-streams` and `LODY_MOBILE_STREAMS_URL` support.

In another terminal at the iOS root, use the same `RUN` and `LODY_ROOT`.
The driver leases a Simulator, trusts the test CA, builds for the
configured origins and resets the test app. Use only a disposable test device.
Use Node 24 for the companion daemon. For a prebuilt signed product add
`--no-rebuild --app /absolute/path/to/Lody.app`. All origins must match.

```sh
LODY_LORO_STREAMS_WS_ENABLED=1 pnpm e2e:selfhost -- \
  --engine rust --scenario permission-recovery --split-origins \
  --ready-file "$RUN/ready.json" --access-log "$RUN/http.jsonl"

LODY_LORO_STREAMS_WS_ENABLED=1 pnpm e2e:selfhost -- \
  --engine rust --scenario e2ee-all --split-origins \
  --ready-file "$RUN/ready.json" --access-log "$RUN/http.jsonl" \
  --lody-root "$LODY_ROOT"
```

Stop the server after the run. Keep credentials, recovery exports, captures,
logs and reports private. Remove the temporary directory and test exports
when finished. The driver writes `report.json`, Simulator logs, AX snapshots
and screenshots under `.artifacts/e2e-selfhost/<run-id>/` or `--output`.

## Required evidence

| Scenario              | Checks                                                                                                                                                                                                                                                                     |
| --------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `plaintext`           | Email sign-in, exact user and Echo bubbles in one turn, matching server session, cold restart under a new PID, Stop on a held turn, cancelled ACP result and successful follow-up.                                                                                         |
| `permission-recovery` | The plaintext checks plus Reject and Allow once. Each choice needs the corresponding runtime result, ACP outcome and visible reply. Then force the scripted agent to exit, require a new failure row and verify a fresh Echo from another ACP process in the same session. |
| `e2ee-chat`           | Create an encrypted workspace, save recovery material, verify unlock, check a matching machine claim and approve it explicitly. Require paired daemon unlock, remote Echo and the original turn after relaunch.                                                            |
| `e2ee-resume`         | After encrypted chat and cold restart, finish a held turn while iOS is suspended. Require its reply in the same process, a single follow-up Echo and the connected machine on Home.                                                                                        |
| `e2ee-roost`          | Run encrypted chat with the Roost experiment on both launches. Require one ACP reply turn across restart, nonempty `lody-ec` session and Roost history streams for that session and no `lody` stream for the workspace.                                                    |
| `e2ee-today`          | Encrypted chat plus a new note, advancing encrypted day stream and exact row identity and text after another cold restart. Reject `WriterNotBound`.                                                                                                                        |
| `e2ee-files`          | Encrypted chat plus authenticated upload and download, ciphertext digest and size, decrypted preview bytes, then a new project file visible via encrypted `file/list-dir` with a matched Streams request and response.                                                     |
| `e2ee-all`            | Run chat, background resume, Today and files in one fresh encrypted workspace.                                                                                                                                                                                             |
| `e2ee-electron-vault` | Restore a desktop-format recovery vault on iOS, verify the exact encrypted Today note from the desktop fixture, and check the wire and storage for plaintext.                                                                                                              |

Every live scenario requires Rust and UI sign-in. Each app process must report
`linked=1 forbidWebView=1 webViews=0` and reach Ready for the active workspace.
Encrypted scenarios register fresh canaries before sending. They require
explicit zero server violations and scan local server storage and captured
traffic for plaintext. The local observer records HTTPS metadata and
encrypted file bytes. It neither serves requests nor stores bearer tokens.

`--split-origins` requires distinct loopback HTTPS ports for Convex, Site
and Worker. The driver checks control RPC, Site and Streams activity and
rejects Site E2EE RPCs and Site 410 or 403 responses. With `--split-streams`,
`/ds/` traffic must reach the separate gateway. Machine pairing and encrypted
file transfers must still reach the Worker. A missing
access log, absent traffic or missing canary evidence fails verification.
The observer is required for split mode and all encrypted scenarios.

### Recheck an encrypted attachment

Start a fresh isolated server as above with this revision of `observe.cjs`.
Older logs lack the upload's `x-session-id`. From the iOS root run

```sh
LODY_LORO_STREAMS_WS_ENABLED=1 pnpm e2e:selfhost -- \
  --engine rust --scenario e2ee-files --split-origins \
  --ready-file "$RUN/ready.json" --access-log "$RUN/http.jsonl" \
  --lody-root "$LODY_ROOT" --output "$RUN/ios"
```

Check the `files` step in `$RUN/ios/report.json`. The card ID may end in a
local UUID. Quick Look must create a new file with the original name and
identical bytes. The step reports the ciphertext SHA-256, byte count and
directory RPC request ID. Compare the digest with `shasum -a 256` on
`$RUN/http.jsonl.<sha256>`.

The dedicated server requires authenticated Worker HTTPS POST and GET
responses of 200 under `/api/workspaces/<workspace>/session-encrypted-files/`.
The POST to `upload` must carry the target session ID. A subsequent GET of
`<session>/<sha256>` must return the same ciphertext digest and length
(plaintext bytes plus 16 for this single chunk).

A separate self-hosted Relay can return POST 201 and GET 200. Its route and
status log alone cannot establish this check. On an isolated Relay, compare
the same session, authenticated requests, body hashes, sizes and captured
upload independently, using that server's status contract. Repeat Quick Look
after a cold launch to check restored history. Keep tokens out of logs.

## Targeted diagnostics

Use `--scenario login-smoke` for sign-in only, `chat-roundtrip --reset-app`
for the plaintext turn across restart, `plaintext-files` to reproduce and verify
Project Files browsing and preview in the default WebView runtime across
`machines:listSessionAccess` modes (`--session-access-mode matrix|teammate|null-context|denied|owner`,
either against an existing `--ready-file` or in one command with `--lody-root "$LODY_ROOT"`),
or `rust-history --engine rust --session-id "$SID" --nonce "$PROMPT"` for a
pre-existing scripted ACP turn.
The history check reads both bubbles, opens and closes the exact session,
and requires the runtime's live status. See `--help` for explicit HTTPS
configuration, timeouts and caller-owned Simulator options.

```sh
# One-command plaintext Project Files matrix (teammate, null-context, denied) on default WebView runtime
LODY_LORO_STREAMS_WS_ENABLED=1 pnpm e2e:selfhost -- \
  --engine webview --scenario plaintext-files --session-access-mode matrix \
  --lody-root "$LODY_ROOT"
```

### Message recovery

Use a fresh single-origin test server and two disposable, automatically leased
iPhone Simulators. Choose the same mobile engine on both devices. The default
WKWebView runtime and the linked Rust runtime each exercise a connected Rust
execution daemon in a plaintext workspace.

Use the server command above with `--ios-webview --ios-peer-port 18445`
in place of `--split-origins`. Pick an unused loopback port for the peer relay.
For custom binary paths, the server reads `LODY_PARITY_RUST_BIN` for the
connected CLI and `LODY_SCRIPTED_ACP_BIN` for the scripted Agent.
The fixture accepts the app's WebView origin only on the HTTPS Streams routes.
The relay forwards TLS bytes and can cut every connection for the peer, including
the advertised Streams endpoint. The control client stays on the original port.

```sh
LODY_LORO_STREAMS_WS_ENABLED=1 pnpm e2e:selfhost -- \
  --engine webview --scenario chat-roundtrip --message-recovery loro \
  --ready-file "$RUN/ready.json" --access-log "$RUN/http.jsonl" \
  --reply-timeout 95 --login-timeout 75
```

Repeat with `--message-recovery roost` on another fresh fixture. To check the
linked Rust engine, use `--engine rust` with a compatible [mobile SDK](../../../../README.md)
and repeat both runs. The fixture still needs the peer relay. Both ports must
see successful HTTPS Streams traffic. WebView requires an allowed preflight
on each port. Rust forbids WebView traffic and checks the linked runtime,
zero WebViews and synchronized Session for each process. An offline restart
can report `request_catalog` as `upstream_unavailable` before reconnect.
The report counts those failures and requires fresh online presence and
Session sync after the relay opens.

Each run builds the app for both origins, signs in twice and verifies the
selected history stream. The independent turn and its reply must also be
visible on the returning client after its history syncs. The driver checks
an offline send across navigation and forced process loss. When the owner
confirms the input was never saved, the reopened message must expose an
enabled retry button. On the Rust path the relay first drops traffic without
closing established connections. Once the app records the outcome, the relay
closes the sockets.

- Loro can prepare a dispatch locally. The driver uses Check and continue
  while offline and terminates the app. When the target returns, the
  operation must recover with the same revision in both caches and a
  single Agent invocation.
- Roost checks fresh metadata before preparing a dispatch. A failed check
  must leave an enabled retry across navigation and an offline restart.
  A second partition begins on the Chats list. On opening the session
  offline, a new input must say it is waiting for a connection and stay
  local without a dispatch. Leave the chat while the other client saves
  an independent turn, then reopen it. The original input must still be
  waiting and resume once after restart and reconnect without manual retry.

It then pauses the scripted Agent, checks the queued Steer request and cuts
the sender's link before the Agent can reply. It restarts that app offline,
checks the same bubble for an enabled inspection action and reconnects during
the next turn. The retained Steer must still target the original turn and
preserve its queue source, revision and operation ID. Expect Check and
continue only when the stored queue move is blocked after bounded checks.
Otherwise the action must report unconfirmed Steer delivery.
On a versioned queue the first device edits
the second queued input. Both caches must agree on the new revision before
the other device converts that input to a Steer. Open the queue menu once
and wait for its enabled action by role and exact label. A previous reply
may itself contain “Steered”. The transfer and ten direct Steers must
retain their IDs, arrive at the intended Agent in order and settle
in both local caches without pending Outbox rows. The driver compares native
user bubbles, SQLite rows, exact queue revisions, RPC receipts and ACP events.
When a pending action and connection status appear in the same accessibility
snapshot their frames must be disjoint.
For owned dispatch it checks each operation, target and revision against the
storage receipt. It matches the same revision in the connected device's cache
before releasing the prompt and in both caches after settlement. During the
burst, each applied Steer must still have one local copy on the sender with
its original text, target and revision. A pending edit counts under the
original message ID even when stored under its own operation ID.
Keep captures and reports local. They contain the synthetic test conversation.
