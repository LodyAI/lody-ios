import { z } from 'zod/v4';

export const E2eeWorkspaceStateKind = z
  .enum([
    'plaintext',
    'unlocked',
    'locked',
    'awaiting_approval',
    'awaiting_keys',
    'revoked',
    'upgrade_required',
    'error',
  ])
  .meta({ id: 'E2eeWorkspaceStateKind' });
export type E2eeWorkspaceStateKind = z.output<typeof E2eeWorkspaceStateKind>;

export const E2eeStateEvent = z
  .object({
    workspaceId: z.string().min(1),
    state: E2eeWorkspaceStateKind,
    genesisHash: z.string().optional(),
    epoch: z.number().int().nonnegative().optional(),
    deviceId: z.string().optional(),
    safetyNumber: z.string().optional(),
    reason: z.string().optional(),
    requiresRecovery: z.boolean().optional(),
  })
  .meta({ id: 'E2eeStateEvent' });
export type E2eeStateEvent = z.output<typeof E2eeStateEvent>;

export const E2eeCustodyParams = z
  .discriminatedUnion('operation', [
    z.object({
      operation: z.literal('getOrCreateKek'),
      accountId: z.string().min(1),
    }),
    z.object({
      operation: z.literal('readSlot'),
      accountId: z.string().min(1),
      workspaceId: z.string().min(1).optional(),
      slot: z.string().min(1),
    }),
    z.object({
      operation: z.literal('writeSlot'),
      accountId: z.string().min(1),
      workspaceId: z.string().min(1).optional(),
      slot: z.string().min(1),
      dataBase64: z.string(),
    }),
    z.object({
      operation: z.literal('deleteSlot'),
      accountId: z.string().min(1),
      workspaceId: z.string().min(1).optional(),
      slot: z.string().min(1),
    }),
    z.object({
      operation: z.literal('clearScope'),
      accountId: z.string().min(1),
      workspaceId: z.string().min(1).optional(),
    }),
    // Replaces the push-notification subkeys the Notification Service Extension holds for one
    // workspace (an empty list removes them). Subkeys only open notification frames.
    z.object({
      operation: z.literal('syncNotificationKeys'),
      accountId: z.string().min(1),
      workspaceId: z.string().min(1),
      genesisHash: z.string().length(64),
      keys: z
        .array(
          z.object({
            epoch: z.number().int().nonnegative(),
            keyBase64: z.string().min(1),
          }),
        )
        .max(8),
    }),
  ])
  .meta({ id: 'E2eeCustodyParams' });
export type E2eeCustodyParams = z.input<typeof E2eeCustodyParams>;

export const E2eeCustodyResult = z
  .object({
    ok: z.boolean(),
    keyBase64: z.string().optional(),
    dataBase64: z.string().optional(),
  })
  .meta({ id: 'E2eeCustodyResult' });
export type E2eeCustodyResult = z.output<typeof E2eeCustodyResult>;

export const E2eeCloudParams = z
  .discriminatedUnion('transport', [
    z.object({
      transport: z.literal('convex'),
      kind: z.enum(['query', 'mutation', 'action']),
      path: z.string().min(1),
      workspaceId: z.string().min(1).optional(),
      args: z.record(z.string(), z.unknown()),
    }),
    z.object({
      transport: z.literal('snapshot'),
      workspaceId: z.string().min(1),
      stateDigest: z.string().min(1),
      target: z.enum(['manifest', 'chunk']),
      chunkIndex: z.number().int().nonnegative().optional(),
      credential: z.string().min(1).optional(),
    }),
  ])
  .meta({ id: 'E2eeCloudParams' });
export type E2eeCloudParams = z.input<typeof E2eeCloudParams>;

export const E2eeCloudResult = z
  .object({
    ok: z.boolean(),
    status: z.number().int().optional(),
    value: z.unknown().optional(),
    bodyBase64: z.string().optional(),
    contentLength: z.number().int().nonnegative().optional(),
    contentEncoding: z.string().optional(),
    errorCode: z.string().optional(),
  })
  .meta({ id: 'E2eeCloudResult' });
export type E2eeCloudResult = z.output<typeof E2eeCloudResult>;

