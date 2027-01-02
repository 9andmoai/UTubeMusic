import Foundation
import AVFoundation
import UIKit
import Combine

struct EngineSong: Decodable {
    let id: String
    let title: String
    let artist: String
    let duration: Double
    let thumbnail: String?
    let live: Bool?
    let show: FollowSource?
    var song: Song {
        var song = Song(id: id, title: title, artist: artist, duration: duration, thumbnail: thumbnail)
        song.live = live
        song.show = show
        return song
    }
}
struct EngineResponse: Decodable {
    let ok: Bool
    let error: String?
    let songs: [EngineSong]?
    let song: EngineSong?
    let url: String?
    let headers: [String: String]?
    let bytes: Int64?
    let has_more: Bool?
    let next_offset: Int?
    let sections: [CatalogSection]?
    let items: [CatalogItem]?
    let collection: CatalogItem?
    let unavailable: Int?
    let suggestions: [String]?
    let preview_start: Double?
    let preview_end: Double?
    let preview_kind: String?
    let loudness_db: Double?
    let audio_duration: Double?
    let audio_source_id: String?
    let lyrics: TrackLyrics?
    let follows: [FollowSource]?
    let follow: FollowSource?
    let publisher: FollowSource?
    let cover: String?
    let live: Bool?
    let pieces: [SoundPieces]?
}

final class PythonService {
    static let shared = PythonService(folder: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
    private final class CachedResponse {
        let response: EngineResponse
        let expires: TimeInterval
        init(_ response: EngineResponse, expires: TimeInterval) {
            self.response = response
            self.expires = expires
        }
    }

    private let worker = EngineLane(label: "local.utubemusic.python")
    // Starting a song must not wait behind Home, search or lyrics.
    private let streamWorker = EngineLane(label: "local.utubemusic.python.stream")
    private let cache = NSCache<NSData, CachedResponse>()
    private let call: (String) throws -> String
    private let now: () -> TimeInterval
    private let patience: (String) -> EngineLane.Patience
    private let homeFile: URL?
    static let homeLifetime: TimeInterval = 6 * 3600

    static func patience(_ op: String) -> EngineLane.Patience {
        switch op {
        case "resolve", "preview": return .init(turn: 25, attempts: 2) // The listener is waiting for sound.
        case "selftest": return .init(turn: 120)
        default: return .init(turn: 30, grace: 60) // A long list may take longer, but search goes on meanwhile.
        }
    }

    init(call: @escaping (String) throws -> String = { text in
        guard let path = Bundle.main.resourcePath else { throw AppFailure("音声取得エンジンを読み込めません。") }
        return try MusicPythonBridge.call(text, resourcePath: path)
    }, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         patience: @escaping (String) -> EngineLane.Patience = { PythonService.patience($0) }, folder: URL? = nil) {
        homeFile = folder?.appendingPathComponent("home.json")
        self.call = call
        self.now = now
        self.patience = patience
        cache.countLimit = 128
        cache.totalCostLimit = 8 * 1024 * 1024
    }

    /// Opening the app again within a few hours shows the same Home without asking for it again.
    private func savedHome() -> String? {
        guard let homeFile, let date = try? FileManager.default.attributesOfItem(atPath: homeFile.path)[.modificationDate] as? Date,
              (0..<Self.homeLifetime).contains(Date().timeIntervalSince(date)) else { return nil }
        return try? String(contentsOf: homeFile, encoding: .utf8)
    }

    /// Add "refresh": "1" to replace a cached answer with a new one.
    func request(_ values: [String: String]) async throws -> EngineResponse {
        var values = values
        let refresh = values.removeValue(forKey: "refresh") != nil, op = values["op"] ?? ""
        let data = try JSONSerialization.data(withJSONObject: values, options: [.sortedKeys])
        let key = data as NSData
        let lifetime: TimeInterval
        switch op {
        case "search" where values["scope"] == "live": lifetime = 120 // Broadcasts begin and end all the time.
        case "suggestions", "search", "catalog_search", "follow_search", "follow_feed", "home", "collection", "cover", "follow_cover": lifetime = 900
        case "lyrics": lifetime = 86400
        default: lifetime = 0
        }
        let skipIfCancelled = ["suggestions", "lyrics", "resolve", "preview", "cover", "follow_cover"].contains(op)
        let lane = ["resolve", "preview", "selftest"].contains(op) ? streamWorker : worker
        let job = EngineLane.Job(patience: patience(op)) {
            if lifetime > 0, !refresh, let cached = self.cache.object(forKey: key), cached.expires > self.now() {
                return cached.response
            }
            if op == "home", !refresh, let saved = self.savedHome(), let response = try? JSONDecoder().decode(EngineResponse.self, from: Data(saved.utf8)) {
                self.cache.setObject(CachedResponse(response, expires: self.now() + lifetime), forKey: key, cost: saved.utf8.count)
                return response
            }
            let output = try self.call(String(decoding: data, as: UTF8.self))
            let response = try JSONDecoder().decode(EngineResponse.self, from: Data(output.utf8))
            guard response.ok else { throw AppFailure(response.error ?? "曲を取得できませんでした。") }
            if op == "home", let homeFile = self.homeFile, response.sections?.isEmpty == false {
                try? Data(output.utf8).write(to: homeFile, options: .atomic)
            }
            // Stream URLs and their headers expire and must be resolved afresh.
            if lifetime > 0, response.url == nil, response.headers == nil {
                let ttl = op == "lyrics" && response.lyrics == nil ? 180 : lifetime
                self.cache.setObject(CachedResponse(response, expires: self.now() + ttl),
                                     forKey: key, cost: data.count + output.utf8.count)
            }
            return response
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lane.submit(job) { continuation.resume(with: $0) }
            }
        } onCancel: {
            if skipIfCancelled { lane.cancel(job) }
        }
    }
}

