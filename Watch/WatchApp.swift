import SwiftUI
import AVFoundation
import WatchConnectivity

@MainActor
private final class WatchPlayer: NSObject, ObservableObject, WCSessionDelegate {
    @Published private(set) var downloads: [WatchDownload] = []
    @Published private(set) var playlists: [WatchPlaylist] = []
    @Published private(set) var current: WatchDownload?
    @Published private(set) var playing = false
    @Published private(set) var elapsed = 0.0
    @Published private(set) var error: String?
    @Published private(set) var failedMusicIDs = Set(UserDefaults.standard.stringArray(forKey: "failedWatchMusicIDs") ?? [])

    var storedMusicIDs: Set<String> {
        Set(downloads.lazy.filter { $0.category == .music }.map(\.sourceID))
    }
    private let player = AVPlayer()
    private var observer: Any?
    private var finished: NSObjectProtocol?
    private var queue: [WatchDownload] = []
    private var generation = UUID()
    private var inventoryUpdate: Task<Void, Never>?

    nonisolated private static var playlistFolder: URL {
        folder.appendingPathComponent("Playlists", isDirectory: true)
    }

    nonisolated private static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Episodes", isDirectory: true)
    }

    override init() {
        super.init()
        reload()
        let playlistFiles = (try? FileManager.default.contentsOfDirectory(at: Self.playlistFolder, includingPropertiesForKeys: nil)) ?? []
        playlists = playlistFiles.filter { $0.pathExtension == "json" }.compactMap {
            guard let data = try? Data(contentsOf: $0),
                  let playlist = try? JSONDecoder().decode(WatchPlaylist.self, from: data),
                  playlist.isValid, $0.deletingPathExtension().lastPathComponent == playlist.id else { return nil }
            return playlist
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            WCSession.default.activate()
        }
        followPosition(every: 1)
        finished = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            let item = note.object as? AVPlayerItem
            Task { @MainActor in
                guard let self, item === self.player.currentItem else { return }
                if let download = self.current, download.category == .podcast {
                    UserDefaults.standard.removeObject(forKey: download.resumeKey)
                }
                self.next()
            }
        }
    }

    /// Nobody watches the position while the wrist is down.
    func setActive(_ active: Bool) {
        followPosition(every: active ? 1 : 4)
        update()
    }
    private func followPosition(every seconds: Double) {
        if let observer { player.removeTimeObserver(observer) }
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: seconds, preferredTimescale: 600), queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.update()
            }
        }
    }
    // Publishing an unchanged value would redraw the whole screen.
    private func update() {
        let position = player.currentTime().seconds, moving = player.rate > 0
        if position.isFinite, elapsed != position { elapsed = position }
        if playing != moving { playing = moving }
        if moving, let item = current, item.category == .podcast, position.isFinite, position >= 1 {
            let key = item.resumeKey
            if abs(position - UserDefaults.standard.double(forKey: key)) >= 3 {
                UserDefaults.standard.set(position, forKey: key)
            }
        }
    }

    private func reload() {
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        downloads = files.filter { $0.pathExtension == "json" }.sorted {
            let key: Set<URLResourceKey> = [.contentModificationDateKey]
            let left = (try? $0.resourceValues(forKeys: key).contentModificationDate) ?? .distantPast
            let right = (try? $1.resourceValues(forKeys: key).contentModificationDate) ?? .distantPast
            return left == right ? $0.lastPathComponent < $1.lastPathComponent : left > right
        }.compactMap {
            guard let data = try? Data(contentsOf: $0),
                  let item = try? JSONDecoder().decode(WatchDownload.self, from: data),
                  item.isValid, $0.deletingPathExtension().lastPathComponent == item.id,
                  FileManager.default.fileExists(atPath: Self.audio(item).path) else { return nil }
            return item
        }
    }

    nonisolated private static func audio(_ item: WatchDownload) -> URL {
        folder.appendingPathComponent(item.file).appendingPathExtension(item.audioExtension)
    }

    func start(_ item: WatchDownload) {
        queue = downloads.filter { $0.category == item.category }
        load(item)
    }

    func start(_ playlist: WatchPlaylist, shuffle: Bool) {
        let songs = playlist.availableSongs(in: downloads)
        guard !songs.isEmpty else { return }
        queue = shuffle ? songs.shuffled() : songs
        load(queue[0])
    }

    func deletePlaylist(_ playlist: WatchPlaylist) {
        do {
            try FileManager.default.removeItem(at: Self.playlistFolder.appendingPathComponent(playlist.id + ".json"))
            playlists.removeAll { $0.id == playlist.id }
            publishInventory()
        } catch { self.error = error.localizedDescription }
    }

    private func load(_ item: WatchDownload) {
        player.pause()
        current = item
        elapsed = 0
        playing = false
        player.replaceCurrentItem(with: AVPlayerItem(url: Self.audio(item)))
        if item.category == .podcast {
            let position = UserDefaults.standard.double(forKey: item.resumeKey)
            if position > 0 && position < item.duration {
                player.seek(to: CMTime(seconds: position, preferredTimescale: 600))
            }
        }
        resume()
    }

    private func resume() {
        error = nil
        let token = UUID(); generation = token
        Task {
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .default, policy: .longFormAudio, options: [])
                let activated = try await session.activate()
                guard generation == token else { return }
                if activated { player.play(); playing = true }
                else { error = "音声の出力先を選んでください。" }
            } catch {
                if generation == token { self.error = error.localizedDescription }
            }
        }
    }

    func toggle() {
        if playing { generation = UUID(); player.pause(); playing = false }
        else {
            if let current, elapsed >= current.duration - 0.1 { player.seek(to: .zero) }
            resume()
        }
    }

    func seek(_ offset: Double) {
        guard let current else { return }
        update()
        let seconds = min(current.duration, max(0, elapsed + offset))
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
    }

    private var queueIndex: Int? { queue.firstIndex { $0.id == current?.id } }
    var hasNext: Bool { queueIndex.map { queue.indices.contains($0 + 1) } ?? false }

    func next() {
        if let index = queueIndex, hasNext {
            load(queue[index + 1])
        } else {
            generation = UUID()
            player.pause()
            playing = false
        }
    }

    func previousSong() {
        update()
        if elapsed < 3, let index = queueIndex, index > 0 {
            load(queue[index - 1])
        } else {
            seek(-elapsed)
        }
    }

    func delete(_ item: WatchDownload) {
        let info = Self.folder.appendingPathComponent(item.id + ".json")
        do {
            try FileManager.default.removeItem(at: info)
            if current?.id == item.id {
                generation = UUID()
                player.pause()
                player.replaceCurrentItem(with: nil)
                current = nil
                playing = false
                elapsed = 0
            }
            if item.category == .podcast { UserDefaults.standard.removeObject(forKey: item.resumeKey) }
            queue.removeAll { $0.id == item.id }
            try? FileManager.default.removeItem(at: Self.audio(item))
            downloads.removeAll { $0.id == item.id }
            publishInventory()
        } catch { self.error = error.localizedDescription }
    }

    private func publishInventory() {
        inventoryUpdate?.cancel()
        inventoryUpdate = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, WCSession.default.activationState == .activated else { return }
            let songIDs = downloads.filter { $0.category == .music }.map(\.sourceID)
            do {
                try WCSession.default.updateApplicationContext([
                    WatchPlaylist.playlistSupportKey: true, WatchPlaylist.musicIDsKey: songIDs,
                    WatchPlaylist.playlistSnapshotsKey: JSONEncoder().encode(playlists)
                ])
            } catch {
                // Manual transfers remain available if the full snapshot exceeds the system limit.
                try? WCSession.default.updateApplicationContext([
                    WatchPlaylist.playlistSupportKey: true, WatchPlaylist.musicIDsKey: songIDs
                ])
            }
        }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        if activationState == .activated { Task { @MainActor in publishInventory() } }
    }

    nonisolated private func receivePlaylist(_ file: WCSessionFile) {
        do {
            let data = try Data(contentsOf: file.fileURL)
            let playlist = try JSONDecoder().decode(WatchPlaylist.self, from: data)
            guard playlist.isValid, file.metadata?["playlistID"] as? String == playlist.id else { return }
            try FileManager.default.createDirectory(at: Self.playlistFolder, withIntermediateDirectories: true)
            let destination = Self.playlistFolder.appendingPathComponent(playlist.id + ".json")
            if file.metadata?[WatchPlaylist.updateOnlyKey] as? Bool == true,
               !FileManager.default.fileExists(atPath: destination.path) { return }
            if let previous = try? Data(contentsOf: destination),
               let saved = try? JSONDecoder().decode(WatchPlaylist.self, from: previous),
               saved.updatedAt > playlist.updatedAt { return }
            try data.write(to: destination, options: .atomic)
            Task { @MainActor in
                playlists.removeAll { $0.id == playlist.id }
                playlists.append(playlist)
                playlists.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                publishInventory()
            }
        } catch {
            Task { @MainActor in self.error = "プレイリストを保存できませんでした。" }
        }
    }

    private func markStorageFailure(_ id: String, failed: Bool) {
        let changed = failed ? failedMusicIDs.insert(id).inserted : failedMusicIDs.remove(id) != nil
        if changed { UserDefaults.standard.set(Array(failedMusicIDs), forKey: "failedWatchMusicIDs") }
    }

    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        if file.metadata?["type"] as? String == WatchPlaylist.transferType {
            receivePlaylist(file)
            return
        }
        guard let metadata = file.metadata, let item = WatchDownload(metadata: metadata, file: UUID()) else { return }
        let info = Self.folder.appendingPathComponent(item.id + ".json")
        let audio = Self.audio(item)
        do {
            try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            if let data = try? Data(contentsOf: info),
               let saved = try? JSONDecoder().decode(WatchDownload.self, from: data),
               saved.isValid, FileManager.default.fileExists(atPath: Self.audio(saved).path) { return }
            try FileManager.default.moveItem(at: file.fileURL, to: audio)
            try JSONEncoder().encode(item).write(to: info, options: .atomic)
            Task { @MainActor in
                downloads.removeAll { $0.id == item.id }
                downloads.insert(item, at: 0)
                if item.category == .music {
                    markStorageFailure(item.sourceID, failed: false)
                    publishInventory()
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: audio)
            Task { @MainActor in
                if item.category == .music { markStorageFailure(item.sourceID, failed: true) }
                self.error = "Watchに音声を保存できませんでした。"
            }
        }
    }
}

