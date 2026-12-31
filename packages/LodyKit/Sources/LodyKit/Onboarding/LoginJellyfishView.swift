import LodyDesignSystem
import MetalKit
import UIKit

/// The sign-in page's jellyfish, set in characters. It builds itself once, the first time the page is
/// on screen, then swims. Reduce Motion leaves one still frame.
@MainActor
final class LoginJellyfishView: UIView, MTKViewDelegate {
  /// Points per character, before snapping to whole device pixels.
  private static let targetCell: CGFloat = 5

  private let metal: MTKView?
  private let queue: MTLCommandQueue?
  private let frames = LoginJellyfishFrames()
  private var started = false
  /// The entrance, until it has played.
  private var build: LoginJellyfishBuild?
  private var built = false
  private var marks: MTLBuffer?
  private var field: MTLTexture?
  private var elapsed: CFTimeInterval = 0
  private var lastFrame: CFTimeInterval?
  private var pointer = (x: Float(0.5), y: Float(0.5), targetX: Float(0.5), targetY: Float(0.5))
  private var columns = 0
  private var rows = 0
  private var cellPixels = 0
  private var observers: [NSObjectProtocol] = []
  var folded = false {
    didSet {
      guard folded != oldValue else { return }
      // Leaving for the email form skips the rest of the entrance; it never replays.
      if folded, started { finishBuild() }
      updatePlayback()
    }
  }

  override init(frame: CGRect) {
    let renderer = Self.renderer
    if let renderer {
      let view = MTKView(frame: .zero, device: renderer.device)
      view.colorPixelFormat = .bgra8Unorm
      view.framebufferOnly = true
      view.autoResizeDrawable = false
      view.isOpaque = false
      view.preferredFramesPerSecond = 60
      view.isUserInteractionEnabled = false
      metal = view
      queue = renderer.queue
    } else {
      metal = nil
      queue = nil
    }
    super.init(frame: frame)
    isAccessibilityElement = false
    accessibilityElementsHidden = true
    backgroundColor = .clear
    clipsToBounds = true
    if let metal {
      metal.delegate = self
      metal.isPaused = true
      metal.enableSetNeedsDisplay = true
      addSubview(metal)
      addSubview(frames)
    }
    lodyObserveTraitChanges([.userInterfaceStyle]) { (view: LoginJellyfishView, _: UITraitCollection) in view.metal?.setNeedsDisplay() }
    lodyObserveTraitChanges([.displayScale]) { (view: LoginJellyfishView, _: UITraitCollection) in view.setNeedsLayout() }
    let pan = UIPanGestureRecognizer(target: self, action: #selector(track(_:)))
    pan.cancelsTouchesInView = false
    addGestureRecognizer(pan)
    for name in [UIAccessibility.reduceMotionStatusDidChangeNotification, UIApplication.didBecomeActiveNotification,
                 UIApplication.didEnterBackgroundNotification] {
      observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.updatePlayback() }
      })
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
  isolated deinit { observers.forEach(NotificationCenter.default.removeObserver) }

