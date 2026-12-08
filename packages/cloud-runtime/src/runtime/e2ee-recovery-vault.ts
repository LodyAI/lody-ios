import { sha256 } from '@noble/hashes/sha2.js';
import { Effect, Layer } from 'effect';
import { ContractError } from './channel.ts';
import { generateDeviceCredential } from './e2ee-cloud-adapter.ts';
import {
  assertDistinctDeviceSeeds,
  base64ToBytes,
  bytesToBase64,
  bytesToHex,
  fetchAndVerifyWorkspaceLedger,
  hexToBytes,
  loadUpstreamE2ee,
  normalizeRecoveryServiceLocator,
  readFreshEpochKey,
  sealCustodySlot,
  sealEpochEnvelopeForRecipient,
  type DeviceKeyTriad,
  type E2eeHostBridge,
  type E2eeSessionController,
  type UpstreamE2eeModule,
} from './e2ee-session.ts';

function formatSafetyNumber(deviceIdBytes: Uint8Array): string {
  const digest = sha256(deviceIdBytes);
  const groups: string[] = [];
  for (let i = 0; i < 6; i += 1) {
    const value = ((digest[i * 2]! << 8) | digest[i * 2 + 1]!) % 100_000;
    groups.push(String(value).padStart(5, '0'));
  }
  return groups.join(' ');
}

const RECOVERY_LOCAL_STORE_SLOT = 'recovery_vault_local_v1';

interface LocalJournalEnvelope {
  readonly v: 1;
  readonly entries: Record<string, string>;
}

function bytesEqual(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i += 1) diff |= a[i]! ^ b[i]!;
  return diff === 0;
}

async function sha256Hex(text: string): Promise<string> {
  const buf = await crypto.subtle.digest(
    'SHA-256',
    new TextEncoder().encode(text),
  );
  return bytesToHex(new Uint8Array(buf));
}

function mapRecoveryVaultErrorCode(error: unknown): string {
  if (error instanceof ContractError) return error.code;
  const record =
    typeof error === 'object' && error !== null
      ? (error as {
          code?: unknown;
          data?: { code?: unknown };
          _tag?: string;
          message?: unknown;
        })
      : undefined;
  const rawCode = record?.data?.code ?? record?.code;
  if (typeof rawCode === 'string' && rawCode.length > 0) {
    if (rawCode === 'locator-mismatch') return 'e2ee_recovery_authentication';
    return rawCode.startsWith('e2ee_recovery_')
      ? rawCode
      : `e2ee_recovery_${rawCode.replace(/-/g, '_')}`;
  }
  if (error instanceof Error && error.message.startsWith('e2ee_recovery_')) {
    return error.message;
  }
  return 'e2ee_recovery_failed';
}

/**
 * Adapts `E2EECloud` (`e2eeRecoveryVault:*` Convex queries/mutations) to the
 * upstream `@lody/e2ee-core/services` `RecoveryVaultStore` port using the
 * upstream `encodeRecoveryVaultCiphertext` / `decodeRecoveryVaultCiphertext`
 * wire contract.
 */
export function createCloudRecoveryVaultStore(
  bridge: E2eeHostBridge,
  upstream: UpstreamE2eeModule,
) {
  const { encodeRecoveryVaultCiphertext, decodeRecoveryVaultCiphertext } =
    upstream.e2eeHost;

  const decodeCiphertext = (value: unknown) => {
    if (value === null || value === undefined) return Effect.succeed(null);
    return Effect.fromResult(decodeRecoveryVaultCiphertext(value));
  };

  const callConvex = (
    kind: 'query' | 'mutation',
    path: string,
    args: Record<string, unknown>,
  ) =>
    Effect.tryPromise({
      try: async () => {
        const reply = await bridge.cloud({
          transport: 'convex',
          kind,
          path,
          args,
        });
        if (!reply.ok) {
          throw new ContractError(
            reply.errorCode ?? 'e2ee_recovery_storage',
            false,
          );
        }
        return reply.value;
      },
      catch: (err) => err,
    });

  const readEntry = (vaultId: string, entryId: string) =>
    callConvex('query', 'e2eeRecoveryVault:readEntry', {
      vaultId,
      entryId,
    }).pipe(Effect.flatMap(decodeCiphertext));

  return {
    putImmutable: (vaultId: string, entry: any) =>
      callConvex('mutation', 'e2eeRecoveryVault:putImmutable', {
        vaultId,
        entry: encodeRecoveryVaultCiphertext(entry),
      }).pipe(
        Effect.flatMap((reply: any) =>
          reply?.ok === true ? Effect.void : Effect.fail({ code: 'storage' }),
        ),
      ),

    readEntry,

    readEntries: (vaultId: string, entryIds: readonly string[]) => {
      if (entryIds.length === 0) return Effect.succeed([]);
      const isMissingReadEntries = (err: unknown): boolean => {
        const text =
          err instanceof Error
            ? `${err.message} ${(err as { code?: string }).code ?? ''}`
            : String(err ?? '');
        return (
          text.includes('Could not find public function') &&
          text.includes('e2eeRecoveryVault:readEntries')
        );
      };
      return callConvex('query', 'e2eeRecoveryVault:readEntries', {
        vaultId,
        entryIds: [...entryIds],
      }).pipe(
        Effect.catchIf(isMissingReadEntries, () =>
          Effect.forEach(entryIds, (entryId) =>
            callConvex('query', 'e2eeRecoveryVault:readEntry', {
              vaultId,
              entryId,
            }),
          ),
        ),
        Effect.flatMap((rows: any) =>
          Array.isArray(rows)
            ? Effect.forEach(rows, decodeCiphertext)
            : Effect.fail({ code: 'storage' }),
        ),
      );
    },

    readIndex: (vaultId: string) =>
      callConvex('query', 'e2eeRecoveryVault:readIndex', { vaultId }).pipe(
        Effect.flatMap(decodeCiphertext),
      ),

    compareAndSwapIndex: (
      vaultId: string,
      expected: { readonly revision: number; readonly digest: string } | null,
      next: any,
      referencedEntryIds: readonly string[],
    ) =>
      callConvex('mutation', 'e2eeRecoveryVault:compareAndSwapIndex', {
        vaultId,
        expected,
        next: encodeRecoveryVaultCiphertext(next),
        referencedEntryIds: [...referencedEntryIds],
      }).pipe(
        Effect.flatMap((reply: any) =>
          reply?.outcome === 'Committed' || reply?.outcome === 'Conflict'
            ? Effect.succeed(reply.outcome as 'Committed' | 'Conflict')
            : Effect.fail({ code: 'storage' }),
        ),
      ),

    deleteUnreferenced: (
      vaultId: string,
      entryId: string,
      expectedIndex: { readonly revision: number; readonly digest: string },
    ) =>
      callConvex('mutation', 'e2eeRecoveryVault:deleteUnreferenced', {
        vaultId,
        entryId,
        expectedIndex,
      }).pipe(
        Effect.flatMap((reply: any) =>
          reply?.ok === true ? Effect.void : Effect.fail({ code: 'storage' }),
        ),
      ),
  };
}

