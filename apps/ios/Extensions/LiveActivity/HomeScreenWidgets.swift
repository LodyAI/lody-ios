import SwiftUI
import WidgetKit

struct LodyHomeScreenWidget: Widget {
    var body: some WidgetConfiguration {
        HomeWidgetKind.conversations.configuration(
            name: widgetText("homeWidget.name"), description: widgetText("homeWidget.description"))
    }
}

struct LodyTokenUsageWidget: Widget {
    var body: some WidgetConfiguration {
        HomeWidgetKind.tokens.configuration(
            name: widgetText("tokenWidget.name"), description: widgetText("tokenWidget.description"))
    }
}

struct LodyProviderQuotaWidget: Widget {
    var body: some WidgetConfiguration {
        HomeWidgetKind.limits.configuration(
            name: widgetText("quotaWidget.name"), description: widgetText("quotaWidget.description"))
    }
}

private extension HomeWidgetKind {
    func configuration(name: String, description: String) -> some WidgetConfiguration {
        StaticConfiguration(kind: rawValue, provider: HomeWidgetTimeline(kind: self)) { entry in
            HomeWidgetView(entry: entry)
        }
        .configurationDisplayName(name)
        .description(description)
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

func widgetText(_ key: String, locale: String? = nil) -> String {
    var bundle = Bundle.main
    if let locale, bundle.localizations.contains(locale),
       let url = bundle.url(forResource: locale, withExtension: "lproj"), let selected = Bundle(url: url) {
        bundle = selected
    }
    return bundle.localizedString(forKey: key, value: nil, table: nil)
}

struct HomeWidgetEntry: TimelineEntry {
    let kind: HomeWidgetKind
    let date: Date
    let locale: String
    let workspaceName: String?
    let content: HomeWidgetSnapshot.Content?
    let stale: Bool

    init(kind: HomeWidgetKind, date: Date, snapshot: HomeWidgetSnapshot?) {
        self.kind = kind
        self.date = date
        locale = snapshot?.locale ?? Bundle.main.preferredLocalizations.first ?? "en"
        let fresh = snapshot?.isFresh(at: date) == true
        stale = snapshot != nil && !fresh
        workspaceName = fresh ? snapshot?.workspaceName : nil
        content = snapshot?.visibleContent(at: date)
    }
}

private struct HomeWidgetTimeline: TimelineProvider {
    let kind: HomeWidgetKind

    func placeholder(in context: Context) -> HomeWidgetEntry { .preview(kind) }

    func getSnapshot(in context: Context, completion: @escaping (HomeWidgetEntry) -> Void) {
        if context.isPreview { completion(.preview(kind)); return }
        let now = Date()
        completion(HomeWidgetEntry(kind: kind, date: now, snapshot: HomeWidgetStore()?.load(kind, now: now)))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<HomeWidgetEntry>) -> Void) {
        let now = Date()
        let snapshot = HomeWidgetStore()?.load(kind, now: now)
        let dates = snapshot?.timelineDates(from: now) ?? [now]
        let entries = dates.map { HomeWidgetEntry(kind: kind, date: $0, snapshot: snapshot) }
        completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(30 * 60))))
    }
}

extension HomeWidgetEntry {
    /// The gallery never reads an account's data.
    static func preview(_ kind: HomeWidgetKind, now: Date = Date()) -> Self {
        let content: HomeWidgetSnapshot.Content
        switch kind {
        case .conversations:
            let samples: [(WidgetConversation.Status, String, String, Double)] = [
                (.waiting, "Claude", widgetText("homeWidget.sample.waiting"), 120),
                (.running, "Codex", widgetText("homeWidget.sample.running"), 60),
                (.unread, "Kimi", widgetText("homeWidget.sample.unread"), 300),
            ]
            content = .conversations(samples.map { status, name, title, age in
                WidgetConversation(title: title, status: status, agentLogoKind: name.lowercased(),
                                   agentLogoText: String(name.prefix(2)), agentName: name,
                                   updatedAt: (now.timeIntervalSince1970 - age) * 1000,
                                   liveUntil: status == .running ? now.addingTimeInterval(90) : nil)
            })
        case .tokens:
            let end = floor(now.timeIntervalSince1970 * 1000)
            let start = floor(end / 86_400_000) * 86_400_000
            let weights: [Double] = [1, 2, 4, 3, 1, 0, 1, 0, 2, 4, 5, 9, 6, 4, 8, 11, 6, 4, 8, 7, 3, 5, 8, 9]
            let hour = Int((end - start) / WidgetTokenUsage.hour)
            let sum = weights.prefix(hour + 1).reduce(0, +)
            let buckets = weights.enumerated().map { index, weight in
                WidgetTokenUsage.Bucket(startMs: start + Double(index) * WidgetTokenUsage.hour,
                                        tokens: index <= hour ? (2_517_300 * weight / sum).rounded() : 0)
            }
            content = .tokens(WidgetTokenUsage(
                startMs: start, endMs: end, total: 2_517_300,
                models: [.init(name: "gpt-6-sol", tokens: 1_700_000), .init(name: "claude-opus", tokens: 817_300)],
                breakdown: nil, buckets: buckets
            ))
        case .limits:
            let samples: [(String, Double?, Double)] = [("Codex", 76, 54), ("Claude", 38, 69), ("Kimi", nil, 81)]
            content = .limits(samples.map { name, short, week in
                var windows: [WidgetProvider.Window] = []
                if let short {
                    windows.append(.init(label: "5h", duration: 18_000, remainingPercent: short,
                                         resetsAt: now.timeIntervalSince1970 + 5_400))
                }
                windows.append(.init(label: "7d", duration: 604_800, remainingPercent: week,
                                     resetsAt: now.timeIntervalSince1970 + 172_800))
                return WidgetProvider(name: name, machineName: "MacBook Pro", sourceIndex: 0, logoKind: name.lowercased(),
                                      logoText: String(name.prefix(2)), online: true, windows: windows, additionalWindows: 0)
            })
        }
        let snapshot = HomeWidgetSnapshot(owner: .init(userId: "preview", workspaceId: "preview"),
                                          workspaceName: "Studio", locale: Bundle.main.preferredLocalizations.first ?? "en",
                                          updatedAt: now, content: content)
        return Self(kind: kind, date: now, snapshot: snapshot)
    }
}