@main
@MainActor
struct UTubeMusicWatchApp: App {
    @StateObject private var store = WatchPlayer()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                List {
                    if store.current != nil {
                        NavigationLink { player } label: { Label("再生中", systemImage: "waveform") }
                    }
                    if !store.playlists.isEmpty {
                        Section("プレイリスト") {
                            let musicIDs = store.storedMusicIDs
                            ForEach(store.playlists) { playlist in
                                let status = playlist.syncStatus(storedMusicIDs: musicIDs, watchFailures: store.failedMusicIDs)
                                NavigationLink {
                                    playlistDetail(playlist.id)
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(playlist.name).lineLimit(2)
                                        Label("\(status.label) · \(status.countLabel)", systemImage: status.symbol)
                                            .font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                                .swipeActions {
                                    Button("リストを削除", role: .destructive) { store.deletePlaylist(playlist) }
                                }
                            }
                        }
                    }
                    if store.downloads.isEmpty && store.playlists.isEmpty {
                        Text("iPhoneで曲やエピソードの「…」からApple Watchにダウンロードできます。").font(.footnote)
                    }
                    ForEach(WatchMediaKind.allCases, id: \.self) { kind in
                        let items = store.downloads.filter { $0.category == kind }
                        if !items.isEmpty {
                            Section(kind.sectionTitle) {
                                ForEach(items) { item in
                                    NavigationLink {
                                        player.onAppear { if store.current?.id != item.id { store.start(item) } }
                                    } label: {
                                        VStack(alignment: .leading) {
                                            Text(item.title).lineLimit(2)
                                            Text(item.publisher).font(.caption2).foregroundStyle(.secondary)
                                        }
                                    }
                                    .swipeActions { Button("削除", role: .destructive) { store.delete(item) } }
                                }
                            }
                        }
                    }
                    if let error = store.error { Text(error).font(.footnote) }
                }.navigationTitle("ダウンロード")
            }.onChange(of: scenePhase) { _, phase in store.setActive(phase == .active) }
        }
    }

    @ViewBuilder private func playlistDetail(_ id: String) -> some View {
        if let playlist = store.playlists.first(where: { $0.id == id }) {
            let status = playlist.syncStatus(storedMusicIDs: store.storedMusicIDs, watchFailures: store.failedMusicIDs)
            List {
                VStack(alignment: .leading, spacing: 5) {
                    Label(status.label, systemImage: status.symbol).font(.footnote.bold())
                    Text("保存済み \(status.countLabel)").font(.caption).foregroundStyle(.secondary)
                    if status.waiting > 0 {
                        ProgressView(value: Double(status.saved), total: Double(status.total))
                            .accessibilityLabel("保存済み \(status.countLabel)")
                        Text("残り \(status.waiting)曲を転送待ち").font(.caption2)
                    }
                    if status.needsAttention > 0 {
                        Text("\(status.needsAttention)曲は未保存。iPhoneの「Apple Watchにダウンロード」から再試行できます。")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Button { store.start(playlist, shuffle: false) } label: {
                    Label("順番に再生", systemImage: "play.fill")
                }.disabled(status.saved == 0)
                Button { store.start(playlist, shuffle: true) } label: {
                    Label("シャッフル再生", systemImage: "shuffle")
                }.disabled(status.saved == 0)
                if store.current != nil {
                    NavigationLink { player } label: { Label("再生中", systemImage: "waveform") }
                }
            }.navigationTitle(playlist.name)
        }
    }

    private var player: some View {
        VStack(spacing: 10) {
            Text(store.current?.title ?? "").font(.headline).lineLimit(3)
            if let episode = store.current {
                ProgressView(value: min(episode.duration, store.elapsed), total: episode.duration)
            }
            HStack {
                if store.current?.category == .podcast {
                    Button { store.seek(-15) } label: { Image(systemName: "gobackward.15") }.accessibilityLabel("15秒戻る")
                } else {
                    Button { store.previousSong() } label: { Image(systemName: "backward.end.fill") }.accessibilityLabel("前の曲")
                }
                Button { store.toggle() } label: { Image(systemName: store.playing ? "pause.fill" : "play.fill") }
                    .accessibilityLabel(store.playing ? "一時停止" : "再生")
                if store.current?.category == .podcast {
                    Button { store.seek(30) } label: { Image(systemName: "goforward.30") }.accessibilityLabel("30秒進む")
                } else {
                    Button { store.next() } label: { Image(systemName: "forward.end.fill") }.accessibilityLabel("次の曲").disabled(!store.hasNext)
                }
            }
            if store.current?.category == .podcast {
                Button("次のエピソード") { store.next() }.font(.footnote).disabled(!store.hasNext)
            }
            if let error = store.error { Text(error).font(.caption2) }
        }.padding(.horizontal, 4)
    }
}
