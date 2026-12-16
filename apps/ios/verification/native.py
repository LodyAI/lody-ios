"""Compile and run existing production Swift behavior checks without credentials."""
import argparse
import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile
import traceback
from simulator import run_simulator_test, run_with_simulator, SimulatorPool

root = Path(__file__).resolve().parents[3]
kit = root / 'packages/LodyKit'
checks_root = root / 'apps/ios/verification/kit'
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--case', action='append', help='Run one named native check, such as attachments or chat; repeat for several')
parser.add_argument(
    '--host-core-products', type=Path,
    help='Reuse the macOS LodyCore products from a completed SwiftPM build of this checkout',
)
parser.add_argument(
    '--udid',
    default=os.environ.get('LODY_VERIFY_UDID') or None,
    help='Existing Simulator; omit to lease a clean Lody Verify Simulator',
)
args = parser.parse_args()
if args.host_core_products:
    args.host_core_products = args.host_core_products.resolve()
    if not (args.host_core_products / 'LodyCore.swiftmodule').exists() or not (args.host_core_products / 'libLodyCore.a').is_file():
        parser.error('--host-core-products must contain LodyCore.swiftmodule and libLodyCore.a')
if args.udid is None:
    command = [sys.executable, __file__, *sys.argv[1:]]
    raise SystemExit(run_with_simulator(SimulatorPool(), 'Native', command))
