import { gcm } from '@noble/ciphers/aes.js';
import { hkdf } from '@noble/hashes/hkdf.js';
import { sha256 } from '@noble/hashes/sha2.js';
import { ContractError } from './channel.ts';
import { IndexedDbStorage, type RoostStorage } from './upstream-roost.js';

const utf8Encoder = new TextEncoder();
const SEALED_MAGIC = new Uint8Array([0x4c, 0x52, 0x49, 0x44, 0x42, 0x31]); // "LRIDB1"
const SEALED_VERSION = 0x01;
const NONCE_BYTES = 12;
const KEY_BYTES = 32;
const GCM_TAG_BYTES = 16;
const MIN_SEALED_BYTES =
  SEALED_MAGIC.byteLength + 1 + NONCE_BYTES + GCM_TAG_BYTES;
const ROW_AAD_DOMAIN = utf8Encoder.encode('lody-roost-idb-v1\0');
const HKDF_INFO_PREFIX = 'lody-ios-roost-idb-v1:';
const PENDING_DELETE_STORAGE_KEY = 'lody:e2ee-roost-pending-delete-v1';
const KNOWN_DBS_STORAGE_KEY = 'lody:e2ee-roost-known-dbs-v1';
const BLOCKED_DELETE_GRACE_MS = 250;

const pendingDeleteNames = new Set<string>();

export type RoostStorageKeyHandle = {
  getKey(): Uint8Array | undefined;
  isUnlocked(): boolean;
};

type LocalStorageLike = Pick<Storage, 'getItem' | 'setItem' | 'removeItem'>;

function getLocalStorage(): LocalStorageLike | undefined {
  try {
    if (typeof globalThis.localStorage !== 'undefined') {
      return globalThis.localStorage;
    }
  } catch {
    // Ignore restricted storage contexts.
  }
  return undefined;
}

function hexToBytes(hex: string): Uint8Array {
  const normalized = hex.trim();
  if (
    normalized.length === 0 ||
    normalized.length % 2 !== 0 ||
    !/^[0-9a-fA-F]+$/.test(normalized)
  ) {
    throw new ContractError(
      'e2ee_invalid_material',
      false,
      'Invalid hex encoding for Roost storage key derivation',
    );
  }
  const out = new Uint8Array(normalized.length / 2);
  for (let i = 0; i < out.length; i += 1) {
    out[i] = Number.parseInt(normalized.slice(i * 2, i * 2 + 2), 16);
  }
  return out;
}

function isAllZero(bytes: Uint8Array): boolean {
  let acc = 0;
  for (let i = 0; i < bytes.byteLength; i += 1) {
    acc |= bytes[i] ?? 0;
  }
  return acc === 0;
}

function requireUnlockedKey(keyHandle: RoostStorageKeyHandle): Uint8Array {
  if (!keyHandle.isUnlocked()) {
    throw new ContractError('e2ee_workspace_locked', false);
  }
  const key = keyHandle.getKey();
  if (!key || key.byteLength !== KEY_BYTES || isAllZero(key)) {
    throw new ContractError('e2ee_workspace_locked', false);
  }
  return key;
}

function toBytes(value: unknown, detail: string): Uint8Array {
  if (value instanceof Uint8Array) {
    return value;
  }
  if (value instanceof ArrayBuffer) {
    return new Uint8Array(value);
  }
  if (ArrayBuffer.isView(value)) {
    return new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
  }
  throw new ContractError('e2ee_storage_corrupt', false, detail);
}

function parseCompoundKey(compoundKey: unknown): [string, Uint8Array] {
  if (
    !Array.isArray(compoundKey) ||
    compoundKey.length !== 2 ||
    typeof compoundKey[0] !== 'string'
  ) {
    throw new ContractError(
      'e2ee_storage_corrupt',
      false,
      'Invalid Roost IndexedDB compound key',
    );
  }
  return [
    compoundKey[0],
    toBytes(compoundKey[1], 'Invalid Roost IndexedDB key bytes'),
  ];
}

