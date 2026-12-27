import SwiftUI
import WidgetKit

extension HomeWidgetView {
    @ViewBuilder func conversations(_ items: [WidgetConversation]) -> some View {
        if small, let item = items.first {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    LodyAgentLogo(kind: item.agentLogoKind, text: item.agentLogoText)
                        .accessibilityHidden(true)
                    Text(item.agentName).font(.caption2.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                }
                Text(title(item)).font(.subheadline.weight(.semibold))
                    .lineLimit(2).minimumScaleFactor(0.9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                progress(item.status)
            }
            .frame(maxHeight: .infinity, alignment: .leading)
            footer(age(item))
        } else {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    if index > 0 { Divider() }
                    HStack(spacing: 8) {
                        LodyAgentLogo(kind: item.agentLogoKind, text: item.agentLogoText)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(title(item)).font(.footnote.weight(.semibold)).lineLimit(1)
                            HStack(spacing: 5) {
                                progress(item.status)
                                Text("·").foregroundStyle(.tertiary)
                                Text(item.agentName).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Text(age(item)).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                    }
                    .font(.system(size: 10, weight: .medium))
                    .accessibilityElement(children: .combine)
                }
            }
            .frame(maxHeight: .infinity)
        }
    }

    private func title(_ item: WidgetConversation) -> String {
        item.title.isEmpty ? text("homeWidget.untitled") : item.title
    }

    private func age(_ item: WidgetConversation) -> String {
        guard item.updatedAt > 0 else { return text("homeWidget.recent") }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = locale
        formatter.unitsStyle = .abbreviated
        let updated = Date(timeIntervalSince1970: min(item.updatedAt / 1000, entry.date.timeIntervalSince1970))
        return formatter.localizedString(for: updated, relativeTo: entry.date)
    }

    private func progress(_ status: WidgetConversation.Status) -> some View {
        let color: Color
        let label: String
        switch status {
        case .waiting:
            color = attention
            label = text("homeWidget.status.waiting")
        case .running:
            color = blue
            label = text("homeWidget.status.running")
        case .unread:
            color = colorScheme == .dark ? LodyWidgetAppearance.unread : Color(uiColor: .systemGreen)
            label = text("homeWidget.status.unread")
        }
        return HStack(spacing: 4) {
            Circle().fill(fullColor ? color : .primary).frame(width: 5, height: 5).accessibilityHidden(true)
            Text(label).lineLimit(1)
        }
        .font(.system(size: small ? 11 : 10, weight: .medium))
        .foregroundStyle(fullColor && colorScheme == .dark ? color : .primary)
        .widgetAccentable()
    }
}
