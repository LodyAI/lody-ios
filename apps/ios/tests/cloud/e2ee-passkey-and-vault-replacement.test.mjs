import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import test from 'node:test';
import { Effect, Layer } from 'effect';
import { createE2eeManagementController } from '../../../../packages/cloud-runtime/src/runtime/e2ee-management.ts';
import { createE2eeMemberService } from '../../../../packages/cloud-runtime/src/runtime/e2ee-members.ts';
import { createE2eeOnboardingController } from '../../../../packages/cloud-runtime/src/runtime/e2ee-onboarding.ts';
import {
  createCloudRecoveryVaultStore,
  createCustodyRecoveryVaultLocalStore,
  makeHostPasskeyPort,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-recovery-vault.ts';
import {
  E2eeSessionController,
  base64ToBytes,
  bytesToBase64,
  bytesToHex,
  hexToBytes,
  loadUpstreamE2ee,
  readFreshEpochKey,
} from '../../../../packages/cloud-runtime/src/runtime/e2ee-session.ts';

function sha256Hex(str) {
  return createHash('sha256').update(str, 'utf8').digest('hex');
}

function makePasskeySimulator({
  available = true,
  prfEnabled = true,
  userVerified = true,
  cancelNext = false,
} = {}) {
  const credentials = new Map(); // credentialId -> { userHandleBase64, prfSecret }
  let counter = 0;
  let shouldCancel = cancelNext;

  return {
    credentials,
    setCancelNext(v) {
      shouldCancel = v;
    },
    async handle(params) {
      if (params.operation === 'available') {
        return { ok: true, available };
      }
      if (!available) {
        return { ok: false, errorCode: 'e2ee_recovery_prf-unavailable' };
      }
      if (shouldCancel) {
        shouldCancel = false;
        return { ok: false, errorCode: 'e2ee_passkey_cancelled' };
      }
      assert.equal(params.rpId, 'lody.ai');
      // Existing vaults depend on this exact 29-byte input, whatever its length.
      assert.equal(
        Buffer.from(params.prfInputBase64, 'base64').toString('utf8'),
        'lody-e2ee/vault-v1/prf-input\0',
      );
      if (params.operation === 'register') {
        counter += 1;
        const credentialId = Buffer.from(
          crypto.getRandomValues(new Uint8Array(16)),
        ).toString('base64url');
        const prfSecret = crypto.getRandomValues(new Uint8Array(32));
        credentials.set(credentialId, {
          userHandleBase64: params.userHandleBase64,
          prfSecret,
        });
        return {
          ok: true,
          credentialId,
          prfEnabled,
        };
      }
      if (params.operation === 'authenticate') {
        const allow = params.allowCredentialIds ?? [];
        let chosenId = allow[0];
        if (!chosenId) {
          // Discoverable: pick the active primary credential.
          chosenId = [...credentials.keys()][0];
        }
        const entry = chosenId ? credentials.get(chosenId) : undefined;
        if (!entry) {
          return { ok: false, errorCode: 'e2ee_passkey_failed' };
        }
        const prfOutput = createHash('sha256')
          .update(entry.prfSecret)
          .update(base64ToBytes(params.prfInputBase64))
          .digest();
        return {
          ok: true,
          credentialId: chosenId,
          userHandleBase64: entry.userHandleBase64,
          userVerified,
          prfFirstBase64: bytesToBase64(new Uint8Array(prfOutput)),
        };
      }
      return { ok: false, errorCode: 'e2ee_passkey_failed' };
    },
  };
}

function makeFullCloudEnv(accountId, upstream) {
  const hashRecord = (hexStr) =>
    bytesToHex(
      upstream.e2eeProtocol.hashRecordBytes(hexToBytes(hexStr)).toBytes(),
    );
  const workspaces = new Map();
  const mailboxes = new Map();
  const credentialOwners = new Map();
  const vaultEntries = new Map();
  const vaultIndexes = new Map();
  const securityEvents = [];
  const convexCalls = [];
  const memberOffers = new Map(); // token -> offer
  const memberRequests = new Map(); // requestId -> request
  const appendRequests = new Map(); // workspace:requestId -> exact original
  let appendFault = null;
  let historyOverride = null;
  let securityEventsDisabled = false;
  let currentVaultId = null;
  let replacingVaultId = null;
  let wsCounter = 0;

  function digestDto(dto) {
    const decoded = upstream.e2eeHost.decodeRecoveryVaultCiphertext(dto);
    if (decoded._tag !== 'Success') throw new Error('invalid dto');
    return upstream.e2eeProtocol.vaultCiphertextDigest(decoded.success);
  }

  function makeDeviceBridge(passkeySim) {
    const custody = new Map();
    const events = [];
    const bridge = {
      custody,
      events,
      emitState(ev) {
        events.push(ev);
      },
      async custodyCall(params) {
        if (params.operation === 'getOrCreateKek') {
          const k = `kek:${params.accountId}`;
          if (!custody.has(k)) {
            custody.set(
              k,
              bytesToBase64(crypto.getRandomValues(new Uint8Array(32))),
            );
          }
          return { ok: true, keyBase64: custody.get(k) };
        }
        const slotKey = `slot:${params.accountId}:${params.workspaceId ?? 'acct'}:${params.slot}`;
        if (params.operation === 'readSlot') {
          const data = custody.get(slotKey);
          return data ? { ok: true, dataBase64: data } : { ok: false };
        }
        if (params.operation === 'writeSlot') {
          custody.set(slotKey, params.dataBase64);
          return { ok: true };
        }
        if (params.operation === 'deleteSlot') {
          custody.delete(slotKey);
          return { ok: true };
        }
        if (params.operation === 'clearScope') {
          const prefix = `slot:${params.accountId}:${params.workspaceId ? `${params.workspaceId}:` : ''}`;
          for (const k of custody.keys()) {
            if (k.startsWith(prefix)) custody.delete(k);
          }
          return { ok: true };
        }
        return { ok: false };
      },
      async passkey(params) {
        if (!passkeySim) {
          return { ok: false, errorCode: 'e2ee_recovery_prf-unavailable' };
        }
        return passkeySim.handle(params);
      },
      async cloud(params) {
        const { path, args } = params;
        convexCalls.push({ path, args });

        if (path === 'accountSecurityEvents:list') {
          if (securityEventsDisabled) {
            return { ok: false, errorCode: 'account_security_disabled' };
          }
          assert.equal(typeof args.limit, 'number');
          return { ok: true, value: { events: [...securityEvents] } };
        }

        if (path === 'e2eeRecoveryVault:hasAccountVault') {
          return { ok: true, value: { exists: currentVaultId !== null } };
        }
        if (path === 'e2eeRecoveryVault:replacementState') {
          return {
            ok: true,
            value: { current: currentVaultId, replacing: replacingVaultId },
          };
        }
        if (path === 'e2eeRecoveryVault:reserveReplacementVault') {
          assert.equal(typeof args.vaultId, 'string');
          assert.equal(replacingVaultId, null);
          replacingVaultId = args.vaultId;
          securityEvents.push({
            kind: 'vault_replacement_reserved',
            occurredAt: Date.now(),
          });
          return { ok: true, value: { ok: true } };
        }
        if (path === 'e2eeRecoveryVault:finishReplacement') {
          assert.equal(args.oldVaultId, currentVaultId);
          assert.equal(args.newVaultId, replacingVaultId);
          currentVaultId = args.newVaultId;
          replacingVaultId = null;
          securityEvents.push({
            kind: 'vault_replacement_finished',
            occurredAt: Date.now(),
          });
          return { ok: true, value: { ok: true } };
        }
        if (path === 'e2eeRecoveryVault:abandonReplacement') {
          assert.equal(args.vaultId, replacingVaultId);
          replacingVaultId = null;
          return { ok: true, value: { ok: true } };
        }
        if (path === 'e2eeRecoveryVault:putImmutable') {
          const key = `${args.vaultId}:${args.entry.entryId}`;
          const existing = vaultEntries.get(key);
          if (existing) {
            if (
              existing.ciphertext !== args.entry.ciphertext ||
              existing.revision !== args.entry.revision
            ) {
              return { ok: false, errorCode: 'e2ee_recovery_conflict' };
            }
            return { ok: true, value: { ok: true } };
          }
          vaultEntries.set(key, { ...args.entry });
          if (currentVaultId === null && replacingVaultId === null) {
            currentVaultId = args.vaultId;
          }
          return { ok: true, value: { ok: true } };
        }
        if (path === 'e2eeRecoveryVault:readEntry') {
          const key = `${args.vaultId}:${args.entryId}`;
          return { ok: true, value: vaultEntries.get(key) ?? null };
        }
        if (path === 'e2eeRecoveryVault:readEntries') {
          const rows = args.entryIds.map(
            (id) => vaultEntries.get(`${args.vaultId}:${id}`) ?? null,
          );
          return { ok: true, value: rows };
        }
        if (path === 'e2eeRecoveryVault:readIndex') {
          const idx = vaultIndexes.get(args.vaultId);
          return { ok: true, value: idx ? idx.dto : null };
        }
        if (path === 'e2eeRecoveryVault:compareAndSwapIndex') {
          const idx = vaultIndexes.get(args.vaultId) ?? null;
          if (args.expected === null) {
            if (idx !== null) {
              return { ok: true, value: { outcome: 'Conflict' } };
            }
          } else {
            if (
              !idx ||
              idx.dto.revision !== args.expected.revision ||
              idx.digest !== args.expected.digest
            ) {
              return { ok: true, value: { outcome: 'Conflict' } };
            }
          }
          vaultIndexes.set(args.vaultId, {
            dto: { ...args.next },
            digest: digestDto(args.next),
            referenced: new Set(args.referencedEntryIds ?? []),
          });
          if (currentVaultId === null && replacingVaultId === null) {
            currentVaultId = args.vaultId;
          }
          return { ok: true, value: { outcome: 'Committed' } };
        }
        if (path === 'e2eeRecoveryVault:deleteUnreferenced') {
          const idx = vaultIndexes.get(args.vaultId);
          if (
            !idx ||
            idx.dto.revision !== args.expectedIndex.revision ||
            idx.digest !== args.expectedIndex.digest
          ) {
            return { ok: false, errorCode: 'e2ee_recovery_conflict' };
          }
          if (!idx.referenced.has(args.entryId)) {
            vaultEntries.delete(`${args.vaultId}:${args.entryId}`);
          }
          return { ok: true, value: { ok: true } };
        }

        // ---- Workspace / Ledger / Mailbox endpoints ----
        if (path === 'e2eeWorkspaces:create') {
          wsCounter += 1;
          const wsId = `ws-e2ee-${wsCounter}`;
          const genesisBytes = hexToBytes(args.genesisRecordHex);
          const genesisHash = hashRecord(args.genesisRecordHex);
          const verified = upstream.e2eeProtocol.verifyLedger({
            anchor: upstream.e2eeProtocol.Bytes.genesisHash(
              hexToBytes(genesisHash),
            ).success,
            records: [genesisBytes],
            checkpoint: {
              head: upstream.e2eeProtocol.hashRecordBytes(genesisBytes),
              length: 1,
            },
          });
          const ownerDev =
            verified._tag === 'Success'
              ? [...verified.success.inspectState().devices.keys()][0]
              : args.ownerDeviceId;
          workspaces.set(wsId, {
            id: wsId,
            name: args.name,
            genesisHash,
            records: [args.genesisRecordHex],
          });
          const credHash = args.deviceCredentialHash ?? args.credentialHash;
          if (credHash && ownerDev) {
            credentialOwners.set(`${wsId}:${credHash}`, ownerDev);
          }
          return {
            ok: true,
            value: { workspaceId: wsId, genesisHash },
          };
        }
        if (path === 'e2eeMembers:workspaces') {
          return {
            ok: true,
            value: [...workspaces.values()].map((w) => ({
              workspaceId: w.id,
              name: w.name,
              genesisHash: w.genesisHash,
            })),
          };
        }
        if (path === 'e2eeWorkspaces:history') {
          if (historyOverride) {
            return historyOverride(args);
          }
          const ws = workspaces.get(args.workspaceId);
          if (!ws) return { ok: false, errorCode: 'not_found' };
          if (args.credential) {
            const credHash = createHash('sha256')
              .update(hexToBytes(args.credential))
              .digest('hex');
            if (!credentialOwners.has(`${ws.id}:${credHash}`)) {
              return { ok: false, errorCode: 'e2ee_device_unauthorized' };
            }
          }
          const headHash = hashRecord(ws.records.at(-1));
          return {
            ok: true,
            value: {
              genesisHash: ws.genesisHash,
              recordsHex: [...ws.records],
              nextCursor: null,
              checkpoint: { headHash, length: ws.records.length },
            },
          };
        }
        if (path === 'e2eeWorkspaces:appendRecord') {
          const ws = workspaces.get(args.workspaceId);
          if (!ws) return { ok: false, errorCode: 'not_found' };
          const fault = appendFault;
          appendFault = null;
          if (fault === 'not-sent') {
            return { ok: false, errorCode: 'e2ee_cloud_unavailable' };
          }
          // The service answers an exact resend with the outcome it stored, and
          // refuses the same request with another credential.
          const { signerCredential: _signer, ...original } = args;
          const requestKey = `${args.workspaceId}:${args.requestId}`;
          const prior = appendRequests.get(requestKey);
          if (prior) {
            return prior === JSON.stringify(original)
              ? { ok: true, value: { status: 'committed' } }
              : { ok: false, errorCode: 'e2ee_request_conflict' };
          }
          // Enforce strict head continuity just like real Convex!
          const decoded = upstream.e2eeProtocol.decodeRecord(
            hexToBytes(args.recordHex),
          );
          if (decoded._tag === 'Success') {
            const parent = decoded.success.body.previousHash;
            if (
              parent &&
              bytesToHex(parent.toBytes()) !== hashRecord(ws.records.at(-1))
            ) {
              return { ok: false, errorCode: 'e2ee_unauthorized_transition' };
            }
          }
          ws.records.push(args.recordHex);
          appendRequests.set(requestKey, JSON.stringify(original));
          if (args.credentialHash) {
            let admittedDev = 'admitted-device';
            if (
              decoded._tag === 'Success' &&
              decoded.success.body.type === 'ordinary'
            ) {
              if (decoded.success.body.operation.type === 'admitDevice') {
                admittedDev = bytesToHex(
                  upstream.e2eeProtocol.deviceIdOf(
                    decoded.success.body.operation.keyBundle,
                  ),
                );
              } else if (
                decoded.success.body.operation.type === 'admitMember'
              ) {
                admittedDev = bytesToHex(
                  upstream.e2eeProtocol.deviceIdOf(
                    decoded.success.body.operation.request.keyBundle,
                  ),
                );
              }
            }
            credentialOwners.set(
              `${ws.id}:${args.credentialHash}`,
              admittedDev,
            );
          }
          if (fault === 'reply-lost') {
            return { ok: false, errorCode: 'e2ee_cloud_unavailable' };
          }
          return {
            ok: true,
            value: { status: 'committed', position: ws.records.length - 1 },
          };
        }
        if (path === 'e2eeMailbox:put') {
          assert.equal(typeof args.id, 'string');
          assert.equal(typeof args.workspaceId, 'string');
          assert.equal(typeof args.credential, 'string');
          assert.equal(typeof args.frameHex, 'string');
          const senderHash = createHash('sha256')
            .update(hexToBytes(args.credential))
            .digest('hex');
          const senderDeviceId =
            credentialOwners.get(`${args.workspaceId}:${senderHash}`) ??
            'unknown-sender';
          const routingRes = upstream.e2eeProtocol.envelopeRouting(
            hexToBytes(args.frameHex),
          );
          if (routingRes._tag !== 'Success') {
            return { ok: false, errorCode: 'e2ee_mailbox_put_invalid_frame' };
          }
          const recipientHex = routingRes.success.recipient.toLowerCase();
          const epoch = routingRes.success.epoch;
          const k = `${args.workspaceId}:${recipientHex}:${epoch}`;
          const list = mailboxes.get(k) ?? [];
          list.push({
            id: args.id,
            sender: senderDeviceId,
            senderDeviceId,
            recipientDeviceId: recipientHex,
            epoch,
            frameHex: args.frameHex,
          });
          mailboxes.set(k, list);
          return { ok: true, value: { ok: true } };
        }
        if (path === 'e2eeMailbox:fetch') {
          const credHash = createHash('sha256')
            .update(hexToBytes(args.credential))
            .digest('hex');
          const recipient =
            credentialOwners.get(`${args.workspaceId}:${credHash}`) ?? '';
          const k = `${args.workspaceId}:${recipient.toLowerCase()}:${args.epoch}`;
          return {
            ok: true,
            value: { items: mailboxes.get(k) ?? [], nextCursor: null },
          };
        }
        if (path === 'e2eeWorkspaces:reportDeviceProfile') {
          return { ok: true, value: { ok: true } };
        }
        if (path === 'e2eeMailbox:reportInstallation') {
          return { ok: true, value: { ok: true } };
        }
        if (path === 'e2eeMembers:createInvitation') {
          memberOffers.set(args.offer.token, args.offer);
          return { ok: true, value: { ok: true } };
        }
        if (path === 'e2eeMembers:preview') {
          const offer = memberOffers.get(args.token);
          return offer
            ? { ok: true, value: { status: 'available', offer } }
            : { ok: true, value: { status: 'unavailable' } };
        }
        if (path === 'e2eeMembers:submit') {
          const offer = memberOffers.get(args.token);
          const decodedPkg = upstream.e2eeMember.decodeMemberKeyPackage(
            args.keyPackageHex,
          );
          const requestId = bytesToHex(decodedPkg.request.requestId.toBytes());
          memberRequests.set(requestId, {
            requestId,
            workspaceId: offer.workspaceId,
            offer,
            keyPackageHex: args.keyPackageHex,
            requestMac: args.requestMac,
            status: 'pending',
          });
          return { ok: true, value: { requestId, state: 'pending' } };
        }
        if (path === 'e2eeMembers:read') {
          const req = memberRequests.get(args.requestId);
          return req
            ? { ok: true, value: req }
            : { ok: false, errorCode: 'not_found' };
        }

        // A rotation that stages its keys first; the recovery vault is what delivers them here.
        if (path === 'e2eeEpochStaging:stageGroup') {
          return { ok: true, value: { ok: true, group: args.group } };
        }
        if (path === 'e2eeEpochStaging:readGroup') {
          return { ok: true, value: null };
        }

        // ---- Secondary P2 endpoints ----
        if (path === 'e2eeMembers:revoke') {
          assert.equal(typeof args.workspaceId, 'string');
          assert.equal(typeof args.credential, 'string');
          assert.equal(typeof args.token, 'string');
          return { ok: true, value: { revoked: true } };
        }
        if (path === 'e2eeMembers:retire') {
          assert.equal(typeof args.token, 'string');
          assert.equal(typeof args.keyPackageHex, 'string');
          return { ok: true, value: { state: 'cancelled' } };
        }
        if (path === 'e2eeAccountPairing:pending') {
          assert.deepEqual(args, {});
          return {
            ok: true,
            value: [
              {
                requestId: 'req-pair-1',
                status: 'pending',
                deviceName: 'MacBook Pro',
                approximateLocation: 'San Francisco, US',
                requestedAt: 1700000000000,
                expiresAt: 1700000600000,
              },
              {
                requestId: 'req-pair-2',
                status: 'expired',
                deviceName: 'Old iPad',
                approximateLocation: null,
                requestedAt: 1699990000000,
                expiresAt: 1699990600000,
              },
            ],
          };
        }

        return { ok: false, errorCode: `unhandled_${path}` };
      },
    };
    return {
      ...bridge,
      custody: bridge.custodyCall,
      rawCustody: custody,
    };
  }

  return {
    makeDeviceBridge,
    convexCalls,
    securityEvents,
    setSecurityEventsDisabled(v) {
      securityEventsDisabled = v;
    },
    getVaultState() {
      return { current: currentVaultId, replacing: replacingVaultId };
    },
    setReplacingVault(vaultId) {
      replacingVaultId = vaultId;
    },
    /** The next ledger record: 'not-sent' or 'reply-lost'. */
    failNextAppend(kind) {
      appendFault = kind;
    },
    setHistoryOverride(fn) {
      historyOverride = fn;
    },
    dropDeliveredKeys(epoch) {
      for (const key of mailboxes.keys())
        if (key.endsWith(`:${epoch}`)) mailboxes.delete(key);
    },
  };
}

test('Passkey PRF bidirectional interop (iOS <-> Web/Desktop), UV rejection, cancellation, iOS < 18 fallback', async () => {
  const upstream = await loadUpstreamE2ee();
  const accountId = 'k97passkey00001';
  const env = makeFullCloudEnv(accountId, upstream);
  const passkeySim = makePasskeySimulator({ available: true });

  // Device A (iOS): creates workspace + Passkey PRF recovery vault.
  const bridgeA = env.makeDeviceBridge(passkeySim);
  const sessionA = new E2eeSessionController(bridgeA);
  sessionA.setServiceLocator('https://lody.ai');
  const onboardingA = createE2eeOnboardingController({
    session: sessionA,
    bridge: bridgeA,
    getAccountId: () => accountId,
  });
  const mgmtA = createE2eeManagementController({
    session: sessionA,
    bridge: bridgeA,
    getAccountId: () => accountId,
  });

  const created = await onboardingA.handlers.e2eeCreateWorkspace({
    name: 'Passkey Vault WS',
    recoveryPassword: 'test-recovery-password',
  });
  assert.ok(created.workspaceId);

  const planBefore = await mgmtA.handlers.e2eeRecovery({
    operation: 'vaultPlan',
    workspaceId: created.workspaceId,
  });
  assert.equal(planBefore.ok, true);
  assert.equal(planBefore.vaultPlan?.passkeySupported, true);
  assert.equal(planBefore.vaultPlan?.hasVault, false);

  const setupRes = await mgmtA.handlers.e2eeRecovery({
    operation: 'vaultSetup',
    workspaceId: created.workspaceId,
    method: 'passkey',
    passkeyLabel: 'iPhone 16 Pro',
  });
  assert.equal(setupRes.ok, true, JSON.stringify(setupRes));

  // List / Add / Remove passkey on the vault via Passkey unlock.
  const listed1 = await mgmtA.handlers.e2eeRecovery({
    operation: 'vaultListPasskeys',
    method: 'passkey',
  });
  assert.equal(listed1.ok, true);
  assert.equal(listed1.passkeys?.length, 1);
  assert.equal(listed1.passkeys?.[0]?.label, 'iPhone 16 Pro');

  const added = await mgmtA.handlers.e2eeRecovery({
    operation: 'vaultAddPasskey',
    method: 'passkey',
    passkeyLabel: 'iPad Pro',
  });
  assert.equal(added.ok, true);
  assert.equal(added.passkeys?.length, 2);

  const removed = await mgmtA.handlers.e2eeRecovery({
    operation: 'vaultRemovePasskey',
    method: 'passkey',
    entryId: added.passkeys?.[1]?.entryId,
  });
  assert.equal(removed.ok, true);
  assert.equal(removed.passkeys?.length, 1);

  // Removing the last way in would lock the backup for good.
  const lastPasskey = await mgmtA.handlers.e2eeRecovery({
    operation: 'vaultRemovePasskey',
    method: 'passkey',
    entryId: removed.passkeys?.[0]?.entryId,
  });
  assert.equal(lastPasskey.ok, false);
  assert.equal(lastPasskey.errorCode, 'e2ee_recovery_last_method');

  // Web/Desktop restores the iOS-created Passkey vault directly via upstream primitives.
  const webBridge = env.makeDeviceBridge(passkeySim);
  const webStore = createCloudRecoveryVaultStore(webBridge, upstream);
  const webLocal = createCustodyRecoveryVaultLocalStore(webBridge, accountId);
  const webLayer = upstream.e2eeCore.RecoveryVaults.layer.pipe(
    Layer.provideMerge(
      Layer.mergeAll(
        Layer.succeed(upstream.e2eeServices.RecoveryVaultStore, webStore),
        Layer.succeed(upstream.e2eeServices.RecoveryVaultLocalStore, webLocal),
      ),
    ),
  );
  const webPort = makeHostPasskeyPort(webBridge, upstream);
  const webOpenedRefs = await Effect.runPromise(
    Effect.scoped(
      Effect.gen(function* () {
        const vaults = yield* upstream.e2eeCore.RecoveryVaults;
        const vault = yield* upstream.e2eePasskeyUnlock.unlockVaultWithPasskey({
          port: webPort,
          open: ({ vaultId, credential }) =>
            vaults.openWithPasskey({
              vaultId,
              locator: 'https://lody.ai',
              credential,
            }),
        });
        return yield* upstream.e2eeRecoveryRestore.listVaultWorkspaces(vault);
      }).pipe(Effect.provide(webLayer)),
    ),
  );
  assert.equal(webOpenedRefs.length, 1);

  // Device B (fresh iOS device): restores workspace using Passkey PRF.
  const bridgeB = env.makeDeviceBridge(passkeySim);
  const sessionB = new E2eeSessionController(bridgeB);
  sessionB.setServiceLocator('https://lody.ai');
  const mgmtB = createE2eeManagementController({
    session: sessionB,
    bridge: bridgeB,
    getAccountId: () => accountId,
  });
  // This device has no local summary: with no file and no password on the vault, a
  // passkey is the only way it can have been created (web reads it the same way).
  const planB = await mgmtB.handlers.e2eeRecovery({ operation: 'vaultPlan' });
  assert.equal(planB.vaultPlan?.hasVault, true);
  assert.equal(planB.vaultPlan?.hasPassword, false);
  assert.equal(planB.vaultPlan?.hasFile, false);
  assert.equal(planB.vaultPlan?.passkeyCount, 1);

  // A method the vault was never given reports `missing`, which the app explains.
  const wrongMethod = await mgmtB.handlers.e2eeRecovery({
    operation: 'vaultRestore',
    method: 'password',
    password: 'never set on this vault',
  });
  assert.equal(wrongMethod.ok, false);
  assert.equal(wrongMethod.errorCode, 'e2ee_recovery_missing');

  // The vault opens but holds no backup of the requested workspace.
  const other = await onboardingA.handlers.e2eeCreateWorkspace({
    name: 'Never backed up',
    recoveryPassword: 'test-recovery-password',
  });
  const notBackedUp = await mgmtB.handlers.e2eeRecovery({
    operation: 'vaultRestore',
    workspaceId: other.workspaceId,
    method: 'passkey',
  });
  assert.equal(notBackedUp.ok, false);
  assert.equal(notBackedUp.errorCode, 'e2ee_recovery_workspace_not_backed_up');

  const restoreRes = await mgmtB.handlers.e2eeRecovery({
    operation: 'vaultRestore',
    method: 'passkey',
  });
  assert.equal(restoreRes.ok, true);
  assert.deepEqual(restoreRes.restoredWorkspaceIds, [created.workspaceId]);
  assert.equal(sessionB.getStatus(created.workspaceId).state, 'unlocked');

  // Cancelled passkey prompt -> e2ee_passkey_cancelled
  passkeySim.setCancelNext(true);
  const cancelled = await mgmtB.handlers.e2eeRecovery({
    operation: 'vaultListPasskeys',
    method: 'passkey',
  });
  assert.equal(cancelled.ok, false);
  assert.equal(cancelled.errorCode, 'e2ee_passkey_cancelled');

  // userVerified: false -> MUST be rejected by upstream verifiedPasskeyPrf
  const unverifiedSim = makePasskeySimulator({
    available: true,
    userVerified: false,
  });
  for (const [k, v] of passkeySim.credentials) {
    unverifiedSim.credentials.set(k, v);
  }
  const bridgeUnverified = env.makeDeviceBridge(unverifiedSim);
  const sessionUnverified = new E2eeSessionController(bridgeUnverified);
  sessionUnverified.setServiceLocator('https://lody.ai');
  const mgmtUnverified = createE2eeManagementController({
    session: sessionUnverified,
    bridge: bridgeUnverified,
    getAccountId: () => accountId,
  });
  const uvRejected = await mgmtUnverified.handlers.e2eeRecovery({
    operation: 'vaultListPasskeys',
    method: 'passkey',
  });
  assert.equal(uvRejected.ok, false);
  assert.notEqual(uvRejected.errorCode, undefined);

  // iOS < 18 fallback: available === false, register/authenticate fail closed with e2ee_recovery_prf-unavailable
  const oldIosSim = makePasskeySimulator({ available: false });
  const bridgeOldIos = env.makeDeviceBridge(oldIosSim);
  const sessionOldIos = new E2eeSessionController(bridgeOldIos);
  sessionOldIos.setServiceLocator('https://lody.ai');
  const mgmtOldIos = createE2eeManagementController({
    session: sessionOldIos,
    bridge: bridgeOldIos,
    getAccountId: () => accountId,
  });
  const oldPlan = await mgmtOldIos.handlers.e2eeRecovery({
    operation: 'vaultPlan',
  });
  assert.equal(oldPlan.ok, true);
  assert.equal(oldPlan.vaultPlan?.passkeySupported, false);
  const oldRestore = await mgmtOldIos.handlers.e2eeRecovery({
    operation: 'vaultRestore',
    method: 'passkey',
  });
  assert.equal(oldRestore.ok, false);
  assert.equal(oldRestore.errorCode, 'e2ee_recovery_prf-unavailable');
});

test('every unlock method can be added to an existing backup, and each one opens it', async () => {
  const upstream = await loadUpstreamE2ee();
  const accountId = 'k97methds000001';
  const env = makeFullCloudEnv(accountId, upstream);
  const passkeySim = makePasskeySimulator({ available: true });
  const makeDevice = () => {
    const bridge = env.makeDeviceBridge(passkeySim);
    const session = new E2eeSessionController(bridge);
    session.setServiceLocator('https://lody.ai');
    const deps = { session, bridge, getAccountId: () => accountId };
    return {
      bridge,
      session,
      onboarding: createE2eeOnboardingController(deps).handlers,
      recover: createE2eeManagementController(deps).handlers.e2eeRecovery,
    };
  };
  const phone = makeDevice();
  const { workspaceId } = await phone.onboarding.e2eeCreateWorkspace({
    name: 'Methods WS',
    recoveryPassword: 'test-recovery-password',
  });
  const password = 'first-password-1234';
  const setup = await phone.recover({
    operation: 'vaultSetup',
    workspaceId,
    method: 'password',
    password,
  });
  assert.equal(setup.ok, true, JSON.stringify(setup));

  // The only method cannot be removed.
  const unlock = { method: 'password', password };
  const onlyMethod = await phone.recover({
    operation: 'vaultRemovePassword',
    ...unlock,
  });
  assert.equal(onlyMethod.ok, false);
  assert.equal(onlyMethod.errorCode, 'e2ee_recovery_last_method');

  // A file is saved once; a second one would need a replacement.
  const files = [];
  phone.bridge.saveFile = async (saving) => {
    files.push(saving);
    return { ok: true };
  };
  const saved = await phone.recover({ operation: 'vaultSaveFile', ...unlock });
  assert.deepEqual(saved, { ok: true });
  assert.match(files[0].fileName, /\.lodyrecovery$/);
  const again = await phone.recover({ operation: 'vaultSaveFile', ...unlock });
  assert.equal(again.errorCode, 'e2ee_recovery_file_exists');
  assert.equal(files.length, 1);

  // The file proves ownership for changing a password, and the old one stops working.
  const file = { method: 'file', fileBase64: files[0].dataBase64 };
  const short = await phone.recover({
    operation: 'vaultSetPassword',
    ...file,
    newPassword: 'short',
  });
  assert.equal(short.errorCode, 'e2ee_recovery_invalid_input');
  const changed = await phone.recover({
    operation: 'vaultSetPassword',
    ...file,
    newPassword: 'second-password-1234',
  });
  assert.equal(changed.ok, true, JSON.stringify(changed));
  const oldPassword = await phone.recover({
    operation: 'vaultListPasskeys',
    ...unlock,
  });
  assert.equal(oldPassword.ok, false);

  // Another device has no local record: neither the workspace nor a passkey is confirmed.
  const other = makeDevice();
  const unseen = (await other.recover({ operation: 'vaultPlan' })).vaultPlan;
  assert.equal(unseen.hasFile, true);
  assert.equal(unseen.hasPassword, true);
  assert.equal(unseen.passkeyCount, 0);
  assert.equal(unseen.passkeyUnconfirmed, true);
  assert.equal(unseen.workspaces[0].backedUp, false);

  const own = (await phone.recover({ operation: 'vaultPlan', workspaceId }))
    .vaultPlan;
  assert.equal(own.passkeyUnconfirmed, false);
  assert.equal(own.workspaces[0].backedUp, true);

  const removed = await phone.recover({
    operation: 'vaultRemovePassword',
    ...file,
  });
  assert.equal(removed.ok, true, JSON.stringify(removed));
  const after = (await phone.recover({ operation: 'vaultPlan' })).vaultPlan;
  assert.equal(after.hasPassword, false);
  assert.equal(after.hasFile, true);

  // The saved file restores the workspace on the other device.
  const restored = await other.recover({
    operation: 'vaultRestore',
    workspaceId,
    ...file,
  });
  assert.equal(restored.ok, true, JSON.stringify(restored));
  assert.equal(other.session.getStatus(workspaceId).state, 'unlocked');

  // While the backup is being replaced its methods do not change.
  env.setReplacingVault('vault-replacing-1');
  for (const operation of [
    'vaultSetPassword',
    'vaultRemovePassword',
    'vaultSaveFile',
    'vaultAddPasskey',
    'vaultRemovePasskey',
  ]) {
    const blocked = await phone.recover({
      operation,
      ...file,
      newPassword: 'third-password-1234',
      passkeyLabel: 'iPhone',
      entryId: 'any',
    });
    assert.equal(blocked.errorCode, 'e2ee_recovery_replacing', operation);
  }
});

test('a workspace whose backup was started but never tested is not shown as backed up', async () => {
  const upstream = await loadUpstreamE2ee();
  const accountId = 'k97ntested00001';
  const env = makeFullCloudEnv(accountId, upstream);
  const bridge = env.makeDeviceBridge(
    makePasskeySimulator({ available: true }),
  );
  const session = new E2eeSessionController(bridge);
  session.setServiceLocator('https://lody.ai');
  const deps = { session, bridge, getAccountId: () => accountId };
  const { workspaceId } = await createE2eeOnboardingController(
    deps,
  ).handlers.e2eeCreateWorkspace({
    name: 'Untested WS',
    recoveryPassword: 'test-recovery-password',
  });
  const recover = createE2eeManagementController(deps).handlers.e2eeRecovery;

  let fileBase64;
  bridge.saveFile = async (saving) => {
    fileBase64 = saving.dataBase64;
    return { ok: true };
  };
  // The backup is created, then the key it should be tested with cannot be delivered.
  const cloud = bridge.cloud;
  bridge.cloud = (params) =>
    params.path === 'e2eeMailbox:put'
      ? { ok: false, errorCode: 'e2ee_cloud_failed' }
      : cloud(params);
  const failed = await recover({
    operation: 'vaultSetup',
    workspaceId,
    method: 'file',
  });
  bridge.cloud = cloud;
  assert.equal(failed.ok, false);

  const plan = (await recover({ operation: 'vaultPlan', workspaceId }))
    .vaultPlan;
  assert.equal(plan.hasVault, true);
  assert.equal(plan.workspaces[0].backedUp, false);

  const retried = await recover({
    operation: 'vaultSetup',
    workspaceId,
    method: 'file',
    fileBase64,
  });
  assert.equal(retried.ok, true, JSON.stringify(retried));
  const done = (await recover({ operation: 'vaultPlan', workspaceId }))
    .vaultPlan;
  assert.equal(done.workspaces[0].backedUp, true);
});

test('a revoked device rejoins from the recovery vault as a new device', async () => {
  const upstream = await loadUpstreamE2ee();
  const accountId = 'k97rejnva000001';
  const env = makeFullCloudEnv(accountId, upstream);
  const passkeySim = makePasskeySimulator();
  const device = () => {
    const bridge = env.makeDeviceBridge(passkeySim);
    const session = new E2eeSessionController(bridge);
    session.setServiceLocator('https://lody.ai');
    const deps = { session, bridge, getAccountId: () => accountId };
    return {
      session,
      onboarding: createE2eeOnboardingController(deps).handlers,
      management: createE2eeManagementController(deps).handlers,
    };
  };
  const owner = device();
  const phone = device();
  const { workspaceId, genesisHash } =
    await owner.onboarding.e2eeCreateWorkspace({
      name: 'Rejoin',
      recoveryPassword: 'test-recovery-password',
    });
  const setup = await owner.management.e2eeRecovery({
    operation: 'vaultSetup',
    workspaceId,
    method: 'passkey',
    passkeyLabel: 'iPhone',
  });
  assert.equal(setup.ok, true, JSON.stringify(setup));

  const restore = async () => {
    const result = await phone.management.e2eeRecovery({
      operation: 'vaultRestore',
      workspaceId,
      method: 'passkey',
    });
    assert.equal(result.ok, true, JSON.stringify(result));
    return phone.session.requireUnlocked(workspaceId).deviceId;
  };
  const first = await restore();
  const revoked = await owner.management.e2eeManageAction({
    workspaceId,
    action: 'revoke_device',
    targetId: first,
  });
  assert.equal(revoked.ok, true);
  const halted = await phone.session.activateWorkspace(
    workspaceId,
    accountId,
    genesisHash,
  );
  assert.equal(halted.state, 'revoked');

  const second = await restore();
  assert.notEqual(second, first, 'the revoked identity must not come back');
  const reopened = await phone.session.activateWorkspace(
    workspaceId,
    accountId,
    genesisHash,
  );
  assert.equal(reopened.state, 'unlocked');
  assert.equal(reopened.epoch, revoked.epoch);
  for (let epoch = 0; epoch <= revoked.epoch; epoch++) {
    const key = await Effect.runPromise(
      readFreshEpochKey(
        upstream,
        phone.session.requireUnlocked(workspaceId),
        epoch,
      ),
    );
    assert.ok(key, `epoch ${epoch} stays readable`);
  }

  // A rotation whose key never reached the vault must not look unlocked.
  const rotated = await owner.management.e2eeManageAction({
    workspaceId,
    action: 'revoke_device',
    targetId: second,
  });
  env.dropDeliveredKeys(rotated.epoch);
  const partial = await phone.management.e2eeRecovery({
    operation: 'vaultRestore',
    workspaceId,
    method: 'passkey',
  });
  assert.equal(partial.ok, true, JSON.stringify(partial));
  assert.equal(phone.session.getStatus(workspaceId).state, 'awaiting_keys');
  assert.throws(() => phone.session.requireUnlocked(workspaceId));
});

const PENDING_RESTORE_SLOT = 'recovery_restore.sealed.v1';

/** An owner with a passkey backup, and a phone that has lost everything. */
async function makeRestoreScene(accountId) {
  const upstream = await loadUpstreamE2ee();
  const env = makeFullCloudEnv(accountId, upstream);
  const passkeySim = makePasskeySimulator();
  const open = (bridge) => {
    const session = new E2eeSessionController(bridge);
    session.setServiceLocator('https://lody.ai');
    const deps = { session, bridge, getAccountId: () => accountId };
    return {
      bridge,
      session,
      onboarding: createE2eeOnboardingController(deps).handlers,
      management: createE2eeManagementController(deps).handlers,
    };
  };
  const owner = open(env.makeDeviceBridge(passkeySim));
  const { workspaceId, genesisHash } =
    await owner.onboarding.e2eeCreateWorkspace({
      name: 'Restore',
      recoveryPassword: 'test-recovery-password',
    });
  const setup = await owner.management.e2eeRecovery({
    operation: 'vaultSetup',
    workspaceId,
    method: 'passkey',
    passkeyLabel: 'iPhone',
  });
  assert.equal(setup.ok, true, JSON.stringify(setup));
  const scene = {
    env,
    owner,
    workspaceId,
    genesisHash,
    phone: open(env.makeDeviceBridge(passkeySim)),
    /** The app was closed: only what the Keychain holds survives. */
    restart() {
      scene.phone = open(scene.phone.bridge);
    },
    restore: () =>
      scene.phone.management.e2eeRecovery({
        operation: 'vaultRestore',
        workspaceId,
        method: 'passkey',
      }),
    restoreOnAnotherPhone: () =>
      open(env.makeDeviceBridge(passkeySim)).management.e2eeRecovery({
        operation: 'vaultRestore',
        workspaceId,
        method: 'passkey',
      }),
    slots: () =>
      [...scene.phone.bridge.rawCustody.keys()].filter((key) =>
        key.includes(`:${workspaceId}:`),
      ),
    async personalDevices() {
      const { material } =
        await owner.session.refreshWorkspaceLedger(workspaceId);
      return [...material.verifiedLedger.inspectState().devices]
        .filter(([, device]) => device.kind === 'personal')
        .map(([id]) => id);
    },
    async assertRestored({ devices }) {
      const result = await scene.restore();
      assert.equal(result.ok, true, JSON.stringify(result));
      const { deviceId } = scene.phone.session.requireUnlocked(workspaceId);
      const personal = await scene.personalDevices();
      assert.ok(personal.includes(deviceId));
      assert.equal(personal.length, devices, 'devices in the ledger');
      assert.deepEqual(
        scene.slots().filter((key) => key.endsWith(PENDING_RESTORE_SLOT)),
        [],
        'nothing is kept once the device is saved',
      );
      scene.restart();
      const reopened = await scene.phone.session.activateWorkspace(
        workspaceId,
        accountId,
        genesisHash,
      );
      assert.equal(reopened.state, 'unlocked');
      return deviceId;
    },
  };
  return scene;
}

test('a restore whose request never arrived can be repeated, also after a restart', async () => {
  const scene = await makeRestoreScene('k97rstnsend0001');
  for (const restart of [false, true]) {
    scene.env.failNextAppend('not-sent');
    const failed = await scene.restore();
    assert.equal(failed.ok, false);
    if (restart) scene.restart();
  }
  await scene.assertRestored({ devices: 2 });
});

test('a request that never arrived is signed again when the ledger has moved on', async () => {
  const scene = await makeRestoreScene('k97rstmved00001');
  scene.env.failNextAppend('not-sent');
  assert.equal((await scene.restore()).ok, false);
  // Another device changes the workspace, so the saved record no longer fits.
  const other = await scene.restoreOnAnotherPhone();
  assert.equal(other.ok, true, JSON.stringify(other));
  scene.restart();
  await scene.assertRestored({ devices: 3 });
});

test('a restore admitted with a lost reply continues as the same device', async () => {
  const scene = await makeRestoreScene('k97rstrepy00001');
  scene.env.failNextAppend('reply-lost');
  assert.equal((await scene.restore()).ok, false);
  scene.restart();
  const admitted = (await scene.personalDevices()).length;
  assert.equal(admitted, 2);
  await scene.assertRestored({ devices: 2 });
});

test('a restore survives a failed ledger read after the admission', async () => {
  const scene = await makeRestoreScene('k97rsthedg00001');
  // Only the new device reads with its own credential.
  const { cloud } = scene.phone.bridge;
  let failures = 1;
  scene.phone.bridge.cloud = (params) => {
    if (
      params.path === 'e2eeWorkspaces:history' &&
      params.args.credential &&
      failures-- > 0
    ) {
      return Promise.resolve({
        ok: false,
        errorCode: 'e2ee_cloud_unavailable',
      });
    }
    return cloud(params);
  };
  assert.equal((await scene.restore()).ok, false);
  scene.restart();
  await scene.assertRestored({ devices: 2 });
});

test('a restore survives a Keychain that refuses to save the device', async () => {
  const scene = await makeRestoreScene('k97rstkeyc00001');
  const { custody } = scene.phone.bridge;
  let refuse = true;
  scene.phone.bridge.custody = (params) =>
    refuse &&
    params.operation === 'writeSlot' &&
    params.slot === 'device.sealed.v2'
      ? Promise.resolve({ ok: false, errorCode: 'e2ee_custody_error' })
      : custody(params);
  assert.equal((await scene.restore()).ok, false);
  refuse = false;
  scene.restart();
  await scene.assertRestored({ devices: 2 });
});

test('nothing is sent when the new device cannot be saved first', async () => {
  const scene = await makeRestoreScene('k97rstpend00001');
  const { custody } = scene.phone.bridge;
  scene.phone.bridge.custody = (params) =>
    params.operation === 'writeSlot' && params.slot === PENDING_RESTORE_SLOT
      ? Promise.resolve({ ok: false, errorCode: 'e2ee_custody_error' })
      : custody(params);
  const sent = () =>
    scene.env.convexCalls.filter(
      (call) =>
        call.path === 'e2eeWorkspaces:appendRecord' &&
        call.args.signerCredential,
    ).length;
  assert.equal((await scene.restore()).ok, false);
  assert.equal(sent(), 0);
});

for (const [name, kind, devices] of [
  ['never arrived', 'not-sent', 2],
  // The admitted device's keys are gone, so it stays listed until it is removed.
  ['was admitted', 'reply-lost', 3],
]) {
  test(`a phone left stuck by an older build recovers when its request ${name}`, async () => {
    const scene = await makeRestoreScene(
      kind === 'not-sent' ? 'k97rststck00001' : 'k97rststck00002',
    );
    scene.env.failNextAppend(kind);
    assert.equal((await scene.restore()).ok, false);
    // Older builds kept the request in the journal, but not the keys it names.
    for (const key of scene.slots()) scene.phone.bridge.rawCustody.delete(key);
    scene.restart();
    await scene.assertRestored({ devices });
  });
}

test('a new backup whose request never arrived is signed again when the ledger has moved on', async () => {
  const scene = await makeRestoreScene('k97bkpmved00001');
  const phoneDevice = await scene.assertRestored({ devices: 2 });
  const { e2eeRecovery, e2eeManageAction } = scene.owner.management;
  const password = 'a-long-recovery-password';
  scene.env.failNextAppend('not-sent');
  const replaced = await e2eeRecovery({
    operation: 'vaultReplace',
    method: 'password',
    password,
  });
  assert.equal(replaced.ok, false);
  const revoked = await e2eeManageAction({
    workspaceId: scene.workspaceId,
    action: 'revoke_device',
    targetId: phoneDevice,
  });
  assert.equal(revoked.ok, true, JSON.stringify(revoked));
  const carryOn = () =>
    e2eeRecovery({
      operation: 'vaultContinueReplacement',
      method: 'password',
      password,
    });
  const refused = await carryOn();
  assert.equal(refused.errorCode, 'e2ee_recovery_pending');
  const finished = await carryOn();
  assert.equal(finished.ok, true, JSON.stringify(finished));
});

test('a saved restore identity that was removed meanwhile is not used again', async () => {
  const scene = await makeRestoreScene('k97rstrvkd00001');
  const before = await scene.personalDevices();
  scene.env.failNextAppend('reply-lost');
  assert.equal((await scene.restore()).ok, false);
  const removed = (await scene.personalDevices()).find(
    (id) => !before.includes(id),
  );
  const revoked = await scene.owner.management.e2eeManageAction({
    workspaceId: scene.workspaceId,
    action: 'revoke_device',
    targetId: removed,
  });
  assert.equal(revoked.ok, true, JSON.stringify(revoked));
  scene.restart();
  assert.notEqual(await scene.assertRestored({ devices: 2 }), removed);
});

test('restoring again on a phone that already has a device keeps that device', async () => {
  const scene = await makeRestoreScene('k97rstagan00001');
  const first = await scene.assertRestored({ devices: 2 });
  assert.equal(await scene.assertRestored({ devices: 2 }), first);
});

test('two restores at once admit one device', async () => {
  const scene = await makeRestoreScene('k97rsttwce00001');
  const results = await Promise.all([scene.restore(), scene.restore()]);
  assert.deepEqual(
    results.map((result) => result.ok),
    [true, true],
  );
  assert.equal((await scene.personalDevices()).length, 2);
});

/** Server calls that make a vault, or make one the account's current vault. */
const vaultWrites = (env) =>
  env.convexCalls.filter(
    ({ path }) =>
      path.startsWith('e2eeRecoveryVault:') &&
      !/:(read|hasAccountVault|replacementState)/.test(path),
  ).length;

async function makeFileScene(accountId, passkeys) {
  const upstream = await loadUpstreamE2ee();
  const env = makeFullCloudEnv(accountId, upstream);
  const open = (bridge = env.makeDeviceBridge(passkeys)) => {
    const session = new E2eeSessionController(bridge);
    session.setServiceLocator('https://lody.ai');
    const deps = { session, bridge, getAccountId: () => accountId };
    return {
      bridge,
      onboarding: createE2eeOnboardingController(deps).handlers,
      recover: createE2eeManagementController(deps).handlers.e2eeRecovery,
    };
  };
  const owner = open();
  const { workspaceId } = await owner.onboarding.e2eeCreateWorkspace({
    name: 'File',
    recoveryPassword: 'test-recovery-password',
  });
  const opensWith = async (unlock) => {
    const result = await open().recover({
      operation: 'vaultRestore',
      workspaceId,
      ...unlock,
    });
    return result.ok;
  };
  return { env, owner, open, workspaceId, opensWith };
}

test('a first backup uploads nothing until the recovery file is saved', async () => {
  const { env, owner, workspaceId, opensWith } =
    await makeFileScene('k97fstfre000001');
  const backUp = () =>
    owner.recover({ operation: 'vaultSetup', workspaceId, method: 'file' });
  const refuse = async (errorCode) => {
    owner.bridge.saveFile = async () => ({ ok: false, errorCode });
    assert.deepEqual(await backUp(), { ok: false, workspaceId, errorCode });
    assert.equal(vaultWrites(env), 0);
  };
  await refuse('e2ee_recovery_file_cancelled');
  await refuse('e2ee_recovery_file_unreadable');
  owner.bridge.saveFile = undefined;
  assert.equal((await backUp()).errorCode, 'e2ee_recovery_file_failed');

  // The app is closed while the save sheet is open: the call never returns.
  await new Promise((shown) => {
    owner.bridge.saveFile = () => {
      shown();
      return new Promise(() => {});
    };
    void backUp();
  });
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.equal(vaultWrites(env), 0);
  assert.equal(env.getVaultState().current, null);

  let file;
  owner.bridge.saveFile = async (saving) => {
    assert.equal(vaultWrites(env), 0);
    file = saving;
    return { ok: true };
  };
  const result = await backUp();
  assert.equal(result.ok, true, JSON.stringify(result));
  assert.ok(
    file.fileName.includes(env.getVaultState().current.slice(0, 8)),
    'the name tells which backup the file opens',
  );
  assert.ok(await opensWith({ method: 'file', fileBase64: file.dataBase64 }));
});

test('replacing the backup keeps the old one until the new file is saved', async () => {
  const { env, owner, workspaceId, opensWith } =
    await makeFileScene('k97rpcfre000001');
  const password = 'the-old-recovery-password';
  const first = await owner.recover({
    operation: 'vaultSetup',
    workspaceId,
    method: 'password',
    password,
  });
  assert.equal(first.ok, true, JSON.stringify(first));
  const before = { state: env.getVaultState(), writes: vaultWrites(env) };
  const replace = () =>
    owner.recover({ operation: 'vaultReplace', method: 'file' });

  owner.bridge.saveFile = async () => ({
    ok: false,
    errorCode: 'e2ee_recovery_file_cancelled',
  });
  assert.equal((await replace()).errorCode, 'e2ee_recovery_file_cancelled');
  assert.deepEqual(env.getVaultState(), before.state);
  assert.equal(vaultWrites(env), before.writes);
  assert.ok(await opensWith({ method: 'password', password }));

  // The reply to the last step is lost. The user already has the file.
  let file;
  owner.bridge.saveFile = async (saving) => {
    assert.equal(vaultWrites(env), before.writes);
    file = saving;
    return { ok: true };
  };
  const { cloud } = owner.bridge;
  owner.bridge.cloud = async (params) => {
    const reply = await cloud(params);
    return params.path === 'e2eeRecoveryVault:finishReplacement'
      ? { ok: false, errorCode: 'e2ee_cloud_failed' }
      : reply;
  };
  assert.equal((await replace()).ok, false);
  assert.notEqual(env.getVaultState().current, before.state.current);
  assert.ok(await opensWith({ method: 'file', fileBase64: file.dataBase64 }));
});

test('a file added later counts only once it is saved, and as the last way in only when shown', async () => {
  const { env, owner, workspaceId, opensWith } =
    await makeFileScene('k97addfre000001');
  const unlock = { method: 'password', password: 'the-recovery-password' };
  const first = await owner.recover({
    operation: 'vaultSetup',
    workspaceId,
    ...unlock,
  });
  assert.equal(first.ok, true, JSON.stringify(first));
  const writes = vaultWrites(env);
  const addFile = () =>
    owner.recover({ operation: 'vaultSaveFile', ...unlock });
  const removePassword = async (method) =>
    (await owner.recover({ operation: 'vaultRemovePassword', ...method }))
      .errorCode;
  const nothingChanged = async () => {
    assert.equal(vaultWrites(env), writes);
    const { vaultPlan } = await owner.recover({ operation: 'vaultPlan' });
    assert.equal(vaultPlan.hasFile, false);
    assert.equal(await removePassword(unlock), 'e2ee_recovery_last_method');
  };

  for (const errorCode of [
    'e2ee_recovery_file_cancelled',
    'e2ee_recovery_file_unreadable',
  ]) {
    owner.bridge.saveFile = async () => ({ ok: false, errorCode });
    assert.deepEqual(await addFile(), { ok: false, errorCode });
    await nothingChanged();
  }

  // The app is closed while the save sheet is open: the call never returns.
  await new Promise((shown) => {
    owner.bridge.saveFile = () => {
      shown();
      return new Promise(() => {});
    };
    void addFile();
  });
  await new Promise((resolve) => setTimeout(resolve, 20));
  await nothingChanged();

  // The entry arrives, but its reply is lost.
  let file;
  owner.bridge.saveFile = async (saving) => {
    assert.equal(vaultWrites(env), writes);
    file = { method: 'file', fileBase64: saving.dataBase64 };
    return { ok: true };
  };
  const { cloud } = owner.bridge;
  owner.bridge.cloud = async (params) => {
    const reply = await cloud(params);
    return params.path === 'e2eeRecoveryVault:putImmutable'
      ? { ok: false, errorCode: 'e2ee_cloud_failed' }
      : reply;
  };
  const lost = await addFile();
  assert.deepEqual(lost, { ok: false, errorCode: 'e2ee_cloud_failed' });
  owner.bridge.cloud = cloud;

  // An entry alone does not show that anyone has the file. The file itself does.
  assert.equal(await removePassword(unlock), 'e2ee_recovery_file_unproven');
  assert.ok(await opensWith(unlock));
  assert.equal(await removePassword(file), undefined);
  assert.ok(await opensWith(file));
});

test('the last passkey goes only when the remaining recovery file is shown', async () => {
  const passkeys = makePasskeySimulator({ available: true });
  const { owner, workspaceId, opensWith } = await makeFileScene(
    'k97pkyfre000001',
    passkeys,
  );
  const passkey = { method: 'passkey' };
  const first = await owner.recover({
    operation: 'vaultSetup',
    workspaceId,
    ...passkey,
    passkeyLabel: 'iPhone',
  });
  assert.equal(first.ok, true, JSON.stringify(first));
  let file;
  owner.bridge.saveFile = async (saving) => {
    file = { method: 'file', fileBase64: saving.dataBase64 };
    return { ok: true };
  };
  const saved = await owner.recover({ operation: 'vaultSaveFile', ...passkey });
  assert.equal(saved.ok, true, JSON.stringify(saved));
  const listed = await owner.recover({
    operation: 'vaultListPasskeys',
    ...passkey,
  });
  const remove = (unlock) =>
    owner.recover({
      operation: 'vaultRemovePasskey',
      entryId: listed.passkeys[0].entryId,
      ...unlock,
    });
  assert.equal(
    (await remove(passkey)).errorCode,
    'e2ee_recovery_file_unproven',
  );
  assert.deepEqual(await remove(file), { ok: true, passkeys: [] });
  assert.ok(await opensWith(file));
});

test('two devices that each remove a method at the same time cannot close the backup', async () => {
  const password = { method: 'password', password: 'the-recovery-password' };
  const passkey = { method: 'passkey' };
  let refused = 0;
  // The other device removes the passkey right after this one's nth index read.
  for (let nth = 1; nth <= 4; nth += 1) {
    const { owner, open, workspaceId, opensWith } = await makeFileScene(
      `k97racefre0000${nth}`,
      makePasskeySimulator({ available: true }),
    );
    for (const step of [
      { operation: 'vaultSetup', workspaceId, passkeyLabel: 'iPhone' },
      { operation: 'vaultSetPassword', newPassword: password.password },
    ]) {
      const result = await owner.recover({ ...step, ...passkey });
      assert.equal(result.ok, true, JSON.stringify(result));
    }
    const { passkeys } = await owner.recover({
      operation: 'vaultListPasskeys',
      ...passkey,
    });
    const { cloud } = owner.bridge;
    let reads = 0;
    let other;
    owner.bridge.cloud = async (params) => {
      const reply = await cloud(params);
      if (params.path !== 'e2eeRecoveryVault:readIndex') return reply;
      reads += 1;
      if (reads === nth) {
        other = await open().recover({
          operation: 'vaultRemovePasskey',
          entryId: passkeys[0].entryId,
          ...passkey,
        });
      }
      return reply;
    };
    const own = await owner.recover({
      operation: 'vaultRemovePassword',
      ...passkey,
    });
    owner.bridge.cloud = cloud;
    if (other?.ok && !own.ok) refused += 1;
    assert.ok(
      (await opensWith(passkey)) || (await opensWith(password)),
      `after read ${nth}: ${JSON.stringify({ own, other })}`,
    );
  }
  assert.ok(refused > 0, 'the race was never reached');
});

test('Vault Replacement (replace, continue, abandon) + Security Events + graceful degrade', async () => {
  const upstream = await loadUpstreamE2ee();
  const accountId = 'k97rvrep0000001';
  const env = makeFullCloudEnv(accountId, upstream);
  const passkeySim = makePasskeySimulator({ available: true });
  const bridge = env.makeDeviceBridge(passkeySim);
  const session = new E2eeSessionController(bridge);
  session.setServiceLocator('https://lody.ai');
  const onboarding = createE2eeOnboardingController({
    session,
    bridge,
    getAccountId: () => accountId,
  });
  const mgmt = createE2eeManagementController({
    session,
    bridge,
    getAccountId: () => accountId,
  });

  const created = await onboarding.handlers.e2eeCreateWorkspace({
    name: 'Replaceable WS',
    recoveryPassword: 'test-recovery-password',
  });
  assert.ok(created.workspaceId);

  // Initial vault setup with password
  const initialSetup = await mgmt.handlers.e2eeRecovery({
    operation: 'vaultSetup',
    workspaceId: created.workspaceId,
    method: 'password',
    password: 'old-password-1234',
  });
  assert.equal(initialSetup.ok, true);
  const oldVaultId = env.getVaultState().current;
  assert.ok(oldVaultId);

  // Replace vault in one step (compromised: false -> new password)
  const callsBeforeReplace = env.convexCalls.length;
  const replaced = await mgmt.handlers.e2eeRecovery({
    operation: 'vaultReplace',
    workspaceId: created.workspaceId,
    method: 'password',
    password: 'new-password-5678',
    compromised: false,
  });
  assert.equal(replaced.ok, true, JSON.stringify(replaced));
  assert.equal(replaced.replacementOutcome, 'Committed');
  const replaceAppends = env.convexCalls
    .slice(callsBeforeReplace)
    .filter((c) => c.path === 'e2eeWorkspaces:appendRecord');
  assert.ok(replaceAppends.length > 0);
  for (const call of replaceAppends) {
    assert.equal(
      'signerCredential' in call.args,
      false,
      'personal device vaultReplace must not pass signerCredential to appendRecord',
    );
  }
  const newVaultId = env.getVaultState().current;
  assert.ok(newVaultId && newVaultId !== oldVaultId);
  assert.equal(env.getVaultState().replacing, null);

  // Security events list returns filtered visible events
  env.securityEvents.push({
    kind: 'personal_device_recovered',
    occurredAt: Date.now() + 10,
  });
  env.securityEvents.push({
    kind: 'ignored_internal_event',
    occurredAt: Date.now() + 20,
  });
  const eventsRes = await mgmt.handlers.e2eeRecovery({
    operation: 'vaultSecurityEvents',
  });
  assert.equal(eventsRes.ok, true);
  assert.equal(eventsRes.securityEvents?.length, 3);
  assert.ok(
    eventsRes.securityEvents?.every((e) => e.kind !== 'ignored_internal_event'),
  );

  // Graceful degrade on account_security_disabled
  env.setSecurityEventsDisabled(true);
  const degraded = await mgmt.handlers.e2eeRecovery({
    operation: 'vaultSecurityEvents',
  });
  assert.equal(degraded.ok, true);
  assert.deepEqual(degraded.securityEvents, []);
  env.setSecurityEventsDisabled(false);

  // Simulate an unfinished replacement and abandon it
  const callsBeforeAbandon = env.convexCalls.length;
  env.setReplacingVault('vault-abandoned-123');
  const abandoned = await mgmt.handlers.e2eeRecovery({
    operation: 'vaultAbandonReplacement',
    workspaceId: created.workspaceId,
  });
  assert.equal(abandoned.ok, true);
  assert.equal(env.getVaultState().replacing, null);
  for (const call of env.convexCalls
    .slice(callsBeforeAbandon)
    .filter((c) => c.path === 'e2eeWorkspaces:appendRecord')) {
    assert.equal(
      'signerCredential' in call.args,
      false,
      'personal device vaultAbandonReplacement must not pass signerCredential to appendRecord',
    );
  }
});

const OLD_PASSWORD = 'the-old-recovery-password';
const NEW_PASSWORD = 'the-new-recovery-password';

/** Workspaces A and B, both backed up with one password from the same phone. */
async function makeTwoWorkspaceScene(accountId) {
  const upstream = await loadUpstreamE2ee();
  const env = makeFullCloudEnv(accountId, upstream);
  const open = (bridge = env.makeDeviceBridge()) => {
    const session = new E2eeSessionController(bridge);
    session.setServiceLocator('https://lody.ai');
    const deps = { session, bridge, getAccountId: () => accountId };
    return {
      bridge,
      session,
      onboarding: createE2eeOnboardingController(deps).handlers,
      recover: createE2eeManagementController(deps).handlers.e2eeRecovery,
      show: async (workspaceId) => {
        const status = await session.activateWorkspace(workspaceId, accountId);
        assert.equal(status.state, 'unlocked');
      },
    };
  };
  const phone = open();
  const ids = [];
  for (const name of ['A', 'B']) {
    const created = await phone.onboarding.e2eeCreateWorkspace({
      name,
      recoveryPassword: 'test-recovery-password',
    });
    ids.push(created.workspaceId);
    const saved = await phone.recover({
      operation: 'vaultSetup',
      workspaceId: created.workspaceId,
      method: 'password',
      password: OLD_PASSWORD,
    });
    assert.equal(saved.ok, true, JSON.stringify(saved));
  }
  const [a, b] = ids;
  return {
    env,
    phone,
    open,
    a,
    b,
    /** The app is started again and shows only `workspaceId`. */
    relaunch: async (workspaceId) => {
      const next = open(phone.bridge);
      await next.show(workspaceId);
      return next;
    },
    restores: async (workspaceId, password) =>
      (
        await open().recover({
          operation: 'vaultRestore',
          workspaceId,
          method: 'password',
          password,
        })
      ).ok,
    /** An unfinished replacement: the service never hears about the last step. */
    interruptFinish: async (device, extra = {}) => {
      const { cloud } = device.bridge;
      device.bridge.cloud = async (params) =>
        params.path === 'e2eeRecoveryVault:finishReplacement'
          ? { ok: false, errorCode: 'e2ee_cloud_unavailable' }
          : cloud(params);
      const result = await device.recover({
        operation: 'vaultReplace',
        method: 'password',
        password: NEW_PASSWORD,
        ...extra,
      });
      device.bridge.cloud = cloud;
      assert.equal(result.ok, false);
      assert.ok(env.getVaultState().replacing);
    },
  };
}

const replaceWith = (password, extra = {}) => ({
  operation: 'vaultReplace',
  method: 'password',
  password,
  ...extra,
});
const statusOf = async (device, workspaceId) =>
  (
    await device.recover({ operation: 'vaultPlan', workspaceId })
  ).vaultPlan.workspaces.find((row) => row.workspaceId === workspaceId);

test('replacing after a relaunch keeps the backup of a workspace that was not opened', async () => {
  const scene = await makeTwoWorkspaceScene('k97twrepa000001');
  const phone = await scene.relaunch(scene.b);
  const result = await phone.recover(replaceWith(NEW_PASSWORD));
  assert.equal(result.ok, true, JSON.stringify(result));
  assert.equal(phone.session.currentWorkspaceId, scene.b);
  assert.ok(phone.session.requireUnlocked(scene.b));
  assert.ok(await scene.restores(scene.b, NEW_PASSWORD));
  assert.ok(await scene.restores(scene.a, NEW_PASSWORD));
});

test('replacing works after switching between workspaces', async () => {
  const scene = await makeTwoWorkspaceScene('k97twrepb000001');
  const result = await scene.phone.recover(replaceWith(NEW_PASSWORD));
  assert.equal(result.ok, true, JSON.stringify(result));
  assert.ok(await scene.restores(scene.a, NEW_PASSWORD));
  assert.ok(await scene.restores(scene.b, NEW_PASSWORD));
});

test('continuing a replacement keeps every backup, also after a relaunch', async () => {
  const scene = await makeTwoWorkspaceScene('k97twcnta000001');
  await scene.interruptFinish(scene.phone);
  const phone = await scene.relaunch(scene.b);
  const result = await phone.recover({
    operation: 'vaultContinueReplacement',
    method: 'password',
    password: NEW_PASSWORD,
  });
  assert.equal(result.ok, true, JSON.stringify(result));
  assert.ok(await scene.restores(scene.a, NEW_PASSWORD));
  assert.ok(await scene.restores(scene.b, NEW_PASSWORD));
});

test('abandoning a replacement works after switching and keeps the old backup', async () => {
  const scene = await makeTwoWorkspaceScene('k97twabna000001');
  const { current } = scene.env.getVaultState();
  await scene.phone.show(scene.a);
  await scene.phone.show(scene.b);
  // Both new recovery devices are admitted, then the network goes away.
  let admitted = 0;
  const { cloud } = scene.phone.bridge;
  scene.phone.bridge.cloud = async (params) => {
    if (params.path === 'e2eeWorkspaces:appendRecord') {
      if (admitted === 2) {
        return { ok: false, errorCode: 'e2ee_cloud_unavailable' };
      }
      if (params.args.credentialHash) admitted += 1;
    }
    return cloud(params);
  };
  assert.equal(
    (await scene.phone.recover(replaceWith(NEW_PASSWORD))).ok,
    false,
  );
  scene.phone.bridge.cloud = cloud;
  assert.equal(admitted, 2);
  assert.ok(scene.env.getVaultState().replacing);

  const result = await scene.phone.recover({
    operation: 'vaultAbandonReplacement',
  });
  assert.equal(result.ok, true, JSON.stringify(result));
  assert.deepEqual(scene.env.getVaultState(), { current, replacing: null });
  for (const id of [scene.a, scene.b]) {
    assert.equal((await statusOf(scene.phone, id)).backedUp, true);
    assert.ok(await scene.restores(id, OLD_PASSWORD));
  }
});

test('a backed up workspace that is not on this phone stops a replacement before it starts', async () => {
  const scene = await makeTwoWorkspaceScene('k97twrefa000001');
  // This phone has only B: A was set up on the first phone.
  const other = scene.open();
  const joined = await other.recover({
    operation: 'vaultRestore',
    workspaceId: scene.b,
    method: 'password',
    password: OLD_PASSWORD,
  });
  assert.equal(joined.ok, true, JSON.stringify(joined));
  other.bridge.rawCustody.forEach((_, key) => {
    if (key.includes(`:${scene.a}:`)) other.bridge.rawCustody.delete(key);
  });
  const only = scene.open(other.bridge);
  await only.show(scene.b);
  const before = vaultWrites(scene.env);
  const refused = await only.recover(replaceWith(NEW_PASSWORD));
  assert.equal(refused.ok, false);
  assert.equal(refused.errorCode, 'e2ee_recovery_workspace_missing');
  assert.deepEqual(refused.missingWorkspaceNames, ['A']);
  assert.equal(vaultWrites(scene.env), before);

  // The same for a replacement that the first phone left unfinished.
  await scene.interruptFinish(scene.phone);
  const writes = vaultWrites(scene.env);
  const stopped = await only.recover({
    operation: 'vaultContinueReplacement',
    method: 'password',
    password: NEW_PASSWORD,
  });
  assert.equal(stopped.errorCode, 'e2ee_recovery_workspace_missing');
  assert.deepEqual(stopped.missingWorkspaceNames, ['A']);
  assert.equal(vaultWrites(scene.env), writes);
});

test('losing access to a workspace during a replacement stops it', async () => {
  const scene = await makeTwoWorkspaceScene('k97twmdwy000001');
  const { current } = scene.env.getVaultState();
  const { cloud } = scene.phone.bridge;
  let revoked = false;
  scene.phone.bridge.cloud = async (params) => {
    if (params.path === 'e2eeWorkspaces:appendRecord') revoked = true;
    return revoked &&
      params.path === 'e2eeWorkspaces:history' &&
      params.args.workspaceId === scene.a
      ? { ok: false, errorCode: 'e2ee_device_revoked' }
      : cloud(params);
  };
  const stopped = await scene.phone.recover(replaceWith(NEW_PASSWORD));
  scene.phone.bridge.cloud = cloud;
  assert.equal(stopped.errorCode, 'e2ee_recovery_workspace_missing');
  assert.deepEqual(stopped.missingWorkspaceNames, ['A']);
  assert.equal(scene.env.getVaultState().current, current);
  assert.ok(await scene.restores(scene.a, OLD_PASSWORD));
});

test('a replacement can be continued after giving it up stopped halfway', async () => {
  const scene = await makeTwoWorkspaceScene('k97twhafw000001');
  await scene.interruptFinish(scene.phone);
  const { cloud } = scene.phone.bridge;
  scene.phone.bridge.cloud = async (params) =>
    params.path === 'e2eeRecoveryVault:abandonReplacement'
      ? { ok: false, errorCode: 'e2ee_cloud_unavailable' }
      : cloud(params);
  const stopped = await scene.phone.recover({
    operation: 'vaultAbandonReplacement',
  });
  scene.phone.bridge.cloud = cloud;
  assert.equal(stopped.ok, false);
  const result = await scene.phone.recover({
    operation: 'vaultContinueReplacement',
    method: 'password',
    password: NEW_PASSWORD,
  });
  assert.equal(result.ok, true, JSON.stringify(result));
  assert.ok(await scene.restores(scene.a, NEW_PASSWORD));
  assert.ok(await scene.restores(scene.b, NEW_PASSWORD));
});

test('a workspace without a backup does not stop a replacement', async () => {
  const scene = await makeTwoWorkspaceScene('k97twnbka000001');
  const created = await scene.phone.onboarding.e2eeCreateWorkspace({
    name: 'C',
    recoveryPassword: 'test-recovery-password',
  });
  scene.phone.bridge.rawCustody.forEach((_, key) => {
    if (key.includes(`:${created.workspaceId}:`)) {
      scene.phone.bridge.rawCustody.delete(key);
    }
  });
  const phone = await scene.relaunch(scene.b);
  const result = await phone.recover(replaceWith(NEW_PASSWORD));
  assert.equal(result.ok, true, JSON.stringify(result));
  assert.ok(await scene.restores(scene.a, NEW_PASSWORD));
});

test('an unreadable workspace list or ledger stops a replacement before it starts', async () => {
  const scene = await makeTwoWorkspaceScene('k97twnet0000001');
  const { cloud } = scene.phone.bridge;
  const fail = (match) => {
    scene.phone.bridge.cloud = async (params) =>
      match(params)
        ? { ok: false, errorCode: 'e2ee_cloud_unavailable' }
        : cloud(params);
  };
  const before = vaultWrites(scene.env);
  fail(({ path }) => path === 'e2eeMembers:workspaces');
  const refused = await scene.phone.recover(replaceWith(NEW_PASSWORD));
  assert.equal(refused.errorCode, 'e2ee_cloud_unavailable');
  fail(
    ({ path, args }) =>
      path === 'e2eeWorkspaces:history' && args.workspaceId === scene.a,
  );
  const unread = await scene.phone.recover(replaceWith(NEW_PASSWORD));
  assert.equal(unread.errorCode, 'e2ee_recovery_workspace_missing');
  assert.deepEqual(unread.missingWorkspaceNames, ['A']);
  assert.equal(vaultWrites(scene.env), before);
  // Nothing says "backed up" either while the ledger cannot be read.
  const row = await statusOf(scene.phone, scene.a);
  assert.equal(row.backedUp, false);
  assert.notEqual(row.backupMissing, true);

  scene.phone.bridge.cloud = cloud;
  await scene.interruptFinish(scene.phone);
  const writes = vaultWrites(scene.env);
  fail(({ path }) => path === 'e2eeMembers:workspaces');
  for (const operation of [
    'vaultContinueReplacement',
    'vaultAbandonReplacement',
  ]) {
    const stopped = await scene.phone.recover({
      operation,
      method: 'password',
      password: NEW_PASSWORD,
    });
    assert.equal(stopped.errorCode, 'e2ee_cloud_unavailable', operation);
  }
  assert.equal(vaultWrites(scene.env), writes);
});

/** The old recovery device is revoked, the network fails, the user gives up. */
async function makeLostBackupScene(accountId) {
  const scene = await makeTwoWorkspaceScene(accountId);
  const { cloud } = scene.phone.bridge;
  let appended = 0;
  scene.phone.bridge.cloud = async (params) => {
    if (params.path === 'e2eeWorkspaces:appendRecord') {
      if (params.args.credentialHash) {
        return { ok: false, errorCode: 'e2ee_cloud_unavailable' };
      }
      appended += 1;
    }
    return cloud(params);
  };
  const stopped = await scene.phone.recover(
    replaceWith(NEW_PASSWORD, { compromised: true }),
  );
  scene.phone.bridge.cloud = cloud;
  assert.equal(stopped.ok, false);
  assert.ok(appended >= 2);
  assert.ok(scene.env.getVaultState().replacing);
  const abandoned = await scene.phone.recover({
    operation: 'vaultAbandonReplacement',
  });
  assert.equal(abandoned.ok, true, JSON.stringify(abandoned));
  return { ...scene, abandoned };
}

test('a backup whose recovery device was revoked is not shown as backed up', async () => {
  const scene = await makeLostBackupScene('k97twcmpa000001');
  assert.equal(await scene.restores(scene.a, OLD_PASSWORD), false);
  for (const id of [scene.a, scene.b]) {
    const row = await statusOf(scene.phone, id);
    assert.equal(row.backedUp, false);
    assert.equal(row.backupMissing, true);
  }
  // Backing up again puts a new recovery device into the same backup.
  for (const id of [scene.a, scene.b]) {
    await scene.phone.show(id);
    const again = await scene.phone.recover({
      operation: 'vaultSetup',
      workspaceId: id,
      method: 'password',
      password: OLD_PASSWORD,
    });
    assert.equal(again.ok, true, JSON.stringify(again));
    assert.equal((await statusOf(scene.phone, id)).backedUp, true);
    assert.ok(await scene.restores(id, OLD_PASSWORD));
  }
});

test('replacing again after a lost backup makes a backup that restores', async () => {
  const scene = await makeLostBackupScene('k97twcmpb000001');
  const result = await scene.phone.recover(
    replaceWith('a-third-recovery-password', { compromised: true }),
  );
  assert.equal(result.ok, true, JSON.stringify(result));
  for (const id of [scene.a, scene.b]) {
    assert.equal((await statusOf(scene.phone, id)).backedUp, true);
    assert.ok(await scene.restores(id, 'a-third-recovery-password'));
  }
});

test('backing up again after a lost backup can be interrupted', async () => {
  const scene = await makeLostBackupScene('k97twcmpc000001');
  await scene.phone.show(scene.a);
  const backUp = () =>
    scene.phone.recover({
      operation: 'vaultSetup',
      workspaceId: scene.a,
      method: 'password',
      password: OLD_PASSWORD,
    });
  // The new recovery device is admitted, but the backup never points to it.
  const { cloud } = scene.phone.bridge;
  scene.phone.bridge.cloud = async (params) =>
    params.path === 'e2eeRecoveryVault:compareAndSwapIndex'
      ? { ok: false, errorCode: 'e2ee_cloud_unavailable' }
      : cloud(params);
  assert.equal((await backUp()).ok, false);
  scene.phone.bridge.cloud = cloud;
  assert.equal((await statusOf(scene.phone, scene.a)).backedUp, false);
  assert.equal(await scene.restores(scene.a, OLD_PASSWORD), false);
  const result = await backUp();
  assert.equal(result.ok, true, JSON.stringify(result));
  assert.equal((await statusOf(scene.phone, scene.a)).backedUp, true);
  assert.ok(await scene.restores(scene.a, OLD_PASSWORD));
});

test('Secondary P2 actions: e2eeInviteRevoke, e2eeMemberRetire (preserves .e2ee pin!), e2eePairListPending', async () => {
  const upstream = await loadUpstreamE2ee();
  const accountId = 'k97p2actns00001';
  const env = makeFullCloudEnv(accountId, upstream);
  const bridge = env.makeDeviceBridge();
  const session = new E2eeSessionController(bridge);
  session.setServiceLocator('https://lody.ai');
  const onboarding = createE2eeOnboardingController({
    session,
    bridge,
    getAccountId: () => accountId,
  });
  const members = createE2eeMemberService({
    bridge,
    e2ee: session,
    getAccountId: () => accountId,
  });

  const created = await onboarding.handlers.e2eeCreateWorkspace({
    name: 'P2 Actions WS',
    recoveryPassword: 'test-recovery-password',
  });
  assert.ok(created.workspaceId);
  assert.equal(session.isWorkspaceEncrypted(created.workspaceId), true);

  // 1. e2eePairListPending
  const pending = await onboarding.handlers.e2eePairListPending({});
  assert.equal(pending.requests.length, 2);
  assert.equal(pending.requests[0].requestId, 'req-pair-1');
  assert.equal(pending.requests[0].status, 'pending');
  assert.equal(pending.requests[0].approximateLocation, 'San Francisco, US');
  assert.equal(pending.requests[1].approximateLocation, undefined);

  // 2. e2eeInviteRevoke
  const revoked = await members.e2eeInviteRevoke({
    workspaceId: created.workspaceId,
    token: 'inv-token-123',
  });
  assert.equal(revoked.ok, true);
  assert.equal(revoked.revoked, true);

  // 3. e2eeMemberRetire: wipes local custody & session keys, MUST preserve `.e2ee` pin!
  const retired = await members.e2eeMemberRetire({
    workspaceId: created.workspaceId,
    token: 'join-tok-1',
    keyPackageHex: 'ab'.repeat(32),
  });
  assert.equal(retired.ok, true);
  assert.equal(retired.state, 'cancelled');
  assert.equal(session.getStatus(created.workspaceId).state, 'locked');
  // Critical non-downgrade invariant: `.e2ee` pin MUST remain true!
  assert.equal(session.isWorkspaceEncrypted(created.workspaceId), true);
});

test('Invited device awaiting_approval unlocks after approval with stale-head refresh and fails closed on ledger tamper', async () => {
  const upstream = await loadUpstreamE2ee();
  const ownerAccount = 'k97adm000000001';
  const memberAccount = 'k97membr0000002';
  const env = makeFullCloudEnv(ownerAccount, upstream);
  const passkeySim = makePasskeySimulator({ available: true });

  // Owner creates workspace on Device A.
  const ownerBridge = env.makeDeviceBridge(passkeySim);
  const ownerSession = new E2eeSessionController(ownerBridge);
  ownerSession.setServiceLocator('https://lody.ai');
  const ownerOnboarding = createE2eeOnboardingController({
    session: ownerSession,
    bridge: ownerBridge,
    getAccountId: () => ownerAccount,
  });
  const ownerMgmt = createE2eeManagementController({
    session: ownerSession,
    bridge: ownerBridge,
    getAccountId: () => ownerAccount,
  });
  const ownerMembers = createE2eeMemberService({
    bridge: ownerBridge,
    e2ee: ownerSession,
    getAccountId: () => ownerAccount,
  });

  const created = await ownerOnboarding.handlers.e2eeCreateWorkspace({
    name: 'Stale Head Invite WS',
    recoveryPassword: 'test-recovery-password',
  });
  assert.ok(created.workspaceId);

  // Owner creates an invite link.
  const invite = await ownerMembers.e2eeInviteCreate({
    workspaceId: created.workspaceId,
    role: 'member',
  });
  assert.ok(invite.invitationId);

  // Member joins -> custody slot has `pendingState: 'awaiting_approval'`.
  const memberBridge = env.makeDeviceBridge();
  const memberSession = new E2eeSessionController(memberBridge);
  const memberMembers = createE2eeMemberService({
    bridge: memberBridge,
    e2ee: memberSession,
    getAccountId: () => memberAccount,
  });
  const joinRes = await memberMembers.e2eeInviteJoin({
    inviteToken: invite.inviteUrl,
    deviceLabel: 'Member iPhone',
  });
  assert.ok(joinRes.requestId);
  assert.equal(joinRes.status, 'pending');

  // Before approval: Convex returns `e2ee_device_unauthorized` -> member stays `awaiting_approval`.
  const beforeApproval = await memberSession.activateWorkspace(
    created.workspaceId,
    memberAccount,
    created.genesisHash,
  );
  assert.equal(beforeApproval.state, 'awaiting_approval');

  // Tampered ledger while `pendingState: 'awaiting_approval'` MUST fail closed (NOT `awaiting_approval`).
  env.setHistoryOverride(() => ({
    ok: true,
    value: {
      genesisHash: '00'.repeat(32),
      recordsHex: ['deadbeef'],
      nextCursor: null,
      checkpoint: { headHash: '00'.repeat(32), length: 1 },
    },
  }));
  const tamperedStatus = await memberSession.activateWorkspace(
    created.workspaceId,
    memberAccount,
    created.genesisHash,
  );
  assert.notEqual(tamperedStatus.state, 'awaiting_approval');
  assert.notEqual(tamperedStatus.state, 'unlocked');
  env.setHistoryOverride(null);

  // Advance the workspace ledger head independently (simulating another device running Vault Setup)
  // while leaving owner's in-memory `verifiedLedger` stale by reverting its cached head!
  const staleHeadBeforeVault = ownerSession.requireUnlocked(
    created.workspaceId,
  ).ledgerHead;
  const staleLedgerBeforeVault = ownerSession.requireUnlocked(
    created.workspaceId,
  ).verifiedLedger;
  const stalePosBeforeVault = ownerSession.requireUnlocked(
    created.workspaceId,
  ).ledgerPosition;

  const vaultSetup = await ownerMgmt.handlers.e2eeRecovery({
    operation: 'vaultSetup',
    workspaceId: created.workspaceId,
    method: 'passkey',
    passkeyLabel: 'Owner iPhone',
  });
  assert.equal(vaultSetup.ok, true);

  // Force owner's in-memory material back to the pre-vault stale head so `e2eeInviteDecide`
  // MUST call `refreshWorkspaceLedger` before signing `AdmitMember` (otherwise our strict
  // mock `e2eeWorkspaces:appendRecord` rejects with `e2ee_unauthorized_transition`).
  const ownerMat = ownerSession.requireUnlocked(created.workspaceId);
  ownerMat.verifiedLedger = staleLedgerBeforeVault;
  ownerMat.ledgerHead = staleHeadBeforeVault;
  ownerMat.ledgerPosition = stalePosBeforeVault;

  const decided = await ownerMembers.e2eeInviteDecide({
    workspaceId: created.workspaceId,
    requestId: joinRes.requestId,
    approve: true,
  });
  assert.equal(decided.ok, true);
  assert.equal(decided.status, 'approved');

  // After approval: member's `activateWorkspace` verifies ledger, hydrates mailbox envelope,
  // clears `pendingState`, and transitions to `unlocked`!
  const afterApproval = await memberSession.activateWorkspace(
    created.workspaceId,
    memberAccount,
    created.genesisHash,
  );
  assert.equal(afterApproval.state, 'unlocked');
});

test('refreshWorkspace checks remote approval and hydrates keys for a pending workspace while another workspace is active', async () => {
  const upstream = await loadUpstreamE2ee();
  const ownerAccount = 'k97adm000000009';
  const memberAccount = 'k97membr0000009';
  const env = makeFullCloudEnv(ownerAccount, upstream);
  const ownerBridge = env.makeDeviceBridge();
  const ownerSession = new E2eeSessionController(ownerBridge);
  const ownerOnboarding = createE2eeOnboardingController({
    session: ownerSession,
    bridge: ownerBridge,
    getAccountId: () => ownerAccount,
  });
  const ownerMembers = createE2eeMemberService({
    bridge: ownerBridge,
    e2ee: ownerSession,
    getAccountId: () => ownerAccount,
  });

  // Owner creates Workspace B and invites the member.
  const targetWs = await ownerOnboarding.handlers.e2eeCreateWorkspace({
    name: 'Invited WS B',
    recoveryPassword: 'test-recovery-password-1234',
  });
  const invite = await ownerMembers.e2eeInviteCreate({
    workspaceId: targetWs.workspaceId,
    role: 'member',
  });

  // Member creates Workspace A and keeps it active (plaintext or another workspace).
  const memberBridge = env.makeDeviceBridge();
  const memberSession = new E2eeSessionController(memberBridge);
  const memberMembers = createE2eeMemberService({
    bridge: memberBridge,
    e2ee: memberSession,
    getAccountId: () => memberAccount,
  });
  memberSession.onScopeChange('ws-other-active', memberAccount, 'plaintext');

  const joinRes = await memberMembers.e2eeInviteJoin({
    inviteToken: invite.inviteUrl,
    deviceLabel: 'Member iPhone',
  });
  assert.equal(joinRes.status, 'pending');

  // Before approval: refreshWorkspace on inactive Workspace B performs remote check and stays awaiting_approval.
  const before = await memberSession.refreshWorkspace(targetWs.workspaceId);
  assert.equal(before.state, 'awaiting_approval');
  assert.equal(memberSession.getStatus('ws-other-active').state, 'plaintext');

  // Owner approves Workspace B.
  const decided = await ownerMembers.e2eeInviteDecide({
    workspaceId: targetWs.workspaceId,
    requestId: joinRes.requestId,
    approve: true,
  });
  assert.equal(decided.ok, true);

  // After approval: refreshWorkspace sees approval and hydrates keys WITHOUT replacing active workspace A.
  const after = await memberSession.refreshWorkspace(targetWs.workspaceId);
  assert.equal(after.state, 'unlocked');
  assert.equal(memberSession.getStatus('ws-other-active').state, 'plaintext');
  assert.notEqual(
    memberSession.getStatus(targetWs.workspaceId).state,
    'unlocked',
  );
  assert.throws(() => memberSession.requireUnlocked(targetWs.workspaceId));

  // Opening Workspace B afterwards unlocks immediately via the hydrated custody slot.
  const opened = await memberSession.activateWorkspace(
    targetWs.workspaceId,
    memberAccount,
    targetWs.genesisHash,
  );
  assert.equal(opened.state, 'unlocked');
});