function buildRowAad(
  dbNameBytes: Uint8Array,
  space: string,
  keyBytes: Uint8Array,
): Uint8Array {
  const spaceBytes = utf8Encoder.encode(space);
  const totalLength =
    ROW_AAD_DOMAIN.byteLength +
    4 +
    dbNameBytes.byteLength +
    4 +
    spaceBytes.byteLength +
    4 +
    keyBytes.byteLength;
  const aad = new Uint8Array(totalLength);
  const view = new DataView(aad.buffer, aad.byteOffset, aad.byteLength);
  let offset = 0;

  aad.set(ROW_AAD_DOMAIN, offset);
  offset += ROW_AAD_DOMAIN.byteLength;

  view.setUint32(offset, dbNameBytes.byteLength, false);
  offset += 4;
  aad.set(dbNameBytes, offset);
  offset += dbNameBytes.byteLength;

  view.setUint32(offset, spaceBytes.byteLength, false);
  offset += 4;
  aad.set(spaceBytes, offset);
  offset += spaceBytes.byteLength;

  view.setUint32(offset, keyBytes.byteLength, false);
  offset += 4;
  aad.set(keyBytes, offset);

  return aad;
}

function sealRowValue(
  key: Uint8Array,
  dbNameBytes: Uint8Array,
  space: string,
  keyBytes: Uint8Array,
  value: unknown,
): ArrayBuffer {
  const plaintext = toBytes(value, 'Invalid Roost IndexedDB value');
  const nonce = new Uint8Array(NONCE_BYTES);
  crypto.getRandomValues(nonce);
  const aad = buildRowAad(dbNameBytes, space, keyBytes);
  const ciphertext = gcm(key, nonce, aad).encrypt(plaintext);

  const out = new Uint8Array(
    SEALED_MAGIC.byteLength + 1 + NONCE_BYTES + ciphertext.byteLength,
  );
  out.set(SEALED_MAGIC, 0);
  out[SEALED_MAGIC.byteLength] = SEALED_VERSION;
  out.set(nonce, SEALED_MAGIC.byteLength + 1);
  out.set(ciphertext, SEALED_MAGIC.byteLength + 1 + NONCE_BYTES);
  return out.buffer;
}

function unsealRowValue(
  key: Uint8Array,
  dbNameBytes: Uint8Array,
  space: string,
  keyBytes: Uint8Array,
  raw: unknown,
): ArrayBuffer {
  const encoded = toBytes(raw, 'Sealed Roost IndexedDB value is not binary');
  if (encoded.byteLength < MIN_SEALED_BYTES) {
    throw new ContractError(
      'e2ee_storage_corrupt',
      false,
      'Sealed Roost IndexedDB record is truncated',
    );
  }
  for (let i = 0; i < SEALED_MAGIC.byteLength; i += 1) {
    if (encoded[i] !== SEALED_MAGIC[i]) {
      throw new ContractError(
        'e2ee_storage_corrupt',
        false,
        'Unsealed or invalid Roost IndexedDB record',
      );
    }
  }
  if (encoded[SEALED_MAGIC.byteLength] !== SEALED_VERSION) {
    throw new ContractError(
      'e2ee_storage_corrupt',
      false,
      'Unsupported sealed Roost IndexedDB record version',
    );
  }

  const nonceStart = SEALED_MAGIC.byteLength + 1;
  const ciphertextStart = nonceStart + NONCE_BYTES;
  const nonce = encoded.subarray(nonceStart, ciphertextStart);
  const ciphertext = encoded.subarray(ciphertextStart);
  const aad = buildRowAad(dbNameBytes, space, keyBytes);

  let plaintext: Uint8Array;
  try {
    plaintext = gcm(key, nonce, aad).decrypt(ciphertext);
  } catch {
    throw new ContractError(
      'e2ee_storage_corrupt',
      false,
      'Sealed Roost IndexedDB authentication failed',
    );
  }
  return plaintext.slice().buffer;
}

function readStringSet(storageKey: string): Set<string> {
  const storage = getLocalStorage();
  if (!storage) return new Set();
  try {
    const raw = storage.getItem(storageKey);
    if (!raw) return new Set();
    const parsed: unknown = JSON.parse(raw);
    if (!Array.isArray(parsed)) return new Set();
    const out = new Set<string>();
    for (const entry of parsed) {
      if (typeof entry === 'string' && entry.length > 0) {
        out.add(entry);
      }
    }
    return out;
  } catch {
    return new Set();
  }
}

function writeStringSet(storageKey: string, values: ReadonlySet<string>): void {
  const storage = getLocalStorage();
  if (!storage) return;
  try {
    if (values.size === 0) {
      storage.removeItem(storageKey);
    } else {
      storage.setItem(storageKey, JSON.stringify([...values]));
    }
  } catch {
    // Ignore localStorage quota or restricted-mode errors.
  }
}