/**
 * Durable account-scoped `RecoveryVaultLocalStore` backed by iOS Keychain
 * custody (`e2eeCustody` account slot `recovery_vault_local_v1`).
 * Stores only non-secret vault index pins and recovery progress journals.
 * All operations are serialized and `compareAndSwap` verifies exact readback
 * before reporting `'Committed'`.
 */
export function createCustodyRecoveryVaultLocalStore(
  bridge: E2eeHostBridge,
  accountId: string,
) {
  let queue: Promise<unknown> = Promise.resolve();

  const serialize = <T>(work: () => Promise<T>): Promise<T> => {
    const next = queue.then(work, work);
    queue = next.then(
      () => undefined,
      () => undefined,
    );
    return next;
  };

  const readMap = async (): Promise<Record<string, string>> => {
    const reply = await bridge.custody({
      operation: 'readSlot',
      accountId,
      slot: RECOVERY_LOCAL_STORE_SLOT,
    });
    if (!reply.ok || !reply.dataBase64) return {};
    const raw = new TextDecoder().decode(base64ToBytes(reply.dataBase64));
    const parsed = JSON.parse(raw) as Partial<LocalJournalEnvelope>;
    if (
      parsed.v !== 1 ||
      !parsed.entries ||
      typeof parsed.entries !== 'object'
    ) {
      throw new ContractError('e2ee_recovery_storage', false);
    }
    return { ...parsed.entries };
  };

  const writeMap = async (entries: Record<string, string>): Promise<void> => {
    const payload: LocalJournalEnvelope = { v: 1, entries };
    const encoded = new TextEncoder().encode(JSON.stringify(payload));
    const reply = await bridge.custody({
      operation: 'writeSlot',
      accountId,
      slot: RECOVERY_LOCAL_STORE_SLOT,
      dataBase64: bytesToBase64(encoded),
    });
    if (!reply.ok) {
      throw new ContractError('e2ee_recovery_storage', false);
    }
  };

  return {
    read: (key: string) =>
      Effect.tryPromise({
        try: () =>
          serialize(async () => {
            const entries = await readMap();
            const b64 = entries[key];
            return b64 !== undefined
              ? new Uint8Array(base64ToBytes(b64))
              : null;
          }),
        catch: (err) => err,
      }),

    compareAndSwap: (
      key: string,
      expected: Uint8Array | null,
      next: Uint8Array,
    ) =>
      Effect.tryPromise({
        try: () =>
          serialize(async (): Promise<'Committed' | 'Conflict'> => {
            const entries = await readMap();
            const existingB64 = entries[key];
            if (expected === null) {
              if (existingB64 !== undefined) return 'Conflict';
            } else {
              if (existingB64 === undefined) return 'Conflict';
              if (!bytesEqual(base64ToBytes(existingB64), expected)) {
                return 'Conflict';
              }
            }
            const nextCopy = new Uint8Array(next);
            entries[key] = bytesToBase64(nextCopy);
            await writeMap(entries);
            // Verify durable readback before reporting Committed.
            const verify = await readMap();
            const readbackB64 = verify[key];
            if (
              readbackB64 === undefined ||
              !bytesEqual(base64ToBytes(readbackB64), nextCopy)
            ) {
              throw new ContractError('e2ee_recovery_storage', false);
            }
            return 'Committed';
          }),
        catch: (err) => err,
      }),

    list: (prefix: string) =>
      Effect.tryPromise({
        try: () =>
          serialize(async () => {
            const entries = await readMap();
            const out: { readonly key: string; readonly value: Uint8Array }[] =
              [];
            for (const [k, b64] of Object.entries(entries)) {
              if (k.startsWith(prefix)) {
                out.push({ key: k, value: new Uint8Array(base64ToBytes(b64)) });
              }
            }
            return out;
          }),
        catch: (err) => err,
      }),

    delete: (key: string) =>
      Effect.tryPromise({
        try: () =>
          serialize(async () => {
            const entries = await readMap();
            if (key in entries) {
              delete entries[key];
              await writeMap(entries);
            }
          }),
        catch: (err) => err,
      }),
  };
}

function makeVaultLayer(
  upstream: UpstreamE2eeModule,
  store: ReturnType<typeof createCloudRecoveryVaultStore>,
  local: ReturnType<typeof createCustodyRecoveryVaultLocalStore>,
) {
  const { RecoveryVaults } = upstream.e2eeCore;
  const { RecoveryVaultStore, RecoveryVaultLocalStore } = upstream.e2eeServices;
  return RecoveryVaults.layer.pipe(
    Layer.provideMerge(
      Layer.mergeAll(
        Layer.succeed(RecoveryVaultStore, store),
        Layer.succeed(RecoveryVaultLocalStore, local),
      ),
    ),
  );
}

