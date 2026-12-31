import LodyDesignSystem
import SwiftUI

struct FirstRunConnectArt: View {
  let clock: FirstRunTimeline
  static let task = FirstRunCarousel.text("firstRun.connect.sample.task")
  private static let log = ["reading", "edited", "tests"].map { FirstRunCarousel.text("firstRun.connect.sample.\($0)") }
  private static let status = ["working", "done"].map { FirstRunCarousel.text("firstRun.connect.sample.\($0)") }
  private static let logStart = 1.82
  private static let stepDuration = 0.68
  private static let replyStart = logStart + Double(log.count) * stepDuration + 0.28
  private static let travelDuration = 0.9

  var body: some View {
    ZStack {
      keyboard
      desktop
        .padding(.leading, 36)
        .frame(width: 214, height: 146)
        .background { FirstRunDeviceCasing(radius: 11, depth: 2.5) }
        .position(x: 184, y: 114)
      phone
        .frame(width: 98, height: 182)
        .background { FirstRunDeviceCasing(radius: 20, depth: 5) }
        .overlay(alignment: .top) {
          Capsule().fill(LodyColor.iconTertiary).frame(width: 22, height: 5).padding(.top, 10)
        }
        .overlay(alignment: .bottom) {
          Capsule().fill(LodyColor.borderStrong).frame(width: 32, height: 2).padding(.bottom, 11)
        }
        .position(x: 69, y: 219)
      signal
    }
    .transformEffect(FirstRunDeviceCasing.projection)
  }

  // Flatten the deck before stroking so the receding edges keep the same line weight.
  private static let deck = CGAffineTransform(a: 1, b: 0, c: 0.375, d: 0.4, tx: 77, ty: 187)
  private static let keys = Path { path in
    for row in 0..<5 {
      var x: CGFloat = 17
      let stagger = CGFloat(row) * 2
      let widths: [CGFloat] = row == 4
        ? [18, 18, 18, 72, 18, 18, 18]
        : [15 + stagger] + Array(repeating: 15, count: 10) + [15 - stagger]
      for width in widths {
        let key = CGRect(x: x + 1, y: 12 + CGFloat(row) * 14, width: width - 2, height: 12)
        path.addRoundedRect(in: key, cornerSize: CGSize(width: 2, height: 2))
        x += width
      }
    }
  }.applying(deck)

  private var keyboard: some View {
    let edge = Path(roundedRect: CGRect(x: 0, y: 0, width: 214, height: 144), cornerRadius: 10).applying(Self.deck)
    let trackpad = Path(roundedRect: CGRect(x: 68, y: 89, width: 78, height: 46), cornerRadius: 4).applying(Self.deck)
    return ZStack {
      Path { rim in
        rim.move(to: CGPoint(x: 77, y: 192))
        rim.addLine(to: CGPoint(x: 127, y: 245))
        rim.addQuadCurve(to: CGPoint(x: 141, y: 249), control: CGPoint(x: 131, y: 249))
        rim.addLine(to: CGPoint(x: 334, y: 249))
        rim.addQuadCurve(to: CGPoint(x: 342, y: 242), control: CGPoint(x: 342, y: 249))
      }.stroke(LodyColor.iconSecondary)
      edge.stroke(LodyColor.iconTertiary)
      Self.keys.stroke(LodyColor.borderDefault.opacity(0.8))
      trackpad.stroke(LodyColor.borderStrong)
    }
  }

