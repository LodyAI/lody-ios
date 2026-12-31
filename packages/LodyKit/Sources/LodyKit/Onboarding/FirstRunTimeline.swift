import LodyDesignSystem
import SwiftUI

/// A single playhead drives the illustration, including the status of both devices.
struct FirstRunTimeline {
  let time: Double

  func progress(_ start: Double, _ duration: Double) -> Double {
    min(1, max(0, (time - start) / duration))
  }

  func arrive(_ start: Double, _ duration: Double = 0.42) -> Double {
    let remaining = 1 - progress(start, duration)
    return 1 - remaining * remaining * remaining
  }
}

struct FirstRunStage<Content: View>: View {
  @ObservedObject var playback: FirstRunPlayback
  let duration: Double
  @ViewBuilder let picture: (FirstRunTimeline) -> Content
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var start: CFTimeInterval?
  @State private var elapsed: CFTimeInterval = 0

  var body: some View {
    GeometryReader { room in
      let scale = min(1, (room.size.width - LodySpacing.xxl) / 360, (room.size.height - LodySpacing.xxl) / 350)
      TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !playback.visible)) { _ in
        let time = elapsed + (start.map { CACurrentMediaTime() - $0 } ?? 0)
        picture(FirstRunTimeline(time: reduceMotion ? duration - 1 : time.truncatingRemainder(dividingBy: duration)))
          .frame(width: 360, height: 350)
          .foregroundStyle(LodyColor.textPrimary)
          .environment(\.layoutDirection, .leftToRight)
          .dynamicTypeSize(.large)
          .scaleEffect(max(0, scale))
          .position(x: room.size.width / 2, y: room.size.height / 2)
      }
    }
    .onAppear { if playback.visible { start = CACurrentMediaTime() } }
    .onChange(of: playback.run) { _ in
      start = nil
      elapsed = 0
    }
    .onChange(of: playback.visible) { play in
      if let start { elapsed += CACurrentMediaTime() - start }
      start = play ? CACurrentMediaTime() : nil
    }
    .accessibilityElement(children: .ignore)
    .accessibilityHidden(true)
  }
}
