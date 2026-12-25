export type DiagnosticErrorFields = {
  failureKind?: string;
  errorSource?: string;
  errorStage?: string;
  errorOp?: string;
  originalCode?: string;
  httpStatus?: number;
  retryable?: boolean;
  errorName?: string;
  errorDetail?: string;
};

export type WorkspaceRepoRoomFailure = {
  readonly kind: 'storage' | 'transport';
  readonly code: string;
  readonly error: unknown;
  readonly at: number;
  readonly details?: DiagnosticErrorFields;
};

const DIAGNOSTIC_ERROR_SYMBOL = Symbol.for('lody.diagnostic-error.v1');
const DIAGNOSTIC_TOKEN_PATTERN = /^[a-z][a-z0-9_]{0,47}$/;
const DIAGNOSTIC_ERROR_NAME_PATTERN = /^[A-Za-z][A-Za-z0-9_.$-]{0,63}$/;
const DIAGNOSTIC_DETAIL_MAX_LENGTH = 200;

const GENERIC_ERROR_MESSAGES = new Set([
  'internal_error',
  'server_error',
  'network_error',
  'timeout',
  'unknown',
  'sync_failed',
  'repo_room_error',
  'repo_room_disconnected',
  'repo_room_persistence_error',
  'session_limit',
  'session_too_large',
  'cancelled',
  'aborted',
]);

export function normalizeDiagnosticToken(value: unknown): string | undefined {
  if (typeof value !== 'string' || value.length === 0) return undefined;
  const normalized = value
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9_]+/g, '_')
    .replace(/^_+|_+$/g, '')
    .slice(0, 48);
  return DIAGNOSTIC_TOKEN_PATTERN.test(normalized) ? normalized : undefined;
}

export function sanitizeDiagnosticErrorName(
  value: unknown,
): string | undefined {
  if (typeof value !== 'string') return undefined;
  const trimmed = value.trim();
  if (!trimmed) return undefined;
  return DIAGNOSTIC_ERROR_NAME_PATTERN.test(trimmed) ? trimmed : undefined;
}

/**
 * Strips credentials, URLs, emails, stream/doc IDs, UUIDs, file paths, and opaque
 * tokens from an error description while keeping concrete failure reasons intact.
 */
