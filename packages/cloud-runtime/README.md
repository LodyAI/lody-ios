# Shared Cloud runtime

Browser-only Lody Cloud protocol used by the iOS and Android offscreen WebViews.
There is no root export: mobile imports verified pure helpers and types through
explicit public subpaths; native asset builders bundle `src/runtime/index.ts`.
This package imports no application, React Native, Expo or platform bridge code.

`src/models` owns wire shapes; `src/protocol` owns pure projections and capability
rules. Catalog projection accepts fallback labels. The mobile facade supplies its
current locale; the isolated runtime retains its existing English defaults.
Mobile attachment drafts and the durable send scheduler remain mobile-owned.

On iOS, accepting an invitation before selecting a workspace starts only the
signed-in account. After `hello`, `startInviteAccount` binds a fresh WebView for
`e2eeInviteJoin` and `e2eeRefresh`; the Rust client starts with no initial
workspace. Neither opens content streams. An inactive refresh verifies admission
and keys without activating the workspace. Once membership is listed, the catalog
replaces this temporary runtime through normal, mode-checked startup. Closing
the sheet releases only its own runtime; reopening it in the same sign-in can
resume the last pending request without keeping the link.

`scripts/build.mjs` exports `buildDataRuntime(output)`. It builds a local-only
HTML document with the existing CSP and inline WASM and copies dependency license
text alongside it. Platform builders supply their own output directory.

The runtime pins Flock 0.6.1, Loro Repo 0.29.2, Streams Client 0.17.1,
Streams CRDT 0.26.2 and Loro 1.21.2.
When IndexedDB is available, `src/runtime/workspace-repo.ts` opens one workspace-scoped
`LoroRepo` backed by `IndexedDBStorageAdaptor`, `ResilientRemoteCursorStore`,
`IncompleteRecoveryStore`, and `StreamsTransportAdapter` so `:meta`, `:wf:workspace`,
`:mf:*`, and `:s:<id>` replicas and their remote cursors persist across restarts and
catch up incrementally over the pooled `loro-ds-v1` WebSocket without redundant
`/bootstrap` calls. Synced live `workspaceReplica` serves read-only MCP selection,
Agent Role resolution/mentions, and workspace Project reads directly.
Control reads and durable uploads retain separate 15-second budgets; long-poll
uses a 35-second poll budget. Uploads explicitly set `uploadTimeoutMs` because
Streams Client 0.12+ otherwise defaults to 60 seconds, beyond native command
budgets. An unconfirmed append remains an unknown outcome and is not replayed.

An open session waiting for its history route checks the in-memory workspace
metadata every 250 ms. Network read failures use exponential backoff.

Run `pnpm --filter @lody/cloud-runtime typecheck`. Existing behavioral fixtures
under `apps/ios/tests` now load these shared production sources, retaining
protocol, write ordering, uncertain delivery and recovery checks.

## Peer leases

A Meta peer identifies an ordered sequence of writes. `flock-stage.ts` keeps one
queue per account, gateway, bucket and stream within this WebView. Bind the
actual client, including a protected client, when opening the stream. A fresh
settings replica and an older live replica then serialize through the same
queue. Check the original account, workspace, access mode and cancellation
signal at dequeue and after asynchronous preparation. A change before submission
rejects the write without marking it as an unknown delivery.

Only the queue creates short-lived staging Flocks with its peer. It
advances the physical clock past both the live state and its own high-water mark.

An append ACK from that stream and a successful local import allow reuse. After
an uncertain append, failed import or missing stream, the next write uses a fresh
peer. Otherwise a late write could be hidden by a higher version from the same
peer. A local ACK import never advances the stream read cursor. A replica
that receives the second ACK before reading the first batch still imports that
first batch by byte offset. Never substitute the replica's visible version
vector for the read cursor.

Eviction drops idle leases only. WebView replacement loses all leases,
so a restored cache or a second WebView cannot issue the same ID. Session
LoroDoc operations use a separate contiguous counter and staging policy.

## Streams WebSocket

Built runtimes enable `LODY_MOBILE_STREAMS_WS` by default (set
`LODY_LORO_STREAMS_WS_ENABLED=0` or `false` in `.env.local` or the build
environment to opt out to HTTP long-poll). It does not change the storage
namespace. When on, one pooled `loro-ds-v1` socket per workspace and gateway,
authenticated with the workspace Streams grant, carries:

