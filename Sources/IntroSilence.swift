import AVFoundation

/// Detect only a near-silent prefix; never remove internal pauses or rewrite audio.
enum IntroSilence {
    static let scanSeconds = 8.0
    // Most songs start at once, and four seconds are enough to hear it. The limit holds the whole scan at 128 kbps.
    static let firstPart = 65536
    static let prefixLimit = 163840
    static var cacheDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("UTubeMusic-Intro", isDirectory: true)
    }
    private static func temporaryURL(_ ext: String) throws -> URL {
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        return cacheDirectory.appendingPathComponent("intro-" + UUID().uuidString + "." + ext)
    }
    static func cleanup(directory: URL = cacheDirectory) {
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return }
        for file in files {
            let name = file.deletingPathExtension().lastPathComponent
            guard ["m4a", "aac"].contains(file.pathExtension), name.hasPrefix("intro-"),
                  UUID(uuidString: String(name.dropFirst(6))) != nil,
                  let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }
    static func read(_ url: URL) async throws -> Double? {
        let task = Task.detached(priority: .userInitiated) { () throws -> Double? in
            let file = try AVAudioFile(forReading: url)
            let format = file.processingFormat
            guard (1...2).contains(Int(format.channelCount)), format.sampleRate > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else { return nil }
            var detector = IntroSilenceDetector(rate: format.sampleRate)
            while file.framePosition < file.length && detector.frames < Int(format.sampleRate * scanSeconds) {
                try Task.checkCancellation()
                let count = AVAudioFrameCount(min(AVAudioFramePosition(buffer.frameCapacity), file.length - file.framePosition))
                try file.read(into: buffer, frameCount: count)
                guard buffer.frameLength > 0, let samples = buffer.floatChannelData else { break }
                for frame in 0..<Int(buffer.frameLength) {
                    var peak = 0.0
                    for channel in 0..<Int(format.channelCount) { peak = max(peak, abs(Double(samples[channel][frame]))) }
                    if let offset = detector.add(peak) { return offset }
                }
            }
            // No sustained sound found: do not guess where an intro should begin.
            return nil
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
    static func readPrefix(_ data: Data) async -> Double? {
        guard data.count <= prefixLimit else { return nil }
        guard let url = try? temporaryURL("aac") else { return nil }
        defer { try? FileManager.default.removeItem(at: url) }
        guard let packets = AACPrefix.adts(data) else { return nil }
        do { try packets.write(to: url); return try await read(url) } catch { return nil }
    }
    static func validPrefix(_ response: HTTPURLResponse, from start: Int = 0) -> Bool {
        guard response.statusCode == 206, response.url?.scheme == "https",
              response.url?.host?.hasSuffix(".googlevideo.com") == true,
              let range = AudioTransfer.parseRange(response.value(forHTTPHeaderField: "Content-Range") ?? "") else { return false }
        return range.start == start && range.end < prefixLimit
    }
    static func remote(_ url: URL, headers: [String: String]) async -> Double? {
        guard url.scheme == "https", url.host?.hasSuffix(".googlevideo.com") == true else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil; config.urlCache = nil
        config.timeoutIntervalForRequest = 5; config.timeoutIntervalForResource = 6
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        return await scan { start, end in
            var request = URLRequest(url: url)
            for (key,value) in headers where ["user-agent", "referer", "origin", "accept", "accept-language"].contains(key.lowercased()) { request.setValue(value, forHTTPHeaderField: key) }
            request.setValue("bytes=\(start)-\(end - 1)", forHTTPHeaderField: "Range")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let (stream, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, validPrefix(http, from: start) else { return nil }
            var part = Data(); part.reserveCapacity(end - start)
            for try await byte in stream {
                if part.count >= end - start { break }
                if part.count % 4096 == 0 { try Task.checkCancellation() }
                part.append(byte)
            }
            return part
        }
    }
    /// Fetch the first seconds, and the rest of the scan only when they are silent.
    static func scan(_ fetch: (_ start: Int, _ end: Int) async throws -> Data?) async -> Double? {
        var bytes = Data()
        for end in [firstPart, prefixLimit] {
            guard let part = try? await fetch(bytes.count, end), !part.isEmpty, !Task.isCancelled else { return nil }
            bytes.append(part)
            if let offset = await detect(bytes) { return offset }
            if bytes.count < end { return nil } // The whole song was shorter.
        }
        return nil
    }
    private static func detect(_ bytes: Data) async -> Double? {
        guard let temporary = try? temporaryURL("m4a") else { return nil }
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard (try? bytes.write(to: temporary)) != nil else { return nil }
        if let offset = try? await read(temporary) { return offset }
        return await readPrefix(bytes)
    }
}

struct IntroSilenceDetector {
    let rate: Double
    init(rate: Double) { self.rate = rate }
    private(set) var frames = 0
    private var energy = 0.0, samples = 0, activeWindows = 0
    private var firstSoundFrame = 0
    mutating func add(_ peak: Double) -> Double? {
        frames += 1; samples += 1
        if peak.isFinite { energy += peak * peak }
        guard samples >= max(1, Int(rate * 0.01)) else { return nil }
        // -70 dBFS RMS, 30 ms sustained audio; preserve 150 ms before onset.
        if energy / Double(samples) >= pow(10, -70.0 / 10) {
            if activeWindows == 0 { firstSoundFrame = frames - samples }
            activeWindows += 1
        } else { activeWindows = 0 }
        energy = 0; samples = 0
        guard activeWindows >= 3 else { return nil }
        let onset = Double(firstSoundFrame) / rate
        return onset >= 0.5 ? max(0, onset - 0.15) : 0
    }
}
