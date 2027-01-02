import { decode } from '@ipld/dag-cbor';
import { Effect } from 'effect';
import { ContractError } from './channel.ts';
import {
  E2eeSessionController,
  bytesToHex,
  fetchAndVerifyWorkspaceLedger,
  type E2eeHostBridge,
  type UpstreamE2eeModule,
} from './e2ee-session.ts';

/** One of the account's encrypted workspaces, as the service lists it. */
export interface RecoveryWorkspace {
  readonly id: string;
  readonly name: string;
  readonly genesisHash?: string;
}

interface RecoveryScope {
  readonly session: E2eeSessionController;
  readonly bridge: E2eeHostBridge;
  readonly accountId: string;
}

interface RecoveryJournal {
  readonly list: (
    prefix: string,
  ) => Effect.Effect<
    readonly { readonly key: string; readonly value: Uint8Array }[],
    unknown
  >;
}

/** Some workspaces that need this operation cannot take part in it. */
export class RecoveryWorkspacesMissing extends ContractError {
  readonly names: readonly string[];
  constructor(names: readonly string[]) {
    super('e2ee_recovery_workspace_missing', false);
    this.names = names;
  }
}

/** Every encrypted workspace of the account. A failed read is never "none". */
export async function queryE2eeWorkspaces(
  bridge: E2eeHostBridge,
): Promise<readonly RecoveryWorkspace[]> {
  const reply = await bridge.cloud({
    transport: 'convex',
    kind: 'query',
    path: 'e2eeMembers:workspaces',
    args: {},
  });
  if (!reply.ok || !Array.isArray(reply.value)) {
    throw new ContractError(reply.errorCode ?? 'e2ee_recovery_storage', true);
  }
  return reply.value.map((item) => {
    const row = (item ?? {}) as Record<string, unknown>;
    const id = [row.id, row.workspaceId].find(
      (value): value is string => typeof value === 'string' && value !== '',
    );
    if (!id) throw new ContractError('e2ee_recovery_storage', true);
    const name = typeof row.name === 'string' ? row.name.trim() : '';
    return {
      id,
      name: name || id,
      ...(typeof row.genesisHash === 'string' && row.genesisHash
        ? { genesisHash: row.genesisHash.toLowerCase() }
        : {}),
    };
  });
}

const UNSENT_REPORTS = new Set([
  'e2eeWorkspaces:reportDeviceProfile',
  'e2eeMailbox:status',
]);

/**
 * Opens a workspace from the keys stored on this device, with the checks of
 * `activateWorkspace`, in a session of its own: the app's session holds the keys of one
 * workspace at a time and keeps showing the one that is open.
 */
async function openStoredWorkspace(
  scope: RecoveryScope,
  workspace: RecoveryWorkspace,
) {
  const session = new E2eeSessionController({
    custody: (params) => scope.bridge.custody(params),
    cloud: async (params) =>
      params.transport === 'convex' && UNSENT_REPORTS.has(params.path)
        ? { ok: false }
        : await scope.bridge.cloud(params),
    emitState: () => {},
  });
  const genesis =
    scope.session.pinnedGenesisHash(workspace.id) ?? workspace.genesisHash;
  const state = await session
    .activateWorkspace(workspace.id, scope.accountId, genesis)
    .then((event) => event.state)
    .catch(() => 'error' as const);
  return { workspace, session, state };
}

export type OpenedWorkspace = Awaited<ReturnType<typeof openStoredWorkspace>>;

/** Opens each workspace beside the app's own session, and closes them all when `use` ends. */
export async function withOpenedWorkspaces<T>(
  scope: RecoveryScope,
  workspaces: readonly RecoveryWorkspace[],
  use: (opened: readonly OpenedWorkspace[]) => Promise<T>,
): Promise<T> {
  const opened = await Promise.all(
    workspaces.map((workspace) => openStoredWorkspace(scope, workspace)),
  );
  try {
    return await use(opened);
  } finally {
    for (const { session } of opened) session.dispose();
  }
}

/** The account's own active recovery devices in a workspace's verified ledger, or
 * `undefined` when the ledger cannot be read. */