- caught-up catalog watchers (`:meta`, machine streams, the workspace stream) and
  Loro session reads;
- Machine RPC replies and Roost session-history (`:sh:`) streams;
- machine presence: a read-only ephemeral JOIN of `:meta` `presence` on the grant
  gateway, even when HTTP presence would use the shard host. Stopping it disposes
  the room, which releases its socket lease;
- appends from every `clientFor` and catalog client once that socket is ready.
  Before it is ready, appends use HTTP. The SDK resends over HTTP only when the
  server reports the frame not executed; an unacknowledged socket append is an
  unknown outcome and is not replayed.

The socket renews its grant for the active workspace even after the RPC that
opened it ends. A server auth close invalidates the refused grant before the
read falls back to HTTP. Bootstrap, catch-up, stream creation and every other
request stay on HTTP.

`createTailReader` returns each up-to-date checkpoint in the shape of a
`readOnce({live: 'long-poll'})` result (JSON streams as one JSON array, as HTTP
returns them), so the callers' budgets, cursors and retry rules are unchanged; 30
quiet seconds return an empty up-to-date window, as a long-poll timeout does. Bytes
inside an unfinished batch are never returned past the last offset the server
confirmed. A dropped socket or error finishes that read over HTTP long-poll from
that offset and keeps WebSocket reads off for 30 seconds, doubling to 10 minutes
while it keeps failing.

## Session memory limits

The standalone session reader renews its 32 MiB input budget only after an
up-to-date checkpoint. The snapshot, imported or pending updates and incoming
batch must also fit within 32 MiB together. After import, a fully replayed
frame counts only against the current read. Hitting either limit stops the
session until it reopens with a readable replica.

Loro and Roost share an 8 MiB transcript budget. Before serializing a session,
the runtime accounts for the queue and control fields, then keeps the newest
complete turns that fit. A very long assistant answer or thought can show its
beginning and end with an ellipsis. The full history remains available to the
replica. Clipping stops older paging for that window. The visible first turn
sets the resume position. The final turn can use up to 12 MiB to preserve
user input, queue items and permissions. Above that limit the host keeps its
previous cache and position until a readable live update arrives.

## Roost sessions

The Developer Mode / Roost History beta preference selects Roost for new sessions
only when the owner advertises `sessionHistory` v5, using the pinned upstream
`resolveNewSessionHistoryBackend` policy. The preference is off by default;
unsupported machines create Loro sessions. The resulting backend is written in
session metadata and never changed by this preference. New Tabs use the same
selection policy.

For ordinary Code Collab v3 reads, the native host reads `machines:listSessionAccess`
and exposes v3 read capabilities only for owned (`canManage: true`) machines, along
with a short-lived `/api/rpc/identity` lease. Visible teammate (`canManage: false`)
and null-context rows stay in the directory without a v3 capability snapshot so they
can use legacy reads, while previously v3-admitted machines never downgrade silently
and absent machines fail closed with `permission_denied`. The runtime shares one
verified machine directory for two minutes across reads in the same account and
workspace. It signs each request with its in-memory Ed25519 key. Replies require a
per-machine AES key and the request signature as authenticated data. A changed host
requires a fresh native capability check. The existing encrypted transport and legacy
hosts keep their own read paths.

The session's metadata selects its history backend. A remote plaintext Roost
session syncs bidirectionally over its Loro Streams session-history stream
`{workspaceId}:sh:{sessionId}` in bucket `lody` through `@loro-dev/roost@0.5.0`
and Native Effect `@loro-dev/streams-crdt/effect`, reusing the workspace Streams
grant and pooled `loro-ds-v1` WebSocket (`workspaceSocketPoolKey`). No separate
`historyToken`, `lody-rh` read-grant, or owner history RPC exists. Each account
and backend scope persists its Roost writer identity seed in `localStorage`
(`lody:roost-device-identity-v1:<scope>`), cleared on sign-out alongside
IndexedDB. Active replicas for the same session are ref-counted so sharing
exports reuse the live replica instead of opening a competing IndexedDB owner,
and `disableWebLocks: true` prevents WebKit Web Locks stalls.

