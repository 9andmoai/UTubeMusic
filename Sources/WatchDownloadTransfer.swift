import SwiftUI
import WatchConnectivity

@MainActor
final class WatchDownloadTransfer: NSObject, ObservableObject, WCSessionDelegate {
    static let shared = WatchDownloadTransfer()
    @Published private(set) var ready = false
    @Published private(set) var busy = false
    @Published private(set) var messages: [String: String] = [:]
    @Published private(set) var playlistSupported = false
    @Published private(set) var watchMusicIDs: Set<String> = []
    @Published private(set) var playlistMessages: [String: String] = [:]
    private var activationGeneration = UUID()
    private let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("UTubeMusic-WatchTransfers", isDirectory: true)

    func activate() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
        updateAvailability()
    }

    private func updateAvailability() {
        let session = WCSession.default
        ready = session.activationState == .activated && session.isPaired && session.isWatchAppInstalled
        let context = ready ? session.receivedApplicationContext : [:]
        playlistSupported = context[WatchPlaylist.playlistSupportKey] as? Bool == true
        watchMusicIDs = Set(context[WatchPlaylist.musicIDsKey] as? [String] ?? [])
    }

    func send(_ song: Song, kind: WatchMediaKind, library: LibraryStore) async {
        guard ready, !busy else { return }
        let id = kind.storageID(for: song.id)
        busy = true
        messages[id] = "音声を準備中…"
        defer { busy = false }
        do {
            try await queueAudio(song, kind: kind, library: library, generation: activationGeneration)
            messages[id] = "転送を予約しました。Watchの「ダウンロード」を確認してください。"
        } catch {
            messages[id] = error.localizedDescription
        }
    }

    func sendPlaylist(id: String, name: String, songs: [Song], library: LibraryStore) async {
        guard ready, playlistSupported, !busy else { return }
        var seen = Set<String>()
        let ordered = songs.filter { WatchDownload.isValidSourceID($0.id, as: .music) && seen.insert($0.id).inserted }
        let playlist = WatchPlaylist(id: id, name: name, songIDs: ordered.map(\.id), updatedAt: Date())
        guard playlist.isValid else { return }

        busy = true
        defer { busy = false }
        let generation = activationGeneration
        let session = WCSession.default
        let manifest = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension("json")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(playlist).write(to: manifest, options: .atomic)
            session.transferFile(manifest, metadata: ["type": WatchPlaylist.transferType, "playlistID": id])
        } catch {
            try? FileManager.default.removeItem(at: manifest)
            playlistMessages[id] = "プレイリストを準備できませんでした。 " + error.localizedDescription
            return
        }

        var failures: [String] = []
        var skipped = 0
        for (index, song) in ordered.enumerated() {
            guard ready, activationGeneration == generation else {
                playlistMessages[id] = "Watchとの接続が変わりました。同じプレイリストをもう一度ダウンロードしてください。"
                return
            }
            if watchMusicIDs.contains(song.id) {
                skipped += 1
                continue
            }
            playlistMessages[id] = "\(ordered.count)曲中\(index + 1)曲目を準備中…"
            do {
                try await queueAudio(song, kind: .music, library: library, generation: generation)
            } catch {
                failures.append(song.title)
            }
        }
        let queued = ordered.count - skipped - failures.count
        var result = "\(queued)曲を転送待ち、\(skipped)曲はWatchに保存済みです。"
        if !failures.isEmpty {
            result += "\n\(failures.count)曲を準備できませんでした。\n" + failures.prefix(3).joined(separator: "、")
        }
        playlistMessages[id] = result + "\nWatchの「プレイリスト」で受信状況を確認できます。"
    }

    private func queueAudio(_ song: Song, kind: WatchMediaKind, library: LibraryStore, generation: UUID) async throws {
        let id = kind.storageID(for: song.id)
        let session = WCSession.default
        if session.outstandingFileTransfers.contains(where: { WatchDownload.transferID($0.file.metadata) == id }) { return }

        let saved = library.song(song.id) ?? song
        let local = library.isAvailable(saved) ? library.file(saved.fileName) : nil
        let fileExtension = local?.pathExtension.lowercased() ?? "m4a"
        guard WatchDownload.audioExtensions.contains(fileExtension), local != nil || song.hasYouTubeSource else {
            throw AppFailure("転送できる音声ファイルが見つかりません。")
        }
        let file = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension(fileExtension)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if let local {
                try FileManager.default.copyItem(at: local, to: file)
            } else {
                let source = try await PythonService.shared.request(["op": "resolve", "id": song.id])
                guard source.song?.id == song.id, let value = source.url, let url = URL(string: value),
                      url.scheme == "https", url.host?.hasSuffix(".googlevideo.com") == true else {
                    throw AppFailure("音声を取得できませんでした。")
                }
                try await AudioTransfer.download(url: url, headers: source.headers ?? [:], expected: source.bytes ?? 0, to: file) { _ in }
            }
            let duration = try await AudioTiming.read(file).duration
            try Task.checkCancellation()
            updateAvailability()
            guard ready, generation == activationGeneration else { throw AppFailure("Watchとの接続を確認してください。") }
            session.transferFile(file, metadata: ["id": id, "title": song.title,
                                                  "publisher": song.artist, "duration": duration,
                                                  "kind": kind.rawValue, "fileExtension": fileExtension])
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Task { @MainActor in
            updateAvailability()
            if activationState == .activated {
                let pending = Set(session.outstandingFileTransfers.map { $0.file.fileURL.lastPathComponent })
                let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
                for file in files where (WatchDownload.audioExtensions.contains(file.pathExtension.lowercased()) || file.pathExtension == "json") && UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil &&
                    !busy && !pending.contains(file.lastPathComponent) {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) { Task { @MainActor in updateAvailability() } }
    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {
        Task { @MainActor in
            activationGeneration = UUID()
            updateAvailability()
        }
    }
    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor in updateAvailability() }
    }
    nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }
    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        let file = fileTransfer.file.fileURL
        let id = WatchDownload.transferID(fileTransfer.file.metadata)
        let playlistID = fileTransfer.file.metadata?["playlistID"] as? String
        Task { @MainActor in
            if file.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL {
                try? FileManager.default.removeItem(at: file)
            }
            if let playlistID, let error {
                playlistMessages[playlistID] = "プレイリスト情報を送れませんでした。 " + error.localizedDescription
            }
            if let id {
                messages[id] = error.map { "Watchへの転送に失敗しました。 " + $0.localizedDescription } ??
                    "転送が完了しました。Watchの「ダウンロード」を確認してください。"
            }
        }
    }
}

