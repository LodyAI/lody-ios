import type { IndexedDbStorage as RoostIndexedDbStorage } from '@loro-dev/roost';
import type { PayloadProtectionProvider } from '@loro-dev/streams-crdt';

export type RoostStorage = Pick<
  RoostIndexedDbStorage,
  'closed' | 'transact' | 'close'
>;

export type RoostStorageOpener = (dbName: string) => Promise<RoostStorage>;

export const IndexedDbStorage: {
  open(name: string): Promise<RoostStorage>;
};

export type RoostDirectoryRow = {
  readonly position?: number;
  readonly state: string;
  readonly turnId?: string;
  readonly scalars?: Record<string, unknown>;
  readonly inputConfig?: unknown;
  readonly userId?: string;
};

export type RoostDirectoryPage = {
  readonly checkpoint?: string;
  readonly startPosition?: number;
  readonly totalCount?: number;
  readonly cursor: string | null;
  readonly hasMoreOlder: boolean;
  readonly forwardCursor?: string | null;
  readonly hasMoreNewer?: boolean;
  readonly rows: readonly RoostDirectoryRow[];
};

export type RoostTurn = {
  readonly id: string;
  readonly role: 'user' | 'assistant' | 'system';
  readonly timestamp: string;
  readonly [key: string]: unknown;
};

export type RoostCloudSyncState = {
  readonly phase:
    | 'idle'
    | 'checking'
    | 'pending'
    | 'owner-required'
    | 'syncing'
    | 'ready'
    | 'retrying'
    | 'refused';
  readonly httpStatus?: number;
  readonly newerVersionPending?: boolean;
  readonly writeBlocked?: boolean;
};

export type RoostHistorySyncState = RoostCloudSyncState & {
  readonly source: 'streams';
};

export type RoostStreamsTransportAccess = {
  readonly token: string;
  readonly gatewayBaseUrl: string;
  readonly shardHostSuffix?: string;
  readonly bucketId?: string;
};

export type RoostWebSocketAuth = (context: {
  readonly reason: 'connect' | 'initial' | 'reauth' | 'renew';
  readonly previousToken?: string;
}) => string | Promise<string>;

export type RoostAcceptedUserTurn = {
  readonly turnId: string;
  readonly active: boolean;
  readonly waitForUploadAck: (
    timeoutMs?: number,
    signal?: AbortSignal,
  ) => Promise<boolean>;
};

export type RoostUserTurnLookupResult =
  | { readonly status: 'unobserved' }
  | { readonly status: 'confirmed'; readonly turn: RoostTurn }
  | { readonly status: 'pending_upload'; readonly turn: RoostTurn };

export type RoostHistoryReader = {
  count(): Promise<number>;
  observe(listener: (change: unknown) => void): {
    readonly initial: Promise<unknown>;
    readonly initialPage: Promise<RoostDirectoryPage>;
    unsubscribe(): void;
  };
  readLatestDirectoryPage(limit: number): Promise<RoostDirectoryPage>;
  readOlderDirectoryPage(
    cursor: string,
    limit: number,
  ): Promise<RoostDirectoryPage>;
  readTurn(
    id: string,
  ): Promise<{ readonly state: string; readonly turn?: unknown }>;
  readDirectory(
    from: number,
    to: number,
  ): Promise<readonly RoostDirectoryRow[]>;
  compareTurnOrder?(a: string, b: string): Promise<-1 | 0 | 1 | null>;
};

export type RoostHistoryReplica = {
  readonly history: RoostHistoryReader;
  syncStatus(): RoostCloudSyncState;
  watchSyncStatus(listener: () => void): () => void;
  prepareLatestWindow(): Promise<void>;
  readPublishedSnapshot(): Promise<RoostTurn[]>;
  acceptUserTurn(entry: {
    readonly id: string;
    readonly [key: string]: unknown;
  }): Promise<RoostAcceptedUserTurn>;
  lookupUserTurn(entry: {
    readonly id: string;
    readonly [key: string]: unknown;
  }): Promise<
    | { readonly status: 'unobserved' }
    | {
        readonly status: 'accepted';
        readonly turnId: string;
        readonly active: boolean;
        readonly localReplica?: boolean;
        readonly waitForUploadAck?: (
          timeoutMs?: number,
          signal?: AbortSignal,
        ) => Promise<boolean>;
      }
  >;
  compareIndexedTurnOrder(left: string, right: string): Promise<number | null>;
  lookupUserTurnById(
    turnId: string,
    options?: { indexedOnly?: boolean },
  ): Promise<RoostUserTurnLookupResult>;
  replaceTurn(turnId: string, turn: RoostTurn): Promise<void>;
  respondPermission(
    requestId: string,
    outcome: Record<string, unknown>,
    options?: { readonly turnId?: string },
  ): Promise<boolean>;
  writeNoticeState(
    turnId: string,
    nextEntry: Record<string, unknown>,
    suffix: string,
  ): Promise<void>;
  waitForUploadAck(
    timeoutMs?: number,
    signal?: AbortSignal,
    uploadOptions?: { readonly resumeWriteBlocked?: boolean },
  ): Promise<boolean>;
  suspendSync(): Promise<void>;
  refresh(): void;
  close(): Promise<void>;
  dispose(): void;
};