Both the control stream (`:s:<id>`) and the Roost history replica must be ready
before the runtime reports a Roost session as live. The replica joins at tail,
loads the latest page, backs scroll with cursor-based older pages, and restores
a reopened session to its last readable `historyAnchorId` turn. Legacy user turns
persist `humanInputReceipts` on `:s:<id>` and write directly into the local
Roost CRDT (`acceptUserTurn`), awaiting up to 5 seconds for upload confirmation
before recording the newer-pointer-guarded dispatch pointer on `:meta` and
sending best-effort `session/dispatch-turn` RPC acceleration (an unconfirmed
upload stays `uploaded` and completes dispatch in the background when sync
recovers, reconciled via `RetryPendingInput` and native Outbox). Local history
can commit before the pending upload marker is pinned. An unexpected error
inside `acceptUserTurn` returns `unknown` so the Outbox checks the original ID
before offering a retry. Permission
replies and proposal-notice outcomes write directly to the Roost CRDT and wait
for upload confirmation. HTTP 403 with `space_read_only` latches `writeBlocked`
in `historySync` without interrupting reads. Sharing snapshots read the full
history through the shared replica.

For automatic iOS Outbox checks, the catalog skips archived sessions while
preserving uncertain records. `retryPendingInput(background: true)` checks a
closed session without opening or reserving its transcript. For legacy inputs Loro
uses a one-shot authoritative document read. Roost looks up the exact indexed
turn and its upload marker, then checks the control queue when needed. Only
an exact pending upload for the current user can restart upload sync. Wait for
acknowledgement and verify the marker again before repairing dispatch. Never
append a replacement turn. Read-only inspections never resume uploads. A miss
or an unresolved pointer order stays pending for explicit recovery. Opening
the session, forgetting that input, or leaving the workspace cancels the
detached check.

A legacy Steer binds to the assistant visible at submission. Its upload and
application are separate events. The host persists each `sessionCache.steerReceipt`
by session, input and target. After reopening, `RetryPendingInput` with
`steerTarget` reads the exact history entry and execution metadata on both
backends without reissuing the RPC. Only a matching application verdict can
confirm a pending intent. Ordinary fallback stays with the daemon when it owns
recovery. Legacy Loro repair requires explicit non-delivery and an eligible
unstarted input.

### Direct input recovery

In a plaintext Session, the runtime prepares the complete storage command after
resolving references and attachments. Direct input and targeted Steer use
`dispatch` with `sessionInputOwnership: 1`. New queue items use `enqueue` with
`sessionQueueOperations: 1` when the legacy queue is empty. Native code saves
the command, its revision and any Steer target in the encrypted Outbox before
contacting the host. A changed account, owner, backend or target blocks delivery.
The WebView and a compatible Rust SDK both validate `ownedRequest` against
`ownedRevision`, including the resolved body. The Rust bridge checks local
`sessionInputProtocol: 1` separately from the machine capability. Older SDKs
cannot inspect or repair these records, so the Outbox retains them.

The [shared events](src/protocol/lody-shared/session-input-vectors.json)
exercise the same receipt decisions on both backends. A linked assistant
or a transport acknowledgement alone supplies no evidence of application.

`session/queue-operation` stores and claims the input. The owner publishes
history and drives execution. A storage receipt leaves the message visible.
When the reply is lost, inspect the confirmed Session document. Only repair
mode can repeat the identical command for an absent decision. Neither a change
of runtime nor a lost provider result permits a second execution request.

Project the user row's `queueRevisionId` as `inputRevision` even before
the claim arrives. Only a matching claim, head and receipt can supply
`inputResult` and the target. This applies to both the indexed Loro row
and the Roost history window.
A Steer can be applied, preserved, or converted by the owner to an ordinary
follow-up after proven non-application. A missing Agent verdict after
submission leaves the input inspectable. The follow-up can itself have an
unknown outcome. Keep it distinct from waiting for the follow-up to start.
Only a matching terminal result and cached user content release the local copy.

### Queue recovery