  private var desktop: some View {
    let idle = 1 - clock.arrive(1.4, 0.48) + clock.arrive(6.55, 0.45)
    let session = clock.arrive(1.68, 0.2) - clock.arrive(6.39, 0.16)
    return VStack(alignment: .leading, spacing: LodySpacing.xs) {
      HStack(spacing: 8) {
        HStack(spacing: 4) {
          // The bundled Sorbet vector is the same jellyfish as desktop's lody.svg.
          Image(decorative: "lody-agent-sorbet").renderingMode(.template).resizable().scaledToFit()
            .frame(width: 20, height: 22)
          Text(verbatim: "Lody").lodyTextStyle(.headline)
        }
        .fixedSize()
        .scaleEffect(1 + 0.42 * idle)
        .offset(x: 25 * idle, y: 36 * idle)
        Group {
          Rectangle().fill(LodyColor.borderStrong).frame(width: 1, height: 14)
          Text(Self.task).lodyTextStyle(.label).lineLimit(1).minimumScaleFactor(0.7)
        }
        .opacity(session)
      }
      .padding(.bottom, LodySpacing.xs)
      ForEach(Self.log.indices, id: \.self) { index in
        let start = Self.logStart + Double(index) * Self.stepDuration
        let show = clock.arrive(start) * session
        HStack(spacing: 6) {
          let complete = clock.arrive(start + Self.stepDuration, 0.22)
          ZStack {
            LodyIcon.stateRunning.image.resizable().foregroundStyle(LodyColor.stateRunning)
              .rotationEffect(.degrees(clock.time * 300)).opacity(1 - complete)
            LodyIcon.check.image.resizable().foregroundStyle(LodyColor.stateDone).opacity(complete)
          }
          .frame(width: 16, height: 16)
          Text(Self.log[index]).lodyTextStyle(.bodySmall).foregroundStyle(LodyColor.textSecondary)
            .lineLimit(1).minimumScaleFactor(0.75)
        }
        .opacity(show).offset(y: (1 - show) * 7)
      }
    }
    .frame(width: 150, alignment: .leading)
  }

  private var phone: some View {
    let reset = clock.arrive(6.55, 0.45)
    let lift = clock.arrive(0.08, 0.65)
    let send = clock.arrive(0.65, 0.25) - reset
    let done = clock.arrive(Self.replyStart + Self.travelDuration) - reset
    return VStack(spacing: 7) {
      Text(Self.task)
        .lodyTextStyle(.label)
        .multilineTextAlignment(.center)
        .lineLimit(2).minimumScaleFactor(0.8)
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(LodyColor.fillSecondary, in: Capsule())
        .frame(width: 80, height: 48)
        .scaleEffect(0.86 + lift * 0.14)
        .offset(y: (1 - lift) * 12)
        .opacity(lift * (1 - reset))
      ZStack {
        LodyIcon.send.image.resizable().opacity(1 - send).offset(y: -10 * send)
        LodyIcon.stateRunning.image.resizable().rotationEffect(.degrees(clock.time * 300))
          .foregroundStyle(LodyColor.stateRunning).opacity(send - done)
        LodyIcon.stateDone.image.resizable().foregroundStyle(LodyColor.stateDone)
          .scaleEffect(0.8 + 0.2 * done).opacity(done)
      }
      .frame(width: 24, height: 24)
      Text(Self.status[done > 0.5 ? 1 : 0]).lodyTextStyle(.bodySmall).foregroundStyle(LodyColor.textSecondary)
        .lineLimit(1).minimumScaleFactor(0.65).opacity(send)
    }
  }

  private var signal: some View {
    Canvas { context, _ in
      var wire = Path()
      wire.move(to: CGPoint(x: 129, y: 284))
      wire.addLine(to: CGPoint(x: 239, y: 284))
      wire.addQuadCurve(to: CGPoint(x: 251, y: 265), control: CGPoint(x: 269, y: 284))
      wire.addLine(to: CGPoint(x: 245, y: 259))
      context.stroke(wire, with: .color(LodyColor.iconTertiary), style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [3, 4]))
      let back = clock.time >= Self.replyStart
      let travel = clock.progress(back ? Self.replyStart : 0.56, Self.travelDuration)
      guard travel > 0, travel < 1 else { return }
      let t = back ? 1 - travel : travel
      let path = wire.trimmedPath(from: 0, to: t)
      guard let point = path.currentPoint else { return }
      let ink = back ? LodyColor.stateDone : LodyColor.stateRunning
      context.opacity = min(1, travel * 8, (1 - travel) * 8)
      context.stroke(back ? wire.trimmedPath(from: t, to: 1) : path, with: .color(ink), lineWidth: 1)
      context.fill(Path(ellipseIn: CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8)), with: .color(ink))
    }
  }
}
