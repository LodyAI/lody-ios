# Upstream E2EE 0.21 browser snapshot

Browser-safe E2EE 0.21 modules (`@lody/e2ee-core`, `@lody/e2ee-client`,
`@lody/client-e2ee`, `@lody/cloud-api`, `@lody/e2ee-machine-sharing`,
`@lody/loro-streams-rpc/e2ee-client`, `@lody/platform`, and E2EE subpaths of
`@lody/shared`) copied verbatim from public Lody commit
[`0108e8abd39d063f2d9319a8faee754ea518c310`](https://github.com/LodyAI/Lody/commit/0108e8abd39d063f2d9319a8faee754ea518c310).

File-level SHA-256 digests and embedded post-quantum WASM digests (ML-DSA-65 and
X-Wing HPKE, both base64-inlined inside `@lody/e2ee-core`) are recorded in
`provenance.json`.

Node-only adapters (`node-custody`, `node-sqlite`, `better-sqlite3`, `sqlite.ts`,
`cloudflare`, `e2ee-node-*`) and React/Electron bindings are excluded. Local
selectors (`entry.ts`, `shared-entry.ts`, `convex-shim.ts`) bridge workspace
imports without adding protocol logic.

Run `node packages/cloud-runtime/scripts/build-upstream-e2ee.mjs` to regenerate
`packages/cloud-runtime/src/runtime/upstream-e2ee.js`. The iOS asset build
verifies the generated module in `--check` mode and rejects any leaked Node or
Electron imports.

## Vector checks

`apps/ios/tests/cloud/e2ee-vendor-vectors.test.mjs` loads the generated bundle and checks it
against byte-identical copies of the shared vectors in `apps/ios/tests/cloud/e2ee-vectors/`
(hashes in `shared-vectors.json`; refresh the copies and hashes together from
`LodyAI/Lody packages/e2ee-core/test/`). The current snapshot (`0108e8ab…`) predates the
exported device-local byte builders (`clientCustodyAad`, `installedEpochKeyHeader`,
`rotationCandidateBindingPrefix`), so the bundle is checked there through the deviceId it
derives, content-v1 and notification-v1. A re-vendor from a newer commit must export those
builders from `entry.ts` as `e2eeInternal`; the test fails until it does and then pins their bytes.
