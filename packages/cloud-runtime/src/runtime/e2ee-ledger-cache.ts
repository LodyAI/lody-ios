import {
  base64ToBytes,
  bytesToBase64,
  bytesToHex,
  hexToBytes,
  openWithKek,
  sealWithKek,
  type E2eeHostBridge,
  type UpstreamE2eeModule,
} from './e2ee-session.ts';

const LEDGER_DOC_ID = 'e2ee-ledger.v1';
const MARK_SLOT = 'ledger.mark.v1';
/** Records verified before yielding, so a long ledger never stalls the host heartbeat. */
const VERIFY_STEP = 16;

/** A ledger whose every record this process has verified. Holds no secrets. */
export interface KnownLedger {
  readonly genesisHash: string;
  readonly view: any;
  readonly records: readonly Uint8Array[];
  readonly recordsHex: readonly string[];
  /** Explicit 0-based ledger positions when local history is sparse (e.g. snapshot join). */
  readonly recordPositions?: readonly number[];
}

export interface LedgerRefusal {
  readonly state: 'revoked' | 'upgrade_required';
  readonly reason: string;
  readonly deviceId: string;
}

/**
 * The newest ledger tip this phone has verified, and a refusal of this device. Kept
 * in the Keychain, apart from the records, so old or lost records cannot undo it.
 */
interface LedgerMark {
  readonly v: 1;
  readonly genesisHash: string;
  readonly headHash: string;
  readonly length: number;
  readonly refusal?: LedgerRefusal;
}

type LedgerCheck =
  | { readonly ok: true; readonly view: any }
  | { readonly ok: false; readonly failure: any };

/**
 * Verifies every record, in steps. `base` is an already verified prefix. The result is
 * the same as one `verifyLedger` call: each step extends the previous verified view.
 */
export async function verifyLedgerRecords(
  upstream: UpstreamE2eeModule,
  args: {
    readonly genesisHash: string;
    readonly records: readonly Uint8Array[];
    readonly checkpoint: { readonly headHash: string; readonly length: number };
    readonly base?: any;
  },
): Promise<LedgerCheck> {
  const { e2eeProtocol } = upstream;
  const tip = e2eeProtocol.Bytes.recordHash(
    hexToBytes(args.checkpoint.headHash),
  );
  const anchor = e2eeProtocol.Bytes.genesisHash(hexToBytes(args.genesisHash));
  if (tip._tag !== 'Success' || anchor._tag !== 'Success') {
    return { ok: false, failure: { code: 'invalid_ledger_anchor' } };
  }
  let view = args.base;
  const start = view ? Number(view.length) : 0;
  let done = 0;
  do {
    const records = args.records.slice(done, done + VERIFY_STEP);
    done += records.length;
    const last = done >= args.records.length;
    const checkpoint = last
      ? { head: tip.success, length: args.checkpoint.length }
      : {
          head: e2eeProtocol.hashRecordBytes(records.at(-1)),
          length: start + done,
        };
    const result = view
      ? e2eeProtocol.extendLedger(view, records, checkpoint)
      : e2eeProtocol.verifyLedger({
          anchor: anchor.success,
          records,
          checkpoint,
        });
    if (result._tag !== 'Success')
      return { ok: false, failure: result.failure };
    view = result.success;
    if (!last) await new Promise((resolve) => setTimeout(resolve, 0));
  } while (done < args.records.length);
  return { ok: true, view };
}

function packRecords(records: readonly Uint8Array[]): Uint8Array {
  const out = new Uint8Array(
    records.reduce((total, record) => total + 4 + record.byteLength, 0),
  );
  const header = new DataView(out.buffer);
  let at = 0;
  for (const record of records) {
    header.setUint32(at, record.byteLength, false);
    out.set(record, at + 4);
    at += 4 + record.byteLength;
  }
  return out;
}

