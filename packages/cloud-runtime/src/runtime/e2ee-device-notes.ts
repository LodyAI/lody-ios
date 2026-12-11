import type { WorkspaceRepoSession } from './workspace-repo.ts';
import {
  base64ToBytes,
  bytesToBase64,
  loadUpstreamE2ee,
  openWithKek,
  sealWithKek,
  type E2eeHostBridge,
  type E2eeSessionController,
  type UpstreamE2eeModule,
} from './e2ee-session.ts';

/**
 * Device notes of an encrypted workspace (`specs/e2ee/device-notes.md` in LodyAI/Lody): a small
 * Flock document `{workspaceId}:dn` inside the workspace's encrypted content. The approving
 * device records what its approval page showed and when; a device adds its own name once.
 * Notes are display text only. Nothing here feeds verification, authorization, key delivery,
 * the choice of a revocation target or the safety code. The format lives in the vendored
 * `@lody/shared/e2ee-device-notes`; this file only decides when this phone reads and writes it.
 */

const DRAFTS_SLOT = 'device-notes.v1';
/** A device still absent from the verified ledger after this long was never admitted. */
const DRAFT_ABANDONED_MS = 7 * 24 * 60 * 60 * 1000;
const RETRY_MS = [5_000, 15_000, 60_000, 300_000] as const;
const READ_TIMEOUT_MS = 8_000;

export interface DeviceApproval {
  readonly deviceId: string;
  /** Exactly the label the approval page showed; none when the request carries none. */
  readonly label?: string;
  readonly at: number;
}

/** Waiting notes of one workspace on this phone, sealed with the account key. */
interface Waiting {
  readonly v: 1;
  approvals: DeviceApproval[];
  /** The own device whose self row has been written. */
  selfDeviceId?: string;
}

export interface DeviceNote {
  readonly label?: string;
  readonly labelBy?: 'approver' | 'device';
  readonly approvedAt?: number;
}

export interface DeviceNotesDeps {
  readonly bridge: E2eeHostBridge;
  readonly session: Pick<
    E2eeSessionController,
    'requireUnlocked' | 'getDeviceProfile' | 'onUnlocked'
  >;
  readonly getAccountId: () => string;
  readonly getRepo: () => WorkspaceRepoSession | undefined;
  readonly now?: () => number;
}

const aad = (accountId: string, workspaceId: string) => [
  'lody-ios-device-notes-v1',
  accountId,
  workspaceId,
];

/** The ledger's own device ids, lowercase hex, with this device's kind. */
function ledgerDevices(material: {
  verifiedLedger?: unknown;
}): Map<string, string> {
  const ledger = material.verifiedLedger as
    | {
        inspectState?: () => {
          devices?: ReadonlyMap<string, { kind?: string }>;
        };
      }
    | undefined;
  const devices = new Map<string, string>();
  for (const [id, device] of ledger?.inspectState?.()?.devices ?? [])
    devices.set(id.toLowerCase(), String(device.kind ?? ''));
  return devices;
}

