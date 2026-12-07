import type {
  E2eeInviteCreateParams,
  E2eeInviteCreateResult,
  E2eeInviteDecideParams,
  E2eeInviteDecideResult,
  E2eeInviteJoinParams,
  E2eeInviteJoinResult,
  E2eeInviteListPendingParams,
  E2eeInviteListPendingResult,
  E2eePendingJoinRequest,
  E2eeReplaceCheckpointParams,
  E2eeReplaceCheckpointResult,
} from '../contract/e2ee.ts';
import type { z } from 'zod/v4';
import { ContractError } from './channel.ts';
import type { RuntimeContext } from './handlers/context.ts';
import {
  assertDistinctDeviceSeeds,
  base64ToBytes,
  bytesToBase64,
  loadUpstreamE2ee,
  sealCustodySlot,
  type DeviceKeyTriad,
  type E2eeHostBridge,
  type E2eeSessionController,
  type UpstreamE2eeModule,
  type WorkspaceKeyMaterial,
} from './e2ee-session.ts';

type SealedDeviceStatePayload = Parameters<typeof sealCustodySlot>[3];

const MEMBER_LINK_SECRETS_SLOT = 'member.invite.secrets.v1';
const DEVICE_CUSTODY_SLOT = 'device.state.v2';
const INVITE_TTL_MS = 7 * 24 * 60 * 60 * 1000;
const CUSTODY_IV_BYTES = 12;

export type JoinRequestMacStatus = 'verified' | 'tampered' | 'unverified';

interface StoredLinkSecretEntry {
  linkSecret: string;
  genesisHash: string;
  createdAt: number;
  expiresAt: number;
}

interface SealedLinkSecretsPayload {
  v: 1;
  workspaceId: string;
  secrets: Record<string, StoredLinkSecretEntry>;
}

interface MemberOfferWire {
  version: 2;
  workspaceId: string;
  genesisHash: string;
  endorser: string;
  token: string;
  mode: 'email' | 'link';
  expiresAt: number;
  checkpointPosition: number;
  checkpointHash: string;
  signature?: string;
}

interface MemberRequestWire {
  id?: string;
  requestId: string;
  workspaceId: string;
  accountId: string;
  keyPackageHex: string;
  signingPublicKey?: string;
  source?: 'email' | 'link';
  state?: string;
  createdAt?: number;
  expiresAt: number;
  applicantName?: string;
  applicantEmail?: string;
  offer: MemberOfferWire;
  requestMac?: string | null;
}

export interface E2eeMembersDeps {
  bridge: E2eeHostBridge;
  e2ee: E2eeSessionController;
  getAccountId: () => string;
  loadUpstream?: () => Promise<UpstreamE2eeModule>;
  now?: () => number;
}

function bytesToHex(bytes: Uint8Array): string {
  let out = '';
  for (let i = 0; i < bytes.length; i += 1) {
    out += bytes[i]!.toString(16).padStart(2, '0');
  }
  return out;
}

function randomHex(byteLength: number): string {
  return bytesToHex(crypto.getRandomValues(new Uint8Array(byteLength)));
}

function generateDistinctSeeds(): DeviceKeyTriad {
  const seeds: DeviceKeyTriad = {
    signatureSeed: crypto.getRandomValues(new Uint8Array(32)),
    encryptionSeed: crypto.getRandomValues(new Uint8Array(32)),
    transportSeed: crypto.getRandomValues(new Uint8Array(32)),
  };
  assertDistinctDeviceSeeds(seeds);
  return seeds;
}

function normalizeSafetyNumber(value: string): string {
  return value.replace(/[\s-]+/g, '').toUpperCase();
}

export async function deriveSafetyNumberFromHex(
  materialHex: string,
): Promise<string> {
  const encoded = new TextEncoder().encode(
    `lody-e2ee/safety-number/v1\0${materialHex}`,
  );
  const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', encoded));
  const groups: string[] = [];
  for (let i = 0; i < 6; i += 1) {
    const n =
      ((digest[i * 4]! << 24) |
        (digest[i * 4 + 1]! << 16) |
        (digest[i * 4 + 2]! << 8) |
        digest[i * 4 + 3]!) >>>
      0;
    groups.push(String(n % 100000).padStart(5, '0'));
  }
  return groups.join(' ');
}

