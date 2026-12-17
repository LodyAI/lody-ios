// Hand-written runtime component. Android counterpart: runtime/android/LodyWorkingGrid.kt.

import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// The web "working" mark (`ui/working-grid.tsx`): a 3×3 grid of rounded tiles rising and
/// sinking in a diagonal wave. Geometry follows the web defaults: tile gap 0.18 and corner
/// radius 0.4 of a tile edge, scale 0.9 → 0.3, opacity 1 → 0.25. Reduce Motion holds it still.
public struct LodyWorkingGrid: View {
    public static let period: Double = 1.6
    fileprivate static let gap: CGFloat = 0.18
    fileprivate static let corner: CGFloat = 0.4
    /// Phase step per tile along the diagonal, in turns.
    fileprivate static let step: Double = 0.12

    private let size: CGFloat
    private let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    public init(size: CGFloat = LodyIconSize.xs, color: Color = LodyColor.accentDefault) {
        self.size = size
        self.color = color
    }

    public var body: some View {
        #if canImport(UIKit)
        LodyWorkingGridRepresentable(
            color: UIColor(color),
            reduceMotion: reduceMotion
        )
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        #else
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion || scenePhase != .active)) { context in
            Canvas { graphics, canvas in
                let time = context.date.timeIntervalSinceReferenceDate / Self.period
                let tile = canvas.width / (3 + 2 * Self.gap)
                for row in 0..<3 {
                    for column in 0..<3 {
                        let height = reduceMotion ? 1 : 0.5 + 0.5 * cos(2 * .pi * (time - Double(row + column) * Self.step))
                        let scale = 0.3 + 0.6 * height
                        let edge = tile * scale
                        let center = CGPoint(
                            x: CGFloat(column) * tile * (1 + Self.gap) + tile / 2,
                            y: CGFloat(row) * tile * (1 + Self.gap) + tile / 2
                        )
                        let rect = CGRect(x: center.x - edge / 2, y: center.y - edge / 2, width: edge, height: edge)
                        var layer = graphics
                        layer.opacity = 0.25 + 0.75 * height
                        layer.fill(Path(roundedRect: rect, cornerRadius: edge * Self.corner, style: .continuous), with: .color(color))
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        #endif
    }
}

#if canImport(UIKit)
private struct LodyWorkingGridRepresentable: UIViewRepresentable {
    let color: UIColor
    let reduceMotion: Bool

    func makeUIView(context: Context) -> LodyWorkingGridView {
        let view = LodyWorkingGridView()
        view.update(color: color, reduceMotion: reduceMotion)
        return view
    }

    func updateUIView(_ uiView: LodyWorkingGridView, context: Context) {
        uiView.update(color: color, reduceMotion: reduceMotion)
    }
}

/// Render-server-driven 3×3 pulse grid backed by CoreAnimation layers so idle working rows
/// incur zero SwiftUI TimelineView ticks and zero app-thread wakeups.
@MainActor
public final class LodyWorkingGridView: UIView {
    private static let animationKey = "lody.workingGrid.pulse"
    private static let sampleCount = 16
    private static let scaleValues: [NSNumber] = (0...sampleCount).map { index in
        let height = 0.5 + 0.5 * cos(2 * .pi * Double(index) / Double(sampleCount))
        return NSNumber(value: 0.3 + 0.6 * height)
    }
    private static let opacityValues: [NSNumber] = (0...sampleCount).map { index in
        let height = 0.5 + 0.5 * cos(2 * .pi * Double(index) / Double(sampleCount))
        return NSNumber(value: 0.25 + 0.75 * height)
    }
    private static let keyTimes: [NSNumber] = (0...sampleCount).map {
        NSNumber(value: Double($0) / Double(sampleCount))
    }

    private var tiles: [CALayer] = []
    private var tileColor: UIColor = UIColor(LodyColor.accentDefault)
    private var envReduceMotion = false
    private var appActive = UIApplication.shared.applicationState == .active
    private var isAnimating = false

    public override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        for _ in 0..<9 {
            let tile = CALayer()
            tile.cornerCurve = .continuous
            layer.addSublayer(tile)
            tiles.append(tile)
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(handleDidBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(handleWillResignActive), name: UIApplication.willResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(handleWillResignActive), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(handleReduceMotionChanged), name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func handleDidBecomeActive() {
        appActive = true
        syncAnimation()
    }

    @objc private func handleWillResignActive() {
        appActive = false
        syncAnimation()
    }

    @objc private func handleReduceMotionChanged() {
        syncAnimation()
    }

    public override var isHidden: Bool {
        didSet {
            guard isHidden != oldValue else { return }
            syncAnimation()
        }
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        applyColor()
        syncAnimation()
    }

    public override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            applyColor()
        }
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let side = min(bounds.width, bounds.height)
        guard side > 0 else { return }
        let tile = side / (3 + 2 * LodyWorkingGrid.gap)
        let originX = (bounds.width - side) / 2
        let originY = (bounds.height - side) / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for row in 0..<3 {
            for column in 0..<3 {
                let tileLayer = tiles[row * 3 + column]
                tileLayer.bounds = CGRect(x: 0, y: 0, width: tile, height: tile)
                tileLayer.position = CGPoint(
                    x: originX + CGFloat(column) * tile * (1 + LodyWorkingGrid.gap) + tile / 2,
                    y: originY + CGFloat(row) * tile * (1 + LodyWorkingGrid.gap) + tile / 2
                )
                tileLayer.cornerRadius = tile * LodyWorkingGrid.corner
            }
        }
        CATransaction.commit()
    }

    public func update(color: UIColor, reduceMotion: Bool = false) {
        let colorChanged = tileColor != color
        let motionChanged = envReduceMotion != reduceMotion
        tileColor = color
        envReduceMotion = reduceMotion
        if colorChanged { applyColor() }
        if motionChanged || !isAnimating { syncAnimation() }
    }

    private func applyColor() {
        let resolved = tileColor.resolvedColor(with: traitCollection).cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for tile in tiles {
            tile.backgroundColor = resolved
        }
        CATransaction.commit()
    }

    private func syncAnimation() {
        let reduced = envReduceMotion || UIAccessibility.isReduceMotionEnabled
        let shouldAnimate = appActive && window != nil && !isHidden && !reduced
        if shouldAnimate {
            guard !isAnimating else { return }
            isAnimating = true
            for row in 0..<3 {
                for column in 0..<3 {
                    let tile = tiles[row * 3 + column]
                    tile.add(Self.makePulseAnimation(diagonalIndex: row + column), forKey: Self.animationKey)
                }
            }
            return
        }
        guard isAnimating || tiles.first?.animation(forKey: Self.animationKey) != nil else {
            applyStaticState()
            return
        }
        isAnimating = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for tile in tiles {
            tile.removeAnimation(forKey: Self.animationKey)
        }
        CATransaction.commit()
        applyStaticState()
    }

    private func applyStaticState() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let staticTransform = CATransform3DMakeScale(0.9, 0.9, 1)
        for tile in tiles {
            tile.transform = staticTransform
            tile.opacity = 1
        }
        CATransaction.commit()
    }

    private static func makePulseAnimation(diagonalIndex: Int) -> CAAnimationGroup {
        let scale = CAKeyframeAnimation(keyPath: "transform.scale")
        scale.values = scaleValues
        scale.keyTimes = keyTimes
        scale.calculationMode = .linear

        let opacity = CAKeyframeAnimation(keyPath: "opacity")
        opacity.values = opacityValues
        opacity.keyTimes = keyTimes
        opacity.calculationMode = .linear

        let group = CAAnimationGroup()
        group.animations = [scale, opacity]
        group.duration = LodyWorkingGrid.period
        group.repeatCount = .infinity
        group.isRemovedOnCompletion = false
        group.beginTime = 0
        group.timeOffset = (1.0 - Double(diagonalIndex) * LodyWorkingGrid.step) * LodyWorkingGrid.period
        group.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 24)
        return group
    }
}
#endif