export const E2eePasskeyParams = z
  .discriminatedUnion('operation', [
    z.object({
      operation: z.literal('available'),
    }),
    z.object({
      operation: z.literal('register'),
      rpId: z.string().min(1),
      userHandleBase64: z.string().min(1),
      userName: z.string().min(1),
      prfInputBase64: z.string().min(1),
      excludeCredentialIds: z.array(z.string()),
    }),
    z.object({
      operation: z.literal('authenticate'),
      rpId: z.string().min(1),
      prfInputBase64: z.string().min(1),
      allowCredentialIds: z.array(z.string()),
    }),
  ])
  .meta({ id: 'E2eePasskeyParams' });
export type E2eePasskeyParams = z.input<typeof E2eePasskeyParams>;

export const E2eePasskeyResult = z
  .object({
    ok: z.boolean(),
    available: z.boolean().optional(),
    credentialId: z.string().optional(),
    prfEnabled: z.boolean().optional(),
    userHandleBase64: z.string().optional(),
    userVerified: z.boolean().optional(),
    prfFirstBase64: z.string().optional(),
    errorCode: z.string().optional(),
  })
  .meta({ id: 'E2eePasskeyResult' });
export type E2eePasskeyResult = z.output<typeof E2eePasskeyResult>;

/** Shows the system save sheet, then reads the saved file back. `ok` means the user has
 * these exact bytes; only then may the runtime upload anything that depends on them. */
export const E2eeSaveFileParams = z
  .object({
    fileName: z.string().min(1),
    dataBase64: z.string().min(1),
  })
  .meta({ id: 'E2eeSaveFileParams' });
export type E2eeSaveFileParams = z.input<typeof E2eeSaveFileParams>;

export const E2eeSaveFileResult = z
  .object({
    ok: z.boolean(),
    errorCode: z.string().optional(),
  })
  .meta({ id: 'E2eeSaveFileResult' });
export type E2eeSaveFileResult = z.output<typeof E2eeSaveFileResult>;

export const E2eeAttachmentManifest = z
  .object({
    v: z.number().int().min(1).max(1),
    key: z.string().min(1),
    resourceId: z.string().min(1),
    kind: z.enum(['image', 'file']),
    sizeBytes: z.number().int().positive(),
    fileName: z.string(),
    mimeType: z.string(),
    parts: z.array(z.string().min(1)).min(1),
  })
  .meta({ id: 'E2eeAttachmentManifest' });
export type E2eeAttachmentManifest = z.output<typeof E2eeAttachmentManifest>;

export const E2eeAttachmentBlobParams = z
  .discriminatedUnion('operation', [
    z.object({
      operation: z.literal('upload'),
      workspaceId: z.string().min(1),
      sessionId: z.string().min(1),
      localUri: z.string().min(1),
      kind: z.enum(['image', 'file']),
      fileName: z.string().min(1),
      mimeType: z.string().min(1),
      attachmentToken: z.string().min(1).optional(),
    }),
    z.object({
      operation: z.literal('download'),
      workspaceId: z.string().min(1),
      sessionId: z.string().min(1),
      manifest: E2eeAttachmentManifest,
      attachmentToken: z.string().min(1).optional(),
    }),
  ])
  .meta({ id: 'E2eeAttachmentBlobParams' });
export type E2eeAttachmentBlobParams = z.input<typeof E2eeAttachmentBlobParams>;

export const E2eeAttachmentBlobResult = z
  .object({
    manifest: E2eeAttachmentManifest.optional(),
    sha256: z.string().optional(),
    localUri: z.string().optional(),
  })
  .meta({ id: 'E2eeAttachmentBlobResult' });
export type E2eeAttachmentBlobResult = z.output<
  typeof E2eeAttachmentBlobResult
>;

export const E2eeStatusParams = z
  .object({
    workspaceId: z.string().min(1),
  })
  .meta({ id: 'E2eeStatusParams' });

export const StartInviteAccountParams = z
  .object({ accountId: z.string().min(1) })
  .meta({ id: 'StartInviteAccountParams' });

export const E2eeCreateWorkspaceParams = z
  .object({
    name: z.string().min(1),
    slug: z.string().min(1).optional(),
    recoveryPassword: z.string().optional(),
    resumeOnly: z.boolean().optional(),
  })
  .meta({ id: 'E2eeCreateWorkspaceParams' });