function secretSlotAad(
  accountId: string,
  workspaceId: string,
): Uint8Array<ArrayBuffer> {
  const bytes = new TextEncoder().encode(
    JSON.stringify([
      'lody-ios-member-secrets-v1',
      accountId,
      workspaceId,
      MEMBER_LINK_SECRETS_SLOT,
    ]),
  );
  const out = new Uint8Array(new ArrayBuffer(bytes.byteLength));
  out.set(bytes);
  return out;
}

async function readLinkSecrets(
  bridge: E2eeHostBridge,
  accountId: string,
  workspaceId: string,
): Promise<Record<string, StoredLinkSecretEntry>> {
  const slotReply = await bridge.custody({
    operation: 'readSlot',
    accountId,
    workspaceId,
    slot: MEMBER_LINK_SECRETS_SLOT,
  });
  if (!slotReply.ok || !slotReply.dataBase64) return {};
  const wrapped = base64ToBytes(slotReply.dataBase64);
  if (wrapped.byteLength <= CUSTODY_IV_BYTES + 16) {
    throw new ContractError('e2ee_custody_corrupt', false);
  }
  const kekReply = await bridge.custody({
    operation: 'getOrCreateKek',
    accountId,
  });
  if (!kekReply.ok || !kekReply.keyBase64) {
    throw new ContractError('e2ee_custody_kek_unavailable', false);
  }
  const rawKek = base64ToBytes(kekReply.keyBase64);
  if (rawKek.byteLength !== 32) {
    rawKek.fill(0);
    throw new ContractError('e2ee_custody_kek_invalid', false);
  }
  try {
    const key = await crypto.subtle.importKey(
      'raw',
      rawKek as Uint8Array<ArrayBuffer>,
      'AES-GCM',
      false,
      ['decrypt'],
    );
    const iv = new Uint8Array(wrapped.subarray(0, CUSTODY_IV_BYTES));
    const ciphertext = new Uint8Array(wrapped.subarray(CUSTODY_IV_BYTES));
    const decrypted = new Uint8Array(
      await crypto.subtle.decrypt(
        {
          name: 'AES-GCM',
          iv,
          additionalData: secretSlotAad(accountId, workspaceId),
        },
        key,
        ciphertext,
      ),
    );
    try {
      const parsed = JSON.parse(
        new TextDecoder().decode(decrypted),
      ) as SealedLinkSecretsPayload;
      if (parsed.v !== 1 || parsed.workspaceId !== workspaceId) {
        throw new ContractError('e2ee_custody_corrupt', false);
      }
      return parsed.secrets ?? {};
    } finally {
      decrypted.fill(0);
    }
  } finally {
    rawKek.fill(0);
  }
}

async function writeLinkSecrets(
  bridge: E2eeHostBridge,
  accountId: string,
  workspaceId: string,
  secrets: Record<string, StoredLinkSecretEntry>,
): Promise<void> {
  const keys = Object.keys(secrets);
  if (keys.length === 0) {
    await bridge.custody({
      operation: 'deleteSlot',
      accountId,
      workspaceId,
      slot: MEMBER_LINK_SECRETS_SLOT,
    });
    return;
  }
  const kekReply = await bridge.custody({
    operation: 'getOrCreateKek',
    accountId,
  });
  if (!kekReply.ok || !kekReply.keyBase64) {
    throw new ContractError('e2ee_custody_kek_unavailable', false);
  }
  const rawKek = base64ToBytes(kekReply.keyBase64);
  if (rawKek.byteLength !== 32) {
    rawKek.fill(0);
    throw new ContractError('e2ee_custody_kek_invalid', false);
  }
  try {
    const key = await crypto.subtle.importKey(
      'raw',
      rawKek as Uint8Array<ArrayBuffer>,
      'AES-GCM',
      false,
      ['encrypt'],
    );
    const iv = crypto.getRandomValues(new Uint8Array(CUSTODY_IV_BYTES));
    const payload: SealedLinkSecretsPayload = {
      v: 1,
      workspaceId,
      secrets,
    };
    const plaintext = new TextEncoder().encode(JSON.stringify(payload));
    const ciphertext = new Uint8Array(
      await crypto.subtle.encrypt(
        {
          name: 'AES-GCM',
          iv,
          additionalData: secretSlotAad(accountId, workspaceId),
        },
        key,
        plaintext,
      ),
    );
    plaintext.fill(0);
    const wrapped = new Uint8Array(CUSTODY_IV_BYTES + ciphertext.byteLength);
    wrapped.set(iv, 0);
    wrapped.set(ciphertext, CUSTODY_IV_BYTES);
    const reply = await bridge.custody({
      operation: 'writeSlot',
      accountId,
      workspaceId,
      slot: MEMBER_LINK_SECRETS_SLOT,
      dataBase64: bytesToBase64(wrapped),
    });
    if (!reply.ok) {
      throw new ContractError('e2ee_custody_write_failed', true);
    }
  } finally {
    rawKek.fill(0);
  }
}