interface RecoveryVaultDeps {
  readonly session: E2eeSessionController;
  readonly bridge: E2eeHostBridge;
  readonly accountId: string;
}

function resolveServiceLocator(
  session: E2eeSessionController,
  override?: string,
): string {
  const locator =
    override !== undefined
      ? normalizeRecoveryServiceLocator(override)
      : session.getServiceLocator();
  if (!locator) {
    throw new ContractError(
      'e2ee_recovery_disabled',
      false,
      'Valid HTTP(S) serviceLocator is required for Recovery Vault operations',
    );
  }
  return locator;
}

async function queryReplacementState(bridge: E2eeHostBridge): Promise<{
  readonly current: string | null;
  readonly replacing: string | null;
}> {
  const reply = await bridge.cloud({
    transport: 'convex',
    kind: 'query',
    path: 'e2eeRecoveryVault:replacementState',
    args: {},
  });
  if (!reply.ok || !reply.value || typeof reply.value !== 'object') {
    throw new ContractError(reply.errorCode ?? 'e2ee_recovery_storage', false);
  }
  const val = reply.value as { current?: unknown; replacing?: unknown };
  return {
    current: typeof val.current === 'string' ? val.current : null,
    replacing: typeof val.replacing === 'string' ? val.replacing : null,
  };
}

async function queryHasAccountVault(bridge: E2eeHostBridge): Promise<boolean> {
  const reply = await bridge.cloud({
    transport: 'convex',
    kind: 'query',
    path: 'e2eeRecoveryVault:hasAccountVault',
    args: {},
  });
  if (!reply.ok || !reply.value || typeof reply.value !== 'object') {
    throw new ContractError(reply.errorCode ?? 'e2ee_recovery_storage', false);
  }
  return (reply.value as { exists?: unknown }).exists === true;
}

async function queryE2eeWorkspaces(bridge: E2eeHostBridge): Promise<
  readonly {
    readonly id: string;
    readonly name: string;
    readonly genesisHash?: string;
  }[]
> {
  const reply = await bridge.cloud({
    transport: 'convex',
    kind: 'query',
    path: 'e2eeMembers:workspaces',
    args: {},
  });
  if (!reply.ok || !Array.isArray(reply.value)) {
    return [];
  }
  const rows: { id: string; name: string; genesisHash?: string }[] = [];
  for (const item of reply.value) {
    if (!item || typeof item !== 'object') continue;
    const rec = item as Record<string, unknown>;
    const id =
      typeof rec.id === 'string'
        ? rec.id
        : typeof rec.workspaceId === 'string'
          ? rec.workspaceId
          : '';
    if (!id) continue;
    const name =
      typeof rec.name === 'string' && rec.name.trim() ? rec.name.trim() : id;
    const genesisHash =
      typeof rec.genesisHash === 'string' && rec.genesisHash.length > 0
        ? rec.genesisHash.toLowerCase()
        : undefined;
    rows.push({ id, name, ...(genesisHash ? { genesisHash } : {}) });
  }
  return rows;
}

/**
 * Inspects the account's cloud Recovery Vault state (`hasAccountVault`,
 * `replacementState`, `readVaultMethods`) and local workspace coverage.
 */
export async function handleVaultPlan(
  deps: RecoveryVaultDeps,
  params: { readonly workspaceId?: string; readonly serviceLocator?: string },
) {
  resolveServiceLocator(deps.session, params.serviceLocator);
  const upstream = await loadUpstreamE2ee();
  const store = createCloudRecoveryVaultStore(deps.bridge, upstream);
  const local = createCustodyRecoveryVaultLocalStore(
    deps.bridge,
    deps.accountId,
  );

  const [hasVaultFlag, repState, remoteWorkspaces] = await Promise.all([
    queryHasAccountVault(deps.bridge),
    queryReplacementState(deps.bridge),
    queryE2eeWorkspaces(deps.bridge),
  ]);

  const vaultId = repState.current;
  const hasVault = hasVaultFlag || vaultId !== null;
  let hasPassword = false;
  let hasFile = false;
  let passkeyCount = 0;
  const backedUpGenesises = new Set<string>();

  if (vaultId) {
    const methods = (await Effect.runPromise(
      upstream.e2eeVaultReplacement.readVaultMethods({
        vaultId,
        store,
        local,
      }) as Effect.Effect<any, unknown, never>,
    )) as {
      hasFile?: boolean;
      hasPassword?: boolean;
      hasPasskey?: boolean | null;
    };
    hasFile = methods.hasFile === true;
    hasPassword = methods.hasPassword === true;
    passkeyCount = methods.hasPasskey === true ? 1 : 0;

    const progressList = (await Effect.runPromise(
      upstream.e2eeCore.readWorkspaceRecoveryProgress(
        local,
        vaultId,
      ) as Effect.Effect<any, unknown, never>,
    ).catch(() => [])) as readonly {
      readonly genesis?: string;
      readonly stage?: string;
    }[];
    if (Array.isArray(progressList)) {
      for (const entry of progressList) {
        if (
          entry?.genesis &&
          (entry.stage === 'recoverable' ||
            entry.stage === 'enveloped' ||
            entry.stage === 'registered')
        ) {
          backedUpGenesises.add(entry.genesis.toLowerCase());
        }
      }
    }
  }

  const workspaceRows = new Map<
    string,
    {
      workspaceId: string;
      name: string;
      genesisHash?: string;
      covered: boolean;
      backedUp: boolean;
    }
  >();

  for (const ws of remoteWorkspaces) {
    const status = deps.session.getStatus(ws.id);
    const genesis =
      ws.genesisHash ??
      (status.genesisHash ? status.genesisHash.toLowerCase() : undefined);
    const covered = status.state === 'unlocked';
    const backedUp = genesis ? backedUpGenesises.has(genesis) : false;
    workspaceRows.set(ws.id, {
      workspaceId: ws.id,
      name: ws.name,
      ...(genesis ? { genesisHash: genesis } : {}),
      covered,
      backedUp,
    });
  }

  if (params.workspaceId && !workspaceRows.has(params.workspaceId)) {
    const status = deps.session.getStatus(params.workspaceId);
    const genesis = status.genesisHash?.toLowerCase();
    workspaceRows.set(params.workspaceId, {
      workspaceId: params.workspaceId,
      name: params.workspaceId,
      ...(genesis ? { genesisHash: genesis } : {}),
      covered: status.state === 'unlocked',
      backedUp: genesis ? backedUpGenesises.has(genesis) : false,
    });
  }

  return {
    ok: true,
    ...(params.workspaceId ? { workspaceId: params.workspaceId } : {}),
    vaultPlan: {
      hasVault,
      replacing: repState.replacing !== null,
      hasPassword,
      hasFile,
      passkeyCount,
      ...(vaultId ? { vaultId } : {}),
      workspaces: [...workspaceRows.values()],
    },
  };
}

