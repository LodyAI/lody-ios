import {
  DurableFailure,
  type ExplicitDurableHealth,
  type TransportError,
} from '@loro-dev/streams-crdt/effect';
import { StoreError } from '@loro-dev/roost';
import { RoostCloudHistoryRequestError, RoostCloudHistoryTransportError } from '@lody/shared';

export class RoostLocalReadOnlyError extends Error {
  constructor() {
    super('Roost history replica is locally read-only');
    this.name = 'RoostLocalReadOnlyError';
  }
}

const WRITE_BLOCKED_SERVER_CODES = new Set([
  'space_read_only',
  'space_quota_exceeded',
  'space_stream_limit_exceeded',
]);

export function getTransportErrorStatus(error: TransportError | undefined): number | undefined {
  if (!error) return undefined;
  if ('status' in error && typeof error.status === 'number') return error.status;
  const ctx = 'context' in error ? error.context : undefined;
  if (ctx && typeof ctx === 'object' && 'status' in ctx && typeof ctx.status === 'number') {
    return ctx.status;
  }
  return undefined;
}

export function getTransportServerErrorCode(error: TransportError | undefined): string | undefined {
  if (!error || typeof error !== 'object') return undefined;
  if ('serverErrorCode' in error && typeof error.serverErrorCode === 'string') {
    return error.serverErrorCode;
  }
  const ctx = 'context' in error ? error.context : undefined;
  if (
    ctx &&
    typeof ctx === 'object' &&
    'serverErrorCode' in ctx &&
    typeof ctx.serverErrorCode === 'string'
  ) {
    return ctx.serverErrorCode;
  }
  return undefined;
}

export function isWriteBlockedTransportError(error: TransportError | undefined): boolean {
  if (!error) return false;
  if (getTransportErrorStatus(error) === 507) return true;
  const code = getTransportServerErrorCode(error);
  return code !== undefined && WRITE_BLOCKED_SERVER_CODES.has(code);
}

export type TerminalPayloadProtectionReason =
  | 'plaintext_forbidden'
  | 'wrong_payload_kind'
  | 'invalid_envelope';

const TERMINAL_PAYLOAD_PROTECTION_REASONS = new Set<string>([
  'plaintext_forbidden',
  'wrong_payload_kind',
  'invalid_envelope',
]);

export function getTerminalPayloadProtectionReason(
  error: TransportError | undefined
): TerminalPayloadProtectionReason | undefined {
  if (!error || typeof error !== 'object') return undefined;
  if (!('code' in error) || error.code !== 'payload_protection_error') {
    return undefined;
  }
  const reason = 'reason' in error ? error.reason : undefined;
  if (typeof reason === 'string' && TERMINAL_PAYLOAD_PROTECTION_REASONS.has(reason)) {
    return reason as TerminalPayloadProtectionReason;
  }
  return undefined;
}

export function extractTerminalPayloadProtectionReason(
  error: unknown
): TerminalPayloadProtectionReason | undefined {
  let current: unknown = error;
  for (let depth = 0; depth < 4 && current != null; depth += 1) {
    if (current instanceof DurableFailure) {
      const fromTransport = getTerminalPayloadProtectionReason(current.transport);
      if (fromTransport) return fromTransport;
    }
    if (typeof current !== 'object') break;
    const candidate = current as {
      code?: unknown;
      reason?: unknown;
      name?: unknown;
      cause?: unknown;
      transport?: TransportError;
    };
    if (candidate.transport) {
      const fromTransport = getTerminalPayloadProtectionReason(candidate.transport);
      if (fromTransport) return fromTransport;
    }
    if (
      (candidate.code === 'payload_protection_error' ||
        candidate.name === 'PayloadProtectionError') &&
      typeof candidate.reason === 'string' &&
      TERMINAL_PAYLOAD_PROTECTION_REASONS.has(candidate.reason)
    ) {
      return candidate.reason as TerminalPayloadProtectionReason;
    }
    current = candidate.cause;
  }
  return undefined;
}

export function isTerminalRefusalStatus(httpStatus: number | undefined): httpStatus is number {
  return httpStatus === 401 || httpStatus === 403 || httpStatus === 404 || httpStatus === 410;
}