struct SaveJob: Identifiable, Codable, Equatable {
    static let waiting = "保存待ち"
    let id: UUID
    var song: Song
    var fraction: Double = 0
    var phase = SaveJob.waiting
    var error: String?
    var cancelled = false
    var finished = false
    var playlistIDs: Set<UUID> = []
    var requiresRegistration = false
}

@MainActor
final class MusicService: ObservableObject {
    @Published private(set) var jobs: [SaveJob] = [] { didSet { rememberSoon() } }
    @Published private(set) var offline = false
    @Published private(set) var repairing = false
    @Published private(set) var repairProgress: String?
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var interrupted: Set<UUID> = []
    private var suspended = false
    private var background = UIBackgroundTaskIdentifier.invalid
    private let request: ([String: String]) async throws -> EngineResponse
    private var connectionWatch: AnyCancellable?
    private var remembered: [SaveJob] = []
    private var rememberTask: Task<Void, Never>?
    private var queueFile: URL { library.root.appendingPathComponent("pending-saves.json") }
    let library: LibraryStore

    init(library: LibraryStore, connection: Connection? = nil,
         request: @escaping ([String: String]) async throws -> EngineResponse = { try await PythonService.shared.request($0) }) {
        self.library = library
        self.request = request
        restore()
        connectionWatch = (connection ?? Connection.shared).changes.sink { [weak self] online in
            guard let self, self.offline == online else { return }
            self.offline = !online; self.scheduleNext()
        }
    }

    // MARK: Songs that still wait when the app ends

    private func restore() {
        guard !library.recoveryNeeded, let data = try? Data(contentsOf: queueFile),
              let saved = try? JSONDecoder().decode([SaveJob].self, from: data) else { return }
        remembered = saved
        jobs = saved.filter { job in
            guard job.song.hasYouTubeSource else { return false }
            guard let song = library.song(job.song.id) else { return !job.requiresRegistration }
            return !library.isAvailable(song)
        }
        // iOS can start the app in the background for the Watch. Saving needs the foreground, so wait for resume().
        suspended = !jobs.isEmpty
    }
    /// Many songs are often added at once. Write the list once afterwards.
    private func rememberSoon() {
        guard rememberTask == nil else { return }
        rememberTask = Task { [weak self] in
            guard let self else { return }
            self.remember()
        }
    }
    private func remember() {
        rememberTask = nil
        guard !library.recoveryNeeded else { return }
        let open = jobs.filter { !$0.finished && !$0.cancelled }.map { job in
            var job = job
            job.fraction = 0; job.phase = SaveJob.waiting
            return job
        }
        guard open != remembered, let data = try? JSONEncoder().encode(open) else { return }
        // Without this file the songs are still saved now. They are only forgotten when the app ends.
        do { try data.write(to: queueFile, options: .atomic); remembered = open } catch {}
    }

