import XCTest
import AVFoundation
@testable import UTubeMusic

final class QueueOutlookTests: XCTestCase {
    func testUpNextFollowsRepeatAndShuffleAndNeverGuesses() {
        var queue = PlaybackQueue()
        XCTAssertNil(queue.upNext)
        queue.start(["a", "b", "c"], at: "b")
        XCTAssertEqual(queue.upNext, "c")
        queue.repeatMode = .one; XCTAssertEqual(queue.upNext, "b")
        queue.repeatMode = .off; queue.jump(to: "c")
        XCTAssertEqual(queue.current, "c"); XCTAssertNil(queue.upNext)
        queue.jump(to: "a"); XCTAssertEqual(queue.current, "c", "Only songs further down can be chosen")
        queue.repeatMode = .all; XCTAssertEqual(queue.upNext, "a")
        queue.start(["a", "b"], at: "a", shuffle: true)
        XCTAssertEqual(queue.upNext, "b")
        _ = queue.advance(automatically: true)
        XCTAssertNil(queue.upNext, "A new shuffled round is decided only when it starts")
    }
    func testLongTimesShowHours() {
        XCTAssertEqual(Song.clock(59), "0:59"); XCTAssertEqual(Song.clock(3599), "59:59")
        XCTAssertEqual(Song.clock(3600), "1:00:00"); XCTAssertEqual(Song.clock(7384), "2:03:04")
        XCTAssertEqual(Song.clock(.nan), "0:00")
    }
}

@MainActor
final class PlaybackContinuityTests: XCTestCase {
    private var asked: [String] = []
    private var probed = 0
    private var broken = Set<String>()
    private lazy var connection = Connection(watching: false)
    private var items: [AVPlayerItem] = []
    private var held: CheckedContinuation<Void, Never>?
    private var holdRequests = false

