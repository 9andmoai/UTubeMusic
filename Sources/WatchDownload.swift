import Foundation

enum WatchMediaKind: String, Codable, CaseIterable {
    case music, podcast

    var sectionTitle: String { self == .music ? "曲" : "エピソード" }

    func storageID(for id: String) -> String {
        self == .music ? "music-" + id : id
    }
}

struct WatchDownload: Codable, Identifiable {
    static let audioExtensions: Set<String> = ["m4a", "mp3", "aac", "wav", "aif", "aiff", "caf"]

    let sourceID: String
    let file: String
    let title: String
    let publisher: String
    let duration: Double
    private let kind: WatchMediaKind?
    private let fileExtension: String?

    private enum CodingKeys: String, CodingKey {
        case sourceID = "id"
        case file, title, publisher, duration, kind, fileExtension
    }

    // Older Watch downloads had no kind or file extension.
    var category: WatchMediaKind { kind ?? .podcast }
    var audioExtension: String { fileExtension ?? "m4a" }
    var id: String { category.storageID(for: sourceID) }
    var resumeKey: String { "episode.position." + sourceID }

    var isValid: Bool {
        return Self.isValidSourceID(sourceID, as: category) && UUID(uuidString: file) != nil &&
            Self.audioExtensions.contains(audioExtension) && duration.isFinite && duration > 0
    }

    static func isValidSourceID(_ sourceID: String, as category: WatchMediaKind) -> Bool {
        let youtube = sourceID.range(of: #"\A[A-Za-z0-9_-]{11}\z"#, options: .regularExpression) != nil
        let imported = category == .music && sourceID.hasPrefix("local-") &&
            UUID(uuidString: String(sourceID.dropFirst(6))) != nil
        return youtube || imported
    }

    init?(metadata: [String: Any], file: UUID) {
        guard let id = metadata["id"] as? String,
              let title = metadata["title"] as? String,
              let publisher = metadata["publisher"] as? String,
              let duration = metadata["duration"] as? Double else { return nil }
        if let rawKind = metadata["kind"] {
            guard let value = rawKind as? String, let category = WatchMediaKind(rawValue: value) else { return nil }
            kind = category
        } else {
            kind = nil
        }
        if let rawExtension = metadata["fileExtension"], !(rawExtension is String) { return nil }
        if kind == .music {
            guard id.hasPrefix("music-") else { return nil }
            sourceID = String(id.dropFirst("music-".count))
        } else {
            sourceID = id
        }
        self.file = file.uuidString
        self.title = title
        self.publisher = publisher
        self.duration = duration
        fileExtension = metadata["fileExtension"] as? String
        guard isValid else { return nil }
    }

    static func transferID(_ metadata: [String: Any]?) -> String? {
        metadata?["id"] as? String
    }
}

struct WatchPlaylist: Codable, Identifiable {
    static let favoritesID = "favorites"
    static let transferType = "playlist"
    static let playlistSupportKey = "playlistDownloads"
    static let musicIDsKey = "downloadedMusicIDs"
    static let playlistSnapshotsKey = "playlistSnapshots"
    static let updateOnlyKey = "updateExistingPlaylist"

    let id: String
    let name: String
    let songIDs: [String]
    let updatedAt: Date

    var isValid: Bool {
        (id == Self.favoritesID || UUID(uuidString: id) != nil) &&
            !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            Set(songIDs).count == songIDs.count &&
            songIDs.allSatisfy { WatchDownload.isValidSourceID($0, as: .music) }
    }

    func hasSameContent(as other: Self) -> Bool {
        id == other.id && name == other.name && songIDs == other.songIDs
    }

    func additions(to previous: Self, storedMusicIDs: Set<String>) -> Set<String> {
        Set(songIDs).subtracting(previous.songIDs).subtracting(storedMusicIDs)
    }

    func availableSongs(in downloads: [WatchDownload]) -> [WatchDownload] {
        let music = Dictionary(downloads.lazy.filter { $0.category == .music }.map { ($0.sourceID, $0) },
                               uniquingKeysWith: { first, _ in first })
        return songIDs.compactMap { music[$0] }
    }
}