    func save(_ song: Song, favorite: Bool, playlistIDs: Set<UUID>) {
        if let existing = library.song(song.id), library.isAvailable(existing) {
            do {
                var updated = existing
                updated.favorite = favorite || existing.favorite
                try library.save(updated, playlistIDs: playlistIDs)
                library.inform("保存済みの曲に選択した追加先を反映しました。")
            } catch { library.message = error.localizedDescription }
            return
        }
        guard !library.recoveryNeeded else { library.message = "ライブラリの復元が必要です。"; return }
        if let index = jobs.firstIndex(where: { $0.song.id == song.id && !$0.finished && $0.error == nil }) {
            jobs[index].playlistIDs.formUnion(playlistIDs)
            jobs[index].song.favorite = jobs[index].song.favorite || favorite
            library.inform("保存中の曲に、選んだ追加先を反映しました。"); return
        }
        let id = UUID()
        var song = song; song.favorite = favorite
        jobs.append(SaveJob(id: id, song: song, playlistIDs: playlistIDs))
        scheduleNext()
    }
    func pendingDownloads(in songs: [Song]) -> [Song] {
        let activeIDs = Set(jobs.filter { !$0.finished && $0.error == nil }.map { $0.song.id })
        var seen = Set<String>()
        return songs.compactMap { value in
            guard seen.insert(value.id).inserted, !activeIDs.contains(value.id),
                  let song = library.song(value.id), song.hasYouTubeSource,
                  !library.isAvailable(song) else { return nil }
            return song
        }
    }

    func downloadSavedSongs(_ songs: [Song]) {
        guard !library.recoveryNeeded else { library.message = "ライブラリの復元が必要です。"; return }
        jobs.append(contentsOf: pendingDownloads(in: songs).map {
            SaveJob(id: UUID(), song: $0, requiresRegistration: true)
        })
        scheduleNext()
    }

