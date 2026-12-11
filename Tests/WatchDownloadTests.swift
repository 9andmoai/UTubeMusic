import XCTest

@testable import UTubeMusic

final class WatchDownloadTests: XCTestCase {
    func testOldEpisodeKeepsItsStorageAndResumeKeys() throws {
        let json = """
        {"id":"12345678901","file":"275D784E-A532-4E90-92A9-2490D57A5767","title":"Episode","publisher":"Show","duration":81}
        """
        let item = try JSONDecoder().decode(WatchDownload.self, from: Data(json.utf8))
        XCTAssertTrue(item.isValid)
        XCTAssertEqual(item.category, .podcast)
        XCTAssertEqual(item.audioExtension, "m4a")
        XCTAssertEqual(item.id, "12345678901")
        XCTAssertEqual(item.resumeKey, "episode.position.12345678901")
    }

    func testMusicMetadataUsesSeparateStorageAndPreservesImportedFormat() throws {
        let id = "local-" + UUID().uuidString
        let metadata: [String: Any] = [
            "id": WatchMediaKind.music.storageID(for: id), "title": "Track", "publisher": "Artist",
            "duration": 81.0, "kind": "music", "fileExtension": "mp3"
        ]
        let item = try XCTUnwrap(WatchDownload(metadata: metadata, file: UUID()))
        XCTAssertEqual(item.category, .music)
        XCTAssertEqual(item.sourceID, id)
        XCTAssertEqual(item.audioExtension, "mp3")
        XCTAssertEqual(WatchDownload.transferID(metadata), item.id)
        let restored = try JSONDecoder().decode(WatchDownload.self, from: JSONEncoder().encode(item))
        XCTAssertEqual(restored.id, item.id)

        var invalid = metadata
        invalid["fileExtension"] = "../../mp3"
        XCTAssertNil(WatchDownload(metadata: invalid, file: UUID()))
    }

    func testPlaylistPreservesOrderAndSkipsMissingTracksAndPodcasts() throws {
        func download(_ id: String, kind: WatchMediaKind) throws -> WatchDownload {
            try XCTUnwrap(WatchDownload(metadata: [
                "id": kind.storageID(for: id), "title": id, "publisher": "Artist",
                "duration": 30.0, "kind": kind.rawValue
            ], file: UUID()))
        }

        let ids = ["abcdefghijk", "12345678901", "12121212121", "98765432100"]
        let playlist = WatchPlaylist(id: UUID().uuidString, name: "Playlist", songIDs: ids, updatedAt: Date())
        let stored = try JSONDecoder().decode(WatchPlaylist.self, from: JSONEncoder().encode(playlist))
        let downloads = try [
            download(ids[3], kind: .music),
            download(ids[0], kind: .music),
            download(ids[1], kind: .podcast)
        ]
        XCTAssertTrue(stored.isValid)
        XCTAssertEqual(stored.availableSongs(in: downloads).map(\.sourceID), [ids[0], ids[3]])
        let invalid = WatchPlaylist(id: "../other", name: "Playlist", songIDs: [ids[0]], updatedAt: Date())
        XCTAssertFalse(invalid.isValid)
    }

    func testPlaylistEditSkipsStoredAudioAndKeepsRemovalAndOrderIndependent() {
        let old = WatchPlaylist(id: UUID().uuidString, name: "Playlist",
                                songIDs: ["00000000001", "00000000002", "00000000003"], updatedAt: Date())
        let edit = WatchPlaylist(id: old.id, name: old.name,
                                 songIDs: ["00000000003", "00000000004", "00000000001", "00000000005"], updatedAt: Date())
        XCTAssertFalse(edit.hasSameContent(as: old))
        XCTAssertEqual(edit.additions(to: old, storedMusicIDs: ["00000000004"]), ["00000000005"])
        XCTAssertEqual(edit.additions(to: old, storedMusicIDs: ["00000000004", "00000000005"]), [])
        let empty = WatchPlaylist(id: old.id, name: old.name, songIDs: [], updatedAt: Date())
        XCTAssertTrue(empty.isValid)
        XCTAssertEqual(empty.additions(to: old, storedMusicIDs: []), [])
    }

    func testPlaylistProgressCountsSavedWaitingAndFailedSeparately() throws {
        let ids = ["00000000001", "00000000002", "00000000003", "00000000004"]
        let playlist = WatchPlaylist(id: UUID().uuidString, name: "Progress", songIDs: ids, updatedAt: Date(),
                                     pendingSongIDs: Array(ids.dropFirst()), failedSongIDs: [ids[3]])
        let restored = try JSONDecoder().decode(WatchPlaylist.self, from: JSONEncoder().encode(playlist))
        XCTAssertTrue(restored.isValid)
        XCTAssertEqual(restored.syncStatus(storedMusicIDs: [ids[0]]),
                       WatchPlaylistSyncStatus(total: 4, saved: 1, waiting: 2))
        XCTAssertEqual(restored.syncStatus(storedMusicIDs: [ids[0]], watchFailures: [ids[2]]).needsAttention, 2)
        XCTAssertEqual(restored.syncStatus(storedMusicIDs: Set(ids)).label, "同期完了")

        let old = WatchPlaylist(id: playlist.id, name: playlist.name, songIDs: ids, updatedAt: playlist.updatedAt)
        XCTAssertEqual(old.syncStatus(storedMusicIDs: [ids[0]]).waiting, 0)
        XCTAssertFalse(old.hasSameContent(as: playlist))
        XCTAssertEqual(old.additions(to: restored, storedMusicIDs: [ids[0], ids[1]]), [ids[2], ids[3]])
    }
}