Older clients wrote a content-free marker in `inputQueueOffers`. It has no
body to replay. Only the same owner can fence a late enqueue and confirm
absence with `resolveEnqueue`. New requests leave this map untouched.
Recover the original revision from the accepted `enqueue:<inputId>` receipt.
Require its current head and row for a queued result. After consumption,
require matching history and delivery evidence for the current claim. A later
edit, a claim in progress or an early Roost history row leaves inspection pending.
Each accepted version has a `qr1:` identifier. The host orders lease changes,
edits, reordering, removal and consumption on both history backends. A reorder
carries both the revision order seen at the tap and the desired order. A newer
order in the WebView cannot replace the one the user saw.

The native Outbox records the operation ID before requesting a move. A queued
Steer starts with an unknown outcome. The device shows confirmation in progress
only during the live request. After a disconnect or restart it can inspect the
original operation even if no history has arrived. A newer revision of the
same input remains visible in the queue. Display and recovery share the
[receipt reader](src/protocol/lody-shared/session-input-delivery.ts). The
claim and the current head must identify the same consumed operation with a
delivery record. Recovery also checks source retirement and the exact history
revision. If ordinary consumption won before the tap, the original target
remains local intent. Only a matching Steer outcome establishes
application. If Steer won before an ordinary Send, that Send can retire its
local copy only after the exact revision has a terminal delivery result.
If the owner rejected the original operation,
a current head and row for that same revision restore the queued state.

For edits, the Outbox keeps the changed text, quotes, run choices and ordered
attachments under the edit operation ID. Enqueue and save return the accepted
`revisionId`. The save receipt must also name the original input and source
revision. Keep that edit until the device commits the corresponding queue or
history body. An ambiguous save or an older host leaves a recoverable copy.
A capability downgrade never moves a versioned row into the legacy queue.

The runtime emits queue summaries with their display references even when
history mentions the same input.
Only the synthetic timeline placeholder yields to that ID. The native
[conversation projection](../../docs/rules/conversation.md) compares complete
copies on the visible page. SQLite handoff checks the actual committed page
independently, including when it arrived before the receipt.

Legacy queue Send and native Steer bind the projected queue revision and Loro
container ID to the request. On restart the host passes those values and
the original queue ID to `RetryPendingInput` alongside the destination input.
Loro commits the move atomically. On Roost a confirmed history upload can
precede queue removal. Send and Steer reuse the queue timestamp. An unpaused
row keeps the original human sender’s display name. A paused row uses the
resend ID without copying a previous sender’s name. Desktop uses the same
fields for replay.
Recovery rechecks the source, owner, control receipt, target and persisted
content before removing only the matching row. An
unconfirmed upload or conflicting edit leaves the row intact. If only the
queue survived, the host restores its original ID.

For a requested Steer that actually used ordinary delivery, `repairDispatch`
can complete a missing dispatch marker after a read-only check identifies
the route. On a legacy Loro refusal, the caller records the machine in
`lodySteerLinks` in the same write that promotes the user row. A missing
pointer keeps that input unconfirmed. Repair checks the original target,
machine and current history before writing the pointer. A host-owned or
uncertain verdict cannot authorize that write. New sends take precedence
over background recovery. Neither
queue repair nor dispatch repair issues an execution RPC.

The iOS runtime package holds the authoring source in `vendor/upstream-roost`.
The iOS asset build verifies the generated `src/runtime/upstream-roost.js` against
that source. Android's runtime snapshot carries the verified module and licenses.

## Host contract

The host (iOS and Android) talks to the runtime only through
versioned JSON envelopes: `{v, gen, kind, id?, method, payload | error}` with
`kind` one of `request`, `result`, `error`, `event`. Every host↔runtime method
is on the contract; there is no other bridge. The runtime's only global is
`dataRuntime.receive(envelope)`, and it posts `ready` once followed by
`envelope` messages.

`src/contract` is the single source: schemas live in per-domain files
(`core.ts`, `sessions.ts`, …), each named with `.meta({ id })`, and `methods.ts`
only lists host→runtime calls (`runtimeCalls`), runtime→host calls
(`hostCalls`) and runtime events. `src/runtime/channel.ts` validates every
inbound payload and outbound result, enforces call timeouts, and adopts the
host generation from the `hello` handshake. `src/runtime/index.ts` owns the
bootstrap and catalog replicas; `src/runtime/handlers/*.ts` register the
`channel.handle` implementations by domain and receive the shared state as a
`RuntimeContext` argument.