export function terminalHealthRefusalStatus(
  health: ExplicitDurableHealth,
  err: TransportError | undefined = health.lastError
): number | undefined {
  if (!err || (health.writeBlocked && isWriteBlockedTransportError(err))) return undefined;
  const httpStatus = getTransportErrorStatus(err);
  if (
    httpStatus === 401 ||
    httpStatus === 403 ||
    httpStatus === 410 ||
    (httpStatus === 404 && health.status === 'error')
  ) {
    return httpStatus;
  }
  return undefined;
}

export function extractHttpStatus(error: unknown): number | undefined {
  if (error instanceof RoostCloudHistoryRequestError) return error.status;
  if (error instanceof DurableFailure) return getTransportErrorStatus(error.transport);
  if (error && typeof error === 'object' && 'status' in error && typeof error.status === 'number') {
    return error.status;
  }
  return undefined;
}

export function toRefusalError(error: unknown): RoostCloudHistoryRequestError | undefined {
  const status = extractHttpStatus(error);
  if (!isTerminalRefusalStatus(status)) return undefined;
  return error instanceof RoostCloudHistoryRequestError
    ? error
    : new RoostCloudHistoryRequestError(status);
}

export function toRetryFailure(httpStatus: number | undefined): {
  readonly retryStatus: number | undefined;
  readonly failure: RoostCloudHistoryRequestError | RoostCloudHistoryTransportError;
} {
  const retryStatus =
    httpStatus !== undefined && !isTerminalRefusalStatus(httpStatus) ? httpStatus : undefined;
  return {
    retryStatus,
    failure:
      retryStatus !== undefined
        ? new RoostCloudHistoryRequestError(retryStatus)
        : new RoostCloudHistoryTransportError(),
  };
}

export function isFatalUploadAckError(error: unknown): error is RoostCloudHistoryRequestError {
  return (
    error instanceof RoostCloudHistoryRequestError &&
    (isTerminalRefusalStatus(error.status) || error.status === 507)
  );
}

export function normalizeReplicaFailure(error: unknown): Error {
  if (
    error instanceof RoostCloudHistoryRequestError ||
    error instanceof RoostCloudHistoryTransportError
  ) {
    return error;
  }
  if (error instanceof DurableFailure && isWriteBlockedTransportError(error.transport)) {
    return new RoostCloudHistoryTransportError();
  }
  const st = extractHttpStatus(error);
  if (st !== undefined) return new RoostCloudHistoryRequestError(st);
  if (
    error instanceof DOMException &&
    (error.name === 'QuotaExceededError' || error.name === 'InvalidStateError')
  ) {
    return error;
  }
  if (error instanceof StoreError && error.code === 'closed') return error;
  if (error instanceof Error && error.name === 'AbortError') return error;
  return new RoostCloudHistoryTransportError();
}

export type ChannelErrorPayload = {
  readonly error?: string;
  readonly httpStatus?: number;
  readonly refused?: boolean;
  readonly transportError?: boolean;
};

export function serializeChannelError(
  error: unknown,
  refusedError?: RoostCloudHistoryRequestError
): ChannelErrorPayload {
  if (refusedError) {
    return {
      error: refusedError.message,
      httpStatus: refusedError.status,
      refused: true,
    };
  }
  const classified = normalizeReplicaFailure(error);
  const httpStatus = extractHttpStatus(classified);
  const refused = isTerminalRefusalStatus(httpStatus);
  return {
    error: classified.message,
    ...(httpStatus !== undefined ? { httpStatus } : {}),
    ...(refused ? { refused: true } : {}),
    ...(classified instanceof RoostCloudHistoryTransportError ? { transportError: true } : {}),
  };
}

export function deserializeChannelError(
  reply: ChannelErrorPayload,
  fallbackMessage: string,
  onRefused: (status: number) => RoostCloudHistoryRequestError
): Error {
  if (reply.refused && isTerminalRefusalStatus(reply.httpStatus)) {
    return onRefused(reply.httpStatus);
  }
  if (reply.httpStatus !== undefined) {
    return new RoostCloudHistoryRequestError(reply.httpStatus);
  }
  if (reply.transportError) {
    return new RoostCloudHistoryTransportError();
  }
  return new Error(reply.error ?? fallbackMessage);
}