struct HomeWidgetView: View {
    let entry: HomeWidgetEntry
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) var renderingMode
    @Environment(\.colorScheme) var colorScheme

    var small: Bool { family == .systemSmall }
    var fullColor: Bool { renderingMode == .fullColor }
    var teal: Color { colorScheme == .dark ? LodyWidgetAppearance.brandTeal : Color(uiColor: .systemTeal) }
    var blue: Color { colorScheme == .dark ? LodyWidgetAppearance.running : LodyWidgetAppearance.brandBlue }
    var attention: Color { colorScheme == .dark ? LodyWidgetAppearance.waiting : Color(uiColor: .systemOrange) }
    var locale: Locale { Locale(identifier: entry.locale) }
    func text(_ key: String) -> String { widgetText(key, locale: entry.locale) }

    @ViewBuilder var body: some View {
        if #available(iOSApplicationExtension 17.0, *) {
            card.containerBackground(for: .widget) { background }
        } else {
            card.padding(16).background(background)
        }
    }

    @ViewBuilder private var background: some View {
        if fullColor {
            let base = colorScheme == .dark ? Color(red: 17 / 255, green: 17 / 255, blue: 19 / 255) : .white
            base.overlay {
                LinearGradient(colors: [teal.opacity(0.13), .clear, blue.opacity(0.12)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: entry.kind == .limits ? 4 : 7) {
            header
            switch entry.content {
            case .conversations(let items) where !items.isEmpty:
                conversations(items)
            case .tokens(let usage):
                tokenUsage(usage)
            case .limits(let providers) where !providers.isEmpty:
                limits(providers)
            default:
                empty
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, entry.kind == .limits && !small ? 6 : 0)
        .privacySensitive(entry.content != nil)
    }

    private var header: some View {
        HStack(spacing: 6) {
            if case .limits(let providers) = entry.content, !providers.isEmpty, !small {
                LodyLogoMark(size: 15).accessibilityHidden(true)
                Text(text("quotaWidget.name")).font(.caption.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 4)
                Text(text("quotaWidget.remaining")).font(.caption2).foregroundStyle(.secondary)
            } else {
                LodyLogoMark(size: 19).accessibilityHidden(true)
                Text("Lody").font(.system(.subheadline, design: .rounded, weight: .bold)).fixedSize()
                Spacer(minLength: 4)
                if let name = entry.workspaceName {
                    Text(name).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
        }
    }

    private var empty: some View {
        let labels: (String, String)
        switch entry.kind {
        case .conversations:
            if entry.stale { labels = ("homeWidget.stale.title", "homeWidget.stale.body") }
            else if entry.content != nil { labels = ("homeWidget.quiet.title", "homeWidget.quiet.body") }
            else { labels = ("homeWidget.empty.title", "homeWidget.empty.body") }
        case .tokens:
            labels = entry.stale ? ("tokenWidget.stale.title", "tokenWidget.stale.body")
                                 : ("tokenWidget.empty.title", "tokenWidget.empty.body")
        case .limits:
            labels = (entry.stale ? "quotaWidget.stale" : "quotaWidget.empty", "quotaWidget.hint")
        }
        return VStack(alignment: .leading, spacing: 4) {
            Spacer(minLength: 0)
            Text(text(labels.0)).font(.subheadline.weight(.semibold)).lineLimit(2).minimumScaleFactor(0.8)
            Text(text(labels.1)).font(.caption2).foregroundStyle(.secondary).lineLimit(3).minimumScaleFactor(0.8)
            Spacer(minLength: 0)
            if case .conversations = entry.content {
                footer(text("homeWidget.open"))
            }
        }
    }

    func footer(_ caption: String) -> some View {
        HStack(spacing: 3) {
            Text(caption).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
            Spacer(minLength: 0)
            Image(systemName: "arrow.up.right").accessibilityHidden(true)
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(.secondary)
    }
}
