// Seed a real Electron-format password Recovery Vault (trust.source = "desktop verified ledger")
// and an encrypted Today note against a local --no-seed-e2ee mobile-selfhost-server instance.
for (const key of [
  'http_proxy',
  'https_proxy',
  'all_proxy',
  'no_proxy',
  'HTTP_PROXY',
  'HTTPS_PROXY',
  'ALL_PROXY',
  'NO_PROXY',
]) {
  delete process.env[key];
}

import assert from 'node:assert/strict';
import {
  createCipheriv,
  createDecipheriv,
  randomBytes,
  randomUUID,
} from 'node:crypto';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { parseArgs } from 'node:util';

const lodyRoot = resolve(process.env.LODY_ROOT || process.cwd());
const req = createRequire(join(lodyRoot, 'apps/cli/package.json'));
const { LoroDoc, LoroText } = req('loro-crdt');
const { Flock } = req('@loro-dev/flock-wasm');
const { StreamsCrdt: LoroStreamsCrdt, createLoroDocAdapter } = await import(
  join(lodyRoot, 'apps/cli/node_modules/@loro-dev/streams-crdt/dist/loro.js')
);
const { StreamsCrdt: FlockStreamsCrdt, createFlockAdapter } = await import(
  join(lodyRoot, 'apps/cli/node_modules/@loro-dev/streams-crdt/dist/flock.js')
);
const { Effect, Result, Scope } = await import(
  join(lodyRoot, 'apps/cli/node_modules/effect/dist/index.js')
);
const { makeNodeE2eeCustody } = await import(
  join(lodyRoot, 'packages/e2ee-core/src/adapters/node-custody/index.ts')
);
const { makeStreamsUpdateBinding } = await import(
  join(lodyRoot, 'packages/e2ee-core/src/adapters/loro-streams/index.ts')
);
const { encodeStreamsRoomAdditionalData } = await import(
  join(lodyRoot, 'apps/cli/node_modules/loro-repo/dist/transport/streams.js')
);
const {
  Bytes,
  DEFAULT_PASSWORD_KDF,
  accountUserId,
  hashRecordBytes,
  prepareEpochEnvelope,
  prepareLedgerCommand,
  signGenesisRecord,
  signLedgerRecord,
  verifyLedger,
} = await import(join(lodyRoot, 'packages/e2ee-core/src/protocol/index.ts'));
const { createRecoveryVaultWithPassword } = await import(
  join(lodyRoot, 'packages/e2ee-core/src/internal/recovery/vault.ts')
);
const { makeWorkspaceRecovery, memoryRecoveryEpochKeys } = await import(
  join(lodyRoot, 'packages/e2ee-core/src/index.ts')
);
const { encodeRecoveryVaultCiphertext, decodeRecoveryVaultCiphertext } =
  await import(join(lodyRoot, 'packages/e2ee-core/src/host/recovery-vault.ts'));
const { createLoroStreamUrl, getLoroStreamIdForDocId } = await import(
  join(lodyRoot, 'packages/shared/src/loro-streams-routing.ts')
);

const ok = (result) => {
  if (Result.isFailure(result)) {
    throw new Error(`Result failure: ${JSON.stringify(result.failure)}`);
  }
  return result.success;
};
const hex = (bytes) => Buffer.from(bytes).toString('hex');
const unhex = (s) => new Uint8Array(Buffer.from(s, 'hex'));

const { values } = parseArgs({
  options: {
    'ready-file': { type: 'string' },
    password: { type: 'string' },
    canary: { type: 'string' },
    out: { type: 'string' },
  },
});

const readyPath = values['ready-file'];
assert.ok(readyPath, '--ready-file is required');
const ready = JSON.parse(readFileSync(readyPath, 'utf8'));
const vaultPassword =
  values.password || `electron-vault-pw-${randomBytes(8).toString('hex')}`;
const todayCanary =
  values.canary || `ELECTRON_VAULT_CANARY_${randomBytes(8).toString('hex')}`;