    private func response(_ id: String) throws -> EngineResponse {
        try JSONDecoder().decode(EngineResponse.self, from: Data("{\"ok\":true,\"url\":\"https://r1.googlevideo.com/\(id)\"}".utf8))
    }
    private func setup(_ count: Int) throws -> (LibraryStore, PlayerStore, [Song]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let library = LibraryStore(root: root)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "audio-fixtures", withExtension: "json"))
        let values = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: source))
        let audio = root.appendingPathComponent("audio.m4a")
        try XCTUnwrap(values["regular"].flatMap { Data(base64Encoded: $0) }).write(to: audio)
        let songs = (1...count).map { Song(id: String(format: "%011d", $0), title: "Track \($0)", artist: "Test", duration: 3) }
        try library.addOnline(songs, favorite: false, playlistID: library.createPlaylist("List"))
        let player = PlayerStore(library: library, connection: connection, introProbe: { [self] _, _ in probed += 1; return 0 }, request: { [self] request in
            let id = request["id"] ?? ""
            asked.append(id)
            if holdRequests { await withCheckedContinuation { held = $0 } }
            if !connection.online { throw AppFailure("No connection") }
            return try response(id)
        }, streamItem: { [self] url, _ in
            let item = AVPlayerItem(url: broken.contains(url.lastPathComponent) ? root.appendingPathComponent("missing.m4a") : audio)
            items.append(item)
            return item
        })
        return (library, player, songs)
    }
    private func wait(_ message: String, seconds: Double = 10, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), message)
    }

    func testNextSongIsLookedUpOnceBeforeThisOneEnds() async throws {
        let (_, player, songs) = try setup(2)
        defer { player.pause() }
        player.start(songs, at: songs[0])
        try await wait("The next song must be prepared while this one plays") { self.asked == songs.map(\.id) && self.probed == 2 }
        XCTAssertEqual(player.current?.id, songs[0].id)
        try await wait("The next song must follow by itself") { player.current?.id == songs[1].id && player.playing && player.elapsed > 0 }
        XCTAssertEqual(asked, songs.map(\.id)); XCTAssertEqual(probed, 2)
        XCTAssertNil(player.error)
    }
    func testBrokenSongIsRetriedOnceAndThenSkipped() async throws {
        let (_, player, songs) = try setup(3)
        defer { player.pause() }
        broken = [songs[1].id]
        player.start(songs, at: songs[0])
        try await wait("Music must continue after a broken song", seconds: 15) { player.current?.id == songs[2].id && player.playing }
        XCTAssertEqual(asked.filter { $0 == songs[1].id }.count, 2, "One new link, then the next song")
        XCTAssertTrue(try XCTUnwrap(player.error).contains(songs[1].title))
    }
    func testBrokenSongChosenByTheListenerStopsAndCanBeRetried() async throws {
        let (_, player, songs) = try setup(2)
        defer { player.pause() }
        broken = [songs[0].id]
        player.start(songs, at: songs[0])
        try await wait("A chosen song must report its problem") { player.error != nil }
        XCTAssertEqual(player.current?.id, songs[0].id); XCTAssertFalse(player.playing)
        XCTAssertEqual(player.playbackButtonLabel, "再生")
        broken = []; player.play()
        try await wait("Play must load the song again") { player.playing && player.elapsed > 0 }
        XCTAssertEqual(player.current?.id, songs[0].id)
    }
    func testPositionChosenDuringLookupIsUsedWhenSoundStarts() async throws {
        let (_, player, songs) = try setup(1)
        defer { player.pause() }
        holdRequests = true
        player.start(songs, at: songs[0])
        try await wait("Lookup must start") { self.held != nil }
        XCTAssertEqual(player.playbackButtonLabel, "一時停止")
        player.seek(1.5); XCTAssertEqual(player.elapsed, 1.5)
        held?.resume(); held = nil
        try await wait("Playback must start") { player.playing && !player.preparingStartPosition }
        XCTAssertGreaterThanOrEqual(player.elapsed, 1.49)
    }
    func testAnswerThatArrivesAfterPauseIsUsedByTheNextPlay() async throws {
        let (_, player, songs) = try setup(1)
        defer { player.pause() }
        holdRequests = true
        player.start(songs, at: songs[0])
        try await wait("Lookup must start") { self.held != nil }
        player.pause(); holdRequests = false
        held?.resume(); held = nil
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(player.playing, "A late answer must not start music")
        player.play()
        try await wait("Playback must start") { player.playing }
        XCTAssertEqual(asked, [songs[0].id])
    }
    func testWithoutAConnectionTheSongWaitsInsteadOfBeingSkipped() async throws {
        let (_, player, songs) = try setup(3)
        defer { player.pause() }
        player.start(songs, at: songs[0])
        try await wait("Playback must start") { player.playing }
        broken = [songs[1].id]; connection.update(false)
        try await wait("The problem must be reported") { player.error != nil }
        XCTAssertEqual(player.current?.id, songs[1].id); XCTAssertFalse(player.playing)
        XCTAssertTrue(try XCTUnwrap(player.error).contains("通信が切れている"))
        broken = []; connection.update(true); player.play()
        try await wait("Play must continue with this song") { player.playing && player.elapsed > 0 }
        XCTAssertEqual(player.current?.id, songs[1].id)
    }
    func testWithoutAConnectionSavedSongsStillFollow() async throws {
        let (library, player, songs) = try setup(3)
        defer { player.pause() }
        var saved = songs[2]; saved.fileName = "audio.m4a"
        try library.save(saved, playlistIDs: [])
        player.start(songs, at: songs[0])
        try await wait("Playback must start") { player.playing }
        broken = [songs[1].id]; connection.update(false)
        try await wait("The saved song must play", seconds: 15) { player.current?.id == songs[2].id && player.playing }
    }
    func testAStallLoadsMoreOfThisSongAndTheNext() async throws {
        let (_, player, songs) = try setup(2)
        defer { player.pause() }
        player.start(songs, at: songs[0])
        XCTAssertTrue(items.isEmpty)
        try await wait("Playback must start") { player.playing && self.items.count == 1 }
        XCTAssertEqual(items[0].preferredForwardBufferDuration, 8, "A song that may be skipped loads little")
        NotificationCenter.default.post(name: .AVPlayerItemPlaybackStalled, object: items[0])
        try await wait("A stall must load more") { self.items[0].preferredForwardBufferDuration == 180 }
        try await wait("The next song must load more too") { self.items.count == 2 && self.items[1].preferredForwardBufferDuration == 180 }
    }
    func testMusicContinuesAndKeepsItsPositionWithTheScreenOff() async throws {
        let (_, player, songs) = try setup(3)
        defer { player.pause() }
        player.start(songs, at: songs[0])
        try await wait("Playback must start") { player.playing && player.elapsed > 0 }
        player.setBackground(true)
        let before = player.elapsed
        try await wait("The position must still be followed") { player.elapsed > before + 0.4 }
        try await wait("The next song must follow by itself") { player.current?.id == songs[1].id && player.playing && player.elapsed > 0.4 }
        XCTAssertEqual(Array(asked.prefix(2)), songs.prefix(2).map(\.id))
        player.pause()
        let paused = player.elapsed
        player.setBackground(false)
        XCTAssertEqual(player.elapsed, paused, accuracy: 0.1, "The paused position must be exact")
        player.play()
        try await wait("The screen must follow again") { player.elapsed > paused + 0.4 || player.current?.id == songs[2].id }
        XCTAssertNil(player.error)
    }
    func testChoosingASongInTheQueueKeepsTheRestOfTheQueue() async throws {
        let (_, player, songs) = try setup(4)
        defer { player.pause() }
        player.start(songs, at: songs[0]); player.jump(to: songs[2].id)
        XCTAssertEqual(player.current?.id, songs[2].id); XCTAssertEqual(player.queue.upcoming, [songs[3].id])
        player.previous(); XCTAssertEqual(player.current?.id, songs[1].id)
    }
}