export function sanitizeDiagnosticErrorDetail(
  value: unknown,
): string | undefined {
  if (typeof value !== 'string') return undefined;
  let text = value
    .replace(/[^\x20-\x7e]+/g, ' ')
    .replace(/\s+/g, ' ')
    .trim();
  if (!text) return undefined;
  text = text
    .replace(/(?:https?|wss?|file):\/\/\S+/gi, '<url>')
    .replace(/\b(?:Bearer|Basic)\s+\S+/gi, '<redacted>')
    .replace(
      /\b(?:token|auth|authorization|secret|password|passwd|cookie|apikey|api_key|access_token|refresh_token)\s*[:=]\s*[^\s,;)}\]]+/gi,
      '<redacted>',
    )
    .replace(
      /\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}(?:\.[A-Za-z0-9_-]*)?\b/g,
      '<jwt>',
    )
    .replace(/\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b/g, '<email>')
    .replace(
      /\b(?:doc:|flock:)?(?:session|schedule|today|flock)-[A-Za-z0-9_-]{6,}\b/g,
      '<doc>',
    )
    .replace(
      /\b[A-Za-z0-9_-]{6,}:(?:s|sh|meta|wf|mf|td|sr|rpc|dn|schedule|shortcut)(?::[^\s,;)}\]]+)?/g,
      '<stream>',
    )
    .replace(
      /\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b/g,
      '<uuid>',
    )
    .replace(/(^|[\s(\['",:=])(?:\/[A-Za-z0-9._~+-]+){2,}/g, '$1<path>')
    .replace(/\b[A-Za-z]:\\(?:[^\s\\]+\\)+[^\s\\]*/g, '<path>')
    .replace(/\b[0-9a-fA-F]{16,}\b/g, '<id>')
    .replace(
      /\b(?=[A-Za-z0-9+/=_-]{24,}\b)(?=[A-Za-z0-9+/=_-]*[0-9+/=])[A-Za-z0-9+/=_-]{24,}\b/g,
      '<id>',
    )
    .replace(/\s+/g, ' ')
    .trim();
  if (!text) return undefined;
  if (text.length > DIAGNOSTIC_DETAIL_MAX_LENGTH) {
    text = `${text.slice(0, DIAGNOSTIC_DETAIL_MAX_LENGTH - 3).trimEnd()}...`;
  }
  return text || undefined;
}

function isWrapperTransportMessage(message: string): boolean {
  return (
    /^Failed to join (?:meta|doc|Flock doc) room\b/.test(message) ||
    /^Streams [a-z_ -]+ failed: [a-z0-9_]+$/i.test(message)
  );
}

function validHttpStatus(value: unknown): number | undefined {
  if (
    typeof value === 'number' &&
    Number.isInteger(value) &&
    value >= 100 &&
    value <= 599
  ) {
    return value;
  }
  return undefined;
}

export function attachDiagnosticError<T extends object>(
  error: T,
  fields: DiagnosticErrorFields | undefined,
): T {
  if (!fields) return error;
  const cleaned = mergeDiagnosticErrorFields(
    readAttachedDiagnosticError(error),
    fields,
  );
  if (Object.keys(cleaned).length > 0) {
    Object.defineProperty(error, DIAGNOSTIC_ERROR_SYMBOL, {
      value: cleaned,
      configurable: true,
      enumerable: false,
      writable: true,
    });
  }
  return error;
}

export function readAttachedDiagnosticError(
  error: unknown,
): DiagnosticErrorFields | undefined {
  if (!error || typeof error !== 'object') return undefined;
  return (error as { [DIAGNOSTIC_ERROR_SYMBOL]?: DiagnosticErrorFields })[
    DIAGNOSTIC_ERROR_SYMBOL
  ];
}

export function mergeDiagnosticErrorFields(
  ...items: Array<DiagnosticErrorFields | undefined>
): DiagnosticErrorFields {
  const out: DiagnosticErrorFields = {};
  for (const item of items) {
    if (!item) continue;
    if (!out.failureKind && item.failureKind) {
      out.failureKind = normalizeDiagnosticToken(item.failureKind);
    }
    if (!out.errorSource && item.errorSource) {
      out.errorSource = normalizeDiagnosticToken(item.errorSource);
    }
    if (!out.errorStage && item.errorStage) {
      out.errorStage = normalizeDiagnosticToken(item.errorStage);
    }
    if (!out.errorOp && item.errorOp) {
      out.errorOp = normalizeDiagnosticToken(item.errorOp);
    }
    if (!out.originalCode && item.originalCode) {
      out.originalCode = normalizeDiagnosticToken(item.originalCode);
    }
    if (out.httpStatus === undefined && item.httpStatus !== undefined) {
      out.httpStatus = validHttpStatus(item.httpStatus);
    }
    if (out.retryable === undefined && typeof item.retryable === 'boolean') {
      out.retryable = item.retryable;
    }
    if (!out.errorName && item.errorName) {
      out.errorName = sanitizeDiagnosticErrorName(item.errorName);
    }
    if (!out.errorDetail && item.errorDetail) {
      out.errorDetail = sanitizeDiagnosticErrorDetail(item.errorDetail);
    }
  }
  return out;
}

function isInformativeMessage(
  message: string,
  normalizedCode?: string,
): boolean {
  const trimmed = message.trim();
  if (!trimmed) return false;
  if (GENERIC_ERROR_MESSAGES.has(trimmed)) return false;
  if (normalizedCode && trimmed === normalizedCode) return false;
  if (isWrapperTransportMessage(trimmed)) return false;
  return true;
}

export function extractDiagnosticErrorFields(
  error: unknown,
  options?: {
    fallbackDetail?: string;
    fallbackName?: string;
    code?: string;
  },
): DiagnosticErrorFields {
  const out: DiagnosticErrorFields = {};
  let genericName: string | undefined;
  let wrapperDetail: string | undefined;
  const visited = new Set<object>();
  let current: unknown = error;
  let depth = 0;

  while (current && typeof current === 'object' && depth < 6) {
    if (visited.has(current)) break;
    visited.add(current);
    depth += 1;

    const attached = readAttachedDiagnosticError(current);
    if (attached) {
      Object.assign(out, mergeDiagnosticErrorFields(out, attached));
    }

    const record = current as {
      name?: unknown;
      message?: unknown;
      code?: unknown;
      streamsCode?: unknown;
      failureKind?: unknown;
      retryable?: unknown;
      status?: unknown;
      httpStatus?: unknown;
      payloadProtectionReason?: unknown;
      streamsContext?: {
        source?: unknown;
        stage?: unknown;
        operation?: unknown;
        requestOperation?: unknown;
        originalCode?: unknown;
        status?: unknown;
        retryable?: unknown;
        networkCode?: unknown;
      };
      context?: {
        source?: unknown;
        stage?: unknown;
        operation?: unknown;
        requestOperation?: unknown;
        originalCode?: unknown;
        serverErrorCode?: unknown;
        status?: unknown;
        retryable?: unknown;
        networkCode?: unknown;
      };
      cause?: unknown;
    };

    if (!out.failureKind) {
      const kind = normalizeDiagnosticToken(record.failureKind);
      if (kind && kind !== 'unknown') out.failureKind = kind;
    }

    const ctx = record.streamsContext ?? record.context;
    if (ctx && typeof ctx === 'object') {
      if (!out.errorSource) {
        const src = normalizeDiagnosticToken(ctx.source);
        if (src && src !== 'unknown') out.errorSource = src;
      }
      if (!out.errorStage) {
        const stage = normalizeDiagnosticToken(ctx.stage);
        if (stage && stage !== 'unknown') out.errorStage = stage;
      }
      if (!out.errorOp) {
        const op =
          normalizeDiagnosticToken(ctx.requestOperation) ??
          normalizeDiagnosticToken(ctx.operation);
        if (op && op !== 'unknown') out.errorOp = op;
      }
      if (!out.originalCode) {
        const orig =
          normalizeDiagnosticToken(record.payloadProtectionReason) ??
          normalizeDiagnosticToken(
            (ctx as { serverErrorCode?: unknown }).serverErrorCode,
          ) ??
          normalizeDiagnosticToken(ctx.originalCode) ??
          normalizeDiagnosticToken(ctx.networkCode);
        if (orig && orig !== 'unknown') out.originalCode = orig;
      }
      if (out.httpStatus === undefined) {
        out.httpStatus = validHttpStatus(ctx.status);
      }
      if (out.retryable === undefined && typeof ctx.retryable === 'boolean') {
        out.retryable = ctx.retryable;
      }
    }

    if (!out.originalCode && record.payloadProtectionReason) {
      out.originalCode = normalizeDiagnosticToken(
        record.payloadProtectionReason,
      );
    }
    if (out.httpStatus === undefined) {
      out.httpStatus =
        validHttpStatus(record.httpStatus) ?? validHttpStatus(record.status);
    }
    if (out.retryable === undefined && typeof record.retryable === 'boolean') {
      out.retryable = record.retryable;
    }

    const name = sanitizeDiagnosticErrorName(record.name);
    if (name) {
      if (
        !out.errorName &&
        name !== 'Error' &&
        name !== 'RepoTransportError' &&
        name !== 'SessionBootstrapTerminalError'
      ) {
        out.errorName = name;
      } else if (!genericName) {
        genericName = name;
      }
    }

    if (!out.errorDetail && typeof record.message === 'string') {
      if (isInformativeMessage(record.message, options?.code)) {
        out.errorDetail = sanitizeDiagnosticErrorDetail(record.message);
      } else if (
        !wrapperDetail &&
        isWrapperTransportMessage(record.message.trim())
      ) {
        wrapperDetail = sanitizeDiagnosticErrorDetail(record.message);
      }
    }

    current = record.cause;
  }

  if (!out.errorName && options?.fallbackName) {
    out.errorName = sanitizeDiagnosticErrorName(options.fallbackName);
  }
  if (!out.errorDetail && options?.fallbackDetail) {
    out.errorDetail = sanitizeDiagnosticErrorDetail(options.fallbackDetail);
  }
  if (!out.errorDetail && wrapperDetail) {
    out.errorDetail = wrapperDetail;
  }
  if (!out.errorName && genericName && out.errorDetail) {
    out.errorName = genericName;
  }
  if (out.originalCode && options?.code && out.originalCode === options.code) {
    delete out.originalCode;
  }
  return out;
}

export function workspaceRepoErrorCode(error: unknown): string {
  if (!error || typeof error !== 'object') return 'unknown';
  const record = error as {
    code?: unknown;
    streamsCode?: unknown;
    name?: unknown;
    cause?: unknown;
  };
  for (const candidate of [record.code, record.streamsCode]) {
    if (typeof candidate === 'string' && candidate.length > 0) {
      const normalized = candidate
        .toLowerCase()
        .replace(/[^a-z0-9_]+/g, '_')
        .replace(/^_+|_+$/g, '')
        .slice(0, 48);
      if (/^[a-z][a-z0-9_]*$/.test(normalized)) return normalized;
    }
  }
  if (typeof record.name === 'string' && record.name.length > 0) {
    const normalized = record.name
      .replace(/([a-z0-9])([A-Z])/g, '$1_$2')
      .toLowerCase()
      .replace(/[^a-z0-9_]+/g, '_')
      .replace(/^_+|_+$/g, '')
      .slice(0, 48);
    if (
      /^[a-z][a-z0-9_]*$/.test(normalized) &&
      normalized !== 'error' &&
      normalized !== 'workspace_repo_storage_error'
    ) {
      return normalized;
    }
  }
  if (record.cause) return workspaceRepoErrorCode(record.cause);
  return 'unknown';
}

export class SessionLimitError extends Error {
  readonly code = 'session_limit';
  constructor(message = 'session_limit', cause?: unknown) {
    super(message, cause !== undefined ? { cause } : undefined);
    this.name = 'SessionLimitError';
  }
}

export function isSessionLimitError(error: unknown): boolean {
  if (error instanceof SessionLimitError) return true;
  if (!error || typeof error !== 'object') return false;
  const record = error as {
    name?: unknown;
    code?: unknown;
    streamsCode?: unknown;
    message?: unknown;
    cause?: unknown;
  };
  if (
    record.name === 'SessionLimitError' ||
    record.code === 'session_limit' ||
    record.code === 'session_too_large' ||
    record.streamsCode === 'session_limit' ||
    record.message === 'session_limit' ||
    record.message === 'session_too_large'
  ) {
    return true;
  }
  return record.cause ? isSessionLimitError(record.cause) : false;
}

export function isNonRetryableRepoInternalError(error: unknown): boolean {
  if (!error || typeof error !== 'object') return false;
  if (isWorkspaceRepoStorageError(error)) return false;
  const record = error as {
    streamsCode?: unknown;
    code?: unknown;
    retryable?: unknown;
    cause?: unknown;
  };
  if (
    record.retryable === false &&
    (record.streamsCode === 'internal_error' ||
      record.code === 'internal_error')
  ) {
    return true;
  }
  return record.cause ? isNonRetryableRepoInternalError(record.cause) : false;
}

export class WorkspaceRepoStorageError extends Error {
  readonly code?: string;
  constructor(message: string, cause?: unknown, code?: string) {
    super(message, cause !== undefined ? { cause } : undefined);
    this.name = 'WorkspaceRepoStorageError';
    this.code = code ?? workspaceRepoErrorCode(cause);
  }
}

export function isWorkspaceRepoStorageError(error: unknown): boolean {
  if (isSessionLimitError(error)) return false;
  if (error instanceof WorkspaceRepoStorageError) {
    return true;
  }
  if (!error || typeof error !== 'object') return false;
  const record = error as { name?: unknown; code?: unknown; cause?: unknown };
  if (
    record.name === 'WorkspaceRepoStorageError' ||
    record.name === 'NativeSqliteStorageError' ||
    record.name === 'RepoStorageError' ||
    record.name === 'QuotaExceededError' ||
    record.name === 'InvalidStateError' ||
    record.name === 'UnknownError' ||
    record.name === 'AbortError'
  ) {
    return true;
  }
  if (
    typeof record.code === 'string' &&
    (record.code.startsWith('sqlite_') ||
      record.code === 'native_storage_error' ||
      record.code === 'missing_checkpoint')
  ) {
    return true;
  }
  return record.cause ? isWorkspaceRepoStorageError(record.cause) : false;
}
