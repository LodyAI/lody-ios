import { Effect } from 'effect';
import { ContractError } from './channel.ts';
import {
  bytesToHex,
  hexToBytes,
  loadUpstreamE2ee,
  readFreshEpochKey,
  type E2eeHostBridge,
  type E2eeSessionController,
  type UpstreamE2eeModule,
} from './e2ee-session.ts';

export interface E2eeMachineSharingDeps {
  readonly session: E2eeSessionController;
  readonly bridge: E2eeHostBridge;
  readonly getAccountId: () => string;
}

interface PendingSharingCommit {
  readonly requestId: string;
  readonly intentKey: string;
  readonly revision: number;
  readonly previousDigest: string | null;
  readonly expectedHead: Record<string, unknown> | null;
  readonly frameHex: string;
}

function randomHex16(): string {
  return bytesToHex(crypto.getRandomValues(new Uint8Array(16)));
}

function deriveMachineDocumentKey(
  upstream: UpstreamE2eeModule,
  epochKey: unknown,
  binding: {
    readonly workspaceId: string;
    readonly genesisHash: string;
    readonly machineId: string;
    readonly ownerMembershipId: string;
    readonly generation: string;
  },
  epoch: number,
) {
  const { e2eeProtocol } = upstream;
  const scopeRes = e2eeProtocol.machineSharingContentScope(binding, epoch);
  if (scopeRes._tag !== 'Success') {
    throw new ContractError('e2ee_machine_sharing_scope_invalid', false);
  }
  const keyRes = e2eeProtocol.deriveDocumentKey(scopeRes.success, epochKey);
  if (keyRes._tag !== 'Success') {
    throw new ContractError('e2ee_machine_sharing_key_failed', false);
  }
  return keyRes.success;
}

function resolveMachineBinding(
  upstream: UpstreamE2eeModule,
  workspaceId: string,
  genesisHash: string,
  verifiedLedger: any,
  machineId: string,
) {
  const state = verifiedLedger.inspectState();
  const devices: ReadonlyMap<string, any> = state.devices;
  let machineDevice: any;
  for (const d of devices.values()) {
    if (d?.kind === 'machine' && d.machineId === machineId) {
      machineDevice = d;
      break;
    }
  }
  if (!machineDevice) return undefined;
  const rawTransport =
    machineDevice.keyBundle?.transportPublicKey ??
    machineDevice.transportPublicKey ??
    (typeof upstream.e2eeProtocol.deviceTransportKey === 'function'
      ? upstream.e2eeProtocol.deviceTransportKey(machineDevice)
      : undefined);
  if (!rawTransport) return undefined;
  const transportPub =
    typeof rawTransport.toBytes === 'function'
      ? rawTransport
      : rawTransport instanceof Uint8Array
        ? upstream.e2eeProtocol.Bytes.signingPublicKey(rawTransport).success
        : undefined;
  if (!transportPub) return undefined;
  const genRes = upstream.e2eeProtocol.verifyMachineSharingGeneration({
    ledger: verifiedLedger,
    machineId,
    device: transportPub,
  });
  if (genRes._tag !== 'Success') return undefined;
  const ownerMembershipId = bytesToHex(machineDevice.membershipId.toBytes());
  const generation =
    typeof genRes.success.generation === 'string'
      ? genRes.success.generation
      : bytesToHex(genRes.success.generation.toBytes());
  return {
    machineGeneration: genRes.success,
    binding: {
      workspaceId,
      genesisHash: genesisHash.toLowerCase(),
      machineId,
      ownerMembershipId,
      generation,
    },
  };
}

async function readHeadAndVersion(
  bridge: E2eeHostBridge,
  credential: string,
  binding: {
    readonly workspaceId: string;
    readonly genesisHash: string;
    readonly machineId: string;
    readonly ownerMembershipId: string;
    readonly generation: string;
  },
): Promise<{
  readonly head: any | null;
  readonly version: any | null;
}> {
  let headReply = await bridge.cloud({
    transport: 'convex',
    kind: 'action',
    path: 'e2eeMachineSharing:readHead',
    workspaceId: binding.workspaceId,
    args: {
      credential,
      ...binding,
      includeVersion: true,
    },
  });
  if (!headReply.ok) {
    // Older backends may reject `includeVersion`; retry without it.
    headReply = await bridge.cloud({
      transport: 'convex',
      kind: 'action',
      path: 'e2eeMachineSharing:readHead',
      workspaceId: binding.workspaceId,
      args: {
        credential,
        ...binding,
      },
    });
  }
  if (!headReply.ok) {
    throw new ContractError(
      headReply.errorCode ?? 'e2ee_machine_sharing_read_failed',
      false,
    );
  }
  const head = headReply.value ?? null;
  if (
    !head ||
    typeof head !== 'object' ||
    (head as { status?: string }).status !== 'active'
  ) {
    return { head, version: null };
  }
  const activeHead = head as { revision: number; version?: unknown };
  if (activeHead.version && typeof activeHead.version === 'object') {
    return { head, version: activeHead.version };
  }
  const versionReply = await bridge.cloud({
    transport: 'convex',
    kind: 'action',
    path: 'e2eeMachineSharing:readVersion',
    workspaceId: binding.workspaceId,
    args: {
      credential,
      ...binding,
      revision: activeHead.revision,
    },
  });
  if (!versionReply.ok) {
    throw new ContractError(
      versionReply.errorCode ?? 'e2ee_machine_sharing_read_failed',
      false,
    );
  }
  return { head, version: versionReply.value ?? null };
}

