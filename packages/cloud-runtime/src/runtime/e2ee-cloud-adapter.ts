import { sha256 } from '@noble/hashes/sha2.js';
import { Effect } from 'effect';
import type { E2eeHostBridge, UpstreamE2eeModule } from './e2ee-session.ts';
import { bytesToHex, hexToBytes } from './e2ee-session.ts';

export interface PersonalCloudClient {
  query(ref: unknown, args: Record<string, unknown>): Promise<unknown>;
  mutation(ref: unknown, args: Record<string, unknown>): Promise<unknown>;
  action(ref: unknown, args: Record<string, unknown>): Promise<unknown>;
}

export interface PersonalCloudConnectionAdapter {
  readonly client: PersonalCloudClient;
  readonly currentAccount: () => Effect.Effect<string | null, unknown>;
}

/**
 * Generates a fresh 32-byte CSPRNG device credential and its SHA-256 hash
 * (lowercase 64-char hex), matching `@lody/cloud-api` `E2eeDeviceAccess` and
 * `E2eeWorkspaceCreateRequest.deviceCredentialHash`.
 */
export function generateDeviceCredential(): {
  credentialBytes: Uint8Array;
  credential: string;
  credentialHash: string;
} {
  const credentialBytes = crypto.getRandomValues(new Uint8Array(32));
  const credential = bytesToHex(credentialBytes);
  const credentialHash = bytesToHex(sha256(credentialBytes));
  return { credentialBytes, credential, credentialHash };
}

/**
 * Computes `deviceCredentialHash = sha256(raw32Bytes)` (lowercase 64-char hex)
 * from a 64-char hex `deviceCredential`.
 */
export function hashDeviceCredentialHex(credentialHex: string): string {
  return bytesToHex(sha256(hexToBytes(credentialHex)));
}

/**
 * Builds an upstream `PersonalCloudConnection` backed by Swift's allowlisted
 * `E2EECloud` bridge (`hostCalls.e2eeCloud`). Uses `upstream.getFunctionName`
 * and `upstream.ConvexError` so `clientE2eeNetwork.makePersonalCloudNetwork`
 * and `api.*` references speak 100% real `@lody/cloud-api` schemas.
 */
export function createPersonalCloudConnection(
  upstream: UpstreamE2eeModule,
  bridge: E2eeHostBridge,
  getAccountId: () => string,
): PersonalCloudConnectionAdapter {
  const invoke = async (
    kind: 'query' | 'mutation' | 'action',
    ref: unknown,
    args: Record<string, unknown>,
  ): Promise<unknown> => {
    const path = typeof ref === 'string' ? ref : upstream.getFunctionName(ref);
    const workspaceId =
      typeof args.workspaceId === 'string' && args.workspaceId.length > 0
        ? args.workspaceId
        : undefined;
    const reply = await bridge.cloud({
      transport: 'convex',
      kind,
      path,
      ...(workspaceId ? { workspaceId } : {}),
      args,
    });
    if (!reply.ok) {
      throw new upstream.ConvexError({
        code: reply.errorCode ?? 'e2ee_cloud_failed',
      });
    }
    return reply.value;
  };

  return {
    client: {
      query: (ref, args) => invoke('query', ref, args),
      mutation: (ref, args) => invoke('mutation', ref, args),
      action: (ref, args) => invoke('action', ref, args),
    },
    currentAccount: () => Effect.sync(() => getAccountId() || null),
  };
}

/**
 * Produces a valid, unique workspace slug matching Convex `e2eeWorkspaces:create`
 * requirements when the caller does not specify one.
 */
export function makeWorkspaceSlug(name: string, explicitSlug?: string): string {
  const base = (explicitSlug ?? name)
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, '-')
    .replace(/^-+|-+$/g, '')
    .slice(0, 40);
  if (explicitSlug && base.length >= 2) {
    return base;
  }
  const suffix = bytesToHex(crypto.getRandomValues(new Uint8Array(4)));
  return `${base || 'workspace'}-${suffix}`;
}