export const LORO_STREAMS_BUCKET_ID: string;
export const ROOST_HISTORY_REPLICA_DB_PREFIX: string;
export const SESSION_HISTORY_PROTOCOL_VERSION: number;
export const E2EE_ROOST_STREAMS_PROTOCOL_VERSION: number;

export function encryptedRoostReplicaDbName(instance: string): string;

export function roostReplicaDbName(
  accountId: string | null | undefined,
  workspaceId: string,
): string;

export function resetRoostDeviceIdentityCacheForTests(): void;

export function getLoroSessionHistoryStreamId(
  workspaceId: string,
  sessionId: string,
): string;

export function createRoostHistoryReplica(options: {
  readonly accountId?: string | null;
  readonly workspaceId: string;
  readonly sessionId: string;
  readonly resolveStreamsTransport: (options?: {
    readonly forceRefresh?: boolean;
    readonly previousToken?: string;
    readonly signal?: AbortSignal;
  }) => Promise<RoostStreamsTransportAccess>;
  readonly bucketId?: string;
  readonly resolveBucketId?: () => string | null | undefined;
  readonly e2ee?: {
    readonly provider: PayloadProtectionProvider;
    readonly readPolicy?: 'encrypted-only';
    readonly writePolicy?: 'encrypt';
    readonly onTerminalProtectionError?: (
      reason: 'plaintext_forbidden' | 'wrong_payload_kind' | 'invalid_envelope',
    ) => void;
  };
  readonly canWrite?: () => boolean;
  readonly isSyncAllowed?: () => boolean;
  readonly webSocketEnabled?: boolean;
  readonly wsAuthPoolKey?: string;
  readonly webSocketFactory?: import('@loro-dev/streams-client').StreamsClientWebSocketOptions['webSocketFactory'];
  readonly webSocketAuth?: RoostWebSocketAuth;
  readonly fetch?: typeof fetch;
  readonly dbName?: string;
  readonly openStorage?: RoostStorageOpener;
  readonly deviceSeed?: Uint8Array;
  readonly disableWebLocks?: boolean;
  readonly onSyncState?: (state: { readonly checkpoint: string }) => void;
}): RoostHistoryReplica;

export class RoostLocalReadOnlyError extends Error {
  constructor();
}

export class RoostCloudHistoryRequestError extends Error {
  constructor(status: number);
  readonly status: number;
  readonly retryable: boolean;
}

export class RoostCloudHistoryTransportError extends Error {
  constructor(options?: ErrorOptions);
}

export function buildPendingUserHistoryEntry(args: {
  readonly userId: string | undefined;
  readonly inputBlocks: readonly Record<string, unknown>[];
  readonly timestamp: string;
  readonly inputConfig?: Record<string, unknown>;
  readonly status?: 'pending' | 'pending_apply';
}): (Record<string, unknown> & { readonly id?: never }) | null;

export const HistoryEntryWriteSchema: unknown;

export function parseHistoryWrite(
  schema: unknown,
  input: unknown,
): { readonly id: string; readonly [key: string]: unknown };

export function readSessionHistoryMetadata(
  reader: Pick<
    RoostHistoryReader,
    'readDirectory' | 'readLatestDirectoryPage' | 'readOlderDirectoryPage'
  >,
): Promise<Record<string, unknown>[]>;

type CapabilityCarrier =
  | {
      readonly protocolCapabilities?: Record<string, unknown>;
    }
  | null
  | undefined;

export function machineSupportsSessionHistoryProtocol(
  machine: CapabilityCarrier,
): boolean;

export function machineSupportsE2eeRoostStreams(
  machine: CapabilityCarrier,
): boolean;

export function resolveNewSessionHistoryBackend(
  machine:
    | { readonly protocolCapabilities?: Record<string, number> }
    | null
    | undefined,
  options: {
    readonly requested?: 'loro' | 'roost';
    readonly preferred?: 'loro' | 'roost';
  },
): 'loro' | 'roost';
