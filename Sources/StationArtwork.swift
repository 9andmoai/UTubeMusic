import ImageIO
import SwiftUI

/// Makes one square picture out of a station's logo, whatever its shape.
enum LogoTile {
    static let side = 440
    private static let dark = UIColor(red: 0.16, green: 0.17, blue: 0.19, alpha: 1)

    static func read(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        // An icon file holds the same picture in several sizes.
        let widths = (0..<min(CGImageSourceGetCount(source), 16)).map { index -> Int in
            let values = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            return values?[kCGImagePropertyPixelWidth] as? Int ?? 0
        }
        guard let widest = widths.max(), let index = widths.firstIndex(of: widest) else { return nil }
        // Some logos are thousands of pixels wide. Read them no larger than they are shown.
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: side]
        return CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
    }
    static func isSquare(_ image: CGImage) -> Bool {
        Double(max(image.width, image.height)) < Double(max(1, min(image.width, image.height))) * 1.15
    }

    static func draw(_ image: CGImage) -> UIImage {
        let (background, transparent) = surroundings(of: image)
        let full = CGFloat(side), width = CGFloat(image.width), height = CGFloat(image.height)
        let scale: CGFloat
        if transparent { scale = full * 0.86 / max(width, height) }
        else if isSquare(image) { scale = full / min(width, height) }
        else { scale = full / max(width, height) }
        let size = CGSize(width: width * scale, height: height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1; format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: full, height: full), format: format).image { context in
            background.setFill()
            context.fill(CGRect(x: 0, y: 0, width: full, height: full))
            UIImage(cgImage: image).draw(in: CGRect(x: (full - size.width) / 2, y: (full - size.height) / 2, width: size.width, height: size.height))
        }
    }

    /// The color that continues the edge of the logo. A logo without a background gets a light or a dark one, so that it can be read.
    private static func surroundings(of image: CGImage) -> (UIColor, transparent: Bool) {
        let count = 32
        var pixels = [UInt8](repeating: 0, count: count * count * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: count, height: count, bitsPerComponent: 8, bytesPerRow: count * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: count, height: count))
            return true
        }
        guard drawn else { return (.white, false) }
        var edge = [0.0, 0.0, 0.0, 0.0], edgeCount = 0.0, light = 0.0, visible = 0.0
        for y in 0..<count {
            for x in 0..<count {
                let place = (y * count + x) * 4
                let values = (0..<4).map { Double(pixels[place + $0]) / 255 }
                if x == 0 || y == 0 || x == count - 1 || y == count - 1 {
                    for index in 0..<4 { edge[index] += values[index] }
                    edgeCount += 1
                }
                light += 0.299 * values[0] + 0.587 * values[1] + 0.114 * values[2] // Already multiplied by the alpha.
                visible += values[3]
            }
        }
        if edge[3] / edgeCount < 0.6 { return (visible > 0 && light / visible > 0.72 ? dark : .white, true) }
        return (UIColor(red: edge[0] / edgeCount, green: edge[1] / edgeCount, blue: edge[2] / edgeCount, alpha: 1), false)
    }
}