async function deleteLinkSecret(
  bridge: E2eeHostBridge,
  accountId: string,
  workspaceId: string,
  token: string,
): Promise<void> {
  const existing = await readLinkSecrets(bridge, accountId, workspaceId);
  if (!(token in existing)) return;
  delete existing[token];
  await writeLinkSecrets(bridge, accountId, workspaceId, existing);
}

/**
 * Classifies a pending member join request using the real upstream 0.21
 * constant-time `verifyMemberJoinRequestMac` primitive.
 */
export function classifyJoinRequestMac(
  upstream: UpstreamE2eeModule,
  input: {
    localLinkSecret: string | undefined;
    workspaceId: string;
    genesisHash: string;
    token: string;
    keyPackageHex: string;
    requestMac: string | null | undefined;
  },
): JoinRequestMacStatus {
  if (!input.localLinkSecret) {
    return 'unverified';
  }
  const ok = upstream.e2eeMember.verifyMemberJoinRequestMac({
    linkSecret: input.localLinkSecret,
    workspaceId: input.workspaceId,
    genesisHash: input.genesisHash,
    token: input.token,
    keyPackageHex: input.keyPackageHex,
    requestMac: input.requestMac,
  });
  return ok ? 'verified' : 'tampered';
}

function parsePastedInviteInput(
  params: z.output<typeof E2eeInviteJoinParams>,
): {
  token?: string;
  memberOfferJson?: string;
  shareSecret?: string;
  workspaceId?: string;
} {
  let token = params.inviteToken?.trim();
  let memberOfferJson = params.memberOffer?.trim();
  let shareSecret = params.shareSecret?.trim();
  let workspaceId = params.workspaceId?.trim();

  if (token && (token.startsWith('https://') || token.startsWith('lody://'))) {
    const hashIdx = token.indexOf('#');
    const withoutFragment = hashIdx >= 0 ? token.slice(0, hashIdx) : token;
    const rawFragment = hashIdx >= 0 ? token.slice(hashIdx + 1) : '';
    if (rawFragment) {
      const frag = new URLSearchParams(rawFragment);
      if (!shareSecret) shareSecret = frag.get('s') ?? undefined;
      if (!memberOfferJson) memberOfferJson = frag.get('e2ee') ?? undefined;
    }
    try {
      const parsed = new URL(withoutFragment);
      const segments = parsed.pathname.split('/').filter(Boolean);
      if (
        parsed.protocol === 'https:' &&
        segments[0] === 'join' &&
        segments[1]
      ) {
        token = segments[1];
      } else if (parsed.protocol === 'lody:') {
        const offerParam = parsed.searchParams.get('memberOffer');
        if (offerParam && !memberOfferJson) memberOfferJson = offerParam;
        token =
          parsed.searchParams.get('inviteId') ??
          parsed.searchParams.get('token') ??
          undefined;
      }
      const ws = parsed.searchParams.get('workspace');
      if (ws && !workspaceId) workspaceId = ws;
    } catch {
      // Leave token as-is for downstream validation to fail closed.
    }
  }
  return { token, memberOfferJson, shareSecret, workspaceId };
}