function unpackRecords(bytes: Uint8Array): Uint8Array[] {
  const header = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const records: Uint8Array[] = [];
  let at = 0;
  while (at < bytes.byteLength) {
    const end = at + 4 + header.getUint32(at, false);
    if (end > bytes.byteLength) throw new Error('e2ee_ledger_cache_corrupt');
    records.push(bytes.slice(at + 4, end));
    at = end;
  }
  return records;
}

/**
 * Keeps each workspace's ledger on the phone, per account. The records are sealed with
 * the account's Keychain key and stored in the native repo database; reading them
 * back always verifies every record. A ledger is only ever replaced by its continuation.
 */
export class E2eeLedgerCache {
  private readonly bridge: E2eeHostBridge;
  private readonly known = new Map<string, KnownLedger>();
  private readonly versions = new Map<string, number>();
  private pendingWrites = 0;
  private writes: Promise<void> = Promise.resolve();

  constructor(bridge: E2eeHostBridge) {
    this.bridge = bridge;
  }

  get hasPendingWrites(): boolean {
    return this.pendingWrites > 0;
  }

  /** Waits for every queued ledger write to settle. */
  flush(): Promise<void> {
    return this.writes;
  }

  /** Drops verified ledgers from memory, for example when the account changes. */
  clearMemory(): void {
    this.known.clear();
  }

  /** Returns the in-memory verified ledger for this scope without disk or network I/O. */
  getMemory(accountId: string, workspaceId: string): KnownLedger | undefined {
    return this.known.get(scopeKey(accountId, workspaceId));
  }

  /** The verified ledger of this scope: from memory, or from storage after full verification. */
  async load(
    upstream: UpstreamE2eeModule,
    accountId: string,
    workspaceId: string,
    genesisHash: string,
  ): Promise<KnownLedger | undefined> {
    const key = scopeKey(accountId, workspaceId);
    const held = this.known.get(key);
    if (held) {
      return sameHash(held.genesisHash, genesisHash) ? held : undefined;
    }
    try {
      const mark = await this.readMark(accountId, workspaceId);
      if (!mark || !sameHash(mark.genesisHash, genesisHash)) return undefined;
      const stored = await this.bridge.repoStorage?.({
        operation: 'loadDoc',
        accountId,
        workspaceId,
        docId: LEDGER_DOC_ID,
      });
      if (!stored?.snapshot) return undefined;
      const records = unpackRecords(
        await openWithKek(
          this.bridge,
          accountId,
          ledgerAad(accountId, workspaceId),
          base64ToBytes(stored.snapshot),
        ),
      );
      if (records.length < mark.length) return undefined;
      const checked = await verifyLedgerRecords(upstream, {
        genesisHash,
        records,
        checkpoint: {
          headHash: bytesToHex(
            upstream.e2eeProtocol.hashRecordBytes(records.at(-1)).toBytes(),
          ),
          length: records.length,
        },
      });
      if (!checked.ok || !holdsTip(upstream, checked.view, mark)) {
        return undefined;
      }
      const ledger: KnownLedger = {
        genesisHash,
        view: checked.view,
        records,
        recordsHex: records.map(bytesToHex),
      };
      // A newer ledger may have been verified while this one was being read.
      const newer = this.known.get(key);
      if (newer) return newer;
      this.known.set(key, ledger);
      return ledger;
    } catch {
      return undefined;
    }
  }

  /** Whether a fully verified `view` contains everything this phone has verified before. */
  async compare(
    upstream: UpstreamE2eeModule,
    accountId: string,
    workspaceId: string,
    view: any,
  ): Promise<'continues' | 'e2ee_ledger_rollback' | 'e2ee_ledger_fork'> {
    const held = this.known.get(scopeKey(accountId, workspaceId));
    const mark = await this.readMark(accountId, workspaceId).catch(
      () => undefined,
    );
    const continues =
      (!held ||
        upstream.e2eeProtocol.requireLedgerContinuation(held.view, view)
          ._tag === 'Success') &&
      (!mark || holdsTip(upstream, view, mark));
    if (continues) return 'continues';
    const verified = Math.max(
      held ? Number(held.view.length) : 0,
      mark?.length ?? 0,
    );
    return Number(view.length) < verified
      ? 'e2ee_ledger_rollback'
      : 'e2ee_ledger_fork';
  }