`pnpm contract` writes `contract/runtime-contract.json` (JSON Schema) and the
generated Swift types in `packages/lody-core/Sources/LodyCore/Contract`;
`pnpm contract:check` fails when either is stale. Unions need a string `const`
discriminator; `z.unknown()` becomes `RuntimeContract.JSONValue`.

To add a method: define its schemas in a domain file and its table entry,
register the runtime side in the matching handler module (`channel.handle`) or
call the host with `channel.request` / `channel.emit`, handle it in the host
through `RuntimeChannel` (iOS: `DataRuntime+*.swift`), run `pnpm contract`, and add its envelopes to
`contract/fixtures/to-runtime.json` / `to-host.json`. Both
`apps/ios/tests/cloud/contract.test.mjs` and
`swift test --package-path packages/lody-core` check the same fixtures.

## Conversation usage

Session summaries carry an optional `usage` display projection through the existing
session/sessionCache events: `context: {used,size} | null`,
`isContextCompacting`, `quotaEligible`, `quota: AgentQuota | null`, and optional
`modelId` / `modelLabel`. Context uses the session's `contextWindowUsage`; the
latest context-compaction tool determines compaction state, including completion.
The selected quota matches the session's exact Agent Config and model (named tier,
exact ID, Codex Spark, generic), gated by subscription-account eligibility and the
config's advertised rate-limit capability. Catalog changes refresh retained session
summaries, without another subscription, polling, or forecast service. Quota reset
values are epoch seconds, preserved even after expiry; native UI owns relative /
absolute formatting, never estimating a new balance from the clock. A local,
unsent model choice must not relabel a quota selected for another `modelId`.

## Native provider settings

`agentProviders` is the shared native provider-management contract. It takes the
workspace and authenticated user scope and supports `list`, `save`, `delete`,
`refresh`, `retrySetup`, and `deleteSetup`. Results contain machines (ownership,
live presence and setup support), providers, pending setups and the provider
catalog. Mutations access only the selected machine and return its provider/setup
rows as the write receipt. Hosts merge those rows by target machine instead of
replacing the workspace list. An unrelated machine's failed read cannot prevent
or obscure a successful target write. `list` reads all machines unless given an
explicit `machineId`; list errors remain errors, never a partial success snapshot.
Existing `remoteSettings` remains available, including the native hosts' separate
usage/quota presentation.

Fresh machine metadata authorizes every read or operation on private provider
settings; client-supplied read-only flags do not. List projections contain no env
values or authentication output. `agentProviderDetail` reads one persisted config
or pending setup, returns env key/presence metadata and safe endpoints, and gives
an opaque revision. Advanced edits require that revision. `envPatch` omits a key
to preserve its secret, writes a string (including empty) explicitly, and removes
with null. Runtime overrides use merge/remove or clear; title options use set or
clear. Unedited opaque fields survive. Codex profiles require the machine's
advertised capability, keep their account binding immutable, and reject launch or
environment overrides that could bypass their isolation. Native hosts keep new
secret drafts in memory and secure controls, never preference storage or logs.

Presets and credential modes reuse the Web editor's public definitions, including
fixed env, token prefixes, endpoint choices and custom-endpoint support. Runtime
paths are gated by provider type; the internal Codex profile sentinel is never
editable or exposed. ACP-owned session titles disable manual title settings,
except builtin Codex's existing Lody-owned title behavior. Machine results expose
creation-time Codex profile, authentication and Pi capability flags. Detail adds
provider-specific availability and unavailable-action reasons.

Builtin creation uses the capability-gated durable setup queue. DeepSeek Harness,
explicit runtime overrides, older machines without setup support, custom ACP and
known registry entries use the existing direct config path. Explicit custom
Save-and-test persists first, then `agentProviderProbe` invokes the real
`machine/acp-capabilities-refresh`; there is no temporary draft-probe protocol.
Pending setups remain daemon-owned: queued/verification waits, awaiting-auth uses
the persisted setup config ID, and failed setups may retry. `agentProvidersChanged`
notifies the target machine when safe provider/setup rows change. Hosts reload and
merge that target rather than replacing other machines or polling setup state.
Cancelling a setup persists its durable tombstone before cleanup. Removing the
last managed builtin records its opt-out and removes only its own quota rows.