function markPendingDelete(dbName: string): void {
  pendingDeleteNames.add(dbName);
  const pending = readStringSet(PENDING_DELETE_STORAGE_KEY);
  pending.add(dbName);
  writeStringSet(PENDING_DELETE_STORAGE_KEY, pending);
}

function clearPendingDelete(dbName: string): void {
  pendingDeleteNames.delete(dbName);
  const pending = readStringSet(PENDING_DELETE_STORAGE_KEY);
  if (!pending.delete(dbName)) return;
  writeStringSet(PENDING_DELETE_STORAGE_KEY, pending);
}

function isPendingDelete(dbName: string): boolean {
  return (
    pendingDeleteNames.has(dbName) ||
    inFlightDeletes.has(dbName) ||
    readStringSet(PENDING_DELETE_STORAGE_KEY).has(dbName)
  );
}

function readKnownDbMap(): Record<string, string[]> {
  const storage = getLocalStorage();
  if (!storage) return {};
  try {
    const raw = storage.getItem(KNOWN_DBS_STORAGE_KEY);
    if (!raw) return {};
    const parsed: unknown = JSON.parse(raw);
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
      return {};
    }
    const out: Record<string, string[]> = {};
    for (const [workspaceId, list] of Object.entries(
      parsed as Record<string, unknown>,
    )) {
      if (!Array.isArray(list)) continue;
      const names = list.filter(
        (item): item is string => typeof item === 'string' && item.length > 0,
      );
      if (names.length > 0) {
        out[workspaceId] = [...new Set(names)];
      }
    }
    return out;
  } catch {
    return {};
  }
}

function writeKnownDbMap(map: Record<string, string[]>): void {
  const storage = getLocalStorage();
  if (!storage) return;
  try {
    if (Object.keys(map).length === 0) {
      storage.removeItem(KNOWN_DBS_STORAGE_KEY);
    } else {
      storage.setItem(KNOWN_DBS_STORAGE_KEY, JSON.stringify(map));
    }
  } catch {
    // Ignore localStorage quota or restricted-mode errors.
  }
}

export function rememberEncryptedRoostDatabase(
  workspaceId: string,
  dbName: string,
): void {
  if (!workspaceId || !dbName) return;
  const map = readKnownDbMap();
  const list = map[workspaceId] ?? [];
  if (list.includes(dbName)) return;
  map[workspaceId] = [...list, dbName];
  writeKnownDbMap(map);
}

export function listRememberedEncryptedRoostDatabases(
  workspaceId: string,
): string[] {
  if (!workspaceId) return [];
  const map = readKnownDbMap();
  return [...(map[workspaceId] ?? [])];
}

export function forgetRememberedEncryptedRoostDatabase(
  workspaceId: string,
  dbName: string,
): void {
  if (!workspaceId || !dbName) return;
  const map = readKnownDbMap();
  const list = map[workspaceId];
  if (!list) return;
  const next = list.filter((item) => item !== dbName);
  if (next.length === 0) {
    delete map[workspaceId];
  } else {
    map[workspaceId] = next;
  }
  writeKnownDbMap(map);
}

export function deriveRoostStorageKey(
  encryptionSeed: Uint8Array,
  genesisHash: string,
  dbName: string,
): Uint8Array {
  if (
    !(encryptionSeed instanceof Uint8Array) ||
    encryptionSeed.byteLength !== KEY_BYTES ||
    isAllZero(encryptionSeed)
  ) {
    throw new ContractError(
      'e2ee_workspace_locked',
      false,
      'Missing or zeroed E2EE encryption seed',
    );
  }
  const trimmedDbName = dbName.trim();
  if (trimmedDbName.length === 0) {
    throw new ContractError(
      'e2ee_replica_db_name_required',
      false,
      'Encrypted Roost storage requires a non-empty database name',
    );
  }
  const salt = hexToBytes(genesisHash);
  if (salt.byteLength !== KEY_BYTES) {
    throw new ContractError(
      'e2ee_invalid_material',
      false,
      'Encrypted Roost genesis hash must be 32 bytes',
    );
  }
  const info = utf8Encoder.encode(`${HKDF_INFO_PREFIX}${trimmedDbName}`);
  return hkdf(sha256, encryptionSeed, salt, info, KEY_BYTES);
}