sdk = subprocess.check_output(['xcrun', '--sdk', 'iphonesimulator', '--show-sdk-path'], text=True).strip()
# The conversation composer's production graph, shared by both composer checks.
COMPOSER = ['Chrome/LodyGlass.swift', 'Chrome/LodyScrollEdges.swift', 'Chrome/LodyEdgeFade.swift', 'LodyLocalization.swift', 'UIFont+Dynamic.swift', 'Chat/ChatAttachments.swift', 'Chat/ChatRecentPhotosView.swift', 'Chat/ChatMcpSelection.swift', 'Chat/ChatMcpSelectionView.swift', 'Chat/ChatAttachmentMenu.swift', 'Chat/ChatCameraCapture.swift', 'Chat/ChatAttachmentOverlayCameraView.swift', 'Chat/ChatCameraPage.swift', 'Chat/ChatComposerSurfaceLayout.swift', 'Chat/ChatComposerLiquidGlassSurfaceLayout.swift', 'Chat/ChatComposerAttachmentStack.swift', 'Chat/ChatComposerGrabber.swift', 'Chat/ChatMentionPanel.swift', 'Chat/ChatComposerModelPanel.swift', 'Chat/ChatComposerView.swift', 'Chat/ChatComposerDictation.swift', 'Chat/ChatImageGallery.swift', 'Chat/ChatSessionUsage.swift', 'Chat/ChatUsagePanel.swift', 'Chat/ChatReferenceNode.swift', 'Chat/LodyAgentIcon.swift', 'Chat/ChatTranscript.swift', 'Chat/ChatSendHandoff.swift', 'Chat/ChatNumericText.swift', 'Chat/ChatThrowCurve.swift', 'LodyTint.swift', 'Toast/LodyToastOverlay.swift', 'Toast/LodyToastPillView.swift', 'Toast/LodySessionBannerView.swift', 'Auth/AuthAPI.swift', 'Sessions/ChatListView.swift', 'List/UICollectionView+ReturnSelection.swift', 'Cloud/ConvexCloud.swift', 'Cloud/GitHubMentions.swift', 'Sessions/InboxProjectIndex.swift', 'List/LodyListModels.swift', 'Sessions/SessionCatalog.swift', 'Sessions/HomeGrouping.swift', 'Sessions/ChatListCollectionView.swift', 'Sessions/InboxSections.swift', 'Sessions/SessionRows.swift', 'Auth/AuthKeychain.swift', 'Settings/LodyListState.swift', 'Chat/ChatMessageQuote.swift', 'Chrome/LodyTraitChanges.swift', 'Chrome/LodyEmptyState.swift', 'Chat/LodyCameraRotation.swift', 'Chrome/LodyAnimate.swift']
LODY_KIT_SUITES = {
    'auto-refresh': 'AutoRefreshTests',
    'chat-message-author': 'ChatMessageAuthorTests',
    'chat-reference-copy': 'ChatReferenceCopyTests',
    'chat-snapshot-reentrancy': 'ChatSnapshotReentrancyTests',
    'data-runtime-cache-chrome': 'DataRuntimeCacheAndChromeTests',
    'e2ee-foundation': 'E2EEFoundationTests',
    'e2ee-recovery': 'E2EERecoveryTests',
    'encrypted-local-store': 'EncryptedLocalStoreTests',
    'file-read-errors': 'FileReadErrorMapperTests',
    'image-pipeline': 'ImagePipelineTests',
    'markdown-links': 'MarkdownLinkTests',
    'home-create': 'HomeCreateButtonTests',
    'machines': 'MachinesSettingsTests',
    'mention-matching': 'MentionMatchingTests',
    'session-automation': 'SessionAutomationTests',
    'session-composer': 'SessionComposerModelTests',
    'session-more-menu': 'SessionMoreMenuTests',
    'permission-question': 'PermissionQuestionViewTests',
    'repo-store': 'RepoSqliteStoreTests',
    'rust-runtime-custody': 'RustRuntimeAndCustodyTests',
    'runtime-state': 'RuntimeStateTests',
    'sealed-notification': 'SealedNotificationTests',
    'selfhost-integration': 'SelfhostIntegrationTests',
    'settings-sections': 'SettingsSectionsTests',
    'subagent-task-formatting': 'SubagentTaskFormattingTests',
    'today': 'TodayTests',
}
checks = {
    'session-subscriptions': ['Cloud/SessionSubscriptions.swift'],
    'home-layout': ['Chrome/LodyHomeLayout.swift'],
    'fold-host': ['Chrome/LodyFoldHost.swift', 'Chrome/LodyVerticalBarRail.swift'],
    'session-feed': ['Cloud/AutoRefresh.swift', 'Sessions/SessionFeed.swift', 'Sessions/SessionEnvelope.swift', 'Sessions/SessionPermission.swift'],
    'session-simulator': ['Sessions/SessionSimulator.swift'],
    'preview-feedback': ['Outbox/OutboxRecord.swift', 'Outbox/OutboxStore.swift', 'HTMLPreview/PreviewFeedback.swift'],
    'pull-request': ['Cloud/AutoRefresh.swift', 'PullRequests/PullRequestStore.swift'],
    'item-details': ['Cloud/AutoRefresh.swift', 'ItemDetails/ItemDetailStore.swift'],
    'message-details': ['LodyLocalization.swift', 'List/LodyListModels.swift', 'Settings/LodyListState.swift', 'Chat/ChatTurnMetadata.swift', 'Chat/ChatSessionUsage.swift', 'Chat/ChatUsagePanel.swift', 'Messages/MessageDetailsSections.swift'],
    'html-preview': ['LodyLocalization.swift', 'HTMLPreview/HTMLPreviewResource.swift', 'HTMLPreview/HTMLPreviewText.swift', 'HTMLPreview/LodyHTMLPreviewView.swift', 'HTMLPreview/HTMLPreviewScripts.swift', 'Cloud/ContentStore.swift', 'LodyAppearanceView.swift', 'Chrome/LodyScrollEdges.swift', 'LodyTint.swift'],
    'simulator-transport': ['LodyLocalization.swift', 'SimulatorStream/SimulatorDeviceView.swift', 'SimulatorStream/SimulatorRemote.swift', 'SimulatorStream/SimulatorRTC.swift', 'SimulatorStream/SimulatorTransport.swift'],
    'chat-kit': [],
    **dict.fromkeys(LODY_KIT_SUITES),
    'lexical-swift': [],
    'scroll-edges': ['Chrome/LodyScrollEdges.swift', 'LodyTint.swift', 'Chrome/LodyEdgeFade.swift'],
    'glass-transition': [],
    'github-mentions': ['Cloud/ConvexCloud.swift', 'Cloud/GitHubMentions.swift'],
    'e2ee': ['Auth/AuthKeychain.swift', 'Auth/E2EEKeychain.swift', 'Auth/WorkspaceModePins.swift', 'E2EE/E2EEWorkspaceState.swift', 'Cloud/ConvexCloud.swift', 'Cloud/E2EECloud.swift', 'Cloud/RuntimeJSON.swift'],
    'github-pr': ['Cloud/GitHubPullRequests.swift', 'Sessions/SessionCatalog.swift', 'Sessions/SessionInfoBar.swift'],
    'session-sharing': ['Cloud/SessionSharing.swift'],
    'settings': ['Cloud/WorkspaceSettingsCloud.swift', 'Cloud/WorkspaceUsage.swift'],
    'workspace-settings-pages': ['LodyLocalization.swift', 'List/LodyListModels.swift', 'Settings/SettingsWorkspace.swift', 'Settings/ProjectVisibilitySections.swift', 'Settings/GitHubSettingsSections.swift'],
    'remote-settings': ['LodyLocalization.swift', 'List/LodyListModels.swift', 'Settings/LodyListState.swift', 'Settings/SettingsWorkspace.swift', 'Settings/RemoteSettingsSections.swift', 'Settings/AgentProviderSections.swift', 'Sessions/SessionUsageSelection.swift', 'Chat/LodyAgentIcon.swift'],
    'session-rows': ['Catalog/CatalogRows.swift', 'Catalog/CatalogDelta.swift', 'Sessions/SessionRelations.swift', 'LodyLocalization.swift', 'List/LodyListModels.swift', 'Settings/LodyListState.swift', 'Sessions/SessionCatalog.swift', 'Sessions/SessionRows.swift', 'Sessions/SessionTabSelection.swift', 'Sessions/HomeGrouping.swift', 'Sessions/InboxSections.swift', 'Sessions/SessionEnvelope.swift', 'Sessions/SessionPermission.swift'],
    'ai-usage': ['LodyLocalization.swift', 'List/LodyListModels.swift', 'Settings/LodyListState.swift', 'Settings/AIUsageModels.swift', 'Settings/AIUsageSections.swift'],
    'settings-roles': ['LodyLocalization.swift', 'List/LodyListModels.swift', 'Settings/PromptShortcutSections.swift', 'Settings/AgentRoleSections.swift'],
    'notifications': ['Notifications/PushRegistration.swift', 'Notifications/PushPermissionLaunchRequest.swift', 'Notifications/PushClickBuffer.swift', 'Notifications/ConversationActivityPolicy.swift'],
    'diagnostics': ['Diagnostics/DiagnosticsStore.swift'],
    'file-link': ['Chat/ChatFileLink.swift', 'Chat/ChatWebLink.swift', 'Sessions/SessionController+Files.swift', 'Shell/LodyPageController.swift', 'Shell/LodyPageStackHost.swift', 'Chrome/LodyTraitChanges.swift', 'LodyLocalization.swift'],
    'strings': ['LodyLocalization.swift'],
    'auth': ['LodyLocalization.swift', 'Auth/AuthAPI.swift', 'Auth/NativeAuthHandoff.swift'],
    'auth-session': ['LodyLocalization.swift', 'Chrome/LodyTraitChanges.swift', 'Auth/AuthAPI.swift', 'Auth/AuthSession.swift', 'Auth/NativeLoginMethod.swift', 'Onboarding/OnboardingService.swift', 'Onboarding/LoginAppearance.swift', 'Onboarding/LoginDitherView.swift', 'Onboarding/OnboardingController.swift', 'Onboarding/PasswordResetController.swift'],
    'session-permission': ['Sessions/PermissionProjection.swift', 'Sessions/SessionPermission.swift', 'Sessions/SessionEnvelope.swift'],
    'session-decisions': ['LodyLocalization.swift', 'Sessions/SessionCatalog.swift', 'Sessions/SessionEnvelope.swift', 'Sessions/SessionPermission.swift', 'Sessions/SessionDecisions.swift'],
    'outbox': ['LodyLocalization.swift', 'Sessions/SessionCatalog.swift', 'Sessions/SessionSender.swift', 'Outbox/OutboxRecord.swift', 'Outbox/OutboxStore.swift', 'Outbox/OutboxDispatcher.swift', 'Outbox/OutboxFixture.swift', 'Outbox/OutboxForeground.swift', 'CreateSession/CreateSessionSubmission.swift', 'Auth/WorkspaceModePins.swift', 'E2EE/E2EEWorkspaceState.swift', 'Sessions/SessionEnvelope.swift', 'Sessions/SessionPermission.swift'],
    'chat-execution': ['LodyLocalization.swift', 'Chat/LodyAgentIcon.swift', 'Chat/ChatTranscript.swift', 'Chat/ChatMessageShare.swift', 'Chat/ChatStream.swift', 'Chat/ChatHaptics.swift', 'Chat/ChatImagePreviewGeometry.swift', 'Chat/ChatImageGallery.swift'],
    'chat': ['LodyLocalization.swift', 'Chat/LodyAgentIcon.swift', 'Chat/ChatTranscript.swift', 'Chat/ChatMessageShare.swift', 'Chat/ChatStream.swift', 'Chat/ChatHaptics.swift', 'Chat/ChatImagePreviewGeometry.swift', 'Chat/ChatImageGallery.swift'],
    'chat-opening': ['LodyLocalization.swift', 'Chat/LodyAgentIcon.swift', 'Chat/ChatTranscript.swift', 'Chat/ChatMessageShare.swift', 'Chat/ChatStream.swift', 'Chat/ChatHaptics.swift', 'Chat/ChatImagePreviewGeometry.swift', 'Chat/ChatImageGallery.swift'],
    'chat-delivery': ['LodyLocalization.swift', 'Chat/LodyAgentIcon.swift', 'Chat/ChatTranscript.swift', 'Chat/ChatMessageShare.swift', 'Chat/ChatStream.swift', 'Chat/ChatHaptics.swift', 'Chat/ChatImagePreviewGeometry.swift', 'Chat/ChatImageGallery.swift'],
    'chat-tools': ['LodyLocalization.swift', 'Chat/LodyAgentIcon.swift', 'Chat/ChatTranscript.swift', 'Chat/ChatMessageShare.swift', 'Chat/ChatStream.swift', 'Chat/ChatHaptics.swift', 'Chat/ChatImagePreviewGeometry.swift', 'Chat/ChatImageGallery.swift'],
    'markdown-repair': ['Chat/ChatMarkdownRepair.swift'],
    'watchdog': [],
    'local-store': ['Catalog/CatalogRows.swift', 'Cloud/LocalStore.swift', 'Cloud/SessionProse.swift', 'Chat/ChatCarriedPlan.swift', 'Text/MarkdownPlainText.swift', 'Text/MarkdownRuby.swift', 'Text/TextSearch.swift', 'LodyLocalization.swift'],
    'content-store': ['Cloud/ContentStore.swift'],
    'chat-render': ['Chrome/LodyGlass.swift', 'List/ConversationTabStrip.swift', 'List/ConversationTreeRow.swift', 'Chat/ChatOperationCell.swift', 'Chat/ChatMessageActionsCell.swift', 'List/LodyImagePipeline.swift', 'List/LodyListPhoto.swift', 'LodyLocalization.swift', 'LodyTint.swift', 'UIFont+Dynamic.swift', 'Appearance/LodyDesign.swift', 'List/LodyStatusGlyph.swift', 'Chat/LodyAgentIcon.swift', 'Chat/ChatTranscript.swift', 'Chat/ChatImageGallery.swift', 'Chat/ChatThrowCurve.swift', 'Chat/ChatAttachments.swift', 'Chat/ChatSendHandoff.swift', 'Chat/ChatReferenceNode.swift', 'Chat/ChatNumericText.swift', 'Chat/ChatCell.swift', 'Chat/ChatAuthorHeader.swift', 'Chat/ChatUserMentions.swift', 'Chrome/LodyTraitChanges.swift', 'Chat/ChatMessageQuote.swift'],
    'chat-subagent': ['LodyLocalization.swift', 'LodyTint.swift', 'UIFont+Dynamic.swift', 'Appearance/LodyDesign.swift', 'Chrome/LodyTraitChanges.swift', 'List/LodyStatusGlyph.swift', 'Chat/LodyAgentIcon.swift', 'Chat/ChatTranscript.swift', 'Chat/ChatThrowCurve.swift', 'Chat/ChatAttachments.swift', 'Chat/ChatSendHandoff.swift', 'Chat/ChatNumericText.swift', 'Chat/ChatCell.swift', 'Chat/ChatUserMentions.swift', 'Chat/ChatSubagentCell.swift'],
    'chat-files': ['LodyLocalization.swift', 'LodyTint.swift', 'UIFont+Dynamic.swift', 'Appearance/LodyDesign.swift', 'Chrome/LodyTraitChanges.swift', 'List/LodyStatusGlyph.swift', 'Chat/LodyAgentIcon.swift', 'Chat/ChatTranscript.swift', 'Chat/ChatThrowCurve.swift', 'Chat/ChatAttachments.swift', 'Chat/ChatSendHandoff.swift', 'Chat/ChatNumericText.swift', 'Chat/ChatCell.swift', 'Chat/ChatUserMentions.swift', 'Chat/ChatFileCell.swift', 'List/LodyImagePipeline.swift', 'List/LodyListPhoto.swift'],
    'chat-chrome': ['Chrome/LodyGlass.swift', 'LodyTint.swift', 'LodyLocalization.swift', 'Chat/ChatOverlay.swift'],
    'model-panel': ['LodyLocalization.swift', 'LodyTint.swift', 'UIFont+Dynamic.swift', 'Chrome/LodyTraitChanges.swift', 'Chat/ChatComposerModelPanel.swift'],
    'composer': COMPOSER.copy(),
    'composer-dictation': COMPOSER.copy(),
    'throw-frame-rate': ['Chat/ChatThrowCurve.swift'],
    'attachments': ['LodyLocalization.swift', 'Diagnostics/DiagnosticsStore.swift', 'Cloud/AutoRefresh.swift', 'Cloud/SessionAttachments.swift', 'Auth/WorkspaceModePins.swift'],
    'inline-diff': ['UIFont+Dynamic.swift', 'Diff/InlineDiffModel.swift', 'Diff/InlineDiffRenderer.swift', 'Diff/DiffDocumentModel.swift', 'Diff/DiffDocumentLayout.swift'],
    'list': [
        'List/LodyListModels.swift',
        'Chrome/LodyGlass.swift',
        'Chrome/LodyAnimate.swift',
        'Chrome/LodyMenuButtonStyle.swift',
        'Chrome/LodyMenuButton.swift',
        'Chrome/WorkspaceSwitcherPanel.swift',
        'Chrome/LodyTraitChanges.swift',
        'Sessions/HomeOnboardingView.swift',
        'Sessions/HomeMachinePairing.swift',
        'Sessions/SessionListView.swift',
        'List/UICollectionView+ReturnSelection.swift',
        'LodyTint.swift',
        'List/LodyListCellBackground.swift',
        'List/LodyImagePipeline.swift', 'List/LodyListPhoto.swift',
        'List/LodyListSectionAnimation.swift',
        'List/LodyUnreadNavigationHold.swift',
        'List/LodySessionRowView.swift',
        'List/LodyProjectRowView.swift',
        'Appearance/LodyDesign.swift',
        'List/LodyStatusGlyph.swift',
        'List/LodyFlatRows.swift',
        'Text/TextSearch.swift',
    ],
    'list-snapshots': ['List/LodyListModels.swift'],
    'chat-list-scroll': ['Sessions/ChatListCollectionView.swift', 'Sessions/InboxProjectIndex.swift', 'Projects/RepositoryIcon.swift', 'List/LodyListModels.swift', 'List/LodyImagePipeline.swift', 'List/LodyListPhoto.swift', 'LodyTint.swift'],
    'banner': [
        'Chrome/LodyGlass.swift',
        'LodyTint.swift',
        'LodyLocalization.swift',
        'Toast/LodySessionBannerView.swift',
    ],
    'chat-title': ['Chrome/LodyGlass.swift', 'LodyLocalization.swift', 'LodyUIVerify.swift', 'LodyTint.swift', 'Chrome/LodyNavigationHeader.swift', 'Chrome/LodyNavigationSearch.swift', 'Chat/ChatNavigationTitle.swift'],
    'page-progress': ['List/LodyPageProgress.swift'],
    'create-session': ['LodyLocalization.swift', 'CreateSession/CreateSessionForm.swift'],
    'session-info-bar': ['LodyLocalization.swift', 'Sessions/SessionCatalog.swift', 'Sessions/SessionInfoBar.swift', 'Sessions/SessionArchive.swift', 'Chat/ChatPullRequestLink.swift'],
    'session-roles': ['LodyLocalization.swift', 'CreateSession/CreateSessionForm.swift', 'Sessions/SessionRoles.swift'],
    'unified-patch': ['Diff/UnifiedPatch.swift'],
    'create-draft': ['LodyLocalization.swift', 'CreateSession/CreateSessionForm.swift', 'Outbox/OutboxRecord.swift', 'CreateSession/CreateDraftRecord.swift'],
    'share-ingest': ['LodyLocalization.swift', 'LodyTint.swift', 'Chat/ChatAttachments.swift', 'Chat/ChatMessageQuote.swift', 'CreateSession/CreateSessionForm.swift', 'CreateSession/ShareStore.swift', str(root / 'apps/ios/Extensions/Share/ShareIngest.swift')],
    'share': ['LodyLocalization.swift', 'CreateSession/CreateSessionForm.swift', 'CreateSession/ShareStore.swift',
        'Shell/NativeShareCoordinator.swift', 'Auth/WorkspaceModePins.swift', 'CreateSession/CreateDraftRecord.swift', 'Outbox/OutboxRecord.swift', 'Sessions/SessionCatalog.swift', 'Sessions/SessionRows.swift',
        'Sessions/InboxSections.swift', 'Sessions/HomeGrouping.swift', 'List/LodyListModels.swift', 'Settings/LodyListState.swift'],
    'design': ['LodyTint.swift'],
    'form': ['Chrome/LodyGlass.swift', 'LodyTint.swift', 'UIFont+Dynamic.swift', 'Chrome/LodyScrollEdges.swift', 'Chrome/LodyEdgeFade.swift', 'Settings/LodyForm.swift'],
}
if args.case:
    for case in args.case:
        if case not in checks:
            parser.error(f'Unknown check {case}; choose from {", ".join(checks)}')
    checks = {case: checks[case] for case in args.case}
