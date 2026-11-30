import SwiftUI
import WatchConnectivity

@MainActor
final class WatchDownloadTransfer: NSObject, ObservableObject, WCSessionDelegate {
    static let shared = WatchDownloadTransfer()
    @Published private(set) var ready = false
    @Published private(set) var busy = false
    @Published private(set) var messages: [String: String] = [:]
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
    }

    func send(_ song: Song, kind: WatchMediaKind, library: LibraryStore) async {
        guard ready, !busy else { return }
        let id = kind.storageID(for: song.id)
        let session = WCSession.default
        guard !session.outstandingFileTransfers.contains(where: { WatchDownload.transferID($0.file.metadata) == id }) else {
            messages[id] = "すでにWatchへの転送を待っています。"
            return
        }

        let saved = library.song(song.id) ?? song
        let local = library.isAvailable(saved) ? library.file(saved.fileName) : nil
        let fileExtension = local?.pathExtension.lowercased() ?? "m4a"
        guard WatchDownload.audioExtensions.contains(fileExtension), local != nil || song.hasYouTubeSource else {
            messages[id] = "転送できる音声ファイルが見つかりません。"
            return
        }

        busy = true
        messages[id] = "音声を準備中…"
        defer { busy = false }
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
            guard ready else { throw AppFailure("Watchとの接続を確認してください。") }
            session.transferFile(file, metadata: ["id": id, "title": song.title,
                                                  "publisher": song.artist, "duration": duration,
                                                  "kind": kind.rawValue, "fileExtension": fileExtension])
            messages[id] = "転送を予約しました。Watchの「ダウンロード」に届くまでお待ちください。"
        } catch {
            try? FileManager.default.removeItem(at: file)
            messages[id] = error.localizedDescription
        }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Task { @MainActor in
            updateAvailability()
            if activationState == .activated {
                let pending = Set(session.outstandingFileTransfers.map { $0.file.fileURL.lastPathComponent })
                let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
                for file in files where WatchDownload.audioExtensions.contains(file.pathExtension.lowercased()) && UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil &&
                    !busy && !pending.contains(file.lastPathComponent) {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) { Task { @MainActor in updateAvailability() } }
    nonisolated func sessionDidBecomeInactive(_ session: WCSession) { Task { @MainActor in ready = false } }
    nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }
    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        let file = fileTransfer.file.fileURL
        let id = WatchDownload.transferID(fileTransfer.file.metadata)
        Task { @MainActor in
            if file.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL {
                try? FileManager.default.removeItem(at: file)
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
