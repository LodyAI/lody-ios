import {
  AgentProviderOperationParams,
  AgentProviderOperationResult,
  AgentProviderOperationProgress,
  AgentProviderRefreshProgress,
  AgentProviderDetailParams,
  AgentProviderDetail,
  AgentProviderProbeParams,
  AgentProviderProbeResult,
  AgentProviderAuthParams,
  AgentProviderAuthState,
} from './provider-details.ts';
import { z } from 'zod/v4';
import {
  CatalogEvent,
  CatalogDeltaEvent,
  Empty,
  EnsureSessionParams,
  Grant,
  HelloParams,
  HelloResult,
} from './core.ts';
import { ProbeSchemaParams, ProbeSchemaReport } from './debug.ts';
import {
  E2eeAttachmentBlobParams,
  E2eeAttachmentBlobResult,
  E2eeCloudParams,
  E2eeCloudResult,
  E2eeCreateWorkspaceParams,
  E2eeCreateWorkspaceResult,
  E2eeCustodyParams,
  E2eeCustodyResult,
  E2eeInviteCreateParams,
  E2eeInviteCreateResult,
  E2eeInviteDecideParams,
  E2eeInviteDecideResult,
  E2eeInviteJoinParams,
  E2eeInviteJoinResult,
  E2eeInviteListPendingParams,
  E2eeInviteListPendingResult,
  E2eeMachineOfferParams,
  E2eeMachineOfferResult,
  E2eeManageActionParams,
  E2eeManageActionResult,
  E2eeManageListParams,
  E2eeManageListResult,
  E2eeLedgerHistoryParams,
  E2eeLedgerHistoryResult,
  E2eePairApproveParams,
  E2eePairApproveResult,
  E2eePairPollParams,
  E2eePairPollResult,
  E2eePairStartParams,
  E2eePairStartResult,
  E2eeRecoveryParams,
  E2eeRecoveryResult,
  E2eeReplaceCheckpointParams,
  E2eeReplaceCheckpointResult,
  E2eeAutoPairParams,
  E2eeAutoPairResult,
  E2eeInviteRevokeParams,
  E2eeInviteRevokeResult,
  E2eeMachineSharingListParams,
  E2eeMachineSharingListResult,
  E2eeMachineSharingUpdateParams,
  E2eeMachineSharingUpdateResult,
  E2eeMemberRetireParams,
  E2eeMemberRetireResult,
  E2eePairListPendingParams,
  E2eePairListPendingResult,
  E2eePasskeyParams,
  E2eePasskeyResult,
  E2eeSaveFileParams,
  E2eeSaveFileResult,
  E2eeStateEvent,
  E2eeStatusParams,
  StartInviteAccountParams,
} from './e2ee.ts';
import { GitHubMentionsParams, GitHubMentionsResult } from './github.ts';
import { GitHostsParams, GitHostsResult } from './git-hosts.ts';
import { MentionCatalog, MentionCatalogParams } from './mentions.ts';
import {
  SessionAutomationParams,
  SessionAutomationResult,
} from './automation.ts';
import {
  AndroidEmulatorControlParams,
  AndroidEmulatorControlResult,
  IosSimulatorControlParams,
  IosSimulatorControlResult,
  SessionPreviewParams,
  SessionPreviewResult,
} from './preview.ts';
import {
  CreationOptions,
  CreationOptionsParams,
  LocalProjectsParams,
  LocalProjectsResult,
  ProjectGroupsParams,
  ProjectGroupsResult,
  ProjectSettingsParams,
  ProjectSettingsResult,
} from './projects.ts';
import {
  ScheduleCommandParams,
  ScheduleCommandResult,
  ScheduleDetail,
  ScheduleDetailParams,
  SchedulesParams,
  SchedulesResult,
  SessionLiveStatusParams,
  SessionLiveStatusResult,
} from './schedules.ts';
import {
  OpenSessionParams,
  ReleaseReserveParams,
  RestoreSessionsParams,
  SetActiveParams,
  StreamsPathParams,
  StartParams,
} from './lifecycle.ts';
import {
  AgentProvidersParams,
  AgentProvidersResult,
  AgentRoleSnapshot,
  AgentRolesParams,
  MachineSettingsParams,
  MachineSettingsResult,
  McpCatalogParams,
  McpCatalogResult,
  RemoteSettingsParams,
  RemoteSettingsResult,
} from './settings.ts';
import {
  SessionSharingParams,
  SessionSharingResult,
  ShareProgressEvent,
  ShareRequestParams,
  ShareRequestResult,
} from './sharing.ts';
import {
  SessionCacheEvent,
  SessionEvent,
  SessionSubscriptionsEvent,
  SessionTraceEvent,
} from './session-events.ts';
import { PromptShortcutsParams, PromptShortcutsResult } from './shortcuts.ts';
import { RepoStorageParams, RepoStorageResult } from './repo-storage.ts';
import {
  DiagnosticEvent,
  MachinePresence,
  PromptSuggestionsEvent,
  SyncErrorEvent,
  SyncedEvent,
  WidgetCatalogParams,
  WidgetCatalogResult,
  WidgetPresenceEvent,
} from './sync.ts';
import {
  DirectoryListing,
  DiffResult,
  FileChunk,
  FileContent,
  FileDiffParams,
  ListDirParams,
  ReadFileChunkParams,
  ReadFileParams,
  TurnDiffParams,
  WorkspaceChanges,
  WorkspaceChangesParams,
} from './files.ts';
import { ItemDetail, ItemDetailParams } from './item-detail.ts';
import {
  ParentConversationCandidatesParams,
  ParentConversationCandidatesResult,
  SetParentConversationParams,
  SnoozePresetsResult,
  StatusViewCommandParams,
  StatusViewCommandResult,
} from './status-view.ts';
import {
  TodayAppendSessionParams,
  TodayAppendSessionResult,
  TodayClosePageParams,
  TodayCommandParams,
  TodayCommandResult,
  TodayDatesChangedEvent,
  TodayExtractParams,
  TodayExtractResult,
  TodayGetSubtreeParams,
  TodayListDatesParams,
  TodayListDatesResult,
  TodayOpenPageParams,
  TodayPageSnapshotPayload,
  TodayResolveImageParams,
  TodayResolveImageResult,
  TodaySubtreePayload,
} from './today.ts';
import {
  ArchiveSessionParams,
  SetTabClosedParams,
  SetCollaborationStoppedParams,
  UnlinkPullRequestParams,
  CheckTurnQuotaParams,
  CheckTurnQuotaResult,
  ControlTurnParams,
  ControlTurnResult,
  ManageMessageQueueParams,
  ManageMessageQueueResult,
  CreateSessionParams,
  CreateTabParams,
  ForkSessionParams,
  ForkSessionResult,
  ForgetPendingInputParams,
  RetryPendingInputParams,
  RetryPendingInputResult,
  CreateSessionResult,
  DeleteSessionParams,
  DeleteSessionResult,
  EditSessionParams,
  EditSessionResult,
  MarkSessionReadParams,
  MarkSessionUnreadParams,
  PinSessionParams,
  RenameSessionParams,
  GenerateSessionTitleParams,
  GenerateSessionTitleResult,
  SetSessionOwnerParams,
  SessionWorkspacePathParams,
  SessionWorkspacePathResult,
  ConversationMarkdownParams,
  ConversationMarkdownResult,
  ConversationShareMessagesParams,
  ConversationShareMessagesResult,
  RespondPermissionParams,
  DecideProposalParams,
  DecideProposalResult,
  InspectProposalParams,
  InspectProposalResult,
  RespondPermissionResult,
  SendTurnParams,
  SendTurnResult,
} from './sessions.ts';

