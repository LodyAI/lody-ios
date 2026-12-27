import SwiftUI
import WidgetKit

extension HomeWidgetView {
    @ViewBuilder func limits(_ providers: [WidgetProvider]) -> some View {
        if small, let provider = providers.first {
            HStack(spacing: 4) {
                identity(provider)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(text("quotaWidget.remaining")).font(.system(size: 9)).foregroundStyle(.secondary)
                    .fixedSize()
            }
            HStack(spacing: 10) {
                ForEach(Array(provider.windows.enumerated()), id: \.offset) { index, window in
                    VStack(spacing: 3) {
                        ring(window, index: index)
                        HStack(spacing: 2) {
                            if window.resetsAt != nil && !window.needsRefresh(at: entry.date) {
                                Image(systemName: "arrow.clockwise")
                            }
                            Text(reset(window, compact: true)).monospacedDigit()
                                .lineLimit(1).minimumScaleFactor(0.75)
                        }
                        .font(.system(size: 8.5, weight: .medium)).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(windowDescription(window))
                }
            }
            .frame(maxHeight: .infinity)
            source(provider.machineName, online: provider.online)
        } else {
            let shared = Set(providers.map(\.sourceIndex)).count == 1
            let columns = WidgetProvider.columns(for: providers)
            let warning = attentionWindow(providers)
            VStack(spacing: shared ? 6 : 4) {
                ForEach(Array(providers.enumerated()), id: \.offset) { index, provider in
                    HStack(spacing: 8) {
                        LodyAgentLogo(kind: provider.logoKind, text: provider.logoText)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            identity(provider)
                            if !shared {
                                source(provider.machineName, online: provider.online, inline: true)
                            } else if !provider.online {
                                Text(text("quotaWidget.cached")).font(.system(size: 9)).foregroundStyle(.secondary)
                            }
                            if let warning, warning.index == index {
                                Text("\(warning.window.label) · \(reset(warning.window))")
                                    .font(.system(size: 9, weight: .medium)).monospacedDigit()
                                    .foregroundStyle(fullColor ? attention : .primary)
                                    .lineLimit(1).minimumScaleFactor(0.8)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        HStack(spacing: 10) {
                            ForEach(Array(columns[index].enumerated()), id: \.offset) { slot, window in
                                if let window {
                                    bar(window, index: slot)
                                } else {
                                    Color.clear.frame(height: 24).accessibilityHidden(true)
                                }
                            }
                        }
                        .frame(maxWidth: 164)
                    }
                }
            }
            .frame(maxHeight: .infinity)
            source(shared ? providers.first?.machineName : nil, online: true)
        }
    }

    private func identity(_ provider: WidgetProvider) -> some View {
        HStack(spacing: 4) {
            if small {
                LodyAgentLogo(kind: provider.logoKind, text: provider.logoText)
                    .accessibilityHidden(true)
            }
            Text(provider.name)
                .font(.system(size: small ? 11 : 12, weight: .semibold))
                .lineLimit(1).minimumScaleFactor(0.8).truncationMode(.middle)
            if provider.additionalWindows > 0 {
                Text("+\(provider.additionalWindows)").font(.system(size: 9)).monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func source(_ name: String?, online: Bool, inline: Bool = false) -> some View {
        let label = text(online ? "quotaWidget.snapshot" : "quotaWidget.cached")
        let parts = [name, inline && online ? nil : label].compactMap { $0 }
        return Text(parts.joined(separator: " · "))
            .font(.system(size: 9)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
    }

    private func ring(_ window: WidgetProvider.Window, index: Int) -> some View {
        ZStack {
            Circle().stroke(Color.secondary.opacity(0.25), lineWidth: 5)
            if !window.needsRefresh(at: entry.date), window.remainingPercent > 0 {
                Circle().trim(from: 0, to: window.remainingPercent / 100)
                    .stroke(tint(window, index: index), style: StrokeStyle(lineWidth: 5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .widgetAccentable()
            }
            VStack(spacing: 0) {
                Text(percent(window)).font(.system(.subheadline, design: .rounded, weight: .bold))
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
                Text(window.label).font(.system(size: 9, weight: .medium)).monospacedDigit()
                    .foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
            }
            .padding(.horizontal, 5)
        }
        .aspectRatio(1, contentMode: .fit)
        .padding(3)
        .frame(maxWidth: 66, maxHeight: 66)
    }

    private func bar(_ window: WidgetProvider.Window, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(window.label).font(.system(size: 10, weight: .medium)).monospacedDigit()
                    .foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.75)
                Spacer(minLength: 0)
                Text(percent(window)).font(.system(.footnote, design: .rounded, weight: .semibold))
                    .monospacedDigit().fixedSize()
            }
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.25))
                    if !window.needsRefresh(at: entry.date), window.remainingPercent > 0 {
                        Capsule().fill(tint(window, index: index))
                            .frame(width: geometry.size.width * window.remainingPercent / 100)
                            .widgetAccentable()
                    }
                }
            }
            .frame(height: 4)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(windowDescription(window))
    }

    private func tint(_ window: WidgetProvider.Window, index: Int) -> Color {
        guard fullColor else { return .primary }
        if window.remainingPercent <= 20 { return attention }
        return window.duration == 604_800 || index == 1 ? blue : teal
    }

    private func attentionWindow(_ providers: [WidgetProvider]) -> (index: Int, window: WidgetProvider.Window)? {
        providers.enumerated().flatMap { index, provider in provider.windows.map { (index: index, window: $0) } }
            .filter { $0.window.needsRefresh(at: entry.date) || $0.window.remainingPercent <= 20 }
            .min { left, right in
                let expired = left.window.needsRefresh(at: entry.date)
                if expired != right.window.needsRefresh(at: entry.date) { return expired }
                return left.window.remainingPercent < right.window.remainingPercent
            }
    }

    private func percent(_ window: WidgetProvider.Window) -> String {
        window.needsRefresh(at: entry.date) ? "—" : String(format: "%.0f%%", window.remainingPercent)
    }

    private func reset(_ window: WidgetProvider.Window, compact: Bool = false) -> String {
        if window.needsRefresh(at: entry.date) { return text("quotaWidget.refresh") }
        guard let reset = window.resetsAt else { return text("quotaWidget.unknownReset") }
        let date = Date(timeIntervalSince1970: reset)
        let formatter = DateFormatter()
        formatter.locale = locale
        let today = Calendar.current.isDate(date, inSameDayAs: entry.date)
        formatter.setLocalizedDateFormatFromTemplate(today ? "HHmm" : "MdHHmm")
        let time = formatter.string(from: date)
        return compact ? time : text("quotaWidget.resets") + " " + time
    }

    private func windowDescription(_ window: WidgetProvider.Window) -> String {
        "\(window.label), \(text("quotaWidget.remaining")) \(percent(window)), \(reset(window))"
    }
}