export const E2eeCreateWorkspaceResult = z
  .object({
    workspaceId: z.string().min(1),
    genesisHash: z.string().min(1),
    deviceId: z.string().min(1),
    safetyNumber: z.string().min(1),
    recoveryBundleJson: z.string().optional(),
    recoveryFileName: z.string().optional(),
  })
  .meta({ id: 'E2eeCreateWorkspaceResult' });

export const E2eePairStartParams = z
  .object({
    mode: z.enum(['requester', 'approver']),
    workspaceId: z.string().min(1).optional(),
    pairingCode: z.string().optional(),
    deviceLabel: z.string().optional(),
    attemptId: z.string().min(1).optional(),
  })
  .meta({ id: 'E2eePairStartParams' });

export const E2eePairStartResult = z
  .object({
    pairingSessionId: z.string().min(1),
    status: z.string().min(1),
    pairingCode: z.string().optional(),
    qrPayload: z.string().optional(),
    safetyNumber: z.string().optional(),
    deviceLabel: z.string().optional(),
    /** Requested workspaces this device holds keys for, once a request arrived. */
    approvableWorkspaceIds: z.array(z.string()).optional(),
    /** How many more it asks for that this device cannot approve. */
    otherWorkspaceCount: z.number().int().nonnegative().optional(),
  })
  .meta({ id: 'E2eePairStartResult' });

export const E2eePairPollParams = z
  .object({
    pairingSessionId: z.string().min(1),
    workspaceId: z.string().min(1).optional(),
  })
  .meta({ id: 'E2eePairPollParams' });

export const E2eePairPollResult = z
  .object({
    pairingSessionId: z.string().min(1),
    status: z.string().min(1),
    safetyNumber: z.string().optional(),
    deviceLabel: z.string().optional(),
    completedWorkspaceId: z.string().optional(),
    /** Approved workspaces this device has not installed, once it has installed another one. */
    unfinishedWorkspaceIds: z.array(z.string()).optional(),
    errorCode: z.string().optional(),
    /** Requested workspaces this device holds keys for, once a request arrived. */
    approvableWorkspaceIds: z.array(z.string()).optional(),
    /** How many more it asks for that this device cannot approve. */
    otherWorkspaceCount: z.number().int().nonnegative().optional(),
  })
  .meta({ id: 'E2eePairPollResult' });

export const E2eePairApproveParams = z
  .object({
    pairingSessionId: z.string().min(1).optional(),
    pairingCode: z.string().min(1).optional(),
    attemptId: z.string().min(1).optional(),
    workspaceId: z.string().min(1).optional(),
    /** Approves exactly these of `approvableWorkspaceIds`; absent, only `workspaceId`. */
    workspaceIds: z.array(z.string().min(1)).min(1).optional(),
    /** `false` declines a request, or withdraws the one this device sent. */
    approve: z.boolean(),
    /** Optional 32-hex `e2eeAutomaticPairing` discovery id to mark `'approved'` ONLY after cryptographic admission succeeds. */
    autoPairId: z.string().min(1).optional(),
  })
  .meta({ id: 'E2eePairApproveParams' });

export const E2eePairApproveResult = z
  .object({
    ok: z.boolean(),
    status: z.string().min(1),
    /** Chosen workspaces that failed while others were approved. The request stays open, so
     * the same call approves them again. */
    unapprovedWorkspaceIds: z.array(z.string()).optional(),
  })
  .meta({ id: 'E2eePairApproveResult' });
export type E2eePairApproveResult = z.output<typeof E2eePairApproveResult>;

export const E2eeMachineOfferParams = z
  .object({
    operation: z.enum(['create', 'poll', 'approve', 'cancel']),
    workspaceId: z.string().min(1),
    offerId: z.string().min(1).optional(),
    machineId: z.string().min(1).optional(),
    ttlMs: z.number().int().positive().optional(),
    label: z.string().optional(),
    deploymentUrl: z.string().optional(),
    ingressUrl: z.string().optional(),
    confirmationSummary: z.string().optional(),
    machineLocation: z.string().optional(),
  })
  .meta({ id: 'E2eeMachineOfferParams' });

export const E2eeMachineOfferResult = z
  .object({
    status: z.string().min(1),
    offerId: z.string().optional(),
    cliCommand: z.string().optional(),
    offer: z.string().optional(),
    expiresAt: z.number().optional(),
    claimSecret: z.string().optional(),
    machineId: z.string().optional(),
    machineName: z.string().optional(),
    autoApproved: z.boolean().optional(),
    confirmationSummary: z.string().optional(),
    machineLocation: z.string().optional(),
  })
  .meta({ id: 'E2eeMachineOfferResult' });