for files in checks.values():
    if files is None:
        continue
    if 'Sessions/SessionCatalog.swift' in files:
        files.append('Sessions/StatusView.swift')
        if 'Chat/ChatAutomationNoteItem.swift' not in files:
            files.append('Chat/ChatAutomationNoteItem.swift')
    if files and 'LodyLocalization.swift' not in files:
        files.append('LodyLocalization.swift')
    if 'LodyTint.swift' in files and 'Appearance/LodyDesign.swift' not in files:
        files.append('Appearance/LodyDesign.swift')
    if 'CreateSession/CreateSessionForm.swift' in files and 'Chat/ChatMcpSelection.swift' not in files:
        files.append('Chat/ChatMcpSelection.swift')
    if 'Chat/ChatComposerView.swift' in files:
        files.append('Chat/ChatActionBar.swift')
        files.extend(['Chat/ChatQueueSheet.swift', 'Sessions/QueuedMessageModels.swift'])
        files.extend(['Projects/RepositoryIcon.swift', 'List/LodyImagePipeline.swift', 'List/LodyListPhoto.swift'])
        files.append('Chat/ChatShortcutInsertion.swift')
    if 'Sessions/SessionEnvelope.swift' in files and 'Sessions/QueuedMessageModels.swift' not in files:
        files.append('Sessions/QueuedMessageModels.swift')
    if 'Chat/ChatTranscript.swift' in files:
        for dependency in ['Chat/ChatAutomationNoteItem.swift',
                           'Chat/ChatPendingSend.swift', 'Chat/ChatTurnMetadata.swift', 'Chat/ChatImageGallery.swift',
                           'Chat/ChatCarriedPlan.swift', 'Chat/ChatMessageQuote.swift']:
            if dependency not in files:
                files.append(dependency)
    if 'Chat/ChatCell.swift' in files:
        for dependency in ['Chat/ChatAuthorHeader.swift', 'List/LodyImagePipeline.swift', 'List/LodyListPhoto.swift']:
            if dependency not in files:
                files.append(dependency)
    if 'Chat/ChatSendHandoff.swift' in files and 'Chat/ChatReferenceNode.swift' not in files:
        files.append('Chat/ChatReferenceNode.swift')
    if 'LodyUIVerify.swift' not in files and ('Chat/ChatSendHandoff.swift' in files or 'Chat/ChatMentionPanel.swift' in files):
        files.insert(0, 'LodyUIVerify.swift')
    if 'Chat/ChatMentionPanel.swift' in files and 'Chat/ChatMentionMatcher.swift' not in files:
        files.append('Chat/ChatMentionMatcher.swift')
    if 'Auth/AuthAPI.swift' in files or 'Cloud/LocalStore.swift' in files:
        if 'Auth/WorkspaceModePins.swift' not in files:
            files.append('Auth/WorkspaceModePins.swift')
    if 'Auth/WorkspaceModePins.swift' in files or 'Cloud/LocalStore.swift' in files:
        if 'Cloud/StorageProtection.swift' not in files:
            files.append('Cloud/StorageProtection.swift')
    if 'Cloud/LocalStore.swift' in files or 'E2EE/E2EEWorkspaceState.swift' in files:
        for dependency in ['Auth/WorkspaceCacheVault.swift', 'Auth/E2EEKeychain.swift']:
            if dependency not in files:
                files.append(dependency)
    if 'Auth/AuthAPI.swift' in files:
        files.append('Workspace/WorkspaceTeam.swift')
    if 'Auth/AuthSession.swift' in files and 'Cloud/RustMobileFFI.swift' not in files:
        files.append('Cloud/RustMobileFFI.swift')
    if 'Cloud/BackendEnvironment.swift' not in files:
        files.append('Cloud/BackendEnvironment.swift')
