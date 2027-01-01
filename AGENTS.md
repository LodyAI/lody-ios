# Lody iOS

This file is an index; the rules live in the linked documents and bind as if
written here. Before any change under `apps/mobile/ios`, read the
[general rules](docs/rules/general.md). Before changing an area below, also read
its rules. These triggers bind callers outside the owning directory as well.

- Any native UI, including text, colour, canvases, touch targets, grouped lists and page chrome: read the [UI baseline](docs/rules/ui-baseline.md).
- Native UI, Debug fixtures, or UI verification, build and simulator workflows, including shared controls and their app or extension hosts: read the [UI verification rules](apps/ios/verification/ui/AGENTS.md).
- The shell, page hosting and presentation, navigation, deep links, page factories or the Debug page: read [Shell and pages](docs/rules/shell.md).
- Home, its tabs and bottom bar, the workspace capsule, the Chats project index or the iPad sidebar: read [Home](docs/rules/home.md).
- The Home Pinned area and pin sections, the Status grouping (Focus / Later / Settled), their drag and drop, swipes, menus and Later sheet, or the conversation page's status actions: read [Status view](docs/rules/status-view.md).
- Conversation-list rendering, grouping, project-index interaction, family or Tab attention, including Home/Shell navigation, Projects and Activity lists, shared list models, catalog projections and their verification fixtures: read the [Sessions rules](packages/LodyKit/Sources/LodyKit/Sessions/AGENTS.md).
- The conversation transcript, turns, header, Tabs, message actions, members, avatars, images or agent marks: read [Conversation](docs/rules/conversation.md).
- The conversation composer, attachments, action bar, merge, the native PR page or usage beside Send: read [Composer and action bar](docs/rules/composer.md).
- @ references, `/` commands, prompt shortcuts in any composer, or Lexical `TextView` marked-text / IME handling: read [Mentions and prompt shortcuts](docs/rules/mentions.md).
- The new-session page, creation options, new-chat Agent Roles, GitHub branches or project groups: read [Create session](docs/rules/create-session.md).
- Settings pages or their caches: read [Settings](docs/rules/settings.md).
- Sending, Steer, the Outbox and queue transfers follow the [cloud runtime](docs/rules/cloud-runtime.md), [composer](docs/rules/composer.md) and [conversation](docs/rules/conversation.md) rules. Commit each input, attachment sources and matching draft handoff together before dispatch. Isolate failed saves and preserve the input until durable handoff or explicit removal. Bind Steer to the observed assistant ID. Persist the complete owner request and revision before submission. Require local runtime support independently of the target machine. Recover uncertain delivery by exact revision without replay. Verify the original queue revision and destination history independently before retiring a transfer. Preserve an edited draft until its versioned save is confirmed or the user resolves it.
- Login, the data runtime, the offscreen WebView and watchdog, the host↔runtime contract, Streams grants or local persistence: read [Cloud runtime](docs/rules/cloud-runtime.md).
- Every writable Meta Streams client must bind its account, gateway, bucket and stream with `bindMetaClient`. Route every Meta append through `stageFlockAppend`, including session creation and settings. Only its queue owns the peer lease. Never persist it, reuse it after uncertain delivery or transfer it to the live replica. See [Peer leases](packages/cloud-runtime/README.md#peer-leases).
- Session document observers that read Loro history must use `LoroHistoryIndex.subscribeDocument`. Update the index before notifying observers, including for batches that only change controls or the queue. Release room listeners before replacing the document.
- For catalog sync, copy only from the same generation’s confirmed revision. Publish and cache a complete revision only after its matching `synced`. Recover gaps with a fresh baseline in the foreground. A heartbeat for the previous revision must never clear a pending refresh. Commit the row changes and their order in one SQLite transaction against the last saved revision, since writes can be coalesced.
- For [catalog projections](packages/cloud-runtime/README.md#catalog-recovery), keep machine invalidation in `MachineRows`. A reconnect or disposal must cancel both scheduled and folded updates. Use `SessionListState.listKey` only for decoded list content. Pending rows can change under the same ID. Storage, settings and Outbox must still see every confirmed revision.
- The Share Extension or its App Group snapshot: read [Share Extension](docs/rules/share-extension.md).
- Push registration, the Notification Service Extension, notification navigation, Live Activities or Home Screen widgets: read [Push notifications](docs/rules/push-notifications.md). Renew widget data only on remote confirmation of its source. Require fresh session presence for running indicators.
- Repository identity, PR marks, the new-chat permission face, creation keyboard handling or the conversation Tab panel: read the [cross-platform rules](../docs/rules/cross-platform.md), shared with Android.

## Two test tiers

- **Tier 1** covers algorithms, policy, protocol, security and recovery in the package test targets. Use XCTest or Swift Testing with deterministic inputs. Keep the protocol vectors and run the tooling tests with `pnpm test`.
- **Tier 2** uses [the self-host driver](apps/ios/verification/e2e/README.md) for all live flows. Require the real signed app, daemon and transport. Keep [offline UIKit smokes](apps/ios/verification/ui/README.md) limited to gestures, keyboard and safe-area geometry, scrolling and transitions.
- Do not recreate `verification/kit/`, standalone Swift test harnesses, hand-written fake services or offline copies of business flows. Missing runtime, network or canary evidence fails the relevant scenario.

## Rust Engine & E2EE Hard Invariants

- **Activation.** For encrypted workspaces complete `pin`, `unlock` and `syncLedger` in order before `setActive`. Require the matching verified security mode before accepting `Ready` or opening remote streams. Unknown modes fail closed. An offline retry must preserve a previously verified local unlock.
- **Background suspension (0xdead10cc).** Drain outstanding work and suspend both Rust `RepoEngine` and `SqliteE2eeStore` before ending the iOS background task. Both must release SQLite WAL locks and `files.lock`, including on the expiration path.
- **Custody (R46 / R31).** Quarantine damaged local pins and deny access. Never infer plaintext or reset identity from corruption. Only confirmed absence of the installation marker during provisioning permits the scoped orphan Keychain KEK cleanup after reinstall. Preserve legacy slots and fail closed on locked, unreadable or mismatched data. Use `RuntimeStorageCleanup` for sign-out and workspace deletion. Never remove the entire `rustRepoDir`, which also holds device identity in `e2ee.sqlite3` and its WAL.
- **Lock scope (R20) and pairing.** Use `E2EELockTarget`. Only logout and account switch can lock all workspaces. Revocation, member removal, explicit lock and ledger rejection must identify the affected workspace and leave every other workspace usable. `e2eeMachineOffer(poll)` is read-only. Approval always requires an explicit user action.
- **Async writes.** After each `await`, recheck the captured `(accountId, workspaceId, generation)` before writing to `WorkspaceCacheVault`, Keychain or notification subkeys, including the results of `exportNotificationKeys`. Discard stale completions.