export const E2eeInviteCreateParams = z
  .object({
    workspaceId: z.string().min(1),
    email: z.string().optional(),
    role: z.enum(['member', 'admin']),
  })
  .meta({ id: 'E2eeInviteCreateParams' });

export const E2eeInviteCreateResult = z
  .object({
    invitationId: z.string().min(1),
    inviteUrl: z.string().min(1),
    shareSecret: z.string().min(1),
    expiresAt: z.number().int().nonnegative(),
  })
  .meta({ id: 'E2eeInviteCreateResult' });

export const E2eeInviteJoinParams = z
  .object({
    workspaceId: z.string().min(1).optional(),
    inviteToken: z.string().min(1).optional(),
    memberOffer: z.string().min(1).optional(),
    shareSecret: z.string().min(1).optional(),
    deviceLabel: z.string().optional(),
  })
  .meta({ id: 'E2eeInviteJoinParams' });

export const E2eeInviteJoinResult = z
  .object({
    requestId: z.string().min(1),
    workspaceId: z.string().min(1),
    status: z.string().min(1),
    safetyNumber: z.string().optional(),
  })
  .meta({ id: 'E2eeInviteJoinResult' });

export const E2eePendingJoinRequest = z
  .object({
    requestId: z.string().min(1),
    accountId: z.string().min(1),
    memberName: z.string().optional(),
    memberEmail: z.string().optional(),
    macStatus: z.enum(['verified', 'tampered', 'unverified']),
    safetyNumber: z.string().min(1),
    createdAt: z.number().int().nonnegative(),
    expiresAt: z.number().int().nonnegative(),
  })
  .meta({ id: 'E2eePendingJoinRequest' });

export const E2eeInviteListPendingParams = z
  .object({
    workspaceId: z.string().min(1),
  })
  .meta({ id: 'E2eeInviteListPendingParams' });

export const E2eeSeatBillingPreview = z
  .object({
    status: z.enum(['not_billed', 'billed']),
    interval: z.enum(['month', 'year']).optional(),
    unitAmount: z.number().optional(),
    proratedAmount: z.number().optional(),
    seatCount: z.number().int().nonnegative().optional(),
    nextSeatCount: z.number().int().nonnegative().optional(),
    currency: z.string().optional(),
    paymentAction: z
      .enum(['method_required', 'payment_required', 'refresh'])
      .optional(),
  })
  .meta({ id: 'E2eeSeatBillingPreview' });

export const E2eeInviteListPendingResult = z
  .object({
    requests: z.array(E2eePendingJoinRequest),
    seatPreview: E2eeSeatBillingPreview.optional(),
  })
  .meta({ id: 'E2eeInviteListPendingResult' });

export const E2eeInviteDecideParams = z
  .object({
    workspaceId: z.string().min(1),
    requestId: z.string().min(1),
    approve: z.boolean(),
    confirmedSafetyNumber: z.string().optional(),
  })
  .meta({ id: 'E2eeInviteDecideParams' });

export const E2eeInviteDecideResult = z
  .object({
    ok: z.boolean(),
    status: z.string().min(1),
  })
  .meta({ id: 'E2eeInviteDecideResult' });

export const E2eeDeviceSummary = z
  .object({
    deviceId: z.string().min(1),
    accountId: z.string().min(1),
    label: z.string(),
    kind: z.enum(['desktop', 'mobile', 'machine', 'web', 'unknown']),
    isCurrent: z.boolean(),
    revoked: z.boolean(),
    safetyNumber: z.string().min(1),
    /**
     * `label` came from a note in the encrypted workspace, which another member or device
     * may have written: show it as unverified. Absent for this device's own facts and for IDs.
     */
    labelFromNote: z.boolean().optional(),
    /** When an approving device recorded the approval, Unix milliseconds. Never inferred. */
    approvedAt: z.number().int().positive().optional(),
  })
  .meta({ id: 'E2eeDeviceSummary' });

export const E2eeMemberSummary = z
  .object({
    accountId: z.string().min(1),
    name: z.string().optional(),
    email: z.string().optional(),
    role: z.enum(['owner', 'admin', 'member', 'guest']),
    deviceCount: z.number().int().nonnegative(),
    revoked: z.boolean(),
  })
  .meta({ id: 'E2eeMemberSummary' });