`agentProviderAuth` owns in-memory flows. Start never replays the same flow ID,
including an unknown result. `method-required` with an interaction ID continues
through submit on that flow; without one, start has ended and a new UUID is needed.
Authenticated progress enters nonterminal `verifying`; only the final receipt,
with authentication no longer required and capability verification not failed,
completes sign-in. Codes, form values, method selection and consent use the
X-Wing `rpc-secret` v2 envelope (`rpcSecretVersion: 2` on start) and exact flow/interaction AAD. Missing
keys never fall back to plaintext. URLs are restricted to HTTP(S); hosts must
submit required encrypted consent before opening the URL. No raw daemon stdout,
public-key material or incidental response fields reach native UI.

Scope changes immediately fence events and new operations, then await parallel,
freshly authorized remote cancellation with one ten-second budget. Unconfirmed
flow cancellations report `provider_auth_cancel_unknown`; they are not replayed.
A recovered metadata replica creates a new service owner even within the same
workspace/user. Transport, bootstrap and authentication lifetimes are bounded.

`agentProviderOperation` uses actual binary-status/install, Pi-extension and
provider-rate-limit RPCs. Binary creation accepts an allowlisted builtin or known
registry identity without a config ID; Pi creation sends an empty scan params
object. Other operations validate the fresh saved target. Catalog selection
never invokes these operations: native buttons initiate them. Progress is not a
completion receipt. Quota refresh requires protocol, query capability and account
eligibility, coalesces concurrent requests, verifies the response identity, then
reads the target MachineFlock into the retained replica and republishes its catalog.
The operation result contains no cached provider/quota snapshot.

Sorbet credential/provider remote management remains explicitly disabled with
`encrypted_feature_transport_unavailable` when advertised. Its Web facade uses
`requestEncryptedFeature` in `workspace-machine-rpc-facade.ts`; the standalone
native runtime does not connect Sorbet management to such a transport. Ordinary ACP
authentication does not have that limitation. Do not substitute plaintext or
invent RPC methods for the Sorbet-specific feature boundary.

The registry catalog is a credential-free projection of the reviewed public
`packages/shared/src/acp/registry-generated.ts` identity table. Regenerate it with
`node --experimental-strip-types scripts/provider-catalog.mjs <source-file>`.
Regenerate presets with `node scripts/provider-presets.mjs <agent-config-dialog.tsx>`.
Both generated files record their source SHA; native builds use only the local
projections. Provider envelope fixtures live in
`contract/fixtures/provider-to-{runtime,host}.json`. The settings and provider RPC
suites cover real Flock mutations, secret redaction, revision fencing, authentic
cryptographic envelopes, progress/final ordering, cancellation uncertainty and
capability/identity checks with synthetic data and deterministic signals.

After changing this canonical package, Android must review and export a new
whole-package vendor snapshot with updated source provenance and file hashes;
do not patch the Android vendor copy by hand.

## Status view

The catalog snapshot carries `pinSections` (the workspace Flock's `pinSection`
rows in render order) and `statusView: { mine, team, nowMs, sectionsLoaded, parents }`,
two `StatusViewLayout`s computed by the shared Lody planner vendored in
`src/protocol/lody-shared` (see its README). Native hosts render the pinned
sections and the Focus / Later / Settled rows in the given order and never sort
or classify them. Layout and rows commit in one catalog revision and restore with
the catalog cache.