const nowLocal = new Date();
const todayDate = `${nowLocal.getFullYear()}-${String(nowLocal.getMonth() + 1).padStart(2, '0')}-${String(nowLocal.getDate()).padStart(2, '0')}`;

const convexUrl = ready.convexUrl;
const siteUrl = ready.siteUrl;
const streamsUrl = ready.streamsUrl ?? ready.workerUrl;
const { email, password: accountPassword, userId } = ready.testAccount;

const signInRes = await fetch(`${siteUrl}/api/auth/sign-in/email`, {
  method: 'POST',
  headers: { 'content-type': 'application/json' },
  body: JSON.stringify({ email, password: accountPassword }),
});
assert.equal(signInRes.status, 200, `sign-in failed: ${signInRes.status}`);
const signInJson = await signInRes.json();
const jwtRes = await fetch(`${siteUrl}/api/auth/convex/token`, {
  headers: { authorization: `Bearer ${signInJson.token}` },
});
assert.equal(jwtRes.status, 200, `convex token failed: ${jwtRes.status}`);
const { token: convexJwt } = await jwtRes.json();

const convex = async (kind, path, args) => {
  const res = await fetch(`${convexUrl}/api/${kind}`, {
    method: 'POST',
    headers: {
      'content-type': 'application/json',
      authorization: `Bearer ${convexJwt}`,
    },
    body: JSON.stringify({ path, format: 'json', args }),
  });
  const text = await res.text();
  assert.equal(res.status, 200, `RPC ${path} HTTP ${res.status}: ${text}`);
  const parsed = JSON.parse(text);
  assert.equal(parsed.status, 'success', `RPC ${path} failed: ${text}`);
  return parsed.value;
};

const workspaceName = `ElectronVault-${randomBytes(3).toString('hex')}`;
const workspaceSlug = `electron-vault-${randomBytes(4).toString('hex')}`;
const custodyDir = mkdtempSync(join(tmpdir(), 'ios-electron-vault-'));
const wrapKey = randomBytes(32);