    func cancel(_ id: UUID) {
        interrupted.remove(id)
        if let task = tasks[id] { task.cancel() } else { markCancelled(id) }
    }
    private func markCancelled(_ id: UUID) { update(id) { $0.error = "保存をキャンセルしました"; $0.cancelled = true } }
    func cancelPending() {
        for job in jobs where !job.finished && job.error == nil { cancel(job.id) }
    }
    /// iOS ends the time for work in the background. Return the song to the queue and continue in resume().
    private func interrupt(_ id: UUID) {
        suspended = true
        if let task = tasks[id] { interrupted.insert(id); task.cancel() }
        endBackground()
    }
    func resume() {
        guard suspended else { return }
        suspended = false; scheduleNext()
    }
    private func endBackground() {
        guard background != .invalid else { return }
        let finished = background; background = .invalid
        UIApplication.shared.endBackgroundTask(finished)
    }
    private func scheduleNext() {
        guard !repairing, !suspended, !offline, tasks.isEmpty, let job = jobs.first(where: { !$0.finished && $0.error == nil }) else { return }
        tasks[job.id] = Task { await perform(job.id) }
    }
    func repairSavedSongs() async {
        guard !repairing else { return }
        guard tasks.isEmpty else { library.message = "曲の保存が終わってから修復してください。"; return }
        guard !library.recoveryNeeded else { library.message = "ライブラリの復元が必要です。"; return }
        repairing = true
        defer { repairing = false; scheduleNext() }
        let candidates = library.songs.filter { $0.hasYouTubeSource && $0.fileName != nil && $0.audioTimingVersion != 1 }
        var repaired = 0
        var failures: [String] = []
        for (index, song) in candidates.enumerated() {
            repairProgress = "\(index + 1) / \(candidates.count)曲：\(song.title)"
            do {
                try Task.checkCancellation()
                guard let originalName = song.fileName, let source = library.file(originalName), library.isAvailable(song) else {
                    throw AppFailure("音声ファイルが見つかりません。")
                }
                let timing = try await AudioTiming.read(source)
                try Task.checkCancellation()
                try library.updateAudioDuration(song.id, expectedFileName: originalName, duration: timing.duration)
                repaired += 1
            } catch {
                failures.append(song.title + "：" + error.localizedDescription)
                if Task.isCancelled { break }
            }
        }
        repairProgress = nil
        if failures.isEmpty { library.inform(candidates.isEmpty ? "修復が必要な曲はありません。" : "\(repaired)曲の再生時間を修復しました。") }
        else { library.message = "\(repaired)曲の再生時間を修復しました。\n修復できなかった曲は元のまま保持しています。\n" + failures.joined(separator: "\n") }
    }
    func saveCollection(_ songs: [Song], title: String, sourceID: String, favorite: Bool, download: Bool = true, cover: String? = nil) throws {
        guard !songs.isEmpty else { throw AppFailure("保存できる曲がありません。") }
        // Reuse only the same imported source; a user's equally named list is separate.
        let playlistID = try library.playlists.first(where: { $0.sourceID == sourceID })?.id ?? library.createPlaylist(title)
        try library.setSourceOrder(songs.map(\.id), sourceID: sourceID, for: playlistID, cover: cover)
        let savedIDs = Set(songs.filter { library.song($0.id).map(library.isAvailable) == true }.map(\.id))
        try library.addOnline(download ? songs.filter { savedIDs.contains($0.id) } : songs, favorite: favorite, playlistID: playlistID)
        if !download { library.inform("曲を追加しました。再生には通信が必要です。"); return }
        for song in songs where !savedIDs.contains(song.id) {
            if let index = jobs.firstIndex(where: { $0.song.id == song.id && !$0.finished && $0.error == nil }) {
                jobs[index].playlistIDs.insert(playlistID)
                jobs[index].song.favorite = jobs[index].song.favorite || favorite
            } else { save(song, favorite: favorite, playlistIDs: [playlistID]) }
        }
        let remaining = songs.filter { !savedIDs.contains($0.id) }.count
        library.inform(remaining == 0 ? "\(songs.count)曲を「\(title)」に追加しました。すべて保存済みです。" : "「\(title)」にまとめます。未保存の\(remaining)曲は順番に保存します。")
    }
    func dismiss(_ id: UUID) { guard tasks[id] == nil else { return }; jobs.removeAll { $0.id == id } }
    func retry(_ id: UUID) {
        guard let job = jobs.first(where: { $0.id == id }), job.error != nil else { return }
        jobs.removeAll { $0.id == id }
        if job.requiresRegistration {
            downloadSavedSongs([job.song])
        } else {
            save(job.song, favorite: job.song.favorite, playlistIDs: job.playlistIDs)
        }
    }
    private func update(_ id: UUID, _ body: (inout SaveJob) -> Void) {
        if let i = jobs.firstIndex(where: { $0.id == id }) { body(&jobs[i]) }
    }
    private func perform(_ id: UUID) async {
        guard let job = jobs.first(where: { $0.id == id }) else { return }
        let fileName = UUID().uuidString + ".m4a"
        let destination = library.root.appendingPathComponent(fileName)
        // One name for every unfinished song: the next one replaces what an ended app left behind.
        let working = FileManager.default.temporaryDirectory.appendingPathComponent("saving.m4a")
        var artworkName: String?
        // Extraction requires the foreground. This assertion only grants a short grace period.
        background = UIApplication.shared.beginBackgroundTask(withName: "Finish saving music") { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.interrupt(id)
            }
        }
        defer {
            tasks[id] = nil; interrupted.remove(id)
            endBackground()
            scheduleNext()
        }
        do {
            try Task.checkCancellation()
            if job.requiresRegistration && library.song(job.song.id) == nil {
                throw AppFailure("曲がライブラリから削除されています。")
            }
            update(id) { $0.phase = "音声を確認中" }
            // A song that is new to the library also needs its title.
            let response = try await request(job.requiresRegistration ? ["op": "resolve", "id": job.song.id, "links_only": "1"]
                                                                      : ["op": "resolve", "id": job.song.id])
            try Task.checkCancellation()
            guard let urlString = response.url, let url = URL(string: urlString),
                  url.scheme == "https", let host = url.host, host.hasSuffix(".googlevideo.com"),
                  let metadata = response.song, metadata.id == job.song.id else { throw AppFailure("音声の保存先を確認できませんでした。") }
            update(id) { $0.phase = "曲を保存中" }
            try await AudioTransfer.download(url: url, headers: response.headers ?? [:], expected: response.bytes ?? 0, to: working) { [weak self] progress in
                Task { @MainActor in self?.update(id) { $0.fraction = progress } }
            }
            try Task.checkCancellation()
            update(id) { $0.phase = "音声の再生時間を確認中" }
            let duration = try await AudioTiming.read(working).duration
            if metadata.duration.isFinite, metadata.duration > 0,
               abs(duration - metadata.duration) > max(2, metadata.duration * 0.02) {
                throw AppFailure("取得元の曲と音声の長さが一致しません。再試行してください。")
            }
            // Measure now, so the first playback starts at once.
            update(id) { $0.phase = "音量を確認中" }
            let loudness = try? await Loudness.read(working)
            if !job.requiresRegistration || library.song(job.song.id)?.artworkName == nil,
               let thumbnail = metadata.thumbnail, let url = URL(string: thumbnail), url.scheme == "https" {
                // Artwork failure must not prevent listening. Cache it for offline use.
                artworkName = await cacheArtwork(url)
            }
            try Task.checkCancellation()
            let registered = library.song(job.song.id)
            if job.requiresRegistration && registered == nil {
                throw AppFailure("曲がライブラリから削除されています。")
            }
            let latest = jobs.first(where: { $0.id == id }) ?? job
            var song = job.requiresRegistration ? (registered ?? metadata.song) : metadata.song
            song.sourceLoudnessDB = response.loudness_db ?? song.sourceLoudnessDB
            if !job.requiresRegistration || !latest.playlistIDs.isEmpty {
                song.favorite = song.favorite || latest.song.favorite
            }
            song.duration = duration
            song.fileName = fileName
            song.artworkName = artworkName ?? song.artworkName
            song.audioTimingVersion = 1
            if let loudness { song.measuredLoudness = loudness; song.loudnessFileName = fileName }
            try FileManager.default.moveItem(at: working, to: destination)
            song.bytes = (try FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
            try library.save(song, playlistIDs: latest.playlistIDs)
            update(id) { $0.song = song; $0.fraction = 1; $0.phase = "保存しました"; $0.finished = true }
        } catch {
            for file in [working, destination] { try? FileManager.default.removeItem(at: file) }
            if let artworkName, let artwork = library.file(artworkName) { try? FileManager.default.removeItem(at: artwork) }
            // Losing the connection must not use up the whole list. Continue when it returns.
            if interrupted.contains(id) || (offline && !Task.isCancelled) {
                update(id) { $0.phase = SaveJob.waiting; $0.fraction = 0 }
            } else if Task.isCancelled || error is CancellationError { markCancelled(id) }
            else { update(id) { $0.error = error.localizedDescription } }
        }
    }
    private func cacheArtwork(_ url: URL) async -> String? {
        do {
            guard let data = await ArtworkCache.shared.data(for: url),
                  let image = UIImage(data: data), let jpg = image.jpegData(compressionQuality: 0.85) else { return nil }
            let name = UUID().uuidString + ".jpg"
            try jpg.write(to: library.root.appendingPathComponent(name), options: .atomic)
            return name
        } catch { return nil }
    }
}