  /** Stores a ledger verified against the server. An older one is ignored. */
  remember(
    accountId: string,
    workspaceId: string,
    ledger: KnownLedger,
  ): Promise<void> {
    const key = scopeKey(accountId, workspaceId);
    const held = this.known.get(key);
    if (held && Number(held.view.length) > Number(ledger.view.length)) {
      return this.writes;
    }
    this.known.set(key, ledger);
    const version = (this.versions.get(key) ?? 0) + 1;
    this.versions.set(key, version);
    return this.enqueue(async () => {
      if (this.versions.get(key) !== version) return;
      const length = Number(ledger.view.length);
      const mark = await this.readMark(accountId, workspaceId).catch(
        () => undefined,
      );
      if (mark && mark.length > length) return;
      if (mark?.length !== length || !held) {
        // Best effort: without the records the next launch reads them all again.
        await this.writeRecords(accountId, workspaceId, ledger.records).catch(
          () => {},
        );
      }
      const nextMark: LedgerMark = {
        v: 1,
        genesisHash: ledger.genesisHash,
        headHash: bytesToHex(ledger.view.head.toBytes()),
        length,
        ...(mark?.refusal ? { refusal: mark.refusal } : {}),
      };
      if (mark && sameMark(mark, nextMark)) return;
      await this.writeMark(accountId, workspaceId, nextMark);
    });
  }

  /** Adds one record that `view` verified on top of the ledger held here. */
  extend(
    accountId: string,
    workspaceId: string,
    view: any,
    record: Uint8Array,
  ): Promise<void> {
    const held = this.known.get(scopeKey(accountId, workspaceId));
    if (!held || Number(view.length) !== held.records.length + 1) {
      return this.writes;
    }
    return this.remember(accountId, workspaceId, {
      genesisHash: held.genesisHash,
      view,
      records: [...held.records, record],
      recordsHex: [...held.recordsHex, bytesToHex(record)],
    });
  }

  /** The refusal last reported for this device, also after a restart without a connection. */
  async refusal(
    accountId: string,
    workspaceId: string,
    deviceId: string,
  ): Promise<LedgerRefusal | undefined> {
    await this.writes;
    const mark = await this.readMark(accountId, workspaceId).catch(
      () => undefined,
    );
    return mark?.refusal?.deviceId.toLowerCase() === deviceId.toLowerCase()
      ? mark.refusal
      : undefined;
  }

  /** Records a refusal, or removes it once the server's ledger shows the device active. */
  setRefusal(
    accountId: string,
    workspaceId: string,
    refusal: LedgerRefusal | undefined,
  ): Promise<void> {
    return this.enqueue(async () => {
      try {
        const mark = await this.readMark(accountId, workspaceId);
        if (!mark) return;
        if (!refusal && !mark.refusal) return;
        const { refusal: _previous, ...rest } = mark;
        const nextMark: LedgerMark = {
          ...rest,
          ...(refusal ? { refusal } : {}),
        };
        if (sameMark(mark, nextMark)) return;
        await this.writeMark(accountId, workspaceId, nextMark);
      } catch {
        // Without a stored refusal the local copy must not unlock this device.
        if (refusal) await this.removeRecords(accountId, workspaceId);
      }
    });
  }

  forget(accountId: string, workspaceId: string): Promise<void> {
    const key = scopeKey(accountId, workspaceId);
    this.known.delete(key);
    this.versions.set(key, (this.versions.get(key) ?? 0) + 1);
    return this.enqueue(async () => {
      await this.removeRecords(accountId, workspaceId);
      await this.bridge.custody({
        operation: 'deleteSlot',
        accountId,
        workspaceId,
        slot: MARK_SLOT,
      });
    });
  }

