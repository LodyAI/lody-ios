import Kingfisher
import LodyDesignSystem
import SwiftUI
import UIKit

/// Web sidebar identity: the repository owner's cached avatar, gently muted
/// unless `muted` is false (Home's project group labels keep the original colours).
struct RepositoryIcon: View {
  let repository: String
  var size: CGFloat = LodyIconSize.sm
  var opacity: Double = 0.6
  var muted = true
  @State private var loaded: UIImage?
  @State private var loadedURL: URL?

  private var url: URL? { RepositoryImages.url(repository) }

  var body: some View {
    Group {
      if let url, loadedURL == url, let loaded {
        Image(uiImage: loaded).resizable().scaledToFill()
          .saturation(muted ? 0.55 : 1).opacity(muted ? opacity : 1)
      } else {
        LodyIcon.github.image.resizable().renderingMode(.template)
          .foregroundStyle(LodyColor.iconSecondary)
      }
    }
    .frame(width: size, height: size)
    .clipShape(RoundedRectangle(cornerRadius: size / 5))
    .accessibilityHidden(true)
    .task(id: url) {
      guard let url else { return }
      if let image = LodyListPhoto.image(for: url, shape: .original, ready: { image in
        loadedURL = url
        loaded = image
      }) {
        loadedURL = url
        loaded = image
      }
    }
  }
}

/// UIKit list rows share the same muted treatment without changing user avatars.
@MainActor
enum RepositoryImages {
  private nonisolated static let mutedSize = CGSize(width: 36, height: 36)
  private nonisolated static let mutedProcessor = LodyMutedRepositoryProcessor(
    size: mutedSize,
    rasterScale: 3
  )

  static func url(_ repository: String) -> URL? {
    let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty,
          let owner = String(parts[0]).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
    return URL(string: "https://avatars.githubusercontent.com/\(owner)?size=96")
  }

  static func image(_ repository: String, ready: @escaping (UIImage) -> Void) -> UIImage? {
    guard let url = RepositoryImages.url(repository) else { return nil }
    return image(for: url, ready: ready)
  }

  static func image(for url: URL, ready: @escaping (UIImage) -> Void) -> UIImage? {
    let key = url.cacheKey
    if let cached = LodyImagePipeline.publicCache.retrieveImageInMemoryCache(
      forKey: key,
      options: [.processor(mutedProcessor)]
    ) {
      return cached
    }
    // If an original avatar was already primed in memory (for example in offline fixtures),
    // derive and cache the muted variant synchronously through Kingfisher's memory cache.
    if let primed = LodyListPhoto.cached(url, shape: .original) {
      let muted = LodyMutedRepositoryProcessor.mute(primed, size: mutedSize)
      LodyImagePipeline.publicCache.store(
        muted,
        forKey: key,
        processorIdentifier: mutedProcessor.identifier,
        toDisk: false
      )
      return muted
    }
    if url.isFileURL || url.scheme?.lowercased() == "data" {
      guard let original = LodyListPhoto.image(for: url, shape: .original, ready: { _ in }) else { return nil }
      let muted = LodyMutedRepositoryProcessor.mute(original, size: mutedSize)
      LodyImagePipeline.publicCache.store(
        muted,
        forKey: key,
        processorIdentifier: mutedProcessor.identifier,
        toDisk: false
      )
      return muted
    }
    let options = LodyImagePipeline.publicOptions(
      processor: mutedProcessor,
      cacheOriginalImage: true
    )
    Task { @MainActor in
      guard let value = try? await LodyImagePipeline.retrieveImage(
        with: url,
        manager: LodyImagePipeline.publicManager,
        options: options
      ) else {
        return
      }
      ready(value.image.withRenderingMode(.alwaysOriginal))
    }
    return nil
  }
}