@MainActor
struct WatchDownloadSheet: View {
    let song: Song
    let kind: WatchMediaKind
    static let title = "Apple Watchにダウンロード"
    @EnvironmentObject private var library: LibraryStore
    @ObservedObject private var transfer = WatchDownloadTransfer.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(Self.title, systemImage: "applewatch").font(.title2.bold())
            Text(song.title).font(.headline)
            Text(transfer.ready ? "Watchに保存すると、iPhoneを持たずにオフラインで聴けます。" :
                "ペアリングしたApple Watchに最新版のUTube Musicを入れてください。").foregroundStyle(Palette.secondary)
            if let message = transfer.messages[kind.storageID(for: song.id)] { Text(message).font(.footnote) }
            PrimaryButton(title: "ダウンロード", symbol: "arrow.down.circle") {
                Task { await transfer.send(song, kind: kind, library: library) }
            }.disabled(!transfer.ready || transfer.busy)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .foregroundStyle(Palette.text).background(Palette.background)
        .presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
    }
}


@MainActor
struct WatchPlaylistDownloadSheet: View {
    let id: String
    let name: String
    let songs: [Song]
    @EnvironmentObject private var library: LibraryStore
    @ObservedObject private var transfer = WatchDownloadTransfer.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label(WatchDownloadSheet.title, systemImage: "applewatch").font(.title2.bold())
                Text(name).font(.headline)
                let savedCount = songs.filter { transfer.watchMusicIDs.contains($0.id) }.count
                Text("Watchに保存済み \(savedCount) / \(songs.count)曲")
                    .font(.subheadline).foregroundStyle(Palette.secondary)
                if transfer.ready && transfer.playlistSupported {
                    Text("Watchに保存済みの曲は再利用します。音声の準備が終わるまでiPhoneでアプリを開いておいてください。")
                        .foregroundStyle(Palette.secondary)
                } else {
                    Text("ペアリングしたApple Watchで最新版のUTube Musicを開いてください。")
                        .foregroundStyle(Palette.secondary)
                }
                if let message = transfer.playlistMessages[id] { Text(message).font(.footnote) }
                PrimaryButton(title: "まとめてダウンロード", symbol: "arrow.down.circle") {
                    Task { await transfer.sendPlaylist(id: id, name: name, songs: songs, library: library) }
                }.disabled(!transfer.ready || !transfer.playlistSupported || transfer.busy)
            }.padding(24)
        }.frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(Palette.text).background(Palette.background)
            .presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
    }
}