export type { Grant } from './core.ts';
export type {
  CheckTurnQuotaResult,
  ControlTurnResult,
  ManageMessageQueueResult,
  CreateSessionResult,
  EditSessionResult,
  SendTurnResult,
  RetryPendingInputResult,
} from './sessions.ts';
export type { CreationOptions } from './projects.ts';
export type { SessionRuntimeEvent, SessionTrace } from './session-events.ts';
export type { RepoStorageParams, RepoStorageResult } from './repo-storage.ts';
export type { ShareRequestParams } from './sharing.ts';

export type CallSpec = {
  params: z.ZodType;
  result: z.ZodType;
  timeoutMs: number;
};

export const runtimeCalls = {
  hello: { params: HelloParams, result: HelloResult, timeoutMs: 10_000 },
  ensureSession: {
    params: EnsureSessionParams,
    result: Empty,
    timeoutMs: 45_000,
  },
  start: { params: StartParams, result: Empty, timeoutMs: 10_000 },
  restoreSessions: {
    params: RestoreSessionsParams,
    result: Empty,
    timeoutMs: 10_000,
  },
  streamsPath: { params: StreamsPathParams, result: Empty, timeoutMs: 10_000 },
  setActive: { params: SetActiveParams, result: Empty, timeoutMs: 10_000 },
  openSession: {
    params: OpenSessionParams,
    result: Empty,
    timeoutMs: 10_000,
  },
  loadOlderSession: {
    params: OpenSessionParams,
    result: Empty,
    timeoutMs: 45_000,
  },
  closeSession: { params: Empty, result: Empty, timeoutMs: 10_000 },
  releaseReserve: {
    params: ReleaseReserveParams,
    result: Empty,
    timeoutMs: 10_000,
  },
  requestCatalog: { params: Empty, result: Empty, timeoutMs: 10_000 },
  widgetCatalog: {
    params: WidgetCatalogParams,
    result: WidgetCatalogResult,
    timeoutMs: 6_000,
  },
  ping: { params: Empty, result: Empty, timeoutMs: 5_000 },
  promptShortcuts: {
    params: PromptShortcutsParams,
    result: PromptShortcutsResult,
    timeoutMs: 130_000,
  },
  remoteSettings: {
    params: RemoteSettingsParams,
    result: RemoteSettingsResult,
    timeoutMs: 45_000,
  },
  machineSettings: {
    params: MachineSettingsParams,
    result: MachineSettingsResult,
    timeoutMs: 45_000,
  },
  gitHosts: {
    params: GitHostsParams,
    result: GitHostsResult,
    timeoutMs: 90_000,
  },
  agentProviderOperation: {
    params: AgentProviderOperationParams,
    result: AgentProviderOperationResult,
    timeoutMs: 350000,
  },
  agentProviderDetail: {
    params: AgentProviderDetailParams,
    result: AgentProviderDetail,
    timeoutMs: 45000,
  },
  agentProviderProbe: {
    params: AgentProviderProbeParams,
    result: AgentProviderProbeResult,
    // Backstop for a refresh that reads every model; a plain probe answers
    // within the runtime's own 125 s budget.
    timeoutMs: 1_215_000,
  },
  agentProviderAuth: {
    params: AgentProviderAuthParams,
    result: AgentProviderAuthState,
    timeoutMs: 60000,
  },
  agentProviders: {
    params: AgentProvidersParams,
    result: AgentProvidersResult,
    timeoutMs: 135_000,
  },
  agentRoles: {
    params: AgentRolesParams,
    result: AgentRoleSnapshot,
    timeoutMs: 45_000,
  },
  mcpCatalog: {
    params: McpCatalogParams,
    result: McpCatalogResult,
    timeoutMs: 45_000,
  },
  mentionCatalog: {
    params: MentionCatalogParams,
    result: MentionCatalog,
    timeoutMs: 45_000,
  },
  creationOptions: {
    params: CreationOptionsParams,
    result: CreationOptions,
    timeoutMs: 45_000,
  },
  projectGroups: {
    params: ProjectGroupsParams,
    result: ProjectGroupsResult,
    timeoutMs: 45_000,
  },
  schedules: {
    params: SchedulesParams,
    result: SchedulesResult,
    timeoutMs: 45_000,
  },
  scheduleDetail: {
    params: ScheduleDetailParams,
    result: ScheduleDetail,
    timeoutMs: 45_000,
  },
  scheduleCommand: {
    params: ScheduleCommandParams,
    result: ScheduleCommandResult,
    timeoutMs: 70_000,
  },
  sessionLiveStatus: {
    params: SessionLiveStatusParams,
    result: SessionLiveStatusResult,
    timeoutMs: 15_000,
  },
  localProjects: {
    params: LocalProjectsParams,
    result: LocalProjectsResult,
    timeoutMs: 130_000,
  },
  projectSettings: {
    params: ProjectSettingsParams,
    result: ProjectSettingsResult,
    timeoutMs: 360_000,
  },
  sessionSharing: {
    params: SessionSharingParams,
    result: SessionSharingResult,
    timeoutMs: 130_000,
  },
  sessionPreview: {
    params: SessionPreviewParams,
    result: SessionPreviewResult,
    timeoutMs: 330_000,
  },
  sessionAutomation: {
    params: SessionAutomationParams,
    result: SessionAutomationResult,
    timeoutMs: 45_000,
  },
  iosSimulatorControl: {
    params: IosSimulatorControlParams,
    result: IosSimulatorControlResult,
    timeoutMs: 100_000,
  },
  androidEmulatorControl: {
    params: AndroidEmulatorControlParams,
    result: AndroidEmulatorControlResult,
    timeoutMs: 100_000,
  },
  itemDetail: {
    params: ItemDetailParams,
    result: ItemDetail,
    timeoutMs: 45_000,
  },
  turnDiff: { params: TurnDiffParams, result: DiffResult, timeoutMs: 45_000 },
  fileDiff: { params: FileDiffParams, result: DiffResult, timeoutMs: 45_000 },
  workspaceChanges: {
    params: WorkspaceChangesParams,
    result: WorkspaceChanges,
    timeoutMs: 45_000,
  },
  readFile: { params: ReadFileParams, result: FileContent, timeoutMs: 45_000 },
  readFileChunk: {
    params: ReadFileChunkParams,
    result: FileChunk,
    timeoutMs: 45_000,
  },
  listDir: {
    params: ListDirParams,
    result: DirectoryListing,
    timeoutMs: 45_000,
  },
  createTab: {
    params: CreateTabParams,
    result: CreateSessionResult,
    timeoutMs: 45_000,
  },
  createSession: {
    params: CreateSessionParams,
    result: CreateSessionResult,
    timeoutMs: 45_000,
  },
  deleteSession: {
    params: DeleteSessionParams,
    result: DeleteSessionResult,
    timeoutMs: 45_000,
  },
  archiveSession: {
    params: ArchiveSessionParams,
    result: Empty,
    timeoutMs: 45_000,
  },
  setTabClosed: {
    params: SetTabClosedParams,
    result: Empty,
    timeoutMs: 45_000,
  },
  setCollaborationStopped: {
    params: SetCollaborationStoppedParams,
    result: Empty,
    timeoutMs: 45_000,
  },
  unlinkPullRequest: {
    params: UnlinkPullRequestParams,
    result: Empty,
    timeoutMs: 45_000,
  },
  pinSession: { params: PinSessionParams, result: Empty, timeoutMs: 45_000 },
  statusViewCommand: {
    params: StatusViewCommandParams,
    result: StatusViewCommandResult,
    timeoutMs: 45_000,
  },
  snoozePresets: {
    params: Empty,
    result: SnoozePresetsResult,
    timeoutMs: 10_000,
  },
  setParentConversation: {
    params: SetParentConversationParams,
    result: StatusViewCommandResult,
    timeoutMs: 45_000,
  },
  parentConversationCandidates: {
    params: ParentConversationCandidatesParams,
    result: ParentConversationCandidatesResult,
    timeoutMs: 10_000,
  },
  markSessionRead: {
    params: MarkSessionReadParams,
    result: Empty,
    timeoutMs: 45_000,
  },
  markSessionUnread: {
    params: MarkSessionUnreadParams,
    result: Empty,
    timeoutMs: 45_000,
  },
  renameSession: {
    params: RenameSessionParams,
    result: Empty,
    timeoutMs: 45_000,
  },
  generateSessionTitle: {
    params: GenerateSessionTitleParams,
    result: GenerateSessionTitleResult,
    timeoutMs: 70_000,
  },
  setSessionOwner: {
    params: SetSessionOwnerParams,
    result: Empty,
    timeoutMs: 45_000,
  },
  sessionWorkspacePath: {
    params: SessionWorkspacePathParams,
    result: SessionWorkspacePathResult,
    timeoutMs: 15_000,
  },
  conversationMarkdown: {
    params: ConversationMarkdownParams,
    result: ConversationMarkdownResult,
    timeoutMs: 15_000,
  },
  conversationShareMessages: {
    params: ConversationShareMessagesParams,
    result: ConversationShareMessagesResult,
    timeoutMs: 15_000,
  },
  checkTurnQuota: {
    params: CheckTurnQuotaParams,
    result: CheckTurnQuotaResult,
    timeoutMs: 45_000,
  },
  sendTurn: {
    params: SendTurnParams,
    result: SendTurnResult,
    timeoutMs: 90_000,
  },
  forkSession: {
    params: ForkSessionParams,
    result: ForkSessionResult,
    timeoutMs: 130_000,
  },
  editSession: {
    params: EditSessionParams,
    result: EditSessionResult,
    timeoutMs: 130_000,
  },
  retryPendingInput: {
    params: RetryPendingInputParams,
    result: RetryPendingInputResult,
    timeoutMs: 60_000,
  },
  forgetPendingInput: {
    params: ForgetPendingInputParams,
    result: Empty,
    timeoutMs: 30_000,
  },
  controlTurn: {
    params: ControlTurnParams,
    result: ControlTurnResult,
    timeoutMs: 45_000,
  },
  manageMessageQueue: {
    params: ManageMessageQueueParams,
    result: ManageMessageQueueResult,
    timeoutMs: 90_000,
  },
  respondPermission: {
    params: RespondPermissionParams,
    result: RespondPermissionResult,
    timeoutMs: 45_000,
  },
  decideProposal: {
    params: DecideProposalParams,
    result: DecideProposalResult,
    timeoutMs: 75_000,
  },
  inspectProposal: {
    params: InspectProposalParams,
    result: InspectProposalResult,
    timeoutMs: 45_000,
  },
  probeSchema: {
    params: ProbeSchemaParams,
    result: ProbeSchemaReport,
    timeoutMs: 45_000,
  },
  todayListDates: {
    params: TodayListDatesParams,
    result: TodayListDatesResult,
    timeoutMs: 15_000,
  },
  todayOpenPage: {
    params: TodayOpenPageParams,
    result: TodayPageSnapshotPayload,
    timeoutMs: 30_000,
  },
  todayClosePage: {
    params: TodayClosePageParams,
    result: Empty,
    timeoutMs: 10_000,
  },
  todayCloseAll: {
    params: Empty,
    result: Empty,
    timeoutMs: 10_000,
  },
  todayGetSubtree: {
    params: TodayGetSubtreeParams,
    result: TodaySubtreePayload,
    timeoutMs: 15_000,
  },
  todayCommand: {
    params: TodayCommandParams,
    result: TodayCommandResult,
    timeoutMs: 15_000,
  },
  todayExtract: {
    params: TodayExtractParams,
    result: TodayExtractResult,
    timeoutMs: 15_000,
  },
  todayAppendSession: {
    params: TodayAppendSessionParams,
    result: TodayAppendSessionResult,
    timeoutMs: 30_000,
  },
  todayResolveImage: {
    params: TodayResolveImageParams,
    result: TodayResolveImageResult,
    timeoutMs: 30_000,
  },
  e2eeStatus: {
    params: E2eeStatusParams,
    result: E2eeStateEvent,
    timeoutMs: 15_000,
  },
  /** Tries again to unlock a waiting or failed workspace and returns the outcome. */
  e2eeRefresh: {
    params: E2eeStatusParams,
    result: E2eeStateEvent,
    timeoutMs: 60_000,
  },
  e2eeCreateWorkspace: {
    params: E2eeCreateWorkspaceParams,
    result: E2eeCreateWorkspaceResult,
    timeoutMs: 90_000,
  },
  e2eePairStart: {
    params: E2eePairStartParams,
    result: E2eePairStartResult,
    timeoutMs: 45_000,
  },
  e2eePairPoll: {
    params: E2eePairPollParams,
    result: E2eePairPollResult,
    timeoutMs: 30_000,
  },
  e2eePairApprove: {
    params: E2eePairApproveParams,
    result: E2eePairApproveResult,
    timeoutMs: 60_000,
  },
  e2eeMachineOffer: {
    params: E2eeMachineOfferParams,
    result: E2eeMachineOfferResult,
    timeoutMs: 45_000,
  },
  e2eeInviteCreate: {
    params: E2eeInviteCreateParams,
    result: E2eeInviteCreateResult,
    timeoutMs: 45_000,
  },
  startInviteAccount: {
    params: StartInviteAccountParams,
    result: Empty,
    timeoutMs: 10_000,
  },
  e2eeInviteJoin: {
    params: E2eeInviteJoinParams,
    result: E2eeInviteJoinResult,
    timeoutMs: 60_000,
  },
  e2eeInviteListPending: {
    params: E2eeInviteListPendingParams,
    result: E2eeInviteListPendingResult,
    timeoutMs: 30_000,
  },
  e2eeInviteDecide: {
    params: E2eeInviteDecideParams,
    result: E2eeInviteDecideResult,
    timeoutMs: 60_000,
  },
  e2eeManageList: {
    params: E2eeManageListParams,
    result: E2eeManageListResult,
    timeoutMs: 30_000,
  },
  e2eeLedgerHistory: {
    params: E2eeLedgerHistoryParams,
    result: E2eeLedgerHistoryResult,
    timeoutMs: 90_000,
  },
  e2eeManageAction: {
    params: E2eeManageActionParams,
    result: E2eeManageActionResult,
    timeoutMs: 90_000,
  },
  e2eeRecovery: {
    params: E2eeRecoveryParams,
    result: E2eeRecoveryResult,
    timeoutMs: 90_000,
  },
  e2eeReplaceCheckpoint: {
    params: E2eeReplaceCheckpointParams,
    result: E2eeReplaceCheckpointResult,
    timeoutMs: 90_000,
  },
  e2eeMachineSharingList: {
    params: E2eeMachineSharingListParams,
    result: E2eeMachineSharingListResult,
    timeoutMs: 30_000,
  },
  e2eeMachineSharingUpdate: {
    params: E2eeMachineSharingUpdateParams,
    result: E2eeMachineSharingUpdateResult,
    timeoutMs: 60_000,
  },
  e2eeAutoPair: {
    params: E2eeAutoPairParams,
    result: E2eeAutoPairResult,
    timeoutMs: 30_000,
  },
  e2eeInviteRevoke: {
    params: E2eeInviteRevokeParams,
    result: E2eeInviteRevokeResult,
    timeoutMs: 30_000,
  },
  e2eeMemberRetire: {
    params: E2eeMemberRetireParams,
    result: E2eeMemberRetireResult,
    timeoutMs: 30_000,
  },
  e2eePairListPending: {
    params: E2eePairListPendingParams,
    result: E2eePairListPendingResult,
    timeoutMs: 30_000,
  },
} satisfies Record<string, CallSpec>;