async function readOwnRecoveryDevices(
  scope: RecoveryScope,
  upstream: UpstreamE2eeModule,
  workspace: RecoveryWorkspace,
): Promise<ReadonlySet<string> | undefined> {
  const { e2eeProtocol } = upstream;
  const userId = e2eeProtocol.accountUserId(scope.accountId);
  if (userId._tag !== 'Success') return undefined;
  const genesis =
    scope.session.pinnedGenesisHash(workspace.id) ?? workspace.genesisHash;
  const fetched = await fetchAndVerifyWorkspaceLedger(scope.bridge, upstream, {
    workspaceId: workspace.id,
    ...(genesis ? { expectedGenesisHash: genesis } : {}),
  }).catch(() => undefined);
  if (!fetched?.ok) return undefined;
  const state = fetched.verifiedLedger.inspectState();
  const own = new Set<string>();
  for (const device of state.devices.values()) {
    const member = state.members.get(bytesToHex(device.membershipId.toBytes()));
    if (device.kind === 'recovery' && member?.userId.equals(userId.success)) {
      own.add(e2eeProtocol.transportKeyHex(device));
    }
  }
  return own;
}

/**
 * Runs a replacement over every workspace whose keys are stored on this device. Finishing
 * one retires the old backup for the whole account, so a workspace that has a backup and
 * cannot be opened here, or cannot be checked, refuses it before anything is sent.
 */
export async function withReplaceableWorkspaces<T>(
  scope: RecoveryScope,
  upstream: UpstreamE2eeModule,
  use: (opened: readonly OpenedWorkspace[]) => Promise<T>,
): Promise<T> {
  const workspaces = await queryE2eeWorkspaces(scope.bridge);
  return withOpenedWorkspaces(scope, workspaces, async (opened) => {
    const missing = await Promise.all(
      opened
        .filter(({ state }) => state !== 'unlocked')
        .map(async ({ workspace }) => {
          const own = await readOwnRecoveryDevices(scope, upstream, workspace);
          return own?.size === 0 ? [] : [workspace.name];
        }),
    );
    if (missing.flat().length > 0) {
      throw new RecoveryWorkspacesMissing(missing.flat());
    }
    return use(opened.filter(({ state }) => state === 'unlocked'));
  });
}

/** Where this device can no longer sign, so it has nothing left to take back. */
const CANNOT_SIGN = new Set(['locked', 'revoked', 'awaiting_approval']);

/** Runs `use` over the workspaces in which this device may have added a recovery device
 * for `vaultId`. Only its journal tells. */
export async function withJournaledWorkspaces<T>(
  scope: RecoveryScope,
  journal: RecoveryJournal,
  vaultId: string,
  use: (opened: readonly OpenedWorkspace[]) => Promise<T>,
): Promise<T> {
  const workspaces = await queryE2eeWorkspaces(scope.bridge);
  const prefix = `vault-v1/${vaultId}/workspace/`;
  const rows = await Effect.runPromise(journal.list(prefix));
  const journaled = new Set(
    rows.map(({ key }) => key.slice(prefix.length).split('/')[0]),
  );
  const involved = workspaces.filter(
    ({ genesisHash }) =>
      journaled.size > 0 && (!genesisHash || journaled.has(genesisHash)),
  );
  return withOpenedWorkspaces(scope, involved, async (opened) => {
    const missing = opened.filter(
      ({ state }) => state !== 'unlocked' && !CANNOT_SIGN.has(state),
    );
    if (missing.length > 0) {
      throw new RecoveryWorkspacesMissing(
        missing.map(({ workspace }) => workspace.name),
      );
    }
    return use(opened.filter(({ state }) => state === 'unlocked'));
  });
}

interface JournaledEntry {
  readonly entryId?: string;
}
interface JournaledProgress {
  readonly reference?: JournaledEntry | null;
  readonly recoveryDevice?: string;
  readonly stage?: string;
  readonly testedEpoch?: number | null;
  readonly skipped?: boolean;
}
interface JournaledRenewal {
  readonly old?: JournaledEntry;
  readonly selected?: JournaledEntry | null;
  readonly done?: boolean;
}

const decodeRow = <T>(value: Uint8Array): T | undefined => {
  try {
    return decode(value) as T;
  } catch {
    return undefined;
  }
};

/** The recovery devices this device has tested for `vaultId`, by workspace genesis. One
 * that a renewal has not put into the backup yet does not count. */
