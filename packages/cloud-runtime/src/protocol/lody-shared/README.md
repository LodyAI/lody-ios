# Vendored Lody shared modules

These files mirror `packages/shared/src` of the public Lody repository at the
commit and branch in `provenance.json` (from LodyAI/Lody#3063; AGPL-3.0-only; the
fractional index is MIT, see its header). They are byte-for-byte upstream except
the relative import extensions listed per file under `adapt`; formatting is
upstream's, so Prettier ignores this directory.

- `session-input-delivery.ts` and `session-input-vectors.json` carry the host receipt reader and cross-client delivery fixtures. Their entries in `provenance.json` pin the shared commit and the SHA-256 digest of each file.
- `today-outline.ts` — Today’s outline, cross-day subtree moves, and linked undo. Its file entry records the feature commit.
- `status-view/` — `buildStatusViewLayout`, `planStatusViewCommand`, tiers, the
  opened-by tree, the parent rule (`resolveStatusViewParentRowId`) and snooze
  presets, with the golden vectors in `vectors/`. Upstream `meta.ts` is not
  copied: it imports `SessionMeta` from `../schema`, which is not vendored, and
  the runtime projects its own rows (`runtime/status-view.ts`). `index.ts`
  records that as its one non-extension adaptation.
- `pinned-sections.ts`, `vendor/loro-fractional-index.ts` — what they import.

`apps/ios/tests/cloud/status-view.test.mjs` checks every file against its
recorded SHA-256 after undoing the adaptations, and runs both vector files
against these copies. To refresh: copy the same paths from the new upstream
commit, re-apply only the import extensions, and update `provenance.json`.
Never edit the logic here; change it upstream and re-vendor.