/**
 * Creates (or opens an existing) cloud Recovery Vault via upstream
 * `RecoveryVaults` (Password Argon2id or binary vault-v1 Recovery File)
 * and backs up the unlocked workspace via upstream `makeWorkspaceRecovery.setup()`.
 */
export async function handleVaultSetup(
  deps: RecoveryVaultDeps,
  params: {
    readonly workspaceId?: string;
    readonly method?: 'password' | 'file';
    readonly password?: string;
    readonly fileBase64?: string;
    readonly serviceLocator?: string;
  },
) {
  const locator = resolveServiceLocator(deps.session, params.serviceLocator);
  if (!params.workspaceId) {
    throw new ContractError('e2ee_workspace_required', false);
  }
  const workspaceId = params.workspaceId;
  const upstream = await loadUpstreamE2ee();
  const { e2eeCore, e2eeProtocol, e2eeVaultReplacement } = upstream;
  const store = createCloudRecoveryVaultStore(deps.bridge, upstream);
  const local = createCustodyRecoveryVaultLocalStore(
    deps.bridge,
    deps.accountId,
  );
  const vaultLayer = makeVaultLayer(upstream, store, local);

  // Refresh verified ledger for the unlocked workspace.
  const refreshed = await deps.session.refreshWorkspaceLedger(workspaceId);
  const material = refreshed.material;
  const genesisRecord = refreshed.records[0];
  if (!genesisRecord) {
    throw new ContractError('e2ee_ledger_empty', false);
  }

  const keySetRes = e2eeProtocol.deriveDeviceKeySet(material.seeds);
  if (keySetRes._tag !== 'Success') {
    throw new ContractError('e2ee_device_keys_invalid', false);
  }
  const inspected = (
    material.verifiedLedger as {
      inspectState: () => {
        devices: ReadonlyMap<string, { membershipId?: any }>;
      };
    }
  ).inspectState();
  const ownDevice = inspected.devices.get(material.deviceId.toLowerCase());
  if (!ownDevice || !ownDevice.membershipId) {
    throw new ContractError('e2ee_device_not_admitted', false);
  }
  const genesisRes = e2eeProtocol.Bytes.genesisHash(
    hexToBytes(material.genesisHash),
  );
  if (genesisRes._tag !== 'Success') {
    throw new ContractError('e2ee_genesis_invalid', false);
  }

  const [hasVaultFlag, repState] = await Promise.all([
    queryHasAccountVault(deps.bridge),
    queryReplacementState(deps.bridge),
  ]);
  if (repState.replacing !== null) {
    return { ok: false, errorCode: 'e2ee_recovery_replacing' };
  }

  const method = params.method ?? (params.fileBase64 ? 'file' : 'password');
  let generatedFileBytes: Uint8Array | undefined;
  let usedVaultId = '';

  try {
    const setupOutcome = await Effect.runPromise(
      Effect.scoped(
        Effect.gen(function* () {
          const vaults = yield* e2eeCore.RecoveryVaults;
          let vault: any;
          if (!hasVaultFlag && !repState.current) {
            if (method === 'file') {
              const created = yield* vaults.create({
                locator,
                persistFile: (file: Uint8Array) =>
                  Effect.sync(() => {
                    generatedFileBytes = new Uint8Array(file);
                  }),
              });
              vault = created.vault;
              if (!generatedFileBytes && created.recoveryFile) {
                generatedFileBytes = new Uint8Array(created.recoveryFile);
              }
              created.recoveryFile?.fill?.(0);
            } else {
              const password = params.password ?? '';
              if (!password) {
                return yield* Effect.fail({ code: 'invalid-input' });
              }
              const created = yield* vaults.createWithPassword({
                locator,
                password,
              });
              vault = created.vault;
            }
          } else {
            const existingVaultId = repState.current;
            if (!existingVaultId) {
              return yield* Effect.fail({ code: 'missing' });
            }
            if (params.fileBase64) {
              const fileBytes = base64ToBytes(params.fileBase64);
              try {
                vault = yield* vaults.open({
                  recoveryFile: fileBytes,
                  locator,
                });
              } finally {
                fileBytes.fill(0);
              }
            } else if (params.password) {
              vault = yield* vaults.openWithPassword({
                vaultId: existingVaultId,
                locator,
                password: params.password,
              });
            } else {
              return yield* Effect.fail({ code: 'invalid-input' });
            }
          }

          usedVaultId = vault.vaultId;
          const personalSigner = yield* e2eeProtocol.makeDeviceKeySigner({
            signatureSeed: material.seeds.signatureSeed,
            encryptionPublicKey: keySetRes.success.bundle.encryptionPublicKey,
            transportPublicKey: keySetRes.success.bundle.transportPublicKey,
          });

          let latestLedger = material.verifiedLedger;
          const refreshLedger = () =>
            Effect.tryPromise({
              try: async () => {
                const next =
                  await deps.session.refreshWorkspaceLedger(workspaceId);
                latestLedger = next.material.verifiedLedger;
                return latestLedger;
              },
              catch: (err) => err,
            });

          const deliverToRecoveryDevices = (
            recipientDeviceIdHex: string,
            targetEpoch: number,
          ) =>
            Effect.tryPromise({
              try: async () => {
                const latest =
                  await deps.session.refreshWorkspaceLedger(workspaceId);
                latestLedger = latest.material.verifiedLedger;
                const sealed = await sealEpochEnvelopeForRecipient(upstream, {
                  material: latest.material,
                  recipientDeviceIdHex,
                  epoch: targetEpoch,
                  ledger: latestLedger,
                });
                const putReply = await deps.bridge.cloud({
                  transport: 'convex',
                  kind: 'mutation',
                  path: 'e2eeMailbox:put',
                  workspaceId,
                  args: {
                    workspaceId,
                    ...(latest.material.deviceCredential
                      ? { credential: latest.material.deviceCredential }
                      : {}),
                    id: sealed.id,
                    frameHex: sealed.frameHex,
                  },
                });
                if (!putReply.ok) {
                  throw new ContractError(
                    putReply.errorCode ?? 'e2ee_mailbox_put_failed',
                    false,
                  );
                }
              },
              catch: (err) => err,
            });

          const fetchCurrentEnvelope = (
            recipient: any,
            epoch: number,
            _identity: any,
            credential: Uint8Array,
          ) =>
            Effect.gen(function* () {
              const credHex = bytesToHex(credential);
              const recipientHex = bytesToHex(recipient.toBytes());
              const fetchPage = () =>
                Effect.tryPromise({
                  try: async () => {
                    const reply = await deps.bridge.cloud({
                      transport: 'convex',
                      kind: 'query',
                      path: 'e2eeMailbox:fetch',
                      workspaceId,
                      args: {
                        workspaceId,
                        credential: credHex,
                        epoch,
                        cursor: null,
                        limit: 100,
                      },
                    });
                    if (
                      !reply.ok ||
                      !reply.value ||
                      typeof reply.value !== 'object'
                    ) {
                      return {
                        items: [] as { sender: string; frame: Uint8Array }[],
                      };
                    }
                    const rawItems =
                      (reply.value as { items?: unknown[] }).items ?? [];
                    const items: { sender: string; frame: Uint8Array }[] = [];
                    for (const row of rawItems) {
                      if (!row || typeof row !== 'object') continue;
                      const r = row as Record<string, unknown>;
                      const sender =
                        typeof r.senderDeviceId === 'string'
                          ? r.senderDeviceId
                          : typeof r.sender === 'string'
                            ? r.sender
                            : '';
                      const frameHex =
                        typeof r.frameHex === 'string' ? r.frameHex : '';
                      if (sender && frameHex) {
                        items.push({ sender, frame: hexToBytes(frameHex) });
                      }
                    }
                    return { items };
                  },
                  catch: (err) => err,
                });

              let page = yield* fetchPage();
              if (page.items.length === 0) {
                yield* deliverToRecoveryDevices(recipientHex, epoch);
                page = yield* fetchPage();
              }
              const row = page.items[0];
              if (!row) {
                return { pending: true } as const;
              }
              return {
                sender: yield* Effect.fromResult(
                  e2eeProtocol.Bytes.deviceId(hexToBytes(row.sender)),
                ),
                frame: row.frame,
              };
            }).pipe(Effect.ensuring(Effect.sync(() => credential.fill(0))));

          const workflow = yield* e2eeCore.makeWorkspaceRecovery({
            vault,
            local,
            genesis: genesisRes.success,
            membershipId: ownDevice.membershipId,
            personalSigner,
            ledger: () => Effect.succeed(latestLedger),
            submitOriginal: (
              record: Uint8Array,
              registration: {
                readonly recoveryCredentialHash: Uint8Array;
              } | null,
              evidence: Uint8Array | null,
            ) =>
              Effect.tryPromise({
                try: async () => {
                  const reqId = bytesToHex(
                    e2eeProtocol.hashRecordBytes(record).toBytes(),
                  );
                  const reply = await deps.bridge.cloud({
                    transport: 'convex',
                    kind: 'action',
                    path: 'e2eeWorkspaces:appendRecord',
                    workspaceId,
                    args: {
                      workspaceId,
                      requestId: reqId,
                      recordHex: bytesToHex(record),
                      ...(evidence
                        ? { evidenceHex: bytesToHex(evidence) }
                        : {}),
                      ...(registration
                        ? {
                            credentialHash: bytesToHex(
                              registration.recoveryCredentialHash,
                            ),
                          }
                        : {}),
                    },
                  });
                  if (
                    !reply.ok ||
                    !reply.value ||
                    typeof reply.value !== 'object'
                  ) {
                    throw new ContractError(
                      reply.errorCode ?? 'e2ee_append_failed',
                      false,
                    );
                  }
                  const status = (reply.value as { status?: string }).status;
                  await Effect.runPromise(refreshLedger());
                  return {
                    outcome:
                      status === 'committed'
                        ? ('Committed' as const)
                        : ('Conflict' as const),
                    record: new Uint8Array(record),
                  };
                },
                catch: (err) => err,
              }),
            fetchCurrentEnvelope,
            installed: {
              saveAndReload: (epoch: number, key: any) =>
                Effect.sync(() => {
                  const bytes =
                    typeof e2eeProtocol.copyEpochKeyBytes === 'function'
                      ? e2eeProtocol.copyEpochKeyBytes(key)
                      : key?.toBytes?.();
                  if (bytes instanceof Uint8Array && bytes.length === 32) {
                    material.epochKeys.set(epoch, new Uint8Array(bytes));
                  }
                }),
              read: (epoch: number) =>
                readFreshEpochKey(upstream, material, epoch),
            },
            trust: {
              source: locator,
              genesisRecord: new Uint8Array(genesisRecord),
              head: material.ledgerHead,
              length:
                typeof (material.verifiedLedger as { length?: number })
                  ?.length === 'number'
                  ? (material.verifiedLedger as { length: number }).length
                  : Math.max(1, refreshed.records.length),
            },
          });

          const res = yield* workflow.setup();
          yield* Effect.ignore(
            e2eeVaultReplacement.syncVaultMethodsSummary(vault),
          );
          return res;
        }).pipe(Effect.provide(vaultLayer)),
      ) as Effect.Effect<any, unknown, never>,
    );

    if (
      setupOutcome?.outcome !== 'Committed' ||
      setupOutcome?.status?.recoverable !== true
    ) {
      generatedFileBytes?.fill(0);
      return {
        ok: false,
        workspaceId,
        genesisHash: material.genesisHash,
        errorCode: 'e2ee_recovery_pending',
      };
    }

    const fileBase64 = generatedFileBytes
      ? bytesToBase64(generatedFileBytes)
      : undefined;
    const fileName = generatedFileBytes
      ? `lody-recovery-${usedVaultId.slice(0, 8)}.lody-recovery`
      : undefined;
    generatedFileBytes?.fill(0);

    return {
      ok: true,
      workspaceId,
      genesisHash: material.genesisHash,
      ...(fileBase64 ? { fileBase64, fileName } : {}),
      backedUpWorkspaceIds: [workspaceId],
      summary: `Vault backed up · Epoch ${material.epoch}`,
    };
  } catch (err) {
    generatedFileBytes?.fill(0);
    return {
      ok: false,
      workspaceId,
      errorCode: mapRecoveryVaultErrorCode(err),
    };
  }
}