export function createDeviceNotes(deps: DeviceNotesDeps) {
  const now = deps.now ?? Date.now;
  const queues = new Map<string, Promise<unknown>>();
  const timers = new Map<string, ReturnType<typeof setTimeout>>();
  const attempts = new Map<string, number>();

  /** One reader or writer per workspace at a time. */
  function serial<T>(workspaceId: string, work: () => Promise<T>): Promise<T> {
    const next = (queues.get(workspaceId) ?? Promise.resolve())
      .catch(() => undefined)
      .then(work);
    queues.set(workspaceId, next);
    return next;
  }

  async function load(workspaceId: string): Promise<Waiting> {
    const accountId = deps.getAccountId();
    const reply = await deps.bridge.custody({
      operation: 'readSlot',
      accountId,
      workspaceId,
      slot: DRAFTS_SLOT,
    });
    if (!reply.ok || !reply.dataBase64) return { v: 1, approvals: [] };
    try {
      const opened = await openWithKek(
        deps.bridge,
        accountId,
        aad(accountId, workspaceId),
        base64ToBytes(reply.dataBase64),
      );
      const parsed = JSON.parse(new TextDecoder().decode(opened)) as Waiting;
      if (parsed.v !== 1 || !Array.isArray(parsed.approvals))
        return { v: 1, approvals: [] };
      return parsed;
    } catch {
      // An unreadable draft loses display text, never an approval.
      return { v: 1, approvals: [] };
    }
  }

  async function save(workspaceId: string, waiting: Waiting): Promise<void> {
    const accountId = deps.getAccountId();
    await deps.bridge.custody({
      operation: 'writeSlot',
      accountId,
      workspaceId,
      slot: DRAFTS_SLOT,
      dataBase64: bytesToBase64(
        await sealWithKek(
          deps.bridge,
          accountId,
          aad(accountId, workspaceId),
          new TextEncoder().encode(JSON.stringify(waiting)),
        ),
      ),
    });
  }

  /** This host's own text, or undefined while its model is unknown. */
  async function ownLabel(upstream: UpstreamE2eeModule) {
    const { model, os, osVersion } = deps.session.getDeviceProfile();
    if (!model) return undefined;
    return upstream.e2eeDeviceNotes.formatE2eeDeviceLabel({
      model,
      os,
      osVersion,
    }) as string | undefined;
  }

  /** The text for this phone's pairing requests; undefined until its model is known. */
  async function requestLabel(): Promise<string | undefined> {
    return ownLabel(await loadUpstreamE2ee());
  }

  /**
   * The upstream writer expects a loro-repo handle. This phone syncs through its workspace
   * repo session instead, so a handle is built from it and the upstream rules run unchanged:
   * read the remote document first, write a row only when its key is absent, sync again.
   */
  async function write(
    upstream: UpstreamE2eeModule,
    repo: WorkspaceRepoSession,
    workspaceId: string,
    writes: readonly unknown[],
  ): Promise<boolean> {
    const signal = AbortSignal.timeout(30_000);
    const streamId = upstream.e2eeDeviceNotes.getE2eeDeviceNotesFlockDocId(
      workspaceId,
    ) as string;
    const handle = {
      async openFlockDoc() {
        const flock = (await repo.syncFlockOnce(streamId, signal)).flock;
        let written = false;
        return {
          flock: {
            scan: () => flock.scan(),
            get: (key: string[]) => flock.get(key),
            put: (key: string[], value: never) => {
              written = true;
              flock.put(key, value);
            },
            txn: <T>(work: () => T) => flock.txn(work),
          },
          async syncOnce() {
            if (written) await repo.persistFlock(streamId, flock);
            const synced = await repo.syncFlockOnce(streamId, signal);
            return { outcome: synced.result.ok ? 'synced' : 'failed' };
          },
        };
      },
    };
    return upstream.e2eeDeviceNotes.writeE2eeDeviceNotes(
      handle,
      workspaceId,
      writes,
    ) as Promise<boolean>;
  }

  /** One round: true when nothing is left to write, false to try again later. */
  async function flushNow(workspaceId: string): Promise<boolean> {
    const material = deps.session.requireUnlocked(workspaceId);
    const repo = deps.getRepo();
    if (!repo || repo.workspaceId !== workspaceId || repo.destroyed())
      return false;
    const upstream = await loadUpstreamE2ee();
    const devices = ledgerDevices(material);
    const waiting = await load(workspaceId);
    const approvals = waiting.approvals.filter((draft) =>
      devices.has(draft.deviceId),
    );
    const unsettled = waiting.approvals.filter(
      (draft) =>
        !devices.has(draft.deviceId) && now() - draft.at < DRAFT_ABANDONED_MS,
    );
    const selfId = material.deviceId.toLowerCase();
    const selfPending =
      devices.get(selfId) === 'personal' && waiting.selfDeviceId !== selfId;
    const label = selfPending ? await ownLabel(upstream) : undefined;
    const writes: unknown[] = approvals.map((draft) => ({
      by: 'approver',
      ...draft,
    }));
    if (label) writes.push({ by: 'device', deviceId: selfId, label });
    if (writes.length > 0) {
      if (!(await write(upstream, repo, workspaceId, writes))) return false;
    }
    waiting.approvals = unsettled;
    if (label) waiting.selfDeviceId = selfId;
    if (writes.length > 0 || unsettled.length !== waiting.approvals.length)
      await save(workspaceId, waiting);
    return unsettled.length === 0 && (!selfPending || !!label);
  }

  function schedule(workspaceId: string): void {
    clearTimeout(timers.get(workspaceId));
    const attempt = attempts.get(workspaceId) ?? 0;
    attempts.set(workspaceId, attempt + 1);
    const timer = setTimeout(
      () => void flush(workspaceId),
      RETRY_MS[Math.min(attempt, RETRY_MS.length - 1)],
    );
    // A retry never keeps a host process alive on its own.
    (timer as { unref?: () => void }).unref?.();
    timers.set(workspaceId, timer);
  }

  /** Never throws and never delays an approval; a failed round is retried later. */
  function flush(workspaceId: string): Promise<boolean> {
    return serial(workspaceId, async () => {
      let done = false;
      try {
        done = await flushNow(workspaceId);
      } catch {
        // Locked, offline or read-only: the note waits.
      }
      if (done) {
        attempts.delete(workspaceId);
        clearTimeout(timers.get(workspaceId));
        timers.delete(workspaceId);
      } else schedule(workspaceId);
      return done;
    });
  }

  /**
   * Keeps what the approval page showed until the verified ledger holds the device. The first
   * approval's time stays: a retry of the same approval is not a new approval.
   */
  function remember(workspaceId: string, approval: DeviceApproval): void {
    void serial(workspaceId, async () => {
      const upstream = await loadUpstreamE2ee();
      const label = upstream.e2eeDeviceNotes.cleanE2eeDeviceLabel(
        approval.label,
      ) as string | undefined;
      const waiting = await load(workspaceId);
      if (
        waiting.approvals.some((draft) => draft.deviceId === approval.deviceId)
      )
        return;
      waiting.approvals.push({
        deviceId: approval.deviceId,
        ...(label ? { label } : {}),
        at: approval.at,
      });
      await save(workspaceId, waiting);
    })
      .catch(() => undefined)
      .then(() => {
        attempts.delete(workspaceId);
        return flush(workspaceId);
      });
  }

  /** What notes say about the devices of an open workspace; empty when they cannot be read. */
  function read(workspaceId: string): Promise<ReadonlyMap<string, DeviceNote>> {
    return serial(workspaceId, async () => {
      const repo = deps.getRepo();
      if (!repo || repo.workspaceId !== workspaceId || repo.destroyed())
        return new Map<string, DeviceNote>();
      try {
        const upstream = await loadUpstreamE2ee();
        const streamId = upstream.e2eeDeviceNotes.getE2eeDeviceNotesFlockDocId(
          workspaceId,
        ) as string;
        const synced = await repo.syncFlockOnce(
          streamId,
          AbortSignal.timeout(READ_TIMEOUT_MS),
        );
        const flock = synced.result.ok ? synced.flock : undefined;
        // A withheld or unreachable document leaves IDs and types, never a wrong name.
        if (!flock) return new Map<string, DeviceNote>();
        return upstream.e2eeDeviceNotes.readE2eeDeviceNotes(flock) as Map<
          string,
          DeviceNote
        >;
      } catch {
        return new Map<string, DeviceNote>();
      }
    });
  }

  const stop = deps.session.onUnlocked((workspaceId) => {
    attempts.delete(workspaceId);
    void flush(workspaceId);
  });

  return {
    remember,
    flush,
    read,
    requestLabel,
    dispose() {
      stop();
      for (const timer of timers.values()) clearTimeout(timer);
      timers.clear();
    },
  };
}

export type DeviceNotes = ReturnType<typeof createDeviceNotes>;
