import Foundation

private final class LodyLiveActivityLocalizationBundleToken {}

func lodyLiveActivityLocalized(_ key: String) -> String {
    NSLocalizedString(
        key,
        tableName: "LiveActivity",
        bundle: Bundle(for: LodyLiveActivityLocalizationBundleToken.self),
        value: key,
        comment: ""
    )
}

func lodyLiveActivityStatusLabel(_ status: LodyConversationActivityStatus) -> String {
    switch status {
    case .permission:
        return lodyLiveActivityLocalized("liveActivity.status.permission")
    case .question:
        return lodyLiveActivityLocalized("liveActivity.status.question")
    case .running:
        return lodyLiveActivityLocalized("liveActivity.status.running")
    case .unread:
        return lodyLiveActivityLocalized("liveActivity.status.unread")
    }
}
