import SwiftUI
import WidgetKit

extension HomeWidgetView {
    @ViewBuilder func tokenUsage(_ usage: WidgetTokenUsage) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(text(usage.isUTCDay ? "tokenWidget.range.utcDay" : "tokenWidget.range.window"))
                    .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.8)
                count(usage.total, style: .title)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            if !small {
                Divider().frame(height: 33)
                if let split = usage.breakdown {
                    HStack(alignment: .bottom, spacing: 8) {
                        detail("tokenWidget.input", split.input)
                        detail("tokenWidget.output", split.output)
                        detail("tokenWidget.cache", split.cacheRead)
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(usage.models.enumerated()), id: \.offset) { _, model in
                            HStack(spacing: 5) {
                                Text(model.name).font(.system(size: 10)).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 0)
                                count(model.tokens, style: .caption).layoutPriority(1)
                            }
                        }
                        if usage.models.isEmpty {
                            Text(text("tokenWidget.noModels")).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        trend(usage)
        footer(period(usage))
    }

    private func count(_ tokens: Double, style: Font.TextStyle) -> some View {
        Text(tokens.formatted(.number.locale(locale).notation(.compactName).precision(.fractionLength(0...1))))
            .font(.system(style, design: .rounded, weight: .semibold))
            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
            .accessibilityLabel(tokens.formatted(.number.locale(locale)))
    }

    private func detail(_ key: String, _ tokens: Double) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text(key)).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                .lineLimit(2).minimumScaleFactor(0.8).frame(minHeight: 22, alignment: .bottomLeading)
            count(tokens, style: .footnote)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func trend(_ usage: WidgetTokenUsage) -> some View {
        let peak = usage.buckets.map(\.tokens).max() ?? 0
        let current = usage.buckets.lastIndex { $0.startMs <= usage.endMs }
        return GeometryReader { geometry in
            HStack(alignment: .bottom, spacing: small ? 2 : 3) {
                ForEach(Array(usage.buckets.enumerated()), id: \.offset) { index, bucket in
                    let color = index == current ? teal : blue
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(fullColor ? color : .primary)
                        .opacity(barOpacity(bucket, end: usage.endMs))
                        .frame(maxWidth: .infinity)
                        .frame(height: peak > 0 ? max(2, geometry.size.height * bucket.tokens / peak) : 2)
                        .widgetAccentable(index == current)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text("tokenWidget.trend"))
        .accessibilityValue(usage.buckets.filter { $0.startMs <= usage.endMs }
            .map { $0.tokens.formatted(.number.locale(locale)) }.joined(separator: ", "))
    }

    private func barOpacity(_ bucket: WidgetTokenUsage.Bucket, end: Double) -> Double {
        if bucket.startMs > end { return 0.1 }
        return bucket.tokens > 0 ? 0.9 : 0.25
    }

    private func period(_ usage: WidgetTokenUsage) -> String {
        let format = DateFormatter()
        format.locale = locale
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "MM/dd HH:mm"
        let start = format.string(from: Date(timeIntervalSince1970: usage.startMs / 1000))
        let end = format.string(from: Date(timeIntervalSince1970: usage.endMs / 1000))
        return small && usage.isUTCDay ? "\(end) UTC" : "\(start)–\(end) UTC"
    }
}