function wrapObjectStore(
  realStore: IDBObjectStore,
  dbNameBytes: Uint8Array,
  keyHandle: RoostStorageKeyHandle,
  abortWith: (error: unknown) => void,
) {
  return {
    put(value: unknown, compoundKey: IDBValidKey) {
      const key = requireUnlockedKey(keyHandle);
      const [space, keyBytes] = parseCompoundKey(compoundKey);
      const sealed = sealRowValue(key, dbNameBytes, space, keyBytes, value);
      return realStore.put(sealed, compoundKey);
    },
    get(compoundKey: IDBValidKey) {
      requireUnlockedKey(keyHandle);
      const [space, keyBytes] = parseCompoundKey(compoundKey);
      const realRequest = realStore.get(compoundKey);
      let decoded: ArrayBuffer | undefined;
      let onSuccessHandler: ((this: unknown, ev: Event) => unknown) | null =
        null;

      const facade = {
        get result() {
          return decoded;
        },
        get error() {
          return realRequest.error;
        },
        get onsuccess() {
          return onSuccessHandler;
        },
        set onsuccess(handler: ((this: unknown, ev: Event) => unknown) | null) {
          onSuccessHandler = handler;
          if (!handler) {
            realRequest.onsuccess = null;
            return;
          }
          realRequest.onsuccess = (event) => {
            const raw = realRequest.result;
            if (raw === undefined) {
              decoded = undefined;
            } else {
              try {
                const key = requireUnlockedKey(keyHandle);
                decoded = unsealRowValue(
                  key,
                  dbNameBytes,
                  space,
                  keyBytes,
                  raw,
                );
              } catch (error) {
                abortWith(error);
                return;
              }
            }
            handler.call(facade, event);
          };
        },
        get onerror() {
          return realRequest.onerror;
        },
        set onerror(
          handler: ((this: IDBRequest<unknown>, ev: Event) => unknown) | null,
        ) {
          realRequest.onerror = handler;
        },
      };
      return facade;
    },
    openCursor(
      range?: IDBValidKey | IDBKeyRange | null,
      direction?: IDBCursorDirection,
    ) {
      requireUnlockedKey(keyHandle);
      let realRequest: IDBRequest<IDBCursorWithValue | null>;
      if (direction === undefined) {
        realRequest =
          range === undefined
            ? realStore.openCursor()
            : realStore.openCursor(range);
      } else {
        realRequest = realStore.openCursor(range, direction);
      }
      let cursorFacade: {
        readonly key: IDBValidKey;
        readonly value: ArrayBuffer;
        continue(nextKey?: IDBValidKey): void;
      } | null = null;
      let onSuccessHandler: ((this: unknown, ev: Event) => unknown) | null =
        null;

      const facade = {
        get result() {
          return cursorFacade;
        },
        get error() {
          return realRequest.error;
        },
        get onsuccess() {
          return onSuccessHandler;
        },
        set onsuccess(handler: ((this: unknown, ev: Event) => unknown) | null) {
          onSuccessHandler = handler;
          if (!handler) {
            realRequest.onsuccess = null;
            return;
          }
          realRequest.onsuccess = (event) => {
            const realCursor = realRequest.result;
            if (!realCursor) {
              cursorFacade = null;
            } else {
              try {
                const key = requireUnlockedKey(keyHandle);
                const [space, keyBytes] = parseCompoundKey(realCursor.key);
                const plaintext = unsealRowValue(
                  key,
                  dbNameBytes,
                  space,
                  keyBytes,
                  realCursor.value,
                );
                cursorFacade = {
                  get key() {
                    return realCursor.key;
                  },
                  get value() {
                    return plaintext;
                  },
                  continue(nextKey?: IDBValidKey) {
                    if (nextKey === undefined) {
                      realCursor.continue();
                    } else {
                      realCursor.continue(nextKey);
                    }
                  },
                };
              } catch (error) {
                abortWith(error);
                return;
              }
            }
            handler.call(facade, event);
          };
        },
        get onerror() {
          return realRequest.onerror;
        },
        set onerror(
          handler:
            | ((
                this: IDBRequest<IDBCursorWithValue | null>,
                ev: Event,
              ) => unknown)
            | null,
        ) {
          realRequest.onerror = handler;
        },
      };
      return facade;
    },
    delete(query: IDBValidKey | IDBKeyRange) {
      requireUnlockedKey(keyHandle);
      return realStore.delete(query);
    },
    count(query?: IDBValidKey | IDBKeyRange) {
      requireUnlockedKey(keyHandle);
      if (query === undefined) {
        return realStore.count();
      }
      return realStore.count(query);
    },
    openKeyCursor(
      range?: IDBValidKey | IDBKeyRange | null,
      direction?: IDBCursorDirection,
    ) {
      requireUnlockedKey(keyHandle);
      if (direction === undefined) {
        if (range === undefined) {
          return realStore.openKeyCursor();
        }
        return realStore.openKeyCursor(range);
      }
      return realStore.openKeyCursor(range, direction);
    },
  };
}

