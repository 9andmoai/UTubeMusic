import XCTest
import AVFoundation
@testable import UTubeMusic

@MainActor
final class TalkTests: XCTestCase {
    private let talk = Song(id: "talk0000001", title: "Interview", artist: "Channel", duration: 3)
    private var broadcast: Song {
        var song = Song(id: "live0000001", title: "News", artist: "Station", duration: 0)
        song.live = true
        return song
    }
    private var asked: [[String: String]] = []
    private var onAir = true

    private func forgetTalks() {
        let keys = ["continuedEpisodes", "continuedEpisode"] + [talk.id, broadcast.id].flatMap { ["episode.position." + $0, "episode.finished." + $0] }
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
    }
    private func setup() throws -> (PlayerStore, [Song]) {
        forgetTalks()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let library = LibraryStore(root: root)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "audio-fixtures", withExtension: "json"))
        let values = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: source))
        let audio = root.appendingPathComponent("audio.m4a")
        try XCTUnwrap(values["regular"].flatMap { Data(base64Encoded: $0) }).write(to: audio)
        let songs = (1...3).map { Song(id: String(format: "%011d", $0), title: "Track \($0)", artist: "Test", duration: 3) }
        try library.addOnline(songs, favorite: false, playlistID: library.createPlaylist("List"))
        let player = PlayerStore(library: library, connection: Connection(watching: false), introProbe: { _, _ in 0 }, request: { [self] request in
            asked.append(request)
            let live = request["live"] == "1" && onAir
            return try JSONDecoder().decode(EngineResponse.self, from: Data("{\"ok\":true,\"url\":\"https://r1.googlevideo.com/audio\",\"live\":\(live)}".utf8))
        }, streamItem: { _, _ in AVPlayerItem(url: audio) })
        return (player, songs)
    }
    private func wait(_ message: String, seconds: Double = 10, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), message)
    }

    func testMusicWaitsWhileTalksPlayAndContinuesWhereItWas() async throws {
        let (player, songs) = try setup()
        defer { player.pause(); forgetTalks() }
        player.start(songs, at: songs[0]); player.toggleRepeat()
        try await wait("Music must start") { player.playing && player.elapsed > 0.3 }
        player.start([talk], at: talk, source: .podcast("Channel"))
        let parked = try XCTUnwrap(player.parkedMusic)
        XCTAssertEqual(parked.song.id, songs[0].id)
        XCTAssertEqual(player.queue.repeatMode, .off, "Repeating was chosen for the music, not for a talk")
        try await wait("The talk must start") { player.playing }
        player.start([broadcast], at: broadcast, source: .podcast("Station"))
        XCTAssertEqual(player.parkedMusic?.song.id, songs[0].id, "The next talk must not replace the music")
        player.returnToMusic()
        XCTAssertNil(player.parkedMusic); XCTAssertFalse(player.isLive)
        XCTAssertEqual(player.current?.id, songs[0].id)
        XCTAssertEqual(player.queue.upcoming, [songs[1].id, songs[2].id]); XCTAssertEqual(player.queue.repeatMode, .all)
        try await wait("Music must continue") { player.playing && !player.preparingStartPosition }
        XCTAssertGreaterThanOrEqual(player.elapsed, (parked.position ?? 0) - 0.05)
        player.start([talk], at: talk, source: .podcast("Channel"))
        player.start(songs, at: songs[1])
        XCTAssertNil(player.parkedMusic, "Choosing other music replaces the music that waited")
        XCTAssertEqual(player.queue.repeatMode, .all)
    }
    func testBroadcastHasNoLengthAndItsRecordingFollows() async throws {
        let (player, _) = try setup()
        defer { player.pause(); forgetTalks() }
        player.start([broadcast], at: broadcast, source: .podcast("Station"))
        try await wait("The broadcast must start") { player.playing && player.liveWindow != nil }
        XCTAssertEqual(asked.last?["live"], "1"); XCTAssertTrue(player.isLive); XCTAssertEqual(player.duration, 0)
        XCTAssertNil(player.parkedMusic)
        try await wait("The broadcast must be listed") { player.continuedEpisodes.first?.song.isLive == true }
        XCTAssertEqual(player.episodePosition(broadcast.id), 0, "A broadcast has no position to keep")
        player.seek(1); XCTAssertEqual(player.elapsed, 1, accuracy: 0.01)
        player.seek(-50); XCTAssertGreaterThanOrEqual(player.elapsed, 0)
        try await wait("The end must be quiet") { !player.playing && player.playbackButtonLabel == "再生" }
        XCTAssertNil(player.error); XCTAssertEqual(asked.count, 1)
        onAir = false; player.play()
        try await wait("The recording must play") { player.playing && self.asked.count == 2 && player.duration > 0 }
        XCTAssertFalse(player.isLive)
    }
    func testTalksHaveNoLyricsAndTheEpisodeOfAnOlderVersionIsKept() throws {
        forgetTalks()
        defer { forgetTalks() }
        let last = PlayerStore.ContinueEpisode(song: talk, show: "Channel")
        UserDefaults.standard.set(try JSONEncoder().encode(last), forKey: "continuedEpisode")
        UserDefaults.standard.set(65.0, forKey: "episode.position." + talk.id)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let player = PlayerStore(library: LibraryStore(root: root), request: { _ in throw CancellationError() })
        XCTAssertEqual(player.continuedEpisodes.map(\.show), ["Channel"])
        XCTAssertEqual(player.episodeLabel(talk), "続きから · 1:05")
        player.start([talk], at: talk, source: .podcast("Channel"))
        XCTAssertNil(player.lyricsSongID); player.pause()
    }
    func testSearchesAskForTheChosenKindAndTilesStayOutOfTheHistory() async throws {
        let suite = "talk-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let answer = try JSONDecoder().decode(EngineResponse.self, from: Data(#"{"ok":true,"has_more":true,"next_offset":20,"songs":[{"id":"live0000001","title":"News","artist":"Station","duration":0,"live":true}]}"#.utf8))
        var requests: [[String: String]] = []
        let state = TalkScreenState(search: SongSearchStore { requests.append($0); return answer }, history: SearchHistory(defaults: defaults, key: "talk"))
        await state.load()
        XCTAssertTrue(requests.isEmpty, "Opening the tab must not use any data")
        state.submit("ニュース", kind: "live", remember: false)
        await state.load(); await state.load()
        await state.search.loadMore()
        XCTAssertEqual(requests.map { $0["scope"] }, ["live", "live"]); XCTAssertEqual(requests.map { $0["offset"] }, ["0", "20"])
        XCTAssertEqual(state.search.results.first?.isLive, true); XCTAssertTrue(state.history.items.isEmpty)
        state.submit(" 落語 ", kind: "podcast"); await state.load()
        XCTAssertEqual(requests.count, 2, "Podcasts have their own search"); XCTAssertEqual(state.history.items, ["落語"])
        XCTAssertTrue(SearchHistory(defaults: defaults).items.isEmpty, "Music keeps its own history")
        state.submit(""); XCTAssertEqual(state.kind, "talk"); XCTAssertEqual(state.submitted, "")
        state.submit(kind: "live", remember: false); await state.load()
        XCTAssertEqual(state.kind, "live", "A kind can be chosen before anything is typed"); XCTAssertEqual(requests.count, 2)
        let music = SongSearchStore { requests.append($0); return answer }
        await music.search("Song")
        XCTAssertNil(requests.last?["scope"])
    }
    func testBroadcastSearchesAreSoonOutOfDate() async throws {
        var calls = 0, time = 0.0
        let engine = PythonService(call: { _ in calls += 1; return "{\"ok\":true,\"songs\":[]}" }, now: { time })
        for scope in ["live", "talk"] {
            _ = try await engine.request(["op": "search", "query": "News", "offset": "0", "scope": scope])
        }
        time = 130
        for scope in ["live", "talk"] {
            _ = try await engine.request(["op": "search", "query": "News", "offset": "0", "scope": scope])
        }
        XCTAssertEqual(calls, 3, "Only the broadcasts are asked for again")
    }
    func testSymbolsExist() {
        for name in ["radio", "radio.fill", "music.note.list", "newspaper.fill", "cloud.sun.fill", "sportscourt.fill", "bubble.left.and.bubble.right.fill",
                     "person.2.fill", "theatermasks.fill", "book.fill", "character.book.closed.fill", "forward.end.fill"] {
            XCTAssertNotNil(UIImage(systemName: name), name)
        }
    }
}
