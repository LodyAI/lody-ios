import type { Flock, ScanValueRow } from '@loro-dev/flock-wasm/base64';
import { projectRows } from '../protocol/catalog.ts';

const projectKeys = ['localProject', 'cmd'] as const;
const usageKeys = ['agentConfig', 'acpCapability', 'rateLimit'] as const;
const optionKeys = [
  'acpCapability',
  'acpModelConfigOptions',
  'acpModelConfigOptionsShape',
  'agentConfig',
] as const;
const providerKeys = ['agentConfig', 'providerSetup'] as const;
const catalogKeys = new Set<string>([...projectKeys, ...usageKeys]);
const providerDependencies = new Set<string>([
  ...providerKeys,
  'acpCapability',
  'providerSetupCancellation',
]);

// Only live watches may share rows. Standalone reads have no invalidation
// source, and a replacement replica must never inherit a machine ID's cache.
const live = new WeakMap<Flock, MachineRows>();

function scan(flock: Flock, key: string) {
  const prefix = key === 'cmd' ? ['cmd', 'deleteLocalProject'] : [key];
  return flock.scan({ prefix, includeRaw: false });
}

export function machineOptionRows(flock: Flock, local: boolean) {
  const cache = live.get(flock);
  const keys = local ? [...optionKeys, ...projectKeys] : optionKeys;
  return keys.flatMap((key) => cache?.read(key) ?? scan(flock, key));
}

export class MachineRows {
  readonly flock: Flock;
  private readonly unsubscribe: () => void;
  private readonly rows = new Map<string, ScanValueRow[]>();
  private catalog?: ReturnType<typeof projectRows>;
  private providersDirty = true;

  constructor(flock: Flock) {
    this.flock = flock;
    // Observe the replica itself, including local writes, merge and HTTP
    // imports. Option requests can precede the coalesced catalog publish.
    this.unsubscribe = flock.subscribe((batch) => {
      if (!Array.isArray(batch?.events) || !batch.events.length) {
        this.reset();
        return;
      }
      for (const event of batch.events) {
        const key = event?.key;
        if (!Array.isArray(key) || typeof key[0] !== 'string') {
          this.reset();
          return;
        }
        const prefix = key[0];
        if (prefix === 'cmd' && key[1] !== 'deleteLocalProject') continue;
        if (catalogKeys.has(prefix)) this.catalog = undefined;
        if (providerDependencies.has(prefix)) this.providersDirty = true;
        const rows = this.rows.get(prefix);
        if (!rows) continue;
        // Preserve Flock scan order. A tombstone still occupies its slot.
        // For a new key, let Flock position it on the next prefix read.
        const index = rows.findIndex(
          (row) =>
            row.key.length === key.length &&
            row.key.every((v, i) => v === key[i]),
        );
        if (index < 0) this.rows.delete(prefix);
        else rows[index] = { key, value: event.value };
      }
    });
    live.set(flock, this);
  }

  private reset() {
    this.rows.clear();
    this.catalog = undefined;
    this.providersDirty = true;
  }

  dispose() {
    if (live.get(this.flock) === this) live.delete(this.flock);
    this.unsubscribe();
    this.reset();
  }

  read(key: string) {
    let rows = this.rows.get(key);
    if (!rows) {
      rows = scan(this.flock, key);
      this.rows.set(key, rows);
    }
    return rows;
  }

  project(machineId: string) {
    return (this.catalog ??= projectRows(
      [...projectKeys, ...usageKeys].flatMap((key) => this.read(key)),
      machineId,
    ));
  }

  changedProviderRows() {
    if (!this.providersDirty) return;
    const rows = providerKeys.flatMap((key) => this.read(key));
    this.providersDirty = false;
    return rows;
  }
}
