import LodyDesignSystem
import SwiftUI

struct FirstRunBuildArt: View {
  let clock: FirstRunTimeline
  private static let gridRequest = FirstRunCarousel.text("firstRun.build.sample.grid")
  private static let progressRequest = FirstRunCarousel.text("firstRun.build.sample.progress")
  private static let preview = FirstRunCarousel.text("session.preview.title")
  private static let completed = FirstRunCarousel.text("session.operation.status.succeeded")
  private static let doneCount = 12
  private static let rows = [
    ("native.chat.subagent.pending", 3), ("session.state.live", 2),
    ("native.chat.queue.paused", 1), ("session.state.done", doneCount),
  ].map { (label: FirstRunCarousel.text($0.0), count: $0.1) }
  private static let fraction = Double(doneCount) / Double(rows.reduce(0) { $0 + $1.count })
  private static let send = 1.6
  private static let tap = send + 0.62
  private static let followUp = 3.55

  private var reset: Double { clock.arrive(8.3, 0.18) }

  var body: some View {
    ZStack(alignment: .bottom) {
      FirstRunDeviceCasing(radius: 46, depth: 0)
        .frame(width: 264, height: 420)
        .overlay(alignment: .top) { phone }
        .position(x: 180, y: 222)
        .mask {
          LinearGradient(
            colors: [.black, .clear],
            startPoint: UnitPoint(x: 0.5, y: 0.89), endPoint: .bottom
          )
        }
      prompt.padding(.bottom, 40)
    }
  }

  private var phone: some View {
    let start = Self.followUp + Self.send + 0.08
    let reveal = clock.arrive(start, 0.28) - reset
    let progress = Self.fraction * clock.arrive(start + 0.1, 0.84)
    return VStack(spacing: 0) {
      Capsule().fill(LodyColor.iconTertiary).frame(width: 60, height: 12).padding(.top, 16)
      HStack(spacing: 4) {
        Text(Self.preview).lodyTextStyle(.headline).lineLimit(1).minimumScaleFactor(0.75)
        Spacer(minLength: 0)
        viewPicker
      }
      .frame(height: 44)
      ZStack(alignment: .top) {
        VStack(spacing: 4) {
          HStack {
            Text(Self.completed).lodyTextStyle(.label).foregroundStyle(LodyColor.textSecondary)
            Spacer(minLength: 4)
            Text(progress, format: .percent.precision(.fractionLength(0))).lodyTextStyle(.label).monospacedDigit()
          }
          .lineLimit(1).minimumScaleFactor(0.75)
          ProgressView(value: progress).tint(LodyColor.stateDone)
        }
        .opacity(reveal)
        summary.offset(y: 32 * reveal)
      }
    }
    .frame(width: 208)
  }

  private var viewPicker: some View {
    let show = clock.arrive(Self.send + 0.08, 0.24)
    let press = clock.arrive(Self.tap - 0.14, 0.14) - clock.arrive(Self.tap, 0.22)
    let slide = clock.arrive(Self.tap, 0.28)
    return HStack(spacing: 0) {
      Image(systemName: "list.bullet").frame(width: 32).opacity(1 - 0.55 * slide)
      Image(systemName: "square.grid.2x2").frame(width: 32).opacity(0.45 + 0.55 * slide)
        .scaleEffect(1 - 0.12 * press)
    }
    .lodyTextStyle(.subhead).frame(height: 26)
    .background {
      Capsule().fill(LodyColor.fillSecondary).frame(width: 32).offset(x: 32 * slide - 16)
    }
    .opacity(show - reset)
  }

  private var summary: some View {
    // Pass the left count and right label in separate lanes before stacking each pair.
    let morph = FirstRunTimeline(time: clock.progress(Self.tap + 0.04, 0.54) - clock.progress(8.3, 0.44))
    let spread = morph.arrive(0, 0.58)
    let stack = morph.arrive(0.34, 0.46)
    let settle = morph.arrive(0.56, 0.44)
    return ZStack {
      Divider()
      Divider().offset(y: -32).opacity(1 - spread)
      Divider().offset(y: 32).opacity(1 - spread)
      Divider().frame(width: 112).rotationEffect(.degrees(90)).opacity(settle)
      ForEach(Self.rows.indices, id: \.self) { index in
        let row = Self.rows[index]
        let left = index.isMultiple(of: 2)
        let listY = 16 + 32 * Double(index)
        let gridY = index < 2 ? 19.0 : 83.0
        let labelX = left ? 0 : 106 * spread + 14 * settle
        let listX = row.count < 10 ? 199.0 : 190.0
        let countX = left ? listX - 109 * spread - 90 * settle : listX + (120 - listX) * settle
        Text(row.label).lodyTextStyle(.bodySmall).foregroundStyle(LodyColor.textSecondary)
          .lineLimit(1).minimumScaleFactor(0.65).frame(width: 80, alignment: .leading)
          .position(x: 40 + labelX, y: listY + (gridY - listY) * stack)
        Text(row.count, format: .number).lodyTextStyle(.title).monospacedDigit()
          .scaleEffect(0.64 + 0.36 * settle, anchor: .leading)
          .frame(width: 32, alignment: .leading)
          .position(x: 16 + countX, y: listY + (gridY + 23 - listY) * stack)
      }
    }
    .frame(height: 128)
  }

  private var prompt: some View {
    let second = clock.time >= Self.followUp
    let turn = second ? FirstRunTimeline(time: clock.time - Self.followUp) : clock
    let request = second ? Self.progressRequest : Self.gridRequest
    let typed = turn.progress(0.2, 1.02)
    let clear = second ? reset : clock.arrive(Self.followUp - 0.18, 0.18)
    let press = turn.arrive(Self.send - 0.12, 0.12) - turn.arrive(Self.send, 0.18)
    let done = turn.arrive(Self.send + 0.12, 0.16) - clear
    return HStack(spacing: 4) {
      Text(String(request.prefix(Int(ceil(typed * Double(request.count))))))
        .lodyTextStyle(.body).lineLimit(1).minimumScaleFactor(0.75).opacity(1 - clear)
      Spacer(minLength: 0)
      ZStack {
        LodyIcon.send.image.resizable().frame(width: 20, height: 20)
          .foregroundStyle(LodyColor.textInverse)
          .frame(width: 36, height: 36).background(LodyColor.bgInverse, in: Circle())
          .scaleEffect(1 - 0.16 * press).opacity(1 - done)
        LodyIcon.stateDone.image.resizable().foregroundStyle(LodyColor.stateDone)
          .frame(width: 24, height: 24).scaleEffect(0.8 + 0.2 * done).opacity(done)
      }
    }
    .padding(.leading, 18).padding(.trailing, 7)
    .frame(width: 316, height: 50)
    .background(LodyColor.bgRaised, in: Capsule())
    .overlay(Capsule().strokeBorder(LodyColor.borderDefault))
  }
}