export const hostCalls = {
  grant: { params: Empty, result: Grant, timeoutMs: 30_000 },
  githubMentions: {
    params: GitHubMentionsParams,
    result: GitHubMentionsResult,
    timeoutMs: 35_000,
  },
  shareRequest: {
    params: ShareRequestParams,
    result: ShareRequestResult,
    timeoutMs: 65_000,
  },
  repoStorage: {
    params: RepoStorageParams,
    result: RepoStorageResult,
    timeoutMs: 15_000,
  },
  e2eeCustody: {
    params: E2eeCustodyParams,
    result: E2eeCustodyResult,
    timeoutMs: 15_000,
  },
  e2eeCloud: {
    params: E2eeCloudParams,
    result: E2eeCloudResult,
    timeoutMs: 45_000,
  },
  e2eeAttachmentBlob: {
    params: E2eeAttachmentBlobParams,
    result: E2eeAttachmentBlobResult,
    timeoutMs: 120_000,
  },
  e2eePasskey: {
    params: E2eePasskeyParams,
    result: E2eePasskeyResult,
    timeoutMs: 120_000,
  },
  e2eeSaveFile: {
    params: E2eeSaveFileParams,
    result: E2eeSaveFileResult,
    timeoutMs: 600_000,
  },
} satisfies Record<string, CallSpec>;