`src/runtime/status-view.ts` builds the planner input as the desktop sidebar
does. Tabs and side chats never list. A conversation's activity is the latest
`lastMessageAt` (or creation time) of itself and its non-archived Tabs and side
chats, on any machine, while its unread state stays its own (`unreadMessageAt`:
`null` keeps it quiet, absent falls back to `lastMessageAt`). Same-machine Tabs,
but not side chats, lend it their running / waiting state. Rows nest by the
shared rule `resolveStatusViewParentRowId`: `parentConversationId` (`null`
detaches), else `openedBySessionId` (the recorded `openedByRootSessionId` when
that opener is unknown), Tabs resolving to their owner and archived ancestors
passed over; an archived conversation nests nowhere. `parents` maps each open
conversation to that parent row, so hosts build their time and project trees and
the opened sub-conversation question from the same rule. A sub-conversation is
placed by that parent unless either is settled (`followsParent`): it has no Later,
pin, section or order of its own, and the planner refuses to give it one. Settled
siblings of an unsettled parent stay together (`placeholderParentId`). Only an explicit
`settledAt` settles; seven quiet days set the display-only `idle` mark. My
tasks lists each conversation the user owns (`session.userId`, desktop
`isSessionInMyScope`), not whole families, and counts every Pinned-area row it
hid (pinned roots and the rows they carry) under the pinned root's section.
Working and waiting come from durable status (`status`, `awaitingUserSince`),
not live presence. `canManage` ports the web `isSessionEditableToUser` with what
the runtime knows: the machine's `ownerUserId` is the user, or its machine stream
was readable and the conversation is not a local-project one (a Project group
with a local member included). Whether a teammate's local project is shared is
server access state the runtime cannot read, and a machine Flock lists private
projects too, so those rows offer no status actions on native even when desktop
does. `canPrefer` also admits the session's author. Read grants on another
member's machine are not discoverable here and are refused.
`start({ workspaceReadOnly })` removes every status, pin and section action, and
section management waits until the section rows are known.

The workspace Flock is read live beside `:meta` and `:mf:<id>`. `start` opens it
together with `:meta` rather than after the first catalog, so the small section
stream is usually ready before the full conversation list publishes and pinned
sections do not appear after the rows. Its failures are
diagnostics, never `syncError`, and keep the last sections. A workspace without
that stream has no sections; the first section write creates the stream, as Agent
Role saves do, and the read restarts at once. Time is the server clock: the
`/api/time` round-trip midpoint (Lody `time-sync.ts`), using the device clock until a sample succeeds. A foreground return reuses a
calibration younger than a minute if wall and monotonic elapsed time still agree. The runtime republishes at
the layouts' `nextChangeAt` while the host is active, on every foreground, and
whenever a calibration changes the offset, since hosts learn it from `nowMs`.

`setParentConversation({ workspaceId, sessionId, parentConversationId })` writes
the logical parent (`null` detaches) after desktop's validation
(`validateSetParentConversation`, ported in `src/runtime/session-parent.ts`):
no archived conversation or parent, no Tab, no self or cycle, and management of
both conversations. `parentConversationCandidates` lists the open root
conversations that pass. Flock's JSON codec (flock-wasm 0.6.1+) preserves an
explicit `null` value rather than reading it back as a tombstone, so a detach
reads back as `null` instead of falling back to `openedBySessionId`.

`statusViewCommand({ workspaceId, command, scope? })` plans against the current
replicas (`scope` names the list a `move` happened in, default `team`) and
writes session fields to the meta Flock and sections to the workspace Flock,
one append each; it returns `{ writes }`, 0 when the planner refused. Each write
stages on a temporary cloned Flock, appends once, and imports into the live
replica via `importJson` only after server confirmation so failed appends never
dirty live replicas or trigger redundant re-bootstraps, and `StreamsCrdt` never
double-uploads. `snoozePresets()` resolves the four presets
on the server clock. Every send clears Later / Settled on the conversation it
belongs to (a Tab or side chat resolves to its conversation, `touchOnSend`): a
dispatch in its pointer append, Loro or Roost, and a guide or an accepted edit
and resend in an append of its own. A new top-level conversation gets the top
Focus `orderKey` (`newSessionOrder`).
`contract/fixtures/catalog-status-view.json` is a decoded catalog with both.

## Catalog recovery

`pendingMachineCatalogs` lists the computers whose first `:mf:` catalog is
still pending in the current runtime. Until a computer leaves this list,
`:meta` may show a project without its folder path or omit it altogether.
A confirmed missing stream counts as an empty catalog. An empty list means
all computers have reported. Older snapshots can omit the field.

Local folder rows carry `hasCheckoutRemote` from the machine's own registration
(`:mf:` or legacy machine metadata). A non-Git folder or a folder without a
recognized remote reports `false` even when a past session or the cache supplies
a repository name for display. PR drafts use this distinction when matching
checkouts. History placeholders and older snapshots omit the field.