function wrapDatabase(
  realDb: IDBDatabase,
  dbName: string,
  keyHandle: RoostStorageKeyHandle,
  onTerminalError?: (error: ContractError) => void,
): IDBDatabase {
  const dbNameBytes = utf8Encoder.encode(dbName);
  const reportTerminal = (error: unknown) => {
    if (error instanceof ContractError) {
      try {
        onTerminalError?.(error);
      } catch {
        // Callback isolation
      }
    }
  };
  const facade = {
    close() {
      realDb.close();
    },
    transaction(
      storeNames: string | Iterable<string>,
      mode?: IDBTransactionMode,
      options?: IDBTransactionOptions,
    ) {
      try {
        requireUnlockedKey(keyHandle);
      } catch (error) {
        reportTerminal(error);
        throw error;
      }
      let realTx: IDBTransaction;
      if (options === undefined) {
        realTx =
          mode === undefined
            ? realDb.transaction(storeNames)
            : realDb.transaction(storeNames, mode);
      } else {
        realTx = realDb.transaction(storeNames, mode, options);
      }
      let sealedError: unknown;
      const abortWith = (error: unknown) => {
        if (sealedError === undefined) {
          sealedError = error;
        }
        reportTerminal(error);
        try {
          realTx.abort();
        } catch {
          // Ignore if transaction is already aborting or finished.
        }
      };

      return {
        get error() {
          return sealedError ?? realTx.error;
        },
        get onabort() {
          return realTx.onabort;
        },
        set onabort(
          handler: ((this: IDBTransaction, ev: Event) => unknown) | null,
        ) {
          realTx.onabort = handler;
        },
        get onerror() {
          return realTx.onerror;
        },
        set onerror(
          handler: ((this: IDBTransaction, ev: Event) => unknown) | null,
        ) {
          realTx.onerror = handler;
        },
        get oncomplete() {
          return realTx.oncomplete;
        },
        set oncomplete(
          handler: ((this: IDBTransaction, ev: Event) => unknown) | null,
        ) {
          realTx.oncomplete = handler;
        },
        abort() {
          realTx.abort();
        },
        objectStore(name: string) {
          return wrapObjectStore(
            realTx.objectStore(name),
            dbNameBytes,
            keyHandle,
            abortWith,
          );
        },
      };
    },
  };
  return facade as unknown as IDBDatabase;
}

export async function createSealedIndexedDbStorage(
  dbName: string,
  keyHandle: RoostStorageKeyHandle,
  options?: { readonly onTerminalError?: (error: ContractError) => void },
): Promise<RoostStorage> {
  const onTerminalError = options?.onTerminalError;
  const failTerminal = (error: ContractError): never => {
    try {
      onTerminalError?.(error);
    } catch {
      // Callback isolation
    }
    throw error;
  };
  const normalizedName = dbName.trim();
  if (normalizedName.length === 0) {
    failTerminal(
      new ContractError(
        'e2ee_replica_db_name_required',
        false,
        'Encrypted Roost storage requires a non-empty database name',
      ),
    );
  }
  try {
    requireUnlockedKey(keyHandle);
  } catch (error) {
    if (error instanceof ContractError) failTerminal(error);
    throw error;
  }

  if (isPendingDelete(normalizedName)) {
    const deleted = await deleteEncryptedRoostDatabase(normalizedName);
    if (!deleted || isPendingDelete(normalizedName)) {
      failTerminal(
        new ContractError(
          'e2ee_storage_delete_pending',
          false,
          'Encrypted Roost database deletion is still pending',
        ),
      );
    }
    try {
      requireUnlockedKey(keyHandle);
    } catch (error) {
      if (error instanceof ContractError) failTerminal(error);
      throw error;
    }
  }

  const storage = (await IndexedDbStorage.open(
    normalizedName,
  )) as RoostStorage & {
    db: IDBDatabase;
  };
  if (isPendingDelete(normalizedName)) {
    await storage.close().catch(() => undefined);
    failTerminal(
      new ContractError(
        'e2ee_storage_delete_pending',
        false,
        'Encrypted Roost database deletion was requested during open',
      ),
    );
  }
  try {
    requireUnlockedKey(keyHandle);
  } catch (error) {
    await storage.close().catch(() => undefined);
    if (error instanceof ContractError) failTerminal(error);
    throw error;
  }

  storage.db = wrapDatabase(
    storage.db,
    normalizedName,
    keyHandle,
    onTerminalError,
  );
  return storage;
}