@MainActor
final class ListRegistrationTests: XCTestCase {
    func testWholeListIsRegisteredInOrderWithOneWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryStore(root: root), music = MusicService(library: library)
        try Data([1]).write(to: root.appendingPathComponent("saved.m4a"))
        let saved = Song(id: "00000000002", title: "Saved", artist: "Artist", duration: 3, fileName: "saved.m4a")
        try library.save(saved, playlistIDs: [])
        let list = try library.createPlaylist("Album")
        try library.setSourceOrder(["00000000001", saved.id, "00000000003"], sourceID: "MPREb_album", for: list)
        let before = try Data(contentsOf: root.appendingPathComponent("library.json"))
        let songs = ["00000000001", saved.id, "00000000003", "00000000001"].map { Song(id: $0, title: $0, artist: "Artist", duration: 3) }
        try library.addOnline(songs, favorite: true, playlistID: list)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("library.previous.json")), before, "Exactly one write")
        let reloaded = LibraryStore(root: root)
        XCTAssertEqual(reloaded.playlists.first?.songIDs, ["00000000001", saved.id, "00000000003"])
        XCTAssertEqual(reloaded.songs.count, 3); XCTAssertEqual(reloaded.favorites.count, 3)
        XCTAssertEqual(reloaded.song(saved.id)?.fileName, "saved.m4a"); XCTAssertNil(reloaded.song(saved.id)?.onlineOnly)
        XCTAssertEqual(reloaded.song("00000000003")?.onlineOnly, true)
        try music.saveCollection(songs, title: "Album", sourceID: "MPREb_album", favorite: false, download: false)
        XCTAssertTrue(music.jobs.isEmpty); XCTAssertEqual(library.playlists.count, 1)
        XCTAssertTrue(library.notice); library.message = "Problem"; XCTAssertFalse(library.notice)
        try library.delete(saved); XCTAssertNil(library.song(saved.id)); XCTAssertNotNil(library.song("00000000003"))
    }
}

final class EngineQueueTests: XCTestCase {
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        func add(_ value: String) { lock.lock(); values.append(value); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return values }
    }
    func testStartingASongDoesNotWaitForHomeAndRefreshReplacesTheCache() async throws {
        let calls = Calls(), gate = DispatchSemaphore(value: 0)
        let engine = PythonService(call: { text in
            calls.add(text)
            if text.contains("home"), calls.all.count == 1 { _ = gate.wait(timeout: .now() + 10) }
            return "{\"ok\":true,\"suggestions\":[\"\(calls.all.count)\"]}"
        })
        let home = Task { try await engine.request(["op": "home"]) }
        while calls.all.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        let started = Date()
        _ = try await engine.request(["op": "resolve", "id": "00000000001"])
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        gate.signal()
        let first = try await home.value.suggestions
        let cached = try await engine.request(["op": "home"]).suggestions
        XCTAssertEqual(first, cached); XCTAssertEqual(calls.all.count, 2)
        let fresh = try await engine.request(["op": "home", "refresh": "1"]).suggestions
        XCTAssertNotEqual(fresh, cached); XCTAssertEqual(calls.all.count, 3)
        XCTAssertFalse(calls.all.contains { $0.contains("refresh") })
        let replaced = try await engine.request(["op": "home"]).suggestions
        XCTAssertEqual(replaced, fresh); XCTAssertEqual(calls.all.count, 3)
    }
    func testSkippedSongsAreNotLookedUp() async throws {
        let calls = Calls(), gate = DispatchSemaphore(value: 0)
        let engine = PythonService(call: { text in
            calls.add(text)
            _ = gate.wait(timeout: .now() + 10)
            return "{\"ok\":true}"
        })
        let first = Task { try await engine.request(["op": "resolve", "id": "00000000001"]) }
        while calls.all.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        let skipped = Task { try await engine.request(["op": "resolve", "id": "00000000002"]) }
        try await Task.sleep(nanoseconds: 50_000_000)
        skipped.cancel(); gate.signal(); gate.signal()
        _ = try await first.value
        do { _ = try await skipped.value; XCTFail("A skipped song must not be looked up") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(calls.all.count, 1)
    }
}