enum AudioTransfer {
    /// A short network change must not discard a song that is almost saved.
    private static func part(_ request: URLRequest, session: URLSession) async throws -> (URL, URLResponse) {
        for attempt in 1...2 {
            do { return try await session.download(for: request) }
            catch let error as URLError where error.code != .cancelled {
                try await Task.sleep(nanoseconds: UInt64(attempt) * 1_000_000_000)
            }
        }
        return try await session.download(for: request)
    }
    // Bounded range requests avoid a single throttled googlevideo GET. Never persist an expired URL.
    static func download(url: URL, headers: [String: String], expected: Int64, to destination: URL,
                         progress: @escaping @Sendable (Double) -> Void) async throws {
        let limit: Int64 = 1_000_000_000
        guard expected <= limit else { throw AppFailure("この曲は1GBを超えるため保存できません。") }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 45; config.timeoutIntervalForResource = 300
        config.httpCookieStorage = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var offset: Int64 = 0
        var total = expected
        let chunk: Int64 = 1_048_576
        repeat {
            try Task.checkCancellation()
            var request = URLRequest(url: url)
            headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let end = total > 0 ? min(total - 1, offset + chunk - 1) : offset + chunk - 1
            request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
            let (temporary, response) = try await part(request, session: session)
            defer { try? FileManager.default.removeItem(at: temporary) }
            guard let http = response as? HTTPURLResponse, [200, 206].contains(http.statusCode),
                  http.url?.scheme == "https", http.url?.host?.hasSuffix(".googlevideo.com") == true else {
                throw AppFailure("曲の転送に失敗しました。もう一度保存すると取得先を更新します。")
            }
            guard !(http.mimeType ?? "").contains("text"), !(http.mimeType ?? "").contains("json") else {
                throw AppFailure("取得元が音声データを返しませんでした。")
            }
            let received = (try FileManager.default.attributesOfItem(atPath: temporary.path)[.size] as? NSNumber)?.int64Value ?? 0
            guard received > 0, offset + received <= limit else { throw AppFailure("音声データのサイズを確認できませんでした。") }
            if http.statusCode == 206 {
                guard let range = http.value(forHTTPHeaderField: "Content-Range"), let parsed = parseRange(range),
                      parsed.start == offset, parsed.end - parsed.start + 1 == received,
                      parsed.total > parsed.end, total == 0 || total == parsed.total else {
                    throw AppFailure("曲の転送順序を確認できませんでした。再試行してください。")
                }
                total = parsed.total
                guard total <= limit else { throw AppFailure("この曲は1GBを超えるため保存できません。") }
            } else {
                guard offset == 0, total == 0 || total == received else { throw AppFailure("曲の転送が途中で途切れました。") }
                total = received
            }
            let input = try FileHandle(forReadingFrom: temporary)
            defer { try? input.close() }
            while let data = try input.read(upToCount: 262_144), !data.isEmpty {
                try Task.checkCancellation()
                try output.write(contentsOf: data)
            }
            offset += received
            progress(total > 0 ? Double(offset) / Double(total) : 0)
        } while offset < total
        guard offset > 0, offset == total else { throw AppFailure("音声の保存が完了しませんでした。") }
    }
    static func parseRange(_ value: String) -> (start: Int64, end: Int64, total: Int64)? {
        guard value.hasPrefix("bytes ") else { return nil }
        let fields = value.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard fields.count == 2 else { return nil }
        let bounds = fields[0].split(separator: "-", omittingEmptySubsequences: false)
        let decimal: (Substring) -> Bool = { !$0.isEmpty && $0.utf8.allSatisfy { $0 >= 48 && $0 <= 57 } }
        guard bounds.count == 2, decimal(bounds[0]), decimal(bounds[1]), decimal(fields[1]),
              let start = Int64(bounds[0]), let end = Int64(bounds[1]), let total = Int64(fields[1]),
              start >= 0, end >= start, total > end else { return nil }
        return (start, end, total)
    }
}