try {
  await Effect.runPromise(
    Effect.scoped(
      Effect.gen(function* () {
        const custody = yield* makeNodeE2eeCustody({
          directory: custodyDir,
          wrapper: {
            protection: 'os-keystore',
            wrap: async (value) => {
              const nonce = randomBytes(12);
              const cipher = createCipheriv('aes-256-gcm', wrapKey, nonce);
              return Buffer.concat([
                nonce,
                cipher.update(value),
                cipher.final(),
                cipher.getAuthTag(),
              ]);
            },
            unwrap: async (value) => {
              const decipher = createDecipheriv(
                'aes-256-gcm',
                wrapKey,
                value.subarray(0, 12),
              );
              decipher.setAuthTag(value.subarray(-16));
              return {
                result: Buffer.concat([
                  decipher.update(value.subarray(12, -16)),
                  decipher.final(),
                ]).toString(),
                shouldReEncrypt: false,
              };
            },
          },
        });
        const prepared = yield* custody.prepareDevice();
        const membershipId = ok(Bytes.membershipId(randomBytes(16)));
        const acctUser = ok(accountUserId(userId));
        const initialKeyBytes = randomBytes(32);
        const { genesis, record: genesisRecord } = yield* signGenesisRecord({
          signer: prepared.ledgerSigner,
          initialKey: ok(Bytes.epochKey(initialKeyBytes)),
          membershipId,
          userId: acctUser,
        });
        const owner = yield* custody.retainDevice(genesis, prepared);
        const ownerDeviceId = ok(Bytes.deviceId(owner.deviceId));
        const { credential: ownerCredential, credentialHash } =
          yield* custody.prepareDeviceCredential(genesis, owner.deviceId);
        const created = yield* Effect.promise(() =>
          convex('action', 'e2eeWorkspaces:create', {
            accountId: userId,
            name: workspaceName,
            slug: workspaceSlug,
            requestId: `ev-create-${randomUUID()}`,
            developerMode: true,
            genesisRecordHex: hex(genesisRecord),
            deviceCredentialHash: credentialHash,
          }),
        );
        const workspaceId = String(created.workspaceId);
        const genesisHash = hex(genesis.toBytes());
        const records = [genesisRecord];
        const currentView = () =>
          ok(
            verifyLedger({
              anchor: genesis,
              records,
              checkpoint: {
                head: hashRecordBytes(records.at(-1)),
                length: records.length,
              },
            }),
          );

        const capRec = yield* signLedgerRecord(
          ok(
            prepareLedgerCommand(currentView(), ownerDeviceId, {
              _tag: 'DeclareCapabilities',
              capabilities: [1, 2],
            }),
          ),
          owner.ledgerSigner,
        );
        const capRes = yield* Effect.promise(() =>
          convex('action', 'e2eeWorkspaces:appendRecord', {
            workspaceId,
            requestId: `ev-cap-${randomUUID()}`,
            recordHex: hex(capRec),
          }),
        );
        assert.equal(
          capRes.status,
          'committed',
          `cap append failed: ${JSON.stringify(capRes)}`,
        );
        records.push(capRec);

        const tokenRes = yield* Effect.promise(() =>
          convex('action', 'e2eeContent:contentStreamsToken', {
            workspaceId,
            credential: ownerCredential,
          }),
        );
        const contentToken = String(tokenRes.token);
        const ns = `lody-e2ee:${genesisHash}`;
        const outerScope = yield* Effect.scope;
        const makePeerE2ee = async (resource, model, roomIdObj) => {
          const binding = await Effect.runPromise(
            makeStreamsUpdateBinding({
              genesis,
              resource,
              model,
              writeEpoch: 0,
              signer: owner.ledgerSigner,
              ledger: () => Effect.succeed(currentView()),
              readEpochKey: (epoch) =>
                epoch === 0
                  ? Effect.succeed(ok(Bytes.epochKey(initialKeyBytes)))
                  : Effect.fail(new Error(`bad epoch ${epoch}`)),
            }).pipe(Scope.provide(outerScope)),
          );
          return {
            readPolicy: 'encrypted-only',
            writePolicy: 'encrypt',
            provider: {
              maxSealOverheadBytes: binding.maxSealOverheadBytes,
              seal: async (reqObj) =>
                Effect.runPromise(
                  binding.seal({
                    ...reqObj,
                    additionalData: (header) =>
                      encodeStreamsRoomAdditionalData(
                        ns,
                        roomIdObj,
                        reqObj.additionalData(header),
                      ),
                  }),
                ),
              open: async (reqObj) =>
                Effect.runPromise(
                  binding.open({
                    ...reqObj,
                    additionalData: encodeStreamsRoomAdditionalData(
                      ns,
                      roomIdObj,
                      reqObj.additionalData,
                    ),
                  }),
                ),
            },
          };
        };

        const todayDocId = `today-${encodeURIComponent(userId)}-${todayDate}`;
        const todayStreamUrl = createLoroStreamUrl({
          baseUrl: streamsUrl,
          bucketId: 'lody-ec',
          streamId: getLoroStreamIdForDocId(workspaceId, todayDocId),
        });
        const metaStreamUrl = createLoroStreamUrl({
          baseUrl: streamsUrl,
          bucketId: 'lody-ec',
          streamId: `${workspaceId}:meta`,
        });
        for (const streamUrl of [metaStreamUrl, todayStreamUrl]) {
          const putRes = yield* Effect.promise(() =>
            fetch(streamUrl, {
              method: 'PUT',
              headers: { authorization: `Bearer ${contentToken}` },
            }),
          );
          assert.ok(putRes.ok, `PUT ${streamUrl} failed: ${putRes.status}`);
        }

        const todayDoc = new LoroDoc();
        todayDoc.configTextStyle({ mention: { expand: 'none' } });
        const tree = todayDoc.getTree('outline');
        tree.enableFractionalIndex(4);
        const node = tree.createNode();
        const text = node.data.setContainer('text', new LoroText());
        text.insert(0, todayCanary);
        todayDoc.commit();

        const todayE2ee = yield* Effect.promise(() =>
          makePeerE2ee(`doc:${todayDocId}`, 'loro', {
            kind: 'doc',
            docId: todayDocId,
          }),
        );
        const todayCrdt = new LoroStreamsCrdt({
          streamUrl: todayStreamUrl,
          adapter: createLoroDocAdapter(todayDoc),
          auth: contentToken,
          e2ee: todayE2ee,
        });
        yield* Effect.promise(() => todayCrdt.join());
        const todaySync = yield* Effect.promise(() => todayCrdt.sync());
        assert.equal(
          todaySync.ok,
          true,
          `today sync failed: ${JSON.stringify(todaySync)}`,
        );
        yield* Effect.promise(() => todayCrdt.close());

        const metaFlock = new Flock('seed-electron-meta');
        const metaE2ee = yield* Effect.promise(() =>
          makePeerE2ee('meta', 'flock', { kind: 'meta' }),
        );
        const metaCrdt = new FlockStreamsCrdt({
          streamUrl: metaStreamUrl,
          adapter: createFlockAdapter(metaFlock),
          auth: contentToken,
          e2ee: metaE2ee,
        });
        yield* Effect.promise(() => metaCrdt.join());
        metaFlock.set(['e', todayDocId], true);
        metaFlock.set(['m', todayDocId, 'userId'], userId);
        const metaSync = yield* Effect.promise(() => metaCrdt.sync());
        assert.equal(
          metaSync.ok,
          true,
          `meta sync failed: ${JSON.stringify(metaSync)}`,
        );
        yield* Effect.promise(() => metaCrdt.close());
        metaFlock.free?.();

        const localMap = new Map();
        const localStore = {
          read: (key) => Effect.sync(() => localMap.get(key) ?? null),
          compareAndSwap: (key, _expected, next) =>
            Effect.sync(() => {
              localMap.set(key, new Uint8Array(next));
              return 'Committed';
            }),
          list: (prefix) =>
            Effect.sync(() =>
              [...localMap]
                .filter(([key]) => key.startsWith(prefix))
                .map(([key, value]) => ({ key, value })),
            ),
        };
        const remoteStore = {
          putImmutable: (vaultId, entry) =>
            Effect.promise(() =>
              convex('mutation', 'e2eeRecoveryVault:putImmutable', {
                vaultId,
                entry: encodeRecoveryVaultCiphertext(entry),
              }),
            ).pipe(Effect.asVoid),
          readEntry: (vaultId, entryId) =>
            Effect.promise(() =>
              convex('query', 'e2eeRecoveryVault:readEntry', {
                vaultId,
                entryId,
              }),
            ).pipe(
              Effect.map((dto) =>
                dto ? ok(decodeRecoveryVaultCiphertext(dto)) : null,
              ),
            ),
          readEntries: (vaultId, entryIds) =>
            Effect.promise(() =>
              convex('query', 'e2eeRecoveryVault:readEntries', {
                vaultId,
                entryIds,
              }),
            ).pipe(
              Effect.map((arr) =>
                arr.map((dto) =>
                  dto ? ok(decodeRecoveryVaultCiphertext(dto)) : null,
                ),
              ),
            ),
          readIndex: (vaultId) =>
            Effect.promise(() =>
              convex('query', 'e2eeRecoveryVault:readIndex', { vaultId }),
            ).pipe(
              Effect.map((dto) =>
                dto ? ok(decodeRecoveryVaultCiphertext(dto)) : null,
              ),
            ),
          compareAndSwapIndex: (vaultId, expected, next, referencedEntryIds) =>
            Effect.promise(() =>
              convex('mutation', 'e2eeRecoveryVault:compareAndSwapIndex', {
                vaultId,
                expected,
                next: encodeRecoveryVaultCiphertext(next),
                referencedEntryIds,
              }),
            ).pipe(Effect.map((res) => res.outcome)),
          deleteUnreferenced: (vaultId, entryId) =>
            Effect.promise(() =>
              convex('mutation', 'e2eeRecoveryVault:deleteUnreferenced', {
                vaultId,
                entryId,
              }),
            ).pipe(Effect.asVoid),
        };

        const { vault } = yield* createRecoveryVaultWithPassword({
          locator: siteUrl,
          password: vaultPassword,
          kdf: DEFAULT_PASSWORD_KDF,
          store: remoteStore,
          local: localStore,
        });

        const installed = memoryRecoveryEpochKeys();
        yield* Effect.addFinalizer(() =>
          Effect.sync(() => installed.dispose()),
        );
        yield* installed.saveAndReload(0, ok(Bytes.epochKey(initialKeyBytes)));

        const genesisHashBytes = hashRecordBytes(genesisRecord);
        const workflow = yield* makeWorkspaceRecovery({
          vault,
          local: localStore,
          genesis,
          membershipId,
          personalSigner: owner.ledgerSigner,
          installed,
          ledger: () => Effect.succeed(currentView()),
          trust: {
            source: 'desktop verified ledger',
            genesisRecord,
            head: hex(genesisHashBytes.toBytes()),
            length: 1,
          },
          submitOriginal: (record, registration, evidence) =>
            Effect.gen(function* () {
              const appended = yield* Effect.promise(() =>
                convex('action', 'e2eeWorkspaces:appendRecord', {
                  workspaceId,
                  requestId: `ev-rec-${randomUUID()}`,
                  recordHex: hex(record),
                  ...(registration
                    ? {
                        credentialHash: hex(
                          registration.recoveryCredentialHash,
                        ),
                      }
                    : {}),
                  ...(evidence ? { evidenceHex: hex(evidence) } : {}),
                }),
              );
              if (appended.status === 'conflict') {
                return { outcome: 'Conflict', record };
              }
              assert.equal(
                appended.status,
                'committed',
                `recovery append failed: ${JSON.stringify(appended)}`,
              );
              records.push(record);
              if (registration) {
                const view = currentView();
                const recoveryDevices = [
                  ...view.inspectState().devices.entries(),
                ].filter(([, d]) => d.kind === 'recovery');
                for (const [recIdHex] of recoveryDevices) {
                  const envelope = yield* prepareEpochEnvelope({
                    context: {
                      genesis,
                      epoch: ok(Bytes.epochNumber(0)),
                      sender: ownerDeviceId,
                      recipient: ok(Bytes.deviceId(unhex(recIdHex))),
                    },
                    key: ok(Bytes.epochKey(initialKeyBytes)),
                    signer: owner.ledgerSigner,
                    ledger: () => Effect.succeed(view),
                  });
                  yield* Effect.promise(() =>
                    convex('mutation', 'e2eeMailbox:put', {
                      workspaceId,
                      credential: ownerCredential,
                      id: `0000${randomBytes(14).toString('hex')}`,
                      frameHex: hex(envelope),
                    }),
                  );
                }
              }
              return { outcome: 'Committed', record };
            }),
          fetchCurrentEnvelope: (_recipient, epoch, _identity, credential) =>
            Effect.promise(async () => {
              const res = await convex('query', 'e2eeMailbox:fetch', {
                workspaceId,
                credential: hex(credential),
                epoch,
                cursor: null,
                limit: 16,
              });
              const items = Array.isArray(res?.items) ? res.items : [];
              if (items.length === 0) return { pending: true };
              const first = items[0];
              return {
                sender: ok(Bytes.deviceId(unhex(first.sender))),
                frame: unhex(first.frameHex),
              };
            }),
        });
        const setupResult = yield* workflow.setup();
        assert.equal(
          setupResult.outcome,
          'Committed',
          `setup failed: ${JSON.stringify(setupResult)}`,
        );

        const output = {
          workspaceId,
          workspaceName,
          vaultId: vault.vaultId,
          locator: siteUrl,
          trustSource: 'desktop verified ledger',
          password: vaultPassword,
          canary: todayCanary,
          todayDate,
          userId,
        };
        if (values.out) {
          writeFileSync(
            values.out,
            JSON.stringify(output, null, 2) + '\n',
            'utf8',
          );
        }
        console.log(JSON.stringify(output));
      }),
    ),
  );
} finally {
  rmSync(custodyDir, { recursive: true, force: true });
}