  private enqueue(write: () => Promise<void>): Promise<void> {
    this.pendingWrites += 1;
    this.writes = this.writes
      .then(write)
      .catch(() => {})
      .finally(() => {
        this.pendingWrites -= 1;
      });
    return this.writes;
  }

  private async writeRecords(
    accountId: string,
    workspaceId: string,
    records: readonly Uint8Array[],
  ): Promise<void> {
    if (!this.bridge.repoStorage) return;
    await this.bridge.repoStorage({
      operation: 'saveDocSnapshot',
      accountId,
      workspaceId,
      docId: LEDGER_DOC_ID,
      snapshot: bytesToBase64(
        await sealWithKek(
          this.bridge,
          accountId,
          ledgerAad(accountId, workspaceId),
          packRecords(records),
        ),
      ),
    });
  }

  private async removeRecords(
    accountId: string,
    workspaceId: string,
  ): Promise<void> {
    await this.bridge.repoStorage?.({
      operation: 'deleteDoc',
      accountId,
      workspaceId,
      docId: LEDGER_DOC_ID,
    });
  }

  private async readMark(
    accountId: string,
    workspaceId: string,
  ): Promise<LedgerMark | undefined> {
    const reply = await this.bridge.custody({
      operation: 'readSlot',
      accountId,
      workspaceId,
      slot: MARK_SLOT,
    });
    if (!reply.ok || !reply.dataBase64) return undefined;
    const mark = JSON.parse(
      new TextDecoder().decode(
        await openWithKek(
          this.bridge,
          accountId,
          markAad(accountId, workspaceId),
          base64ToBytes(reply.dataBase64),
        ),
      ),
    ) as LedgerMark;
    if (mark.v !== 1) throw new Error('e2ee_ledger_mark_invalid');
    return mark;
  }

  private async writeMark(
    accountId: string,
    workspaceId: string,
    mark: LedgerMark,
  ): Promise<void> {
    const reply = await this.bridge.custody({
      operation: 'writeSlot',
      accountId,
      workspaceId,
      slot: MARK_SLOT,
      dataBase64: bytesToBase64(
        await sealWithKek(
          this.bridge,
          accountId,
          markAad(accountId, workspaceId),
          new TextEncoder().encode(JSON.stringify(mark)),
        ),
      ),
    });
    if (!reply.ok) throw new Error('e2ee_ledger_mark_write_failed');
  }
}

const scopeKey = (accountId: string, workspaceId: string) =>
  JSON.stringify([accountId, workspaceId]);
const ledgerAad = (accountId: string, workspaceId: string) => [
  'lody-ios-ledger-v1',
  accountId,
  workspaceId,
];
const markAad = (accountId: string, workspaceId: string) => [
  'lody-ios-ledger-mark-v1',
  accountId,
  workspaceId,
];
const sameHash = (a: string, b: string) => a.toLowerCase() === b.toLowerCase();
const sameMark = (a: LedgerMark, b: LedgerMark) =>
  a.v === b.v &&
  sameHash(a.genesisHash, b.genesisHash) &&
  sameHash(a.headHash, b.headHash) &&
  a.length === b.length &&
  a.refusal?.state === b.refusal?.state &&
  a.refusal?.reason === b.refusal?.reason &&
  a.refusal?.deviceId === b.refusal?.deviceId;

function holdsTip(
  upstream: UpstreamE2eeModule,
  view: any,
  mark: LedgerMark,
): boolean {
  const head = upstream.e2eeProtocol.Bytes.recordHash(
    hexToBytes(mark.headHash),
  );
  if (head._tag !== 'Success') return false;
  const held = upstream.e2eeProtocol.hasVerifiedTip(view, {
    head: head.success,
    length: mark.length,
  });
  return held._tag === 'Success' && held.success === true;
}