async function readTestedRecoveryDevices(
  journal: RecoveryJournal,
  vaultId: string,
): Promise<ReadonlyMap<string, string>> {
  const prefix = `vault-v1/${vaultId}/workspace/`;
  const rows = await Effect.runPromise(journal.list(prefix)).catch(() => []);
  const unfinished = new Set<string | undefined>();
  for (const { key, value } of rows) {
    if (key.slice(prefix.length).split('/')[2] !== 'replacement') continue;
    const renewal = decodeRow<JournaledRenewal>(value);
    if (!renewal?.done) unfinished.add(renewal?.selected?.entryId);
  }
  const tested = new Map<string, string>();
  for (const { key, value } of rows) {
    const [genesis, , ...rest] = key.slice(prefix.length).split('/');
    if (!genesis || rest.length > 0) continue;
    const progress = decodeRow<JournaledProgress>(value);
    // Same rule as web and desktop: a backup counts once it has been tested.
    if (
      progress?.recoveryDevice &&
      progress.stage === 'recoverable' &&
      typeof progress.testedEpoch === 'number' &&
      !progress.skipped &&
      !unfinished.has(progress.reference?.entryId)
    ) {
      tested.set(genesis, progress.recoveryDevice);
    }
  }
  return tested;
}

/**
 * Whether each workspace can be restored from `vaultId`. The journal alone cannot tell: a
 * replacement may have revoked the recovery device since. `backedUp` needs a tested one
 * that is active in the verified ledger, `backupMissing` a verified ledger without any.
 * Neither means that this device cannot tell.
 */
export async function readBackupStates(
  scope: RecoveryScope,
  upstream: UpstreamE2eeModule,
  journal: RecoveryJournal,
  vaultId: string,
  workspaces: readonly RecoveryWorkspace[],
): Promise<
  ReadonlyMap<
    string,
    { readonly backedUp: boolean; readonly backupMissing: boolean }
  >
> {
  const tested = await readTestedRecoveryDevices(journal, vaultId);
  return new Map(
    await Promise.all(
      workspaces.map(async (workspace) => {
        const own = await readOwnRecoveryDevices(scope, upstream, workspace);
        const device = tested.get(workspace.genesisHash ?? '');
        return [
          workspace.id,
          {
            backedUp: device !== undefined && own?.has(device) === true,
            backupMissing: own?.size === 0,
          },
        ] as const;
      }),
    ),
  );
}

/**
 * Core's `setup`, also for a workspace whose recovery device was revoked while the backup
 * stayed. The ledger never admits that device again, so core's `replace` puts a new one
 * into the same backup. An interrupted renewal resumes from its journal.
 */
export const setUpWorkspaceBackup = Effect.fnUntraced(function* (input: {
  readonly upstream: UpstreamE2eeModule;
  readonly workflow: any;
  readonly vault: any;
  readonly journal: RecoveryJournal;
  readonly genesisHash: string;
  readonly membershipId: string;
  readonly ledger: () => Effect.Effect<any, unknown>;
}) {
  const index = yield* input.vault.readIndex() as Effect.Effect<any, unknown>;
  const entryId: string | undefined = index.value.entries.find(
    (entry: any) =>
      !entry.retired &&
      entry.genesis === input.genesisHash &&
      entry.membershipId === input.membershipId,
  )?.entryId;
  if (!entryId) return yield* input.workflow.setup() as Effect.Effect<any>;

  const key = `vault-v1/${input.vault.vaultId}/workspace/${input.genesisHash}/${input.membershipId}`;
  const rows = yield* input.journal.list(key);
  const renewals = `${key}/replacement/`;
  let requestId = rows
    .filter((row) => row.key.startsWith(renewals))
    .find(({ value }) => {
      const renewal = decodeRow<JournaledRenewal>(value);
      return (
        renewal?.done === false &&
        [renewal.old?.entryId, renewal.selected?.entryId].includes(entryId)
      );
    })
    ?.key.slice(renewals.length);
  if (!requestId) {
    const entry = yield* input.vault.readCandidate(entryId) as Effect.Effect<
      any,
      unknown
    >;
    const deviceId: string | undefined = entry?.value.deviceId;
    if (entry) input.upstream.e2eeProtocol.wipeRecoveryPackage(entry.value);
    const ledger = yield* input.ledger();
    const revoked =
      deviceId !== undefined && ledger.classifyDevice(deviceId) === 'revoked';
    // Another device may have renewed this backup since this one last set it up.
    const own = rows.find((row) => row.key === key);
    const known =
      own && decodeRow<JournaledProgress>(own.value)?.reference?.entryId;
    if (!revoked && (!known || known === entryId)) {
      return yield* input.workflow.setup() as Effect.Effect<any>;
    }
    requestId = crypto.randomUUID();
  }
  const status = yield* input.workflow.replace({
    requestId,
    compromised: false,
  }) as Effect.Effect<any, unknown>;
  return { outcome: 'Committed' as const, status };
});