type InFlightDelete = {
  blocked: boolean;
  settled: boolean;
  succeeded: boolean;
  waiters: Set<(deleted: boolean) => void>;
};

const inFlightDeletes = new Map<string, InFlightDelete>();

export async function deleteEncryptedRoostDatabase(
  dbName: string,
): Promise<boolean> {
  const normalizedName = dbName.trim();
  if (normalizedName.length === 0) return true;
  if (typeof indexedDB === 'undefined') {
    clearPendingDelete(normalizedName);
    return true;
  }

  const existing = inFlightDeletes.get(normalizedName);
  if (existing) {
    if (existing.settled) {
      inFlightDeletes.delete(normalizedName);
    } else if (existing.blocked) {
      // Wait up to a short bounded grace window for an already-queued delete
      // request to settle if the blocking connection just closed (Safari
      // out-of-process IDB can deliver onsuccess asynchronously after close).
      const settled = await new Promise<boolean>((resolve) => {
        let done = false;
        const onSettled = (deleted: boolean) => {
          if (done) return;
          done = true;
          clearTimeout(timer);
          resolve(deleted);
        };
        const timer = setTimeout(() => {
          if (done) return;
          done = true;
          existing.waiters.delete(onSettled);
          resolve(false);
        }, BLOCKED_DELETE_GRACE_MS);
        existing.waiters.add(onSettled);
      });
      if (settled) {
        return true;
      }
      if (existing.settled) {
        return existing.succeeded;
      }
      markPendingDelete(normalizedName);
      return false;
    } else {
      return await new Promise<boolean>((resolve) => {
        existing.waiters.add(resolve);
      });
    }
  }

  const entry: InFlightDelete = {
    blocked: false,
    settled: false,
    succeeded: false,
    waiters: new Set(),
  };
  inFlightDeletes.set(normalizedName, entry);

  return await new Promise<boolean>((resolve) => {
    entry.waiters.add(resolve);
    let blockedGraceTimer: ReturnType<typeof setTimeout> | undefined;
    const clearBlockedTimer = () => {
      if (blockedGraceTimer !== undefined) {
        clearTimeout(blockedGraceTimer);
        blockedGraceTimer = undefined;
      }
    };
    const notifyWaiters = (deleted: boolean) => {
      clearBlockedTimer();
      const pendingWaiters = [...entry.waiters];
      entry.waiters.clear();
      for (const wake of pendingWaiters) {
        wake(deleted);
      }
    };

    let request: IDBOpenDBRequest;
    try {
      request = indexedDB.deleteDatabase(normalizedName);
    } catch {
      entry.settled = true;
      entry.succeeded = false;
      inFlightDeletes.delete(normalizedName);
      markPendingDelete(normalizedName);
      notifyWaiters(false);
      return;
    }

    request.onsuccess = () => {
      entry.settled = true;
      entry.succeeded = true;
      if (inFlightDeletes.get(normalizedName) === entry) {
        inFlightDeletes.delete(normalizedName);
      }
      clearPendingDelete(normalizedName);
      notifyWaiters(true);
    };
    request.onblocked = () => {
      entry.blocked = true;
      markPendingDelete(normalizedName);
      if (blockedGraceTimer === undefined) {
        blockedGraceTimer = setTimeout(() => {
          blockedGraceTimer = undefined;
          if (!entry.settled) {
            notifyWaiters(false);
          }
        }, BLOCKED_DELETE_GRACE_MS);
      }
    };
    request.onerror = () => {
      entry.settled = true;
      entry.succeeded = false;
      if (inFlightDeletes.get(normalizedName) === entry) {
        inFlightDeletes.delete(normalizedName);
      }
      markPendingDelete(normalizedName);
      notifyWaiters(false);
    };
  });
}

export async function drainPendingEncryptedRoostDeletions(): Promise<void> {
  const pending = new Set<string>([
    ...pendingDeleteNames,
    ...inFlightDeletes.keys(),
    ...readStringSet(PENDING_DELETE_STORAGE_KEY),
  ]);
  for (const dbName of pending) {
    await deleteEncryptedRoostDatabase(dbName);
  }
}

export function listPendingEncryptedRoostDeletions(): string[] {
  return [
    ...new Set<string>([
      ...pendingDeleteNames,
      ...readStringSet(PENDING_DELETE_STORAGE_KEY),
    ]),
  ];
}