export const E2eeManageListParams = z
  .object({
    workspaceId: z.string().min(1),
  })
  .meta({ id: 'E2eeManageListParams' });

export const E2eeMailboxDeliverySummary = z
  .object({
    installed: z.number().int().nonnegative(),
    pending: z.number().int().nonnegative(),
    needsRepair: z.number().int().nonnegative(),
  })
  .meta({ id: 'E2eeMailboxDeliverySummary' });

export const E2eeManageListResult = z
  .object({
    workspaceId: z.string().min(1),
    genesisHash: z.string().min(1),
    epoch: z.number().int().nonnegative(),
    ownDeviceId: z.string().min(1),
    safetyNumber: z.string().min(1),
    devices: z.array(E2eeDeviceSummary),
    members: z.array(E2eeMemberSummary),
    deliverySummary: E2eeMailboxDeliverySummary.optional(),
  })
  .meta({ id: 'E2eeManageListResult' });

export const E2eeManageActionParams = z
  .object({
    workspaceId: z.string().min(1),
    action: z.enum([
      'revoke_device',
      'revoke_member',
      'rotate_epoch',
      'delete_workspace',
    ]),
    targetId: z.string().min(1).optional(),
  })
  .meta({ id: 'E2eeManageActionParams' });

export const E2eeManageActionResult = z
  .object({
    ok: z.boolean(),
    epoch: z.number().int().nonnegative().optional(),
    status: z.string().min(1),
  })
  .meta({ id: 'E2eeManageActionResult' });

export const E2eeLedgerHistoryParams = z
  .object({
    workspaceId: z.string().min(1),
    mode: z.enum(['local', 'audit']).optional(),
  })
  .meta({ id: 'E2eeLedgerHistoryParams' });

export const E2eeLedgerHistoryRecordField = z
  .object({
    key: z.string().min(1),
    value: z.string(),
  })
  .meta({ id: 'E2eeLedgerHistoryRecordField' });

export const E2eeLedgerHistoryRecord = z
  .object({
    index: z.number().int().nonnegative(),
    hash: z.string().min(1),
    operationType: z.string().min(1),
    actorLabel: z.string().optional(),
    targetLabel: z.string().optional(),
    deviceId: z.string().optional(),
    deviceLabel: z.string().optional(),
    deviceLabelFromNote: z.boolean().optional(),
    role: z.string().optional(),
    deviceKind: z.string().optional(),
    epoch: z.number().int().nonnegative().optional(),
    baseEpoch: z.number().int().nonnegative().optional(),
    parentPosition: z.number().int().nonnegative().optional(),
    machineId: z.string().optional(),
    rekey: z.boolean().optional(),
    capabilities: z.string().optional(),
    approvedAt: z.number().int().positive().optional(),
    fields: z.array(E2eeLedgerHistoryRecordField),
    rawHex: z.string().optional(),
  })
  .meta({ id: 'E2eeLedgerHistoryRecord' });

export const E2eeLedgerHistoryResult = z
  .object({
    workspaceId: z.string().min(1),
    genesisHash: z.string().min(1),
    headHash: z.string().min(1),
    totalLength: z.number().int().nonnegative(),
    records: z.array(E2eeLedgerHistoryRecord),
    auditedFullHistory: z.boolean().optional(),
    stateDigest: z.string().optional(),
  })
  .meta({ id: 'E2eeLedgerHistoryResult' });

export const E2eeRecoveryVaultWorkspaceStatus = z
  .object({
    workspaceId: z.string().min(1),
    name: z.string(),
    genesisHash: z.string().optional(),
    covered: z.boolean(),
    /** Tested on this device, and its recovery device is active in the verified ledger. */
    backedUp: z.boolean(),
    /** The verified ledger has no recovery device of this account: nothing can restore it. */
    backupMissing: z.boolean().optional(),
  })
  .meta({ id: 'E2eeRecoveryVaultWorkspaceStatus' });

export const E2eeRecoveryPasskeySummary = z
  .object({
    entryId: z.string().min(1),
    label: z.string(),
  })
  .meta({ id: 'E2eeRecoveryPasskeySummary' });

export const E2eeSecurityEventSummary = z
  .object({
    kind: z.enum([
      'personal_device_recovered',
      'vault_replacement_reserved',
      'vault_replacement_finished',
    ]),
    occurredAt: z.number().int().nonnegative(),
  })
  .meta({ id: 'E2eeSecurityEventSummary' });

