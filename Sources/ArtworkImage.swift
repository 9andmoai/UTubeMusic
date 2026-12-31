import SwiftUI

/// Ask the image servers for no more than the screen shows. A full cover is often ten times as large.
enum ArtworkSize {
    static func url(_ url: URL, points: CGFloat, scale: CGFloat) -> URL {
        guard url.scheme == "https", let host = url.host,
              let pixels = [180, 320, 480].first(where: { CGFloat($0) >= points * scale * 0.95 }) else { return url }
        if host == "i.ytimg.com" {
            // Only this small version exists for every video and has no black bars.
            let parts = url.pathComponents
            guard pixels == 180, parts.count == 4, ["vi", "vi_webp"].contains(parts[1]),
                  parts[2].range(of: "^[A-Za-z0-9_-]{11}$", options: .regularExpression) != nil else { return url }
            return URL(string: "https://i.ytimg.com/vi/\(parts[2])/mqdefault.jpg") ?? url
        }
        guard host.hasSuffix(".googleusercontent.com") || host.hasSuffix(".ggpht.com"),
              let match = url.absoluteString.wholeMatch(of: #/(.+)=(?:s(\d+)|w(\d+)-h(\d+))((?:-[A-Za-z0-9]+)*)/#) else { return url }
        let width = match.2 ?? match.3, height = match.2 ?? match.4
        guard let width, width == height, let current = Int(width), current > pixels else { return url }
        // Keep instructions such as cropping. JPEG at quality 80 looks the same at this size.
        let rest = match.5.isEmpty ? "-l80-rj" : String(match.5).replacingOccurrences(of: "-l90", with: "-l80")
        return URL(string: "\(match.1)=w\(pixels)-h\(pixels)\(rest)") ?? url
    }
}

actor ArtworkCache {
    static let shared = ArtworkCache()

    private let session: URLSession
    private let recent = NSCache<NSURL, NSData>()
    private var pending: [URL: Task<Data?, Never>] = [:]

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.default
            let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
                .appendingPathComponent("UTubeMusic-Artwork", isDirectory: true)
            configuration.urlCache = URLCache(memoryCapacity: 4 * 1024 * 1024, diskCapacity: 32 * 1024 * 1024,
                                              directory: directory)
            configuration.requestCachePolicy = .returnCacheDataElseLoad // A changed cover has a new address.
            configuration.httpCookieStorage = nil
            configuration.timeoutIntervalForRequest = 12
            self.session = URLSession(configuration: configuration)
        }
        recent.countLimit = 128
        recent.totalCostLimit = 8 * 1024 * 1024
    }

    /// A large copy that is already here also serves the small places.
    func data(for original: URL, points: CGFloat, scale: CGFloat) async -> Data? {
        let small = ArtworkSize.url(original, points: points, scale: scale)
        if small != original, recent.object(forKey: original as NSURL) == nil {
            if let data = await data(for: small) { return data }
            guard !Task.isCancelled else { return nil }
        }
        return await data(for: original)
    }

    func data(for url: URL) async -> Data? {
        guard url.scheme == "https" else { return nil }
        if let cached = recent.object(forKey: url as NSURL) { return cached as Data }
        if let task = pending[url] { return await task.value }
        let task = Task { [session] () -> Data? in
            guard let (data, response) = try? await session.data(from: url),
                  let response = response as? HTTPURLResponse, response.statusCode == 200,
                  response.url?.scheme == "https", data.count < 8_000_000,
                  UIImage(data: data) != nil else { return nil }
            return data
        }
        pending[url] = task
        let data = await task.value
        pending[url] = nil
        if let data { recent.setObject(data as NSData, forKey: url as NSURL, cost: data.count) }
        return data
    }
}

struct ArtworkImage<Placeholder: View>: View {
    let url: URL
    let size: CGFloat
    @ViewBuilder let placeholder: () -> Placeholder
    @Environment(\.displayScale) private var displayScale
    @State private var loaded: (URL, UIImage)?

    var body: some View {
        Group {
            if let loaded, loaded.0 == url {
                Image(uiImage: loaded.1).resizable().scaledToFill()
            } else { placeholder() }
        }
        .task(id: url) {
            guard loaded?.0 != url else { return }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard let data = await ArtworkCache.shared.data(for: url, points: size, scale: displayScale),
                  !Task.isCancelled, let image = UIImage(data: data) else { return }
            loaded = (url, image)
        }
    }
}