Each bootstrap/catch-up window has a 16 MiB input and 100-page catch-up budget.
The bootstrap budget includes its snapshot; reaching `upToDate` resets both
counters for the next window. Transient read retries retain the current budget
and replica. A limit after a previously synchronized replica discards it and
bootstraps the latest snapshot; a fresh bootstrap that still exceeds the limit
stops that stream. Writes are never replayed.

Both native WebViews negotiate `hello.catalogDeltas`. The runtime emits ordered
`catalogDelta` frames and then `synced` for a revision. Base zero replaces all
three tables (projects, sessions, metadata). Later revisions omit unchanged
tables. Each run has a single operation. `copy` reuses a disjoint range of
the preceding confirmed revision (`source`, `count`) and `insert` carries new JSON strings (`rows`). Removed rows
are absent from the new order. Empty runs clear a table. Metadata strings
concatenate to a JSON object with machine settings, usage, pins and the two
Status layouts. The first frame carries the current Status clock sample
separately so a new time alone never retransmits the layouts.

Hosts commit only a complete matching revision from their current generation.
An unchanged revision can repeat `synced`. A missing base or incomplete batch
requests a new baseline via `requestCatalog` on the existing channel. Cached
snapshots are for display until the first live baseline arrives. Hosts without
delta negotiation receive the legacy catalog string.

An iOS Home Screen widget can call `widgetCatalog` for the published revision
of the current standard workspace. A local `synced` can repeat before a
reconnect. The call checks the applied cursor of the exact Meta or owned
machine replica against a read-only remote HEAD. A pending projection,
a different tail or a lost foreground scope leaves the old expiry intact.
With Conversation progress installed, `widgetPresence` also forwards the
current user's session IDs, waiting flags and expiry times from the existing
ephemeral subscription. No permission contents enter these events.

Each source row can be copied once. A decoder that skips an unreadable
record must preserve its slot for future offsets. The publisher caches row
JSON by object identity, so changes must replace the row object. Metadata
fragment boundaries carry no meaning. Only the concatenation is JSON.

The iOS decoder may reuse a complete personal or team layout when the
confirmed fragments match byte for byte. Unknown boundaries fall back to
decoding the full metadata. A reset discards both cached layouts.

`CatalogSnapshot` advances the full revision on every replacement. A quota
update can change settings while leaving the list revision unchanged.
Use `SessionListState.listKey` for list projections only. It includes the
account and workspace and becomes unavailable while local rows are pending.
If a field affects list content, include it in the decoded model and its
equality check. If it changes index membership, update
`SessionIndex.sameMembership` or rebuild the index.

Healthy `:meta` publishes independently of machine streams. Machine projections remain at their last synchronized value while
pending or failed; a machine with no projection contributes no projects.
`syncError` describes metadata unavailability, while machine failures emit
`diagnostic` with `sync_error:<reason>` and clear only that target's readiness.
Creation and other machine operations retain their target readiness checks.

Catalogs and cached settings compare a newer snapshot offset with the retained
cursor using exact decimal byte arithmetic. After the first backlog response,
catalogs check HEAD once per catch-up window; cached settings check before their
read. The estimate uses the last downloaded snapshot size: switch only when
backlog bytes exceed `max(256 KiB, snapshotBytes / 2 + tail - snapshotOffset)`.
HEAD has a two-second budget and failures retain incremental reads. A proposed
replacement must be fully caught up and within the existing input budget before
it replaces the old replica; larger or incomplete candidates keep incremental
catch-up. This is an estimate, not a guarantee about the newest snapshot size.

Frame imports share a 12 ms cooperative slice across bootstrap parts and yield
macrotasks between slices, checking cancellation before further imports. Binary
snapshot imports yield before execution; a single JSON parse or Wasm call cannot
be preempted. Machine initialization has two slots through first sync; metadata
and live reads bypass them. A 16 ms publication window coalesces bursts using the
current scope. Each live machine replica owns a `MachineRows` cache. Its
Flock subscription sees local changes, imports, merges and deletions. Only
`takeChanges()` at publication consumes pending invalidations. Opening a picker
must not consume them. A pending machine update can join an earlier publication
once the room has caught up. Reconnecting or disposing the room cancels both
the timer and its entry in the pending set.