export const E2eeRecoveryVaultPlan = z
  .object({
    hasVault: z.boolean(),
    replacing: z.boolean(),
    hasPassword: z.boolean(),
    hasFile: z.boolean(),
    passkeyCount: z.number().int().nonnegative(),
    /** The backup may have a passkey this device has no record of. */
    passkeyUnconfirmed: z.boolean().optional(),
    passkeySupported: z.boolean().optional(),
    vaultId: z.string().optional(),
    workspaces: z.array(E2eeRecoveryVaultWorkspaceStatus),
  })
  .meta({ id: 'E2eeRecoveryVaultPlan' });

/** What a restore came to for one workspace. */
export const E2eeRecoveryRestoredWorkspace = z
  .object({
    workspaceId: z.string().min(1),
    name: z.string(),
    /** `awaitingKeys`: this device is let in, but the backup lacked the newest key. */
    outcome: z.enum(['restored', 'awaitingKeys', 'notBackedUp', 'failed']),
  })
  .meta({ id: 'E2eeRecoveryRestoredWorkspace' });

export const E2eeRecoveryParams = z
  .object({
    operation: z.enum([
      'export',
      'verify',
      'restore',
      'vaultPlan',
      'vaultSetup',
      'vaultRestore',
      'vaultListPasskeys',
      'vaultAddPasskey',
      'vaultRemovePasskey',
      'vaultSetPassword',
      'vaultRemovePassword',
      'vaultSaveFile',
      'vaultReplace',
      'vaultContinueReplacement',
      'vaultAbandonReplacement',
      'vaultSecurityEvents',
    ]),
    workspaceId: z.string().min(1).optional(),
    bundleJson: z.string().optional(),
    fileBase64: z.string().optional(),
    password: z.string().optional(),
    newPassword: z.string().optional(),
    method: z.enum(['password', 'file', 'passkey']).optional(),
    serviceLocator: z.string().min(1).optional(),
    passkeyLabel: z.string().optional(),
    entryId: z.string().optional(),
    compromised: z.boolean().optional(),
    /** vaultRestore: also restore the account's other workspaces this device cannot open. */
    includeOthers: z.boolean().optional(),
    cursor: z.string().optional(),
    limit: z.number().int().positive().max(50).optional(),
  })
  .meta({ id: 'E2eeRecoveryParams' });

export const E2eeRecoveryResult = z
  .object({
    ok: z.boolean(),
    workspaceId: z.string().optional(),
    genesisHash: z.string().optional(),
    vaultId: z.string().optional(),
    bundleJson: z.string().optional(),
    recoveryFileB64: z.string().optional(),
    fileName: z.string().optional(),
    summary: z.string().optional(),
    errorCode: z.string().optional(),
    vaultPlan: E2eeRecoveryVaultPlan.optional(),
    restoredWorkspaceIds: z.array(z.string()).optional(),
    /** Set once the backup was opened, also when the named workspace was not restored. */
    restoreOutcomes: z.array(E2eeRecoveryRestoredWorkspace).optional(),
    backedUpWorkspaceIds: z.array(z.string()).optional(),
    passkeys: z.array(E2eeRecoveryPasskeySummary).optional(),
    pendingPasskeyRemovals: z.array(E2eeRecoveryPasskeySummary).optional(),
    securityEvents: z.array(E2eeSecurityEventSummary).optional(),
    securityEventsDisabled: z.boolean().optional(),
    replacementOutcome: z.string().optional(),
    /** Backed up workspaces this device cannot open or check, so it must not go on. */
    missingWorkspaceNames: z.array(z.string()).optional(),
  })
  .meta({ id: 'E2eeRecoveryResult' });

export const E2eeReplaceCheckpointParams = z
  .object({
    workspaceId: z.string().min(1),
    pairingCode: z.string().optional(),
    recoveryBundleJson: z.string().optional(),
    password: z.string().optional(),
  })
  .meta({ id: 'E2eeReplaceCheckpointParams' });

export const E2eeReplaceCheckpointResult = z
  .object({
    ok: z.boolean(),
    state: E2eeWorkspaceStateKind,
    epoch: z.number().int().nonnegative().optional(),
  })
  .meta({ id: 'E2eeReplaceCheckpointResult' });

