# Upstream E2EE 0.21 browser snapshot

Browser-safe E2EE 0.21 modules (`@lody/e2ee-core`, `@lody/e2ee-client`,
`@lody/client-e2ee`, `@lody/cloud-api`, `@lody/e2ee-machine-sharing`,
`@lody/loro-streams-rpc/e2ee-client`, `@lody/platform`, and E2EE subpaths of
`@lody/shared`) copied verbatim from public Lody commit
[`ee0c717ea44619031b8a4816a4fa5a767f5ef562`](https://github.com/LodyAI/Lody/commit/ee0c717ea44619031b8a4816a4fa5a767f5ef562).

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
