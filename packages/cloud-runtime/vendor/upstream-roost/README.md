# Upstream Roost 0.4.0 replica snapshot

The browser Roost 0.4.0 replica (`packages/components/src/lib/roost-history-replica.ts`,
`packages/components/src/lib/roost-replica/*`, `json-value-equal.ts`) and shared
session-data / Streams routing / E2EE intent support files are copied from public Lody commit
[`51de2974105b9daf35f4f11052fa980a903eb749`](https://github.com/LodyAI/Lody/commit/51de2974105b9daf35f4f11052fa980a903eb749).

Mobile forwards the optional WebSocket factory to the durable stream so both
plaintext and encrypted history can use the selected transport. Auth pool keys
stay separate.

Mobile preserves three thin direct-write/reconciliation methods on `RoostHistoryReplica`
(`lookupUserTurnById`, `writeNoticeState`, and `waitForUploadAck`) in
`roost-replica/direct-writes.ts`, `roost-replica/leader-runtime.ts`, and
`roost-history-replica.ts` so mobile Outbox reconciliation and proposal-notice decisions
run directly over `{workspaceId}:sh:{sessionId}` without legacy owner history RPC tokens.
In encrypted mode, `writeNoticeState` enforces `assertWritable()`, rejects unsafe
prototype/`__proto__` payloads, and validates both `preservesImmutableEncryptedUserFields`
and `isValidEncryptedProposalOutcomeUpdate` against the authoritative primary entry.

Mobile also adds an optional `openStorage?: (dbName: string) => Promise<IndexedDbStorage>`
hook in `roost-replica/storage.ts` and `roost-history-replica.ts`. Custom storages bypass
the shared plaintext `databases` cache, own their lifecycle per replica, coordinate close
completion per database name, and close deterministically via `close()` / `dispose()`.

Mobile also adds an optional `e2ee.onTerminalProtectionError?: (reason: 'plaintext_forbidden' | 'wrong_payload_kind' | 'invalid_envelope') => void`
callback in `roost-history-replica.ts`, backed by `getTerminalPayloadProtectionReason` /
`extractTerminalPayloadProtectionReason` in `roost-replica/errors.ts` and
`handleTerminalProtection` in `roost-replica/leader-runtime.ts`. Pre-provider
`@loro-dev/streams-crdt` `payload_protection_error` failures with structural/security
reasons (`plaintext_forbidden`, `wrong_payload_kind`, `invalid_envelope`) across HTTP,
multipart bootstrap, backward reads, SSE, and WebSocket latch terminal refusal and tear
down the leader without latching retryable `decrypt_failed` (e.g. `missing-read-key`
during live epoch rotation) and without purging encrypted replicas.

`packages/acp-extension-dsh/src/capabilities.ts` is from its upstream submodule
commit `b1b0735fd8c38d191c87d6fbd14f7a27c0f0421e`, with its
[license](../../licenses/acp-extension-dsh-LICENSE.txt) in the runtime package.
The public `acp-extension-core` dependency is pinned to `0.3.0`.

To refresh, export each file's repository-relative path from its recorded public
source commit. Keep the three browser export selectors (`entry.ts`, `shared-entry.ts`,
`session-data.ts`) local; they select public APIs without implementing Roost behavior.

The runtime bundle uses `@loro-dev/roost@0.4.0` bundled into `src/runtime/upstream-roost.js`
while externalizing `effect`, `@loro-dev/streams-client`, and `@loro-dev/streams-crdt`
(and `@loro-dev/streams-crdt/effect`) so both iOS and Android share one runtime copy of
Effect and the workspace Streams WebSocket multiplexer. Run
`node scripts/build-upstream-roost.mjs` to regenerate `src/runtime/upstream-roost.js`.
The iOS asset build verifies the module. Android's runtime snapshot carries the verified
browser module and its license files.
