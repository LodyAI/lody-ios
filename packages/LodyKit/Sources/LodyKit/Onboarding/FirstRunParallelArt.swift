import LodyDesignSystem
import SwiftUI

struct FirstRunParallelArt: View {
  let clock: FirstRunTimeline
  // A task can finish before the one above it. The first already finished on the phone.
  private static let fleet = [
    ("codex", nil, "office", 0.1), ("claude", "export", "office", -0.92), ("cursor", "search", "home", 0.76),
    ("gemini", "translate", "server", 0.2), ("opencode", "docs", "server", 0.5), ("github-copilot-cli", "upgrade", "office", -0.72),
    ("kimi", "notes", "home", 0.78), ("grok", "flags", "server", -0.3),
  ].map { agent, task, machine, finish in
    let name = LodyAgentIcon.displayName(cliType: nil, agentType: agent)
    let asset = LodyAgentIcon.asset(cliType: nil, agentType: agent)
    let host = FirstRunCarousel.text("firstRun.parallel.machine.\(machine)")
    let title = task.map { FirstRunCarousel.text("firstRun.parallel.sample.\($0)") } ?? FirstRunConnectArt.task
    return (asset: asset, task: title, detail: "\(name) · \(host)", finish: finish)
  }

  var body: some View {
    ZStack {
      ForEach(Self.fleet.indices, id: \.self) { index in
        // Wrap beyond the stage so no two rows cross as the loop restarts.
        let count = Double(Self.fleet.count)
        let place = (Double(index) + count + 3.5 - clock.time / 2).truncatingRemainder(dividingBy: count) - 4
        if abs(place) < 2.25 {
          let fade = min(1, (2.25 - abs(place)) / 1.5)
          row(index, place: place)
            .offset(y: 76 * place)
            .opacity(fade * fade * (3 - 2 * fade))
        }
      }
    }
  }

  private func row(_ index: Int, place: Double) -> some View {
    let item = Self.fleet[index]
    let done = min(1, max(0, (item.finish - place) * 9))
    return HStack(spacing: LodySpacing.lg) {
      if let asset = item.asset {
        Image(decorative: asset).renderingMode(.template).resizable().scaledToFit()
          .frame(width: 34, height: 34)
      }
      VStack(alignment: .leading, spacing: LodySpacing.xxs) {
        Text(item.task).lodyTextStyle(.headline)
        Text(item.detail).lodyTextStyle(.bodySmall).foregroundStyle(LodyColor.textSecondary)
      }
      .lineLimit(1).minimumScaleFactor(0.75)
      Spacer(minLength: 0)
      ZStack {
        LodyIcon.stateRunning.image.resizable().foregroundStyle(LodyColor.stateRunning)
          .rotationEffect(.degrees(300 * clock.time + 40 * Double(index))).opacity(1 - done)
        LodyIcon.stateDone.image.resizable().foregroundStyle(LodyColor.stateDone)
          .scaleEffect(0.7 + 0.3 * done).opacity(done)
      }
      .frame(width: 23, height: 23)
    }
    .frame(width: 282)
  }
}