/**
 * Unlocks an existing cloud Recovery Vault (created on Web, Desktop, CLI, or iOS)
 * with either a Recovery Password or a binary `vault-v1` Recovery File, admits a
 * fresh 3-seed iOS personal device via upstream `prepareVaultRestore` +
 * `makeWorkspaceRecovery.restoreFromRecovery`, installs recovered epoch keys into
 * Keychain custody, and unlocks the workspace(s).
 */
export async function handleVaultRestore(
  deps: RecoveryVaultDeps,
  params: {
    readonly workspaceId?: string;
    readonly password?: string;
    readonly fileBase64?: string;
    readonly serviceLocator?: string;
  },
) {
  const locator = resolveServiceLocator(deps.session, params.serviceLocator);
  const upstream = await loadUpstreamE2ee();
  const { e2eeCore, e2eeProtocol, e2eeRecoveryRestore } = upstream;
  const store = createCloudRecoveryVaultStore(deps.bridge, upstream);
  const local = createCustodyRecoveryVaultLocalStore(
    deps.bridge,
    deps.accountId,
  );
  const vaultLayer = makeVaultLayer(upstream, store, local);

  try {
    const remoteWorkspaces = await queryE2eeWorkspaces(deps.bridge);
    const repState = await queryReplacementState(deps.bridge);

    const restoredIds: string[] = [];
    let primaryWorkspaceId = params.workspaceId;
    let primaryGenesisHash: string | undefined;

    await Effect.runPromise(
      Effect.scoped(
        Effect.gen(function* () {
          const vaults = yield* e2eeCore.RecoveryVaults;
          let vault: any;
          if (params.fileBase64) {
            const fileBytes = base64ToBytes(params.fileBase64);
            try {
              vault = yield* vaults.open({
                recoveryFile: fileBytes,
                locator,
              });
            } finally {
              fileBytes.fill(0);
            }
          } else if (params.password) {
            if (!repState.current) {
              return yield* Effect.fail({ code: 'missing' });
            }
            vault = yield* vaults.openWithPassword({
              vaultId: repState.current,
              locator,
              password: params.password,
            });
          } else {
            return yield* Effect.fail({ code: 'invalid-input' });
          }

          const references: readonly any[] =
            yield* e2eeRecoveryRestore.listVaultWorkspaces(vault);
          if (references.length === 0) {
            return yield* Effect.fail({ code: 'missing' });
          }

          // Map each vault entry reference to a workspaceId.
          const targets: {
            readonly workspaceId: string;
            readonly reference: any;
          }[] = [];
          for (const ref of references) {
            const genLower = String(ref.genesis ?? '').toLowerCase();
            const matched = remoteWorkspaces.find(
              (ws) => ws.genesisHash?.toLowerCase() === genLower,
            );
            if (params.workspaceId) {
              if (matched && matched.id === params.workspaceId) {
                targets.push({
                  workspaceId: params.workspaceId,
                  reference: ref,
                });
              } else if (!matched && references.length === 1) {
                targets.push({
                  workspaceId: params.workspaceId,
                  reference: ref,
                });
              }
            } else if (matched) {
              targets.push({ workspaceId: matched.id, reference: ref });
            }
          }

          if (targets.length === 0 && params.workspaceId) {
            // Fallback: check ledger genesis for the explicitly requested workspaceId.
            const fetched = yield* Effect.tryPromise({
              try: () =>
                fetchAndVerifyWorkspaceLedger(deps.bridge, upstream, {
                  workspaceId: params.workspaceId!,
                }),
              catch: (err) => err,
            });
            if (fetched.ok) {
              const ref = references.find(
                (r) =>
                  String(r.genesis ?? '').toLowerCase() ===
                  fetched.genesisHash.toLowerCase(),
              );
              if (ref) {
                targets.push({
                  workspaceId: params.workspaceId,
                  reference: ref,
                });
              }
            }
          }

          if (targets.length === 0) {
            return yield* Effect.fail({ code: 'missing' });
          }

          for (const { workspaceId, reference } of targets) {
            const seeds: DeviceKeyTriad = {
              signatureSeed: crypto.getRandomValues(new Uint8Array(32)),
              encryptionSeed: crypto.getRandomValues(new Uint8Array(32)),
              transportSeed: crypto.getRandomValues(new Uint8Array(32)),
            };
            assertDistinctDeviceSeeds(seeds);
            const keySetRes = e2eeProtocol.deriveDeviceKeySet(seeds);
            if (keySetRes._tag !== 'Success') {
              seeds.signatureSeed.fill(0);
              seeds.encryptionSeed.fill(0);
              seeds.transportSeed.fill(0);
              return yield* Effect.fail({ code: 'invalid-input' });
            }
            const {
              credentialBytes: newCredBytes,
              credential: newDeviceCredential,
              credentialHash: newDeviceCredentialHash,
            } = generateDeviceCredential();
            newCredBytes.fill(0);
            const recoveredKeys = e2eeCore.memoryRecoveryEpochKeys();
            let installed = false;

            try {
              const scopedVault =
                yield* e2eeRecoveryRestore.scopedRecoveryVault(
                  vault,
                  reference,
                );

              const ledgerFn = (expectedGenesisHex: string) =>
                Effect.tryPromise({
                  try: async () => {
                    const fetched = await fetchAndVerifyWorkspaceLedger(
                      deps.bridge,
                      upstream,
                      {
                        workspaceId,
                        expectedGenesisHash: expectedGenesisHex,
                      },
                    );
                    if (!fetched.ok) {
                      throw new ContractError(fetched.errorCode, false);
                    }
                    return fetched.verifiedLedger;
                  },
                  catch: (err) => err,
                });

              let personalDevice:
                | {
                    readonly publicKey: any;
                    readonly encryptionPublicKey: any;
                    readonly ledgerSigner: any;
                  }
                | undefined;

              const plan = yield* e2eeRecoveryRestore.prepareVaultRestore({
                vault: scopedVault,
                local,
                reference,
                ports: (anchor: any) =>
                  Effect.gen(function* () {
                    const anchorGenesisHex = bytesToHex(
                      anchor.genesis.toBytes(),
                    );
                    const personalSigner =
                      yield* e2eeProtocol.makeDeviceKeySigner({
                        signatureSeed: seeds.signatureSeed,
                        encryptionPublicKey:
                          keySetRes.success.bundle.encryptionPublicKey,
                        transportPublicKey:
                          keySetRes.success.bundle.transportPublicKey,
                      });
                    const pubKey = yield* Effect.fromResult(
                      e2eeProtocol.Bytes.signingPublicKey(
                        keySetRes.success.bundle.transportPublicKey,
                      ),
                    );
                    const encPubKey = yield* Effect.fromResult(
                      e2eeProtocol.Bytes.encryptionPublicKey(
                        keySetRes.success.bundle.encryptionPublicKey,
                      ),
                    );
                    personalDevice = {
                      publicKey: pubKey,
                      encryptionPublicKey: encPubKey,
                      ledgerSigner: personalSigner,
                    };

                    return {
                      personalSigner,
                      ledger: () => ledgerFn(anchorGenesisHex),
                      fetchCurrentEnvelope: (
                        _recipient: any,
                        epoch: number,
                        _identity: any,
                        credential: Uint8Array,
                      ) =>
                        Effect.tryPromise({
                          try: async () => {
                            const credHex = bytesToHex(credential);
                            const reply = await deps.bridge.cloud({
                              transport: 'convex',
                              kind: 'query',
                              path: 'e2eeMailbox:fetch',
                              workspaceId,
                              args: {
                                workspaceId,
                                credential: credHex,
                                epoch,
                                cursor: null,
                                limit: 100,
                              },
                            });
                            if (
                              !reply.ok ||
                              !reply.value ||
                              typeof reply.value !== 'object'
                            ) {
                              return { pending: true } as const;
                            }
                            const rawItems =
                              (reply.value as { items?: unknown[] }).items ??
                              [];
                            const first = rawItems[0] as
                              Record<string, unknown> | undefined;
                            if (!first) return { pending: true } as const;
                            const senderHex =
                              typeof first.senderDeviceId === 'string'
                                ? first.senderDeviceId
                                : typeof first.sender === 'string'
                                  ? first.sender
                                  : '';
                            const frameHex =
                              typeof first.frameHex === 'string'
                                ? first.frameHex
                                : '';
                            if (!senderHex || !frameHex) {
                              return { pending: true } as const;
                            }
                            const senderRes = e2eeProtocol.Bytes.deviceId(
                              hexToBytes(senderHex),
                            );
                            if (senderRes._tag !== 'Success') {
                              return { pending: true } as const;
                            }
                            return {
                              sender: senderRes.success,
                              frame: hexToBytes(frameHex),
                            };
                          },
                          catch: (err) => err,
                        }).pipe(
                          Effect.ensuring(
                            Effect.sync(() => credential.fill(0)),
                          ),
                        ),
                      installed: recoveredKeys,
                      submitOriginalAsRecovery: (
                        record: Uint8Array,
                        _identity: any,
                        recoveryCredential: Uint8Array,
                        evidence: Uint8Array | null,
                      ) =>
                        Effect.tryPromise({
                          try: async () => {
                            const reqId = bytesToHex(
                              e2eeProtocol.hashRecordBytes(record).toBytes(),
                            );
                            const reply = await deps.bridge.cloud({
                              transport: 'convex',
                              kind: 'action',
                              path: 'e2eeWorkspaces:appendRecord',
                              workspaceId,
                              args: {
                                workspaceId,
                                requestId: reqId,
                                recordHex: bytesToHex(record),
                                signerCredential:
                                  bytesToHex(recoveryCredential),
                                ...(evidence
                                  ? {
                                      evidenceHex: bytesToHex(evidence),
                                      credentialHash: newDeviceCredentialHash,
                                    }
                                  : {}),
                              },
                            });
                            if (
                              !reply.ok ||
                              !reply.value ||
                              typeof reply.value !== 'object'
                            ) {
                              throw new ContractError(
                                reply.errorCode ?? 'e2ee_append_failed',
                                false,
                              );
                            }
                            const status = (reply.value as { status?: string })
                              .status;
                            return {
                              outcome:
                                status === 'committed'
                                  ? ('Committed' as const)
                                  : ('Conflict' as const),
                              record: new Uint8Array(record),
                            };
                          },
                          catch: (err) => err,
                        }).pipe(
                          Effect.ensuring(
                            Effect.sync(() => recoveryCredential.fill(0)),
                          ),
                        ),
                      acquirePersonal: () => Effect.succeed(personalDevice!),
                    };
                  }),
              });

              const workflow = yield* e2eeCore.makeWorkspaceRecovery(
                plan.workflow,
              );
              const result = yield* workflow.restoreFromRecovery({
                personal: personalDevice!,
                submitOriginalAsRecovery: plan.submitOriginalAsRecovery,
              });

              if (result.outcome !== 'Committed') {
                seeds.signatureSeed.fill(0);
                seeds.encryptionSeed.fill(0);
                seeds.transportSeed.fill(0);
                continue;
              }

              // Fetch final verified ledger including our newly admitted personal device.
              const finalLedger = yield* Effect.tryPromise({
                try: () =>
                  fetchAndVerifyWorkspaceLedger(deps.bridge, upstream, {
                    workspaceId,
                    credential: newDeviceCredential,
                    expectedGenesisHash: String(
                      reference.genesis,
                    ).toLowerCase(),
                  }),
                catch: (err) => err,
              });
              if (!finalLedger.ok) {
                seeds.signatureSeed.fill(0);
                seeds.encryptionSeed.fill(0);
                seeds.transportSeed.fill(0);
                continue;
              }

              const newDeviceIdHex = bytesToHex(keySetRes.success.deviceId);
              const safetyNumber = formatSafetyNumber(
                keySetRes.success.deviceId,
              );

              // Self-seal each recovered opaque EpochKey into a signed X-Wing HPKE
              // envelope for this newly admitted device so custody stores only
              // authenticated envelopes (zero raw EpochKey bytes exposed in JS).
              const epochKeys = new Map<number, Uint8Array>();
              const epochEnvelopes = new Map<
                number,
                { readonly senderDeviceId: string; readonly frame: Uint8Array }
              >();
              const epochEnvelopesRecord: Record<
                string,
                { senderDeviceId: string; frameBase64: string }
              > = {};
              const baseMaterial = {
                workspaceId,
                accountId: deps.accountId,
                genesisHash: finalLedger.genesisHash,
                deviceId: newDeviceIdHex,
                safetyNumber,
                deviceCredential: newDeviceCredential,
                epoch: finalLedger.epoch,
                ledgerHead: finalLedger.ledgerHead,
                ledgerPosition: finalLedger.ledgerPosition,
                seeds,
                epochKeys,
                epochEnvelopes,
                verifiedLedger: finalLedger.verifiedLedger,
              };

              for (const [ep, keyObj] of recoveredKeys.entries()) {
                const sealed = yield* Effect.tryPromise({
                  try: () =>
                    sealEpochEnvelopeForRecipient(upstream, {
                      material: baseMaterial,
                      recipientDeviceIdHex: newDeviceIdHex,
                      epoch: ep,
                      epochKey: keyObj,
                      ledger: finalLedger.verifiedLedger,
                    }),
                  catch: (err) => err,
                });
                const frameBytes = hexToBytes(sealed.frameHex);
                epochEnvelopes.set(ep, {
                  senderDeviceId: newDeviceIdHex,
                  frame: frameBytes,
                });
                epochEnvelopesRecord[String(ep)] = {
                  senderDeviceId: newDeviceIdHex,
                  frameBase64: bytesToBase64(frameBytes),
                };
              }

              yield* Effect.tryPromise({
                try: () =>
                  sealCustodySlot(deps.bridge, deps.accountId, workspaceId, {
                    v: 2,
                    workspaceId,
                    genesisHash: finalLedger.genesisHash,
                    deviceId: newDeviceIdHex,
                    safetyNumber,
                    deviceCredential: newDeviceCredential,
                    epoch: finalLedger.epoch,
                    ledgerHead: finalLedger.ledgerHead,
                    ledgerPosition: finalLedger.ledgerPosition,
                    signatureSeedBase64: bytesToBase64(seeds.signatureSeed),
                    encryptionSeedBase64: bytesToBase64(seeds.encryptionSeed),
                    transportSeedBase64: bytesToBase64(seeds.transportSeed),
                    epochKeysBase64: {},
                    ...(Object.keys(epochEnvelopesRecord).length > 0
                      ? { epochEnvelopes: epochEnvelopesRecord }
                      : {}),
                  }),
                catch: (err) => err,
              });

              deps.session.installUnlockedMaterial(baseMaterial);
              installed = true;

              restoredIds.push(workspaceId);
              if (!primaryWorkspaceId) primaryWorkspaceId = workspaceId;
              if (!primaryGenesisHash) {
                primaryGenesisHash = finalLedger.genesisHash;
              }
            } finally {
              if (!installed) {
                seeds.signatureSeed.fill(0);
                seeds.encryptionSeed.fill(0);
                seeds.transportSeed.fill(0);
              }
              recoveredKeys.dispose();
            }
          }
        }).pipe(Effect.provide(vaultLayer)),
      ) as Effect.Effect<void, unknown, never>,
    );

    if (restoredIds.length === 0) {
      return {
        ok: false,
        ...(params.workspaceId ? { workspaceId: params.workspaceId } : {}),
        errorCode: 'e2ee_recovery_failed',
      };
    }

    return {
      ok: true,
      ...(primaryWorkspaceId ? { workspaceId: primaryWorkspaceId } : {}),
      ...(primaryGenesisHash ? { genesisHash: primaryGenesisHash } : {}),
      restoredWorkspaceIds: restoredIds,
      summary: `Restored ${restoredIds.length} workspace(s)`,
    };
  } catch (err) {
    return {
      ok: false,
      ...(params.workspaceId ? { workspaceId: params.workspaceId } : {}),
      errorCode: mapRecoveryVaultErrorCode(err),
    };
  }
}