/// Finds a station's real logo. Many are listed without one or with a tiny one, so the station's own page is the second place to look.
actor StationLogos {
    static let shared = StationLogos()
    /// Smaller pictures would be blurred on the shelf.
    private static let clear = 120
    private static let usable = 64

    private let recent: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>(); cache.totalCostLimit = 20 * 1024 * 1024; return cache
    }()
    private var pending: [String: Task<UIImage?, Never>] = [:]
    /// When nothing was found. Looking again each time the row appears would only waste data.
    private var missing: [String: TimeInterval] = [:]
    private static let patience: TimeInterval = 600
    private let load: (URL) async -> Data?
    private let page: (URL) async -> (String, URL)?

    init(load: @escaping (URL) async -> Data? = { await ArtworkCache.shared.data(for: $0) }, page: ((URL) async -> (String, URL)?)? = nil) {
        self.load = load
        if let page { self.page = page; return }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 15
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration)
        self.page = { url in
            guard let (data, response) = try? await session.data(from: url), (response as? HTTPURLResponse)?.statusCode == 200,
                  let address = response.url, address.scheme == "https" else { return nil }
            return (String(decoding: data.prefix(600_000), as: UTF8.self), address)
        }
    }

    func image(for source: FollowSource) async -> UIImage? {
        let key = source.id + " " + (source.thumbnail ?? "")
        if let image = recent.object(forKey: key as NSString) { return image }
        if let task = pending[key] { return await task.value }
        if let time = missing[key], ProcessInfo.processInfo.systemUptime - time < Self.patience { return nil }
        let task = Task { await self.find(source).map(LogoTile.draw) }
        pending[key] = task
        let image = await task.value
        pending[key] = nil
        missing[key] = image == nil ? ProcessInfo.processInfo.systemUptime : nil
        if let image { recent.setObject(image, forKey: key as NSString, cost: LogoTile.side * LogoTile.side * 4) }
        return image
    }

    private func read(_ text: String?) async -> CGImage? {
        // ui-avatars.com only draws the first letters of a name.
        guard let text, let url = URL(string: text), url.scheme == "https", let host = url.host, !host.hasSuffix("ui-avatars.com"),
              let data = await load(url) else { return nil }
        return LogoTile.read(data)
    }
    private func find(_ source: FollowSource) async -> CGImage? {
        let listed = await read(source.thumbnail)
        if let listed, min(listed.width, listed.height) >= Self.clear { return listed }
        var found = [listed].compactMap { $0 }
        if let home = source.homepage.flatMap(Self.secure), let (text, address) = await page(home) {
            for link in Self.pictures(in: text, at: address).prefix(4) {
                guard let image = await read(link.absoluteString) else { continue }
                found.append(image)
                if LogoTile.isSquare(image), min(image.width, image.height) >= Self.clear { break }
            }
        }
        func rank(_ image: CGImage) -> Int {
            let size = min(image.width, image.height)
            return size + (LogoTile.isSquare(image) && size >= Self.clear ? 10_000 : 0)
        }
        return found.filter { min($0.width, $0.height) >= Self.usable }.max { rank($0) < rank($1) }
    }
    private static func secure(_ text: String) -> URL? {
        guard var address = URLComponents(string: text), address.host?.isEmpty == false else { return nil }
        address.scheme = "https"
        return address.url
    }

    /// Icons for a home screen are square and large. The picture for shared links is often a wide photo, so it comes last.
    static func pictures(in text: String, at address: URL) -> [URL] {
        var icons: [(size: Int, url: URL)] = [], shared: [URL] = []
        for tag in text.matches(of: #/<(?:link|meta)\b[^>]*>/#.ignoresCase()) {
            var values: [String: String] = [:]
            for pair in tag.output.matches(of: #/([A-Za-z:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')/#) {
                values[pair.output.1.lowercased()] = String(pair.output.2 ?? pair.output.3 ?? "").replacingOccurrences(of: "&amp;", with: "&")
            }
            let kind = values["rel"]?.lowercased() ?? ""
            if kind.contains("icon"), let link = values["href"], let url = URL(string: link, relativeTo: address)?.absoluteURL {
                let size = values["sizes"].flatMap { Int($0.prefix { $0.isNumber }) } ?? (kind.contains("apple-touch-icon") ? 180 : 0)
                if size >= usable { icons.append((size, url)) }
            } else if values["property"]?.lowercased() == "og:image", let link = values["content"], !link.contains("/nowplaying/"),
                      let url = URL(string: link, relativeTo: address)?.absoluteURL {
                shared.append(url) // A "now playing" picture shows the present song, not the station.
            }
        }
        return icons.sorted { $0.size > $1.size }.map(\.url) + shared
    }
}

struct StationArtwork: View {
    let source: FollowSource
    let size: CGFloat
    @State private var loaded: (id: String, image: UIImage)?
    var body: some View {
        Group {
            if let loaded, loaded.id == source.id {
                Image(uiImage: loaded.image).resizable().scaledToFill()
            } else {
                PlaylistArtwork(name: source.title, size: size)
            }
        }
        .frame(width: size, height: size).clipped().accessibilityHidden(true)
        .task(id: source.id) {
            guard loaded?.id != source.id, let image = await StationLogos.shared.image(for: source), !Task.isCancelled else { return }
            loaded = (source.id, image)
        }
    }
}