export const E2eeMachineSharingPolicySummary = z
  .object({
    machineId: z.string().min(1),
    ownerMembershipId: z.string().min(1),
    isOwner: z.boolean(),
    generation: z.string().min(1),
    revision: z.number().int().nonnegative(),
    sharedWithTeam: z.boolean(),
    projects: z.array(z.string()),
    signerRevoked: z.boolean(),
    needsReSign: z.boolean(),
    removed: z.boolean(),
  })
  .meta({ id: 'E2eeMachineSharingPolicySummary' });

export const E2eeMachineSharingListParams = z
  .object({
    workspaceId: z.string().min(1),
  })
  .meta({ id: 'E2eeMachineSharingListParams' });

export const E2eeMachineSharingListResult = z
  .object({
    workspaceId: z.string().min(1),
    policies: z.array(E2eeMachineSharingPolicySummary),
  })
  .meta({ id: 'E2eeMachineSharingListResult' });

export const E2eeMachineSharingUpdateParams = z
  .object({
    workspaceId: z.string().min(1),
    machineId: z.string().min(1),
    sharedWithTeam: z.boolean(),
    projects: z.array(z.string()).optional(),
  })
  .meta({ id: 'E2eeMachineSharingUpdateParams' });

export const E2eeMachineSharingUpdateResult = z
  .object({
    ok: z.boolean(),
    status: z.string().min(1),
    revision: z.number().int().nonnegative().optional(),
    errorCode: z.string().optional(),
  })
  .meta({ id: 'E2eeMachineSharingUpdateResult' });

export const E2eeAutoPairRecord = z
  .object({
    id: z.string().min(1),
    workspaceId: z.string().min(1),
    genesisHash: z.string().min(1),
    deviceName: z.string(),
    expiresAt: z.number().int().nonnegative(),
    state: z.enum(['pending', 'approved', 'declined', 'cancelled']),
  })
  .meta({ id: 'E2eeAutoPairRecord' });

export const E2eeAutoPairParams = z
  .object({
    operation: z.enum(['announce', 'pending', 'poll', 'respond']),
    id: z.string().min(1).optional(),
    workspaceId: z.string().min(1).optional(),
    genesisHash: z.string().min(1).optional(),
    deviceName: z.string().optional(),
    terminal: z.enum(['approved', 'declined', 'cancelled']).optional(),
  })
  .meta({ id: 'E2eeAutoPairParams' });

export const E2eeAutoPairResult = z
  .object({
    ok: z.boolean(),
    id: z.string().optional(),
    state: z.enum(['pending', 'approved', 'declined', 'cancelled']).optional(),
    records: z.array(E2eeAutoPairRecord).optional(),
    errorCode: z.string().optional(),
  })
  .meta({ id: 'E2eeAutoPairResult' });

export const E2eeInviteRevokeParams = z
  .object({
    workspaceId: z.string().min(1),
    token: z.string().min(1),
  })
  .meta({ id: 'E2eeInviteRevokeParams' });

export const E2eeInviteRevokeResult = z
  .object({
    ok: z.boolean(),
    revoked: z.boolean(),
  })
  .meta({ id: 'E2eeInviteRevokeResult' });

export const E2eeMemberRetireParams = z
  .object({
    workspaceId: z.string().min(1),
    token: z.string().min(1).optional(),
    keyPackageHex: z.string().min(1).optional(),
  })
  .meta({ id: 'E2eeMemberRetireParams' });

export const E2eeMemberRetireResult = z
  .object({
    ok: z.boolean(),
    state: z.string().min(1),
  })
  .meta({ id: 'E2eeMemberRetireResult' });

export const E2eeAccountPairingPendingSummary = z
  .object({
    requestId: z.string().min(1),
    status: z.enum(['pending', 'approved', 'declined', 'expired']),
    deviceName: z.string(),
    approximateLocation: z.string().optional(),
    requestedAt: z.number().int().nonnegative(),
    expiresAt: z.number().int().nonnegative(),
  })
  .meta({ id: 'E2eeAccountPairingPendingSummary' });

export const E2eePairListPendingParams = z
  .object({})
  .meta({ id: 'E2eePairListPendingParams' });

export const E2eePairListPendingResult = z
  .object({
    requests: z.array(E2eeAccountPairingPendingSummary),
  })
  .meta({ id: 'E2eePairListPendingResult' });