export const runtimeEvents = {
  agentProviderAuthChanged: AgentProviderAuthState,
  agentProviderOperationProgress: AgentProviderOperationProgress,
  agentProviderRefreshProgress: AgentProviderRefreshProgress,
  agentProvidersChanged: z
    .object({ machineId: z.string() })
    .meta({ id: 'AgentProvidersChangedEvent' }),
  agentRolesChanged: Empty,
  mcpCatalogChanged: Empty,
  catalog: CatalogEvent,
  catalogDelta: CatalogDeltaEvent,
  shareProgress: ShareProgressEvent,
  creationOptionsChanged: Empty,
  e2eeStateChanged: E2eeStateEvent,
  machinePresence: MachinePresence,
  widgetPresence: WidgetPresenceEvent,
  promptSuggestions: PromptSuggestionsEvent,
  synced: SyncedEvent,
  syncError: SyncErrorEvent,
  sessionSubscriptions: SessionSubscriptionsEvent,
  session: SessionEvent,
  sessionCache: SessionCacheEvent,
  sessionTrace: SessionTraceEvent,
  todayPageUpdated: TodayPageSnapshotPayload,
  todayDatesChanged: TodayDatesChangedEvent,
  diagnostic: DiagnosticEvent,
} satisfies Record<string, z.ZodType>;