  override func layoutSubviews() {
    super.layoutSubviews()
    // A whole number of device pixels keeps every character the same size and edge-sharp.
    let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : UIScreen.main.scale
    let nextCellPixels = max(2, Int((Self.targetCell * scale).rounded()))
    let cell = CGFloat(nextCellPixels) / scale
    guard let metal, bounds.width >= cell, bounds.height >= cell else { return }
    // Auto Layout applies the folded model height before its presentation layer
    // finishes collapsing. Keep the full drawable while that layer clips it;
    // resizing to one row here would stretch it through the fold.
    let nextColumns = max(1, Int(floor(bounds.width / cell)))
    let nextRows = max(1, Int(floor(bounds.height / cell)))
    metal.frame = CGRect(x: 0, y: 0, width: CGFloat(nextColumns) * cell, height: CGFloat(nextRows) * cell)
    guard nextColumns != columns || nextRows != rows || nextCellPixels != cellPixels else { return }
    columns = nextColumns
    rows = nextRows
    cellPixels = nextCellPixels
    metal.drawableSize = CGSize(width: nextColumns * nextCellPixels, height: nextRows * nextCellPixels)
    frames.frame = metal.frame
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: columns, height: rows, mipmapped: false)
    descriptor.usage = [.renderTarget, .shaderRead]
    descriptor.storageMode = .private
    field = metal.device?.makeTexture(descriptor: descriptor)
    if build != nil { finishBuild() }
    metal.setNeedsDisplay()
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    updatePlayback()
  }

  /// Call once the page has arrived, so the entrance is not spent under a transition.
  func start() {
    started = true
    updatePlayback()
  }

  /// Keep UI verification deterministic and avoid starving software-rendered
  /// CI Simulators with a Metal ray-march loop while AXe queries the tree.
  /// Recordings of the page pass `--ui-verify-login-motion` to keep it moving.
  private static let freezeForVerify = LodyUIVerify.enabled && !LodyUIVerify.has("--ui-verify-login-motion")

  private var staticFrame: Bool {
    UIAccessibility.isReduceMotionEnabled || Self.freezeForVerify
  }

  private var animates: Bool {
    window != nil && !folded && !staticFrame && UIApplication.shared.applicationState != .background
  }

  private func updatePlayback() {
    guard let metal else { return }
    let playing = animates
    lastFrame = nil
    metal.enableSetNeedsDisplay = !playing
    metal.isPaused = !playing
    if !playing { metal.setNeedsDisplay() }
  }

  @objc private func track(_ gesture: UIPanGestureRecognizer) {
    let point = gesture.location(in: self)
    pointer.targetX = Float(point.x / max(bounds.width, 1))
    pointer.targetY = Float(1 - point.y / max(bounds.height, 1))
  }

  nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

  nonisolated func draw(in view: MTKView) {
    MainActor.assumeIsolated { render(view) }
  }

  private func render(_ view: MTKView) {
    if staticFrame { finishBuild() }
    // At launch the first frames would play behind the system's opening animation.
    guard built || (started && UIApplication.shared.applicationState == .active),
          let renderer = Self.renderer, let queue, let field, let buffer = queue.makeCommandBuffer() else { return }
    let now = CACurrentMediaTime()
    if !view.isPaused, let lastFrame { elapsed += now - lastFrame }
    lastFrame = view.isPaused ? nil : now
    pointer.x += (pointer.targetX - pointer.x) * 0.05
    pointer.y += (pointer.targetY - pointer.y) * 0.05
    if !built {
      if elapsed >= LoginJellyfishBuild.duration { finishBuild() }
      else if build == nil { build = LoginJellyfishBuild(columns: columns, rows: rows) }
    }
    // Bursts hold the pose for a few frames at a time.
    let holds = build != nil && LoginJellyfishBuild.force(at: elapsed) > 0
    // A page that never moves rests on a stretched-out pose.
    let clock = staticFrame ? 1.8 : elapsed
    let pose = (holds ? (clock * 14).rounded(.down) / 14 : clock) + 3
    let dark = traitCollection.userInterfaceStyle == .dark
    var uniforms = Uniforms(
      ink: LoginPalette.label.shaderColor(traitCollection), tentacle: (dark ? LodyUIColor.accentDefault : LodyUIColor.accentSolid).shaderColor(traitCollection),
      tip: LodyUIColor.accentDefault.shaderColor(traitCollection), grid: SIMD2(Float(columns), Float(rows)), pointer: SIMD2(pointer.x, pointer.y),
      time: Float(pose), age: Float(elapsed), cell: Float(cellPixels), building: build == nil ? 0 : 1)

    let fieldPass = MTLRenderPassDescriptor()
    fieldPass.colorAttachments[0].texture = field
    fieldPass.colorAttachments[0].loadAction = .dontCare
    fieldPass.colorAttachments[0].storeAction = .store
    draw(renderer.field, into: fieldPass, buffer, &uniforms)

    var output = buffer
    if build?.needsAdvance(at: elapsed) == true {
      // The frames look for the body in this very pose, so read it back before drawing.
      guard advanceBuild(pose: pose, field: field, buffer), let next = queue.makeCommandBuffer() else { return }
      output = next
    }
    guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable else { return output.commit() }
    draw(renderer.glyphs, into: pass, output, &uniforms) { encoder in
      encoder.setFragmentBuffer(marks ?? renderer.noMarks, offset: 0, index: 1)
      encoder.setFragmentTexture(field, index: 0)
      encoder.setFragmentTexture(renderer.atlas, index: 1)
    }
    if view.presentsWithTransaction {
      output.commit()
      output.waitUntilScheduled()
      drawable.present()
    } else {
      output.present(drawable)
      output.commit()
    }
  }

  private func draw(_ pipeline: MTLRenderPipelineState, into pass: MTLRenderPassDescriptor, _ buffer: MTLCommandBuffer,
                    _ uniforms: inout Uniforms, bind: (MTLRenderCommandEncoder) -> Void = { _ in }) {
    guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
    encoder.setRenderPipelineState(pipeline)
    encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
    bind(encoder)
    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    encoder.endEncoding()
  }

  private func advanceBuild(pose: Double, field: MTLTexture, _ buffer: MTLCommandBuffer) -> Bool {
    let stride = MemoryLayout<SIMD4<Float>>.stride, count = columns * rows
    guard var build, let device = metal?.device, let copy = device.makeBuffer(length: count * stride, options: .storageModeShared),
          let blit = buffer.makeBlitCommandEncoder() else { return false }
    blit.copy(from: field, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(), sourceSize: MTLSize(width: columns, height: rows, depth: 1),
              to: copy, destinationOffset: 0, destinationBytesPerRow: columns * stride, destinationBytesPerImage: count * stride)
    blit.endEncoding()
    buffer.commit()
    buffer.waitUntilCompleted()
    build.advance(to: elapsed, pose: pose, field: UnsafeBufferPointer(start: copy.contents().bindMemory(to: SIMD4<Float>.self, capacity: count), count: count))
    self.build = build
    marks = device.makeBuffer(bytes: build.marks, length: count * stride, options: .storageModeShared)
    frames.show(build, cell: CGFloat(cellPixels) / (metal?.contentScaleFactor ?? 1))
    // The frames are a UIKit layer; present with it so both change on the same refresh.
    metal?.presentsWithTransaction = true
    return true
  }

  private func finishBuild() {
    guard !built else { return }
    built = true
    build = nil
    marks = nil
    metal?.presentsWithTransaction = false
    frames.removeFromSuperview()
  }

  /// Keep the fields in the same order as the shader's Uniforms.
  private struct Uniforms {
    var ink, tentacle, tip: SIMD4<Float>
    var grid, pointer: SIMD2<Float>
    var time, age, cell, building: Float
  }

  private struct Renderer: @unchecked Sendable {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let field, glyphs: MTLRenderPipelineState
    let atlas: MTLTexture
    let noMarks: MTLBuffer
  }

  private static let renderer: Renderer? = {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
          let library = try? device.makeLibrary(source: LoginJellyfishShader.source, options: nil) else { return nil }
    func pipeline(_ fragment: String, _ format: MTLPixelFormat) -> MTLRenderPipelineState? {
      let descriptor = MTLRenderPipelineDescriptor()
      descriptor.vertexFunction = library.makeFunction(name: "jellyfishVertex")
      descriptor.fragmentFunction = library.makeFunction(name: fragment)
      descriptor.colorAttachments[0].pixelFormat = format
      return try? device.makeRenderPipelineState(descriptor: descriptor)
    }
    guard let field = pipeline("jellyfishField", .rgba32Float), let glyphs = pipeline("jellyfishGlyphs", .bgra8Unorm),
          let image = atlas().cgImage,
          let atlas = try? MTKTextureLoader(device: device).newTexture(cgImage: image, options: [.SRGB: false]),
          let noMarks = device.makeBuffer(length: MemoryLayout<SIMD4<Float>>.stride) else { return nil }
    return Renderer(device: device, queue: queue, field: field, glyphs: glyphs, atlas: atlas, noMarks: noMarks)
  }()

  /// The characters side by side, white on black, each centred in a square.
  private static func atlas() -> UIImage {
    let side: CGFloat = 48, characters = LoginJellyfishShader.characters
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    return UIGraphicsImageRenderer(size: CGSize(width: side * CGFloat(characters.count), height: side), format: format).image { context in
      UIColor.black.setFill()
      context.fill(CGRect(x: 0, y: 0, width: side * CGFloat(characters.count), height: side))
      for (index, character) in characters.enumerated() {
        let text = NSAttributedString(string: String(character), attributes: [
          .font: UIFont.monospacedSystemFont(ofSize: 46, weight: .semibold), .foregroundColor: UIColor.white,
        ])
        let size = text.size()
        text.draw(at: CGPoint(x: (CGFloat(index) + 0.5) * side - size.width / 2, y: (side - size.height) / 2 - 1))
      }
    }
  }
}