async function callConvex<T>(
  bridge: E2eeHostBridge,
  kind: 'query' | 'mutation' | 'action',
  path: string,
  args: Record<string, unknown>,
  workspaceId?: string,
): Promise<T> {
  const reply = await bridge.cloud({
    transport: 'convex',
    kind,
    path,
    ...(workspaceId ? { workspaceId } : {}),
    args,
  });
  if (!reply.ok) {
    throw new ContractError(
      reply.errorCode ?? 'e2ee_cloud_failed',
      reply.status !== undefined && reply.status >= 500,
    );
  }
  return reply.value as T;
}

export function createE2eeMemberService(deps: E2eeMembersDeps) {
  const getUpstream = deps.loadUpstream ?? loadUpstreamE2ee;
  const now = deps.now ?? (() => Date.now());

  async function e2eeInviteCreate(
    params: z.output<typeof E2eeInviteCreateParams>,
  ): Promise<z.input<typeof E2eeInviteCreateResult>> {
    const accountId = deps.getAccountId();
    if (!accountId) {
      throw new ContractError('unauthenticated', false);
    }
    const material = deps.e2ee.requireUnlocked(params.workspaceId);
    const upstream = await getUpstream();
    const isEmail = Boolean(params.email && params.email.trim().length > 0);
    const token = randomHex(16);
    const expiresAt = now() + INVITE_TTL_MS;
    const checkpointPosition = Math.floor(material.ledgerPosition / 129) * 129;
    const checkpointHash =
      checkpointPosition === 0 ? material.genesisHash : material.ledgerHead;

    const offer: MemberOfferWire = {
      version: 2,
      workspaceId: params.workspaceId,
      genesisHash: material.genesisHash,
      endorser: material.deviceId,
      token,
      mode: isEmail ? 'email' : 'link',
      expiresAt,
      checkpointPosition,
      checkpointHash,
    };

    // Never upload linkSecret to Convex: only the signed offer (and optional email) is sent.
    await callConvex<{ offer: MemberOfferWire }>(
      deps.bridge,
      'mutation',
      'e2eeMembers:createInvitation',
      {
        workspaceId: params.workspaceId,
        deviceId: material.deviceId,
        role: params.role,
        offer,
        ...(isEmail ? { email: params.email!.trim() } : {}),
      },
      params.workspaceId,
    );

    if (isEmail) {
      return {
        invitationId: token,
        inviteUrl: `https://lody.ai/join/${token}`,
        shareSecret: 'email',
        expiresAt,
      };
    }

    // Generate 128-bit out-of-band linkSecret using real upstream 0.21 primitive.
    const linkSecret: string = upstream.e2eeMember.generateMemberLinkSecret();
    const secrets = await readLinkSecrets(
      deps.bridge,
      accountId,
      params.workspaceId,
    );
    secrets[token] = {
      linkSecret,
      genesisHash: material.genesisHash,
      createdAt: now(),
      expiresAt,
    };
    await writeLinkSecrets(deps.bridge, accountId, params.workspaceId, secrets);

    return {
      invitationId: token,
      inviteUrl: `https://lody.ai/join/${token}#s=${linkSecret}`,
      shareSecret: linkSecret,
      expiresAt,
    };
  }

  async function e2eeInviteJoin(
    params: z.output<typeof E2eeInviteJoinParams>,
  ): Promise<z.input<typeof E2eeInviteJoinResult>> {
    const accountId = deps.getAccountId();
    if (!accountId) {
      throw new ContractError('unauthenticated', false);
    }
    const upstream = await getUpstream();
    const parsed = parsePastedInviteInput(params);
    let offer: MemberOfferWire | undefined;
    if (parsed.memberOfferJson) {
      try {
        offer = JSON.parse(parsed.memberOfferJson) as MemberOfferWire;
      } catch {
        throw new ContractError('e2ee_invalid_member_offer', false);
      }
    }
    const token = parsed.token ?? offer?.token;
    if (!token) {
      throw new ContractError('e2ee_invalid_invite_token', false);
    }
    if (!offer || !offer.workspaceId || !offer.genesisHash) {
      const preview = await callConvex<
        | { status: 'unavailable' }
        | { status: 'available'; offer: MemberOfferWire }
      >(deps.bridge, 'query', 'e2eeMembers:preview', { token });
      if (!preview || preview.status !== 'available' || !preview.offer) {
        throw new ContractError('e2ee_invite_unavailable', false);
      }
      offer = preview.offer;
    }

    const workspaceId = offer.workspaceId;
    const genesisHash = offer.genesisHash;
    const seeds = generateDistinctSeeds();
    const deviceId = randomHex(16);
    const keyPackageHex = bytesToHex(
      new TextEncoder().encode(
        JSON.stringify({
          v: 2,
          deviceId,
          accountId,
          label: params.deviceLabel ?? 'iOS',
        }),
      ),
    );
    const safetyNumber = await deriveSafetyNumberFromHex(keyPackageHex);

    let requestMac: string | undefined;
    let transientSecret = parsed.shareSecret;
    if (transientSecret) {
      const validSecret =
        upstream.e2eeMember.parseMemberLinkSecret(transientSecret);
      if (!validSecret) {
        transientSecret = undefined;
        throw new ContractError('e2ee_invalid_link_secret', false);
      }
      validSecret.fill(0);
      // Compute 64-char lowercase hex requestMac via real upstream 0.21 primitive.
      requestMac = upstream.e2eeMember.computeMemberJoinRequestMac({
        linkSecret: transientSecret,
        workspaceId,
        genesisHash,
        token,
        keyPackageHex,
      });
      // Immediately clear secret after computing requestMac; never persist or log.
      transientSecret = undefined;
    }

    const submitted = await callConvex<MemberRequestWire>(
      deps.bridge,
      'mutation',
      'e2eeMembers:submit',
      {
        token,
        keyPackageHex,
        ...(requestMac ? { requestMac } : {}),
      },
      workspaceId,
    );

    const sealedPending: SealedDeviceStatePayload = {
      v: 2,
      workspaceId,
      genesisHash,
      deviceId,
      safetyNumber,
      epoch: 0,
      ledgerPosition: offer.checkpointPosition ?? 0,
      ledgerHead: offer.checkpointHash ?? genesisHash,
      signatureSeedBase64: bytesToBase64(seeds.signatureSeed),
      encryptionSeedBase64: bytesToBase64(seeds.encryptionSeed),
      transportSeedBase64: bytesToBase64(seeds.transportSeed),
      epochKeysBase64: {},
      pendingState: 'awaiting_approval',
    };
    await sealCustodySlot(deps.bridge, accountId, workspaceId, sealedPending);
    seeds.signatureSeed.fill(0);
    seeds.encryptionSeed.fill(0);
    seeds.transportSeed.fill(0);

    deps.bridge.emitState({
      workspaceId,
      state: 'awaiting_approval',
      genesisHash,
      deviceId,
      safetyNumber,
      reason: 'member_join_submitted',
    });

    return {
      requestId: submitted.requestId ?? submitted.id ?? token,
      workspaceId,
      status: submitted.state ?? 'pending',
      safetyNumber,
    };
  }

  async function e2eeInviteListPending(
    params: z.output<typeof E2eeInviteListPendingParams>,
  ): Promise<z.input<typeof E2eeInviteListPendingResult>> {
    const accountId = deps.getAccountId();
    if (!accountId) {
      throw new ContractError('unauthenticated', false);
    }
    const material = deps.e2ee.requireUnlocked(params.workspaceId);
    const upstream = await getUpstream();
    const reply = await callConvex<{ items?: MemberRequestWire[] }>(
      deps.bridge,
      'query',
      'e2eeMembers:pending',
      {
        workspaceId: params.workspaceId,
        deviceId: material.deviceId,
      },
      params.workspaceId,
    );
    const secrets = await readLinkSecrets(
      deps.bridge,
      accountId,
      params.workspaceId,
    );
    const requests: z.input<typeof E2eePendingJoinRequest>[] = [];
    for (const item of reply?.items ?? []) {
      const token = item.offer?.token ?? '';
      const localSecret = token ? secrets[token]?.linkSecret : undefined;
      const macStatus = classifyJoinRequestMac(upstream, {
        localLinkSecret: localSecret,
        workspaceId: params.workspaceId,
        genesisHash: material.genesisHash,
        token,
        keyPackageHex: item.keyPackageHex,
        requestMac: item.requestMac,
      });
      const safetyNumber = await deriveSafetyNumberFromHex(item.keyPackageHex);
      requests.push({
        requestId: item.requestId,
        accountId: item.accountId,
        ...(item.applicantName ? { memberName: item.applicantName } : {}),
        ...(item.applicantEmail ? { memberEmail: item.applicantEmail } : {}),
        macStatus,
        safetyNumber,
        createdAt: item.createdAt ?? now(),
        expiresAt: item.expiresAt,
      });
    }
    return { requests };
  }

  async function e2eeInviteDecide(
    params: z.output<typeof E2eeInviteDecideParams>,
  ): Promise<z.input<typeof E2eeInviteDecideResult>> {
    const accountId = deps.getAccountId();
    if (!accountId) {
      throw new ContractError('unauthenticated', false);
    }
    const material = deps.e2ee.requireUnlocked(params.workspaceId);
    const upstream = await getUpstream();
    const request = await callConvex<MemberRequestWire>(
      deps.bridge,
      'query',
      'e2eeMembers:read',
      {
        workspaceId: params.workspaceId,
        deviceId: material.deviceId,
        requestId: params.requestId,
      },
      params.workspaceId,
    );
    if (!request || request.workspaceId !== params.workspaceId) {
      throw new ContractError('e2ee_join_request_not_found', false);
    }
    const token = request.offer?.token ?? '';
    const secrets = await readLinkSecrets(
      deps.bridge,
      accountId,
      params.workspaceId,
    );
    const localSecret = token ? secrets[token]?.linkSecret : undefined;
    const macStatus = classifyJoinRequestMac(upstream, {
      localLinkSecret: localSecret,
      workspaceId: params.workspaceId,
      genesisHash: material.genesisHash,
      token,
      keyPackageHex: request.keyPackageHex,
      requestMac: request.requestMac,
    });

    if (!params.approve) {
      await callConvex(
        deps.bridge,
        'mutation',
        'e2eeMembers:reject',
        {
          workspaceId: params.workspaceId,
          deviceId: material.deviceId,
          requestId: params.requestId,
        },
        params.workspaceId,
      );
      if (token) {
        await deleteLinkSecret(
          deps.bridge,
          accountId,
          params.workspaceId,
          token,
        );
      }
      return { ok: true, status: 'rejected' };
    }

    // Hard runtime gate: tampered join requests can NEVER be approved.
    if (macStatus === 'tampered') {
      throw new ContractError(
        'e2ee_join_request_tampered',
        false,
        'Join request MAC verification failed; approval is blocked',
      );
    }

    // Unverified join requests require explicit safety number confirmation.
    if (macStatus === 'unverified') {
      const expectedSafety = await deriveSafetyNumberFromHex(
        request.keyPackageHex,
      );
      if (
        !params.confirmedSafetyNumber ||
        normalizeSafetyNumber(params.confirmedSafetyNumber) !==
          normalizeSafetyNumber(expectedSafety)
      ) {
        throw new ContractError(
          'e2ee_safety_number_confirmation_required',
          false,
          'Safety number confirmation is required for unverified join requests',
        );
      }
    }

    await callConvex(
      deps.bridge,
      'action',
      'e2eeWorkspaces:appendRecord',
      {
        workspaceId: params.workspaceId,
        deviceId: material.deviceId,
        requestId: params.requestId,
        keyPackageHex: request.keyPackageHex,
        macStatus,
      },
      params.workspaceId,
    );

    // Immediately delete consumed linkSecret after approval.
    if (token) {
      await deleteLinkSecret(deps.bridge, accountId, params.workspaceId, token);
    }
    return { ok: true, status: 'approved' };
  }

  /**
   * Accepts an approved member join checkpoint without replaying from position 0.
   */
  async function acceptMemberJoinCheckpoint(args: {
    workspaceId: string;
    requestId: string;
    checkpointPosition: number;
    checkpointHash: string;
    genesisHash: string;
    epoch: number;
    epochKeyBytes?: Uint8Array;
  }): Promise<WorkspaceKeyMaterial> {
    const accountId = deps.getAccountId();
    if (!accountId) {
      throw new ContractError('unauthenticated', false);
    }
    const claim = await callConvex<MemberRequestWire>(
      deps.bridge,
      'query',
      'e2eeMembers:claim',
      { workspaceId: args.workspaceId, requestId: args.requestId },
      args.workspaceId,
    );
    if (!claim || claim.state !== 'committed') {
      throw new ContractError('e2ee_join_not_committed', true);
    }
    const history = await callConvex<{
      checkpointPosition?: number;
      headHash?: string;
      epoch?: number;
      position?: number;
    }>(
      deps.bridge,
      'action',
      'e2eeWorkspaces:history',
      {
        workspaceId: args.workspaceId,
        fromPosition: args.checkpointPosition,
      },
      args.workspaceId,
    );
    const resolvedPosition =
      history?.position ??
      history?.checkpointPosition ??
      args.checkpointPosition;
    const resolvedHead = history?.headHash ?? args.checkpointHash;
    const resolvedEpoch = history?.epoch ?? args.epoch;

    const seeds = generateDistinctSeeds();
    const deviceId = randomHex(16);
    const safetyNumber = await deriveSafetyNumberFromHex(
      bytesToHex(seeds.signatureSeed),
    );
    const epochKeys = new Map<number, Uint8Array>();
    const epochKeysBase64: Record<string, string> = {};
    if (args.epochKeyBytes && args.epochKeyBytes.byteLength === 32) {
      epochKeys.set(resolvedEpoch, new Uint8Array(args.epochKeyBytes));
      epochKeysBase64[String(resolvedEpoch)] = bytesToBase64(
        args.epochKeyBytes,
      );
    }

    const sealed: SealedDeviceStatePayload = {
      v: 2,
      workspaceId: args.workspaceId,
      genesisHash: args.genesisHash,
      deviceId,
      safetyNumber,
      epoch: resolvedEpoch,
      ledgerPosition: resolvedPosition,
      ledgerHead: resolvedHead,
      signatureSeedBase64: bytesToBase64(seeds.signatureSeed),
      encryptionSeedBase64: bytesToBase64(seeds.encryptionSeed),
      transportSeedBase64: bytesToBase64(seeds.transportSeed),
      epochKeysBase64,
    };
    await sealCustodySlot(deps.bridge, accountId, args.workspaceId, sealed);

    const material: WorkspaceKeyMaterial = {
      workspaceId: args.workspaceId,
      accountId,
      genesisHash: args.genesisHash,
      deviceId,
      safetyNumber,
      epoch: resolvedEpoch,
      ledgerPosition: resolvedPosition,
      ledgerHead: resolvedHead,
      seeds,
      verifiedLedger: undefined,
      epochKeys,
    };
    deps.e2ee.installUnlockedMaterial(material);
    return material;
  }

  /**
   * In-place checkpoint replacement for a revoked device: clears old revoked
   * custody state, adopts a fresh device identity at the latest checkpoint
   * (no app reinstall, no position-0 full replay), and restores unlocked state.
   */
  async function e2eeReplaceCheckpoint(
    params: z.output<typeof E2eeReplaceCheckpointParams>,
  ): Promise<z.input<typeof E2eeReplaceCheckpointResult>> {
    const accountId = deps.getAccountId();
    if (!accountId) {
      throw new ContractError('unauthenticated', false);
    }
    const upstream = await getUpstream();
    if (params.pairingCode) {
      const parsedPairing = upstream.e2eeProtocol.parsePairingString(
        params.pairingCode,
      );
      if (parsedPairing._tag !== 'Success') {
        throw new ContractError('e2ee_invalid_pairing_code', false);
      }
      parsedPairing.success.fill(0);
    } else if (!params.recoveryBundleJson) {
      throw new ContractError('e2ee_replacement_credentials_required', false);
    }

    // 1. Clear old revoked device custody slot and halt stale in-memory state.
    deps.e2ee.haltWorkspace(
      params.workspaceId,
      'locked',
      'replacing_checkpoint',
    );
    await deps.bridge.custody({
      operation: 'deleteSlot',
      accountId,
      workspaceId: params.workspaceId,
      slot: DEVICE_CUSTODY_SLOT,
    });

    // 2. Read current workspace checkpoint metadata (never replaying from position 0).
    const described = await callConvex<{
      genesisHash: string;
      checkpointPosition: number;
      checkpointHash: string;
      epoch: number;
      epochKeyBase64?: string;
    }>(
      deps.bridge,
      'query',
      'e2eeWorkspaces:describe',
      { workspaceId: params.workspaceId },
      params.workspaceId,
    );
    if (!described || !described.genesisHash || !described.checkpointHash) {
      throw new ContractError('e2ee_checkpoint_unavailable', true);
    }
    const checkpointPosition = described.checkpointPosition ?? 0;

    // 3. Fetch only from the checkpoint anchor forward (not position 0 when checkpointPosition > 0).
    const history = await callConvex<{
      position?: number;
      headHash?: string;
      epoch?: number;
    }>(
      deps.bridge,
      'action',
      'e2eeWorkspaces:history',
      {
        workspaceId: params.workspaceId,
        fromPosition: checkpointPosition,
      },
      params.workspaceId,
    );

    const resolvedPosition = history?.position ?? checkpointPosition;
    const resolvedHead = history?.headHash ?? described.checkpointHash;
    const resolvedEpoch = history?.epoch ?? described.epoch ?? 1;

    // 4. Generate a fresh independent device identity & seal into custody.
    const seeds = generateDistinctSeeds();
    const deviceId = randomHex(16);
    const safetyNumber = await deriveSafetyNumberFromHex(
      bytesToHex(seeds.signatureSeed),
    );
    const epochKeys = new Map<number, Uint8Array>();
    const epochKeysBase64: Record<string, string> = {};
    if (described.epochKeyBase64) {
      const rawEpochKey = base64ToBytes(described.epochKeyBase64);
      if (rawEpochKey.byteLength === 32) {
        epochKeys.set(resolvedEpoch, rawEpochKey);
        epochKeysBase64[String(resolvedEpoch)] = described.epochKeyBase64;
      }
    }

    const sealed: SealedDeviceStatePayload = {
      v: 2,
      workspaceId: params.workspaceId,
      genesisHash: described.genesisHash,
      deviceId,
      safetyNumber,
      epoch: resolvedEpoch,
      ledgerPosition: resolvedPosition,
      ledgerHead: resolvedHead,
      signatureSeedBase64: bytesToBase64(seeds.signatureSeed),
      encryptionSeedBase64: bytesToBase64(seeds.encryptionSeed),
      transportSeedBase64: bytesToBase64(seeds.transportSeed),
      epochKeysBase64,
    };
    await sealCustodySlot(deps.bridge, accountId, params.workspaceId, sealed);

    const material: WorkspaceKeyMaterial = {
      workspaceId: params.workspaceId,
      accountId,
      genesisHash: described.genesisHash,
      deviceId,
      safetyNumber,
      epoch: resolvedEpoch,
      ledgerPosition: resolvedPosition,
      ledgerHead: resolvedHead,
      seeds,
      verifiedLedger: undefined,
      epochKeys,
    };
    deps.e2ee.installUnlockedMaterial(material);

    return {
      ok: true,
      state: 'unlocked',
      epoch: resolvedEpoch,
    };
  }

  return {
    e2eeInviteCreate,
    e2eeInviteJoin,
    e2eeInviteListPending,
    e2eeInviteDecide,
    e2eeReplaceCheckpoint,
    acceptMemberJoinCheckpoint,
  };
}

export function createRuntimeMemberHandlers(ctx: RuntimeContext) {
  const bridge: E2eeHostBridge = {
    custody: (params) => ctx.channel.request('e2eeCustody', params),
    cloud: (params) => ctx.channel.request('e2eeCloud', params),
    emitState: (event) => ctx.channel.emit('e2eeStateChanged', event),
  };
  if (!ctx.e2ee) return {};
  return createE2eeMemberService({
    bridge,
    e2ee: ctx.e2ee,
    getAccountId: () => ctx.state.userId,
  });
}
