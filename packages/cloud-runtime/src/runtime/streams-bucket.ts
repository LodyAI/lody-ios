export const DEFAULT_PLAINTEXT_STREAMS_BUCKET_ID = 'lody';

export interface StreamsBucketGrant {
  readonly bucketId?: string;
  readonly encrypted?: boolean;
}

/**
 * Resolves the Loro Streams bucket id for a grant.
 *
 * Plaintext workspaces default to `'lody'` when `bucketId` is omitted.
 * Encrypted (`.e2ee`) workspaces MUST provide a non-empty scoped bucket id
 * distinct from `'lody'`; otherwise fail closed with `e2ee_content_bucket_unavailable`
 * so encrypted traffic can never silently fall back to the plaintext bucket.
 */
export function resolveStreamsBucketId(
  grant: StreamsBucketGrant,
  encrypted = false,
): string {
  const isEncrypted = encrypted || grant.encrypted === true;
  const raw = typeof grant.bucketId === 'string' ? grant.bucketId.trim() : '';
  if (isEncrypted) {
    if (!raw || raw === DEFAULT_PLAINTEXT_STREAMS_BUCKET_ID) {
      throw new Error('e2ee_content_bucket_unavailable');
    }
    return raw;
  }
  return raw || DEFAULT_PLAINTEXT_STREAMS_BUCKET_ID;
}

/**
 * Coordinates one-shot auto-provisioning of a newly created workspace's `:meta`
 * stream when the first join/bootstrap gets `not_found`.
 *
 * Returns `true` when the stream was provisioned (or already existed via
 * `conflict`) so the caller can immediately retry without marking the workspace
 * unhealthy. Returns `false` for read-only workspaces, non-`meta` streams,
 * repeated `not_found` attempts within the same unsynced cycle (preventing a
 * tight loop if the server rejects creation), or failed create calls.
 */
export async function attemptProvisionMissingMetaStream(options: {
  readonly mode: string;
  readonly readOnly: boolean;
  readonly alreadyAttempted: boolean;
  readonly provision: () => Promise<boolean>;
}): Promise<{ readonly attempted: boolean; readonly recovered: boolean }> {
  if (options.mode !== 'meta' || options.readOnly || options.alreadyAttempted) {
    return { attempted: options.alreadyAttempted, recovered: false };
  }
  try {
    const recovered = await options.provision();
    return { attempted: true, recovered };
  } catch {
    return { attempted: true, recovered: false };
  }
}
