#if os(macOS) || os(iOS)
import Foundation
import SwiftUI
#if os(iOS)
import UIKit
typealias PlatformArtworkImage = UIImage
#else
import AppKit
typealias PlatformArtworkImage = NSImage
#endif

private final class ArtworkNoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private struct DecodedArtwork: @unchecked Sendable {
    let image: PlatformArtworkImage
    let cost: Int
}

@MainActor
final class ArtworkCache {
    static let shared = ArtworkCache()

    private let cache: NSCache<NSURL, PlatformArtworkImage> = {
        let c = NSCache<NSURL, PlatformArtworkImage>()
        c.countLimit = 64
        c.totalCostLimit = 32 * 1_024 * 1_024
        return c
    }()

    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 10
        return URLSession(configuration: config, delegate: ArtworkNoRedirectDelegate(), delegateQueue: nil)
    }()

    private var inFlight: [URL: Task<DecodedArtwork?, Never>] = [:]

    func cachedImage(for url: URL) -> Image? {
        guard let platform = cache.object(forKey: url as NSURL) else { return nil }
        return swiftUIImage(from: platform)
    }

    func image(for url: URL) async -> Image? {
        if let hit = cachedImage(for: url) {
            return hit
        }
        let task: Task<DecodedArtwork?, Never>
        if let existing = inFlight[url] {
            task = existing
        } else {
            let session = self.session
            let created = Task<DecodedArtwork?, Never> {
                await Self.fetchAndDecode(url: url, session: session)
            }
            inFlight[url] = created
            task = created
        }
        let decoded = await task.value
        inFlight[url] = nil
        guard let decoded else { return nil }
        cache.setObject(decoded.image, forKey: url as NSURL, cost: decoded.cost)
        return swiftUIImage(from: decoded.image)
    }

    nonisolated private static func fetchAndDecode(url: URL, session: URLSession) async -> DecodedArtwork? {
        do {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
            request.httpMethod = "GET"
            let (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  data.count <= 2 * 1_024 * 1_024 else {
                return nil
            }
            return await Task.detached(priority: .utility) {
                guard let image = PlatformArtworkImage(data: data) else { return nil }
                #if os(iOS)
                let scale = image.scale
                let cost = Int(image.size.width * scale * image.size.height * scale * 4)
                #else
                let cost = Int(image.size.width * image.size.height * 4)
                #endif
                return DecodedArtwork(image: image, cost: cost)
            }.value
        } catch {
            return nil
        }
    }

    private func swiftUIImage(from platform: PlatformArtworkImage) -> Image {
        #if os(iOS)
        Image(uiImage: platform)
        #else
        Image(nsImage: platform)
        #endif
    }
}

@MainActor
struct CachedArtworkImage<Placeholder: View>: View {
    let url: URL?
    @ViewBuilder let placeholder: () -> Placeholder
    @State private var loaded: Image?
    @State private var loadedURL: URL?

    var body: some View {
        let display: Image? = url.flatMap { current in
            if loadedURL == current, let loaded { return loaded }
            return ArtworkCache.shared.cachedImage(for: current)
        }
        Group {
            if let display {
                display.resizable().scaledToFill()
            } else {
                placeholder()
            }
        }
        .task(id: url) {
            guard let url else {
                loaded = nil; loadedURL = nil
                return
            }
            if let cached = ArtworkCache.shared.cachedImage(for: url) {
                loaded = cached; loadedURL = url
                return
            }
            let image = await ArtworkCache.shared.image(for: url)
            guard !Task.isCancelled else { return }
            loaded = image
            loadedURL = url
        }
    }
}
#endif
