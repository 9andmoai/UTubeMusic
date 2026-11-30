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
}