failures = []


def attempt(name, work):
    """Keep going after a failure, so one broken check cannot hide the others."""
    try:
        work()
    except Exception as error:
        failures.append(name)
        traceback.print_exc()
        prefix = '::error title=Native check failed::' if os.environ.get('GITHUB_ACTIONS') else 'FAILED '
        print(f'{prefix}{name}: {type(error).__name__}', flush=True)


with tempfile.TemporaryDirectory(prefix='lody-native-verify-') as output:
    shader_bundle = Path(output) / 'LodyKitShaders.bundle'
    shader_bundle.mkdir()

    def compile_shaders():
        air = str(Path(output) / 'ChatEffortHeat.air')
        subprocess.run(['xcrun', '--sdk', 'iphonesimulator', 'metal', '-c', '-target', 'air64-apple-ios16.4-simulator', '-isysroot', sdk, str(kit / 'Sources/LodyKit/Chat/Shaders/ChatEffortHeat.metal'), '-o', air], check=True, timeout=120)
        subprocess.run(['xcrun', '--sdk', 'iphonesimulator', 'metallib', air, '-o', str(shader_bundle / 'default.metallib')], check=True, timeout=120)

    attempt('shaders', compile_shaders)
    # Build the extracted modules from their production sources. Core remains
    # host-testable; UIKit checks link the same package module as the app.
    module_dirs = {}
    def chat_modules(simulator):
        if simulator in module_dirs:
            return module_dirs[simulator]
        directory = Path(output) / ('chat-package-ios' if simulator else 'chat-package-host')
        directory.mkdir(exist_ok=True)
        command = ['xcrun', 'swiftc', '-swift-version', '6']
        if simulator:
            arch = 'arm64' if platform.machine() == 'arm64' else 'x86_64'
            command += ['-sdk', sdk, '-target', f'{arch}-apple-ios16.4-simulator']
        modules = ['ChatKitCore', 'ChatKit'] if simulator else ['ChatKitCore']
        for module in modules:
            sources = sorted((root / 'packages/chat-kit/Sources' / module).glob('*.swift'))
            subprocess.run(command + ['-I', str(directory), '-emit-module', '-emit-library', '-static',
                '-module-name', module, '-emit-module-path', str(directory / f'{module}.swiftmodule'),
                *map(str, sources), '-o', str(directory / f'lib{module}.a')], check=True, timeout=240)
        module_dirs[simulator] = directory
        return directory

    lexical_dir = Path(output) / 'lexical-package'
    lexical_modules = [('Lexical', '5'), ('LexicalListPlugin', '5'), ('LexicalLinkPlugin', '5'), ('LexicalMarkdown', '6'), ('EditorHistoryPlugin', '5'), ('LexicalHTML', '6')]

    def lexical_package():
        if (lexical_dir / f'lib{lexical_modules[-1][0]}.a').is_file():
            return lexical_dir
        lexical_dir.mkdir(exist_ok=True)
        arch = 'arm64' if platform.machine() == 'arm64' else 'x86_64'
        for module, version in lexical_modules:
            sources = sorted((root / 'packages/lexical-swift/Sources' / module).rglob('*.swift'))
            subprocess.run(['xcrun', 'swiftc', '-swift-version', version, '-sdk', sdk, '-target', f'{arch}-apple-ios16.4-simulator',
                '-I', str(lexical_dir), '-emit-module', '-emit-library', '-static', '-module-name', module,
                '-emit-module-path', str(lexical_dir / f'{module}.swiftmodule'), *map(str, sources),
                '-o', str(lexical_dir / f'lib{module}.a')], check=True, timeout=600)
        return lexical_dir

    def kingfisher_package():
        arch = 'arm64' if platform.machine() == 'arm64' else 'x86_64'
        kf_dir = root / '.artifacts' / f'native-kingfisher-ios-{arch}'
        if (kf_dir / 'Kingfisher.swiftmodule').exists() and (kf_dir / 'libKingfisher.a').is_file():
            return kf_dir
        checkout_candidates = [
            root / '.artifacts/native-lody-kit/SourcePackages/checkouts/Kingfisher',
            kit / '.build/checkouts/Kingfisher',
        ]
        checkout = next((path for path in checkout_candidates if (path / 'Sources').is_dir()), None)
        if checkout is None:
            derived = root / '.artifacts/native-lody-kit'
            subprocess.run(['xcodebuild', '-resolvePackageDependencies', '-scheme', 'LodyKit',
                '-derivedDataPath', str(derived)], cwd=kit, check=True, timeout=600)
            checkout = derived / 'SourcePackages/checkouts/Kingfisher'
        if not (checkout / 'Sources').is_dir():
            raise RuntimeError(f'Kingfisher checkout missing at {checkout}')
        kf_dir.mkdir(parents=True, exist_ok=True)
        sources = sorted(
            path for path in (checkout / 'Sources').rglob('*.swift')
            if 'Documentation.docc' not in path.parts
        )
        subprocess.run(['xcrun', 'swiftc', '-swift-version', '5', '-sdk', sdk, '-target', f'{arch}-apple-ios16.4-simulator',
            '-emit-module', '-emit-library', '-static', '-module-name', 'Kingfisher',
            '-emit-module-path', str(kf_dir / 'Kingfisher.swiftmodule'), *map(str, sources),
            '-o', str(kf_dir / 'libKingfisher.a')], check=True, timeout=600)
        return kf_dir

    kit_cases = [name for name in checks if name in LODY_KIT_SUITES]

    def run_check(name, files):
        if name in LODY_KIT_SUITES:
            print(f'Native LodyKit suites: {", ".join(kit_cases)}', flush=True)
            subprocess.run(['xcodebuild', 'test', '-scheme', 'LodyKit', '-destination', f'id={args.udid}',
                '-derivedDataPath', str(root / '.artifacts/native-lody-kit'), '-collect-test-diagnostics', 'never',
                *(f'-only-testing:LodyKitTests/{LODY_KIT_SUITES[case]}' for case in kit_cases)],
                cwd=kit, check=True, timeout=1800)
            return
        print(f'Native case: {name}', flush=True)
        if name == 'markdown-repair':
            subprocess.run(['node', str(root / 'apps/ios/scripts/build-decoder.mjs')], cwd=root, check=True, timeout=120)
        if name == 'lexical-swift':
            subprocess.run(['xcodebuild', 'test', '-scheme', 'Lexical-Package', '-destination', f'id={args.udid}',
                '-derivedDataPath', str(root / '.artifacts/native-lexical-swift'), '-collect-test-diagnostics', 'never'],
                cwd=root / 'packages/lexical-swift', check=True, timeout=1800)
            return
        if name == 'local-store':
            # Compile the production parser, not a regex or a test-only stand-in.
            package = Path(output) / name
            sources = package / 'Sources'
            sources.mkdir(parents=True)
            for file in files:
                (sources / Path(file).name).symlink_to(kit / 'Sources/LodyKit' / file)
            (sources / 'Resources').symlink_to(kit / 'Sources/LodyKit/Resources', target_is_directory=True)
            (sources / 'main.swift').symlink_to(checks_root / name / 'main.swift')
            (package / 'Package.swift').symlink_to(checks_root / name / 'Package.swift')
            subprocess.run(['swift', 'run', '--package-path', str(package), '--scratch-path', str(root / '.artifacts/native-local-store')], check=True, timeout=600)
            return
        binary = str(Path(output) / name)
        simulator = name in ['html-preview', 'share', 'auth-session', 'fold-host', 'message-details', 'simulator-transport', 'share-ingest', 'chat-kit', 'scroll-edges', 'glass-transition', 'model-panel', 'chat-render', 'composer', 'composer-dictation', 'throw-frame-rate', 'attachments', 'inline-diff', 'list', 'list-snapshots', 'chat-list-scroll', 'ai-usage', 'workspace-settings-pages', 'settings-roles', 'remote-settings', 'session-rows', 'banner', 'chat-title', 'chat-chrome', 'design', 'form', 'chat-subagent', 'chat-files', 'file-link']
        command = ['xcrun', '--sdk', 'iphonesimulator', 'swiftc'] if simulator else ['xcrun', 'swiftc']
        command += ['-swift-version', '6']
        if name in ['share', 'message-details', 'list-snapshots', 'ai-usage', 'workspace-settings-pages', 'settings-roles', 'remote-settings', 'session-rows']:
            command += ['-D', 'LODY_SHARE_EXTENSION']
        if name == 'simulator-transport':
            subprocess.run(['/bin/bash', str(kit / 'DataChannel/build.sh')], check=True)
            command += ['-F', str(kit / 'Vendor/LodyDataChannel.xcframework/ios-arm64_x86_64-simulator'),
                        '-framework', 'LodyDataChannel']
        if simulator:
            arch = 'arm64' if platform.machine() == 'arm64' else 'x86_64'
            # These checks exercise iOS 26 scroll edges, glass and navigation APIs directly.
            ios = '26.0' if name in ['scroll-edges', 'glass-transition', 'model-panel', 'chat-title'] else '16.4'
            command += ['-sdk', sdk, '-target', f'{arch}-apple-ios{ios}-simulator']
        if name in ['composer', 'composer-dictation']:
            manifest = subprocess.check_output([
                'node', '-p', 'require.resolve("@rien7/anchored-overlay-kit/package.json")',
            ], cwd=root / 'apps/ios', text=True).strip()
            sources = sorted((Path(manifest).parent / 'Sources/AnchoredOverlayKit').glob('*.swift'))
            subprocess.run([
                *command, '-emit-library', '-static', '-emit-module',
                '-module-name', 'AnchoredOverlayKit',
                '-emit-module-path', str(Path(output) / 'AnchoredOverlayKit.swiftmodule'),
                *map(str, sources), '-o', str(Path(output) / 'libAnchoredOverlayKit.a'),
            ], check=True, timeout=120)
            command += ['-I', output, '-L', output, '-lAnchoredOverlayKit']
        if name in ['auth-session', 'session-feed', 'session-simulator', 'preview-feedback', 'pull-request', 'item-details', 'attachments', 'auth', 'outbox', 'github-mentions', 'github-pr', 'session-sharing', 'settings', 'file-link']:
            command += ['-parse-as-library']
        if name == 'inline-diff':
            command += ['-framework', 'UIKit']
        if name in ['chat-render', 'composer', 'composer-dictation', 'chat-title', 'chat-subagent', 'chat-files']:
            command += ['-framework', 'SwiftUI']
        main = checks_root / name / 'main.swift'
        package_sources = [kit / 'Sources/LodyKit' / file for file in files] + [main]
        if any('import LodyDesignSystem' in source.read_text() for source in package_sources):
            directory = Path(output) / 'design-system-ios'
            if not (directory / 'libLodyDesignSystem.a').is_file():
                directory.mkdir(exist_ok=True)
                design = root / 'packages/LodyAppearance/Sources/LodyDesignSystem'
                resources = directory / 'LodyAppearance_LodyDesignSystem.bundle'
                resources.mkdir(exist_ok=True)
                subprocess.run(['xcrun', 'actool', str(design / 'Resources/LodyIcons.xcassets'),
                    '--compile', str(resources), '--platform', 'iphonesimulator',
                    '--minimum-deployment-target', '16.4', '--target-device', 'iphone',
                    '--target-device', 'ipad'], check=True, timeout=120)
                # SwiftPM normally generates this accessor; these checks compile directly.
                accessor = directory / 'resource_bundle_accessor.swift'
                accessor.write_text('import Foundation\nextension Bundle { static let module = Bundle(path: '
                                    + '"' + str(resources) + '")! }\n')
                subprocess.run(['xcrun', 'swiftc', '-swift-version', '6', '-sdk', sdk,
                    '-target', f'{arch}-apple-ios16.4-simulator', '-emit-module', '-emit-library', '-static',
                    '-module-name', 'LodyDesignSystem', '-emit-module-path', str(directory / 'LodyDesignSystem.swiftmodule'),
                    *map(str, sorted(design.glob('*.swift'))), str(accessor),
                    '-o', str(directory / 'libLodyDesignSystem.a')], check=True, timeout=240)
            command += ['-I', str(directory), '-L', str(directory), '-lLodyDesignSystem']
        if any('import LodyCore' in source.read_text() for source in package_sources):
            directory = Path(output) / ('lody-core-ios' if simulator else 'lody-core-host')
            if not simulator and args.host_core_products:
                directory = args.host_core_products
            if not (directory / 'libLodyCore.a').is_file():
                directory.mkdir(exist_ok=True)
                sources = sorted((root / 'packages/lody-core/Sources/LodyCore').rglob('*.swift'))
                compile_core = ['xcrun', 'swiftc', '-swift-version', '6']
                if simulator:
                    compile_core += ['-sdk', sdk, '-target', f'{arch}-apple-ios16.4-simulator']
                subprocess.run(compile_core + ['-emit-module', '-emit-library', '-static', '-module-name', 'LodyCore',
                    '-emit-module-path', str(directory / 'LodyCore.swiftmodule'), *map(str, sources),
                    '-o', str(directory / 'libLodyCore.a')], check=True, timeout=300)
            command += ['-I', str(directory), '-L', str(directory), '-lLodyCore']
        if name == 'html-preview':
            # This focused check compiles the production document policy without
            # pulling the credential-bearing cloud runtime into the preview.
            runtime = Path(output) / 'preview-runtime'
            runtime.mkdir()
            subprocess.run(['xcrun', 'swiftc', '-swift-version', '6', '-sdk', sdk,
                '-target', f'{arch}-apple-ios16.4-simulator', '-emit-module', '-emit-library', '-static',
                '-module-name', 'LodyRuntime', '-emit-module-path', str(runtime / 'LodyRuntime.swiftmodule'),
                str(root / 'packages/lody-core/Sources/LodyRuntime/RuntimeDocument.swift'),
                '-o', str(runtime / 'libLodyRuntime.a')], check=True, timeout=240)
            command += ['-I', str(runtime), '-L', str(runtime), '-lLodyRuntime']
        if any('import ChatKit' in source.read_text() for source in package_sources):
            modules = chat_modules(simulator)
            command += ['-I', str(modules), '-L', str(modules), '-lChatKitCore']
            if simulator:
                command += ['-lChatKit']
        if any('import Lexical' in source.read_text() for source in package_sources):
            modules = lexical_package()
            command += ['-I', str(modules), '-L', str(modules)] + [f'-l{module}' for module, _ in lexical_modules]
        if any('import Kingfisher' in source.read_text() for source in package_sources):
            kf_dir = kingfisher_package()
            command += ['-I', str(kf_dir), '-L', str(kf_dir), '-lKingfisher']
        command += [str(kit / 'Sources/LodyKit' / file) for file in files]
        command += [str(main), '-o', binary]
        # Xcode 27 CI compiles the larger chat/composer graphs much slower than a local Mac.
        subprocess.run(command, check=True, timeout=480)
        # A cold CI Simulator draws its first text far slower than a warm local one.
        if name == 'simulator-transport':
            subprocess.run(['codesign', '--force', '--sign', '-', binary], check=True)
            with subprocess.Popen(['node', str(checks_root / 'simulator-transport/server.mjs')], stdout=subprocess.PIPE, text=True) as server:
                try:
                    endpoint = server.stdout.readline().strip()
                    if not endpoint.startswith('http://127.0.0.1:'):
                        raise RuntimeError('Simulator transport fixture server did not start')
                    run_simulator_test(args.udid, binary, timeout=90,
                                       env={**os.environ, 'SIMCTL_CHILD_LODY_SIMULATOR_TEST_URL': endpoint,
                                            'SIMCTL_CHILD_OS_ACTIVITY_DT_MODE': 'enable'})
                finally:
                    server.terminate()
        elif name == 'auth':
            subprocess.run([binary], check=True, timeout=60)
            # Exercise the real build-owned Bundle configuration, not a policy stub.
            import plistlib
            import shutil
            contents = Path(output) / 'LocalReset.app/Contents'
            (contents / 'MacOS').mkdir(parents=True)
            executable = contents / 'MacOS/auth'
            shutil.copy2(binary, executable)
            (contents / 'Info.plist').write_bytes(plistlib.dumps({
                'CFBundleExecutable': 'auth', 'CFBundleIdentifier': 'ai.lody.verify.local-reset',
                'LodyBackends': {'CONVEX_SITE_URL': 'https://local.example.test'},
            }))
            subprocess.run([str(executable)], check=True, timeout=60)
        elif name == 'strings':
            resources = Path(output) / 'Localization.bundle'
            resources.mkdir()
            subprocess.run(['xcrun', 'xcstringstool', 'compile', str(kit / 'Sources/LodyKit/Resources/Localizable.xcstrings'),
                            '--output-directory', str(resources)], check=True)
            # Foundation formats plurals using the process locale.
            subprocess.run([binary, str(resources), '-AppleLanguages', '(en)', '-AppleLocale', 'en_US'],
                           check=True, timeout=60)
        elif name == 'attachments':
            with subprocess.Popen([sys.executable, str(checks_root / 'attachments/progress-server.py')], stdout=subprocess.PIPE, text=True) as server:
                try:
                    endpoint = server.stdout.readline().strip()
                    run_simulator_test(args.udid, binary, '--ui-verify', env={**os.environ, 'SIMCTL_CHILD_LODY_UPLOAD_TEST_URL': endpoint})
                finally:
                    server.terminate()
        elif simulator:
            run_simulator_test(args.udid, binary)
        else:
            subprocess.run([binary], check=True, timeout=300)

    for name, files in checks.items():
        if name in LODY_KIT_SUITES and name != kit_cases[0]:
            continue
        attempt('LodyKit suites' if name in LODY_KIT_SUITES else name, lambda: run_check(name, files))
if failures:
    print(f'{len(failures)} native check{"s" if len(failures) > 1 else ""} failed: {", ".join(failures)}', flush=True)
    raise SystemExit(1)