export function createE2eeMachineSharingController(
  deps: E2eeMachineSharingDeps,
) {
  /** Pending commits keyed by `${accountId}:${workspaceId}:${machineId}:${generation}`. */
  const pendingCommits = new Map<string, PendingSharingCommit>();

  function scopeKey(
    accountId: string,
    workspaceId: string,
    machineId: string,
    generation: string,
  ): string {
    return `${accountId}:${workspaceId}:${machineId}:${generation}`;
  }

  return {
    clearPendingForWorkspace(workspaceId: string): void {
      for (const key of pendingCommits.keys()) {
        if (key.includes(`:${workspaceId}:`)) {
          pendingCommits.delete(key);
        }
      }
    },

    async e2eeMachineSharingList(params: { readonly workspaceId: string }) {
      const accountId = deps.getAccountId();
      if (!accountId) {
        throw new ContractError('e2ee_unauthenticated', false);
      }
      const { workspaceId } = params;
      await deps.session.refreshWorkspaceLedger(workspaceId).catch(() => {});
      const material = deps.session.requireUnlocked(workspaceId);
      const credential = material.deviceCredential ?? '';
      if (!credential) {
        throw new ContractError('e2ee_device_credential_missing', false);
      }
      const upstream = await loadUpstreamE2ee();
      const { e2eeProtocol } = upstream;
      const verifiedLedger = material.verifiedLedger as any;
      const state = verifiedLedger.inspectState();
      const ownDevice = state.devices.get(material.deviceId.toLowerCase());
      const ownMembershipId = ownDevice?.membershipId
        ? bytesToHex(ownDevice.membershipId.toBytes())
        : '';

      // Untrusted invalidation hints (best-effort; authority comes from verified frames).
      await deps.bridge
        .cloud({
          transport: 'convex',
          kind: 'query',
          path: 'e2eeMachineSharing:listVersions',
          workspaceId,
          args: { workspaceId },
        })
        .catch(() => {});

      const machineIds = new Set<string>();
      for (const d of state.devices.values()) {
        if (d?.kind === 'machine' && typeof d.machineId === 'string') {
          machineIds.add(d.machineId);
        }
      }

      const policies: Array<{
        machineId: string;
        ownerMembershipId: string;
        isOwner: boolean;
        generation: string;
        revision: number;
        sharedWithTeam: boolean;
        projects: string[];
        signerRevoked: boolean;
        needsReSign: boolean;
        removed: boolean;
      }> = [];

      for (const machineId of machineIds) {
        const resolved = resolveMachineBinding(
          upstream,
          workspaceId,
          material.genesisHash,
          verifiedLedger,
          machineId,
        );
        if (!resolved) continue;
        const { machineGeneration, binding } = resolved;
        const isOwner =
          ownMembershipId.length > 0 &&
          ownMembershipId === binding.ownerMembershipId;

        const { head, version } = await readHeadAndVersion(
          deps.bridge,
          credential,
          binding,
        );

        if (!head) {
          policies.push({
            machineId,
            ownerMembershipId: binding.ownerMembershipId,
            isOwner,
            generation: binding.generation,
            revision: 0,
            sharedWithTeam: false,
            projects: [],
            signerRevoked: false,
            needsReSign: false,
            removed: false,
          });
          continue;
        }
        if (head.status === 'removed') {
          policies.push({
            machineId,
            ownerMembershipId: binding.ownerMembershipId,
            isOwner,
            generation: binding.generation,
            revision: Number(head.revision ?? 0),
            sharedWithTeam: false,
            projects: [],
            signerRevoked: false,
            needsReSign: false,
            removed: true,
          });
          continue;
        }
        if (!version || typeof version.frameHex !== 'string') {
          continue;
        }

        const frame = hexToBytes(version.frameHex);
        // Try opening against current epoch first, then historical epochs if needed.
        let openedPolicy: any;
        for (let ep = material.epoch; ep >= 0; ep -= 1) {
          const epochKey = await Effect.runPromise(
            readFreshEpochKey(upstream, material, ep),
          ).catch(() => undefined);
          if (!epochKey) continue;
          let documentKey: unknown;
          try {
            documentKey = deriveMachineDocumentKey(
              upstream,
              epochKey,
              binding,
              ep,
            );
          } finally {
            e2eeProtocol.disposeEpochKey?.(epochKey);
          }
          try {
            const verified = await Effect.runPromise(
              e2eeProtocol.openMachineSharingPolicy({
                machineGeneration,
                ledger: verifiedLedger,
                binding,
                epoch: ep,
                documentKey,
                frame,
                expectedHead: {
                  revision: head.revision,
                  digest: head.digest,
                },
                previous: null,
              }) as Effect.Effect<any, unknown, never>,
            );
            openedPolicy = verified.inspect();
            break;
          } catch {
            // Try older epoch
          } finally {
            e2eeProtocol.disposeDocumentKey?.(documentKey);
          }
        }
        if (!openedPolicy) continue;

        const signerClass =
          typeof verifiedLedger.classifyDevice === 'function'
            ? verifiedLedger.classifyDevice(
                String(openedPolicy.signer).toLowerCase(),
              )
            : 'active';
        const signerRevoked = signerClass !== 'active';

        policies.push({
          machineId,
          ownerMembershipId: binding.ownerMembershipId,
          isOwner,
          generation: binding.generation,
          revision: openedPolicy.revision,
          sharedWithTeam: openedPolicy.sharedWithTeam === true,
          projects: Array.isArray(openedPolicy.projects)
            ? [...openedPolicy.projects]
            : [],
          signerRevoked,
          needsReSign: signerRevoked,
          removed: false,
        });
      }

      return { workspaceId, policies };
    },

    async e2eeMachineSharingUpdate(params: {
      readonly workspaceId: string;
      readonly machineId: string;
      readonly sharedWithTeam: boolean;
      readonly projects?: readonly string[];
    }) {
      const accountId = deps.getAccountId();
      if (!accountId) {
        throw new ContractError('e2ee_unauthenticated', false);
      }
      const { workspaceId, machineId } = params;
      await deps.session.refreshWorkspaceLedger(workspaceId).catch(() => {});
      const material = deps.session.requireUnlocked(workspaceId);
      const credential = material.deviceCredential ?? '';
      if (!credential) {
        throw new ContractError('e2ee_device_credential_missing', false);
      }
      const upstream = await loadUpstreamE2ee();
      const { e2eeProtocol } = upstream;
      const verifiedLedger = material.verifiedLedger as any;
      const state = verifiedLedger.inspectState();
      const ownDevice = state.devices.get(material.deviceId.toLowerCase());
      const ownMembershipId = ownDevice?.membershipId
        ? bytesToHex(ownDevice.membershipId.toBytes())
        : '';

      const resolved = resolveMachineBinding(
        upstream,
        workspaceId,
        material.genesisHash,
        verifiedLedger,
        machineId,
      );
      if (!resolved) {
        throw new ContractError('e2ee_machine_not_found', false);
      }
      const { machineGeneration, binding } = resolved;
      if (!ownMembershipId || ownMembershipId !== binding.ownerMembershipId) {
        throw new ContractError('e2ee_machine_sharing_owner_only', false);
      }

      const key = scopeKey(
        accountId,
        workspaceId,
        machineId,
        binding.generation,
      );
      const normalizedProjects = [
        ...new Set((params.projects ?? []).filter((p) => p.length > 0)),
      ].sort();
      const intentKey = JSON.stringify({
        sharedWithTeam: params.sharedWithTeam,
        projects: normalizedProjects,
      });

      // If we have an uncertain prior commit with the same intent, check `readRequest` first
      // and reuse the exact same `requestId` + `frameHex` (idempotent retry).
      let pending = pendingCommits.get(key);
      if (pending && pending.intentKey === intentKey) {
        const checkReply = await deps.bridge.cloud({
          transport: 'convex',
          kind: 'action',
          path: 'e2eeMachineSharing:readRequest',
          workspaceId,
          args: {
            credential,
            ...binding,
            requestId: pending.requestId,
          },
        });
        if (
          checkReply.ok &&
          checkReply.value &&
          typeof checkReply.value === 'object'
        ) {
          const val = checkReply.value as {
            status?: string;
            revision?: number;
          };
          pendingCommits.delete(key);
          if (val.status === 'removed') {
            return {
              ok: false,
              status: 'removed',
              errorCode: 'e2ee_machine_sharing_removed',
            };
          }
          return {
            ok: true,
            status: 'committed',
            revision: Number(val.revision ?? pending.revision),
          };
        }
      } else {
        pending = undefined;
      }

      if (!pending) {
        const { head } = await readHeadAndVersion(
          deps.bridge,
          credential,
          binding,
        );
        if (head && head.status === 'removed') {
          return {
            ok: false,
            status: 'removed',
            errorCode: 'e2ee_machine_sharing_removed',
          };
        }
        const expectedHead = head
          ? {
              ...binding,
              status: 'active' as const,
              revision: head.revision,
              digest: head.digest,
            }
          : null;
        const nextRevision = head ? Number(head.revision) + 1 : 1;
        const previousDigest = head ? String(head.digest) : null;
        const requestId = randomHex16();

        const keySetRes = e2eeProtocol.deriveDeviceKeySet(material.seeds);
        if (keySetRes._tag !== 'Success') {
          throw new ContractError('e2ee_device_keys_invalid', false);
        }
        const epochKey = await Effect.runPromise(
          readFreshEpochKey(upstream, material, material.epoch),
        );
        let documentKey: unknown;
        try {
          documentKey = deriveMachineDocumentKey(
            upstream,
            epochKey,
            binding,
            material.epoch,
          );
        } finally {
          e2eeProtocol.disposeEpochKey?.(epochKey);
        }
        const sealedFrame: Uint8Array = await Effect.runPromise(
          Effect.scoped(
            Effect.gen(function* () {
              const signer = yield* e2eeProtocol.makeDeviceKeySigner({
                signatureSeed: material.seeds.signatureSeed,
                encryptionPublicKey:
                  keySetRes.success.bundle.encryptionPublicKey,
                transportPublicKey: keySetRes.success.bundle.transportPublicKey,
              });
              const policy = {
                ...binding,
                sharedWithTeam: params.sharedWithTeam,
                projects: normalizedProjects,
                sessions: [],
                revision: nextRevision,
                previousDigest,
                requestId,
                signer: material.deviceId.toLowerCase(),
                issuedAt: Date.now(),
              };
              const sealed = yield* e2eeProtocol.sealMachineSharingPolicy({
                policy,
                epoch: material.epoch,
                documentKey,
                signer,
                ledger: () => Effect.succeed(verifiedLedger),
                machineGeneration,
              });
              return (sealed?.frame ?? sealed) as Uint8Array;
            }),
          ).pipe(
            Effect.ensuring(
              Effect.sync(() => e2eeProtocol.disposeDocumentKey?.(documentKey)),
            ),
          ) as Effect.Effect<Uint8Array, unknown, never>,
        );

        pending = {
          requestId,
          intentKey,
          revision: nextRevision,
          previousDigest,
          expectedHead,
          frameHex: bytesToHex(sealedFrame),
        };
        pendingCommits.set(key, pending);
      }

      const commitReply = await deps.bridge.cloud({
        transport: 'convex',
        kind: 'action',
        path: 'e2eeMachineSharing:commit',
        workspaceId,
        args: {
          credential,
          ...binding,
          expectedHead: pending.expectedHead,
          revision: pending.revision,
          previousDigest: pending.previousDigest,
          requestId: pending.requestId,
          frameHex: pending.frameHex,
        },
      });

      if (
        !commitReply.ok ||
        !commitReply.value ||
        typeof commitReply.value !== 'object'
      ) {
        // Uncertain network outcome: keep `pending` intact so next retry reuses `requestId` + `readRequest`.
        throw new ContractError(
          commitReply.errorCode ?? 'e2ee_machine_sharing_commit_uncertain',
          true,
        );
      }

      const outcome = commitReply.value as {
        status?: string;
        version?: { revision?: number };
      };
      pendingCommits.delete(key);

      if (outcome.status === 'committed') {
        return {
          ok: true,
          status: 'committed',
          revision: Number(outcome.version?.revision ?? pending.revision),
        };
      }
      if (outcome.status === 'conflict') {
        return {
          ok: false,
          status: 'conflict',
          errorCode: 'e2ee_machine_sharing_conflict',
        };
      }
      return {
        ok: false,
        status: 'removed',
        errorCode: 'e2ee_machine_sharing_removed',
      };
    },
  };
}
