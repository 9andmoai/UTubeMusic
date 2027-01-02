import XCTest
import AVFoundation
@testable import UTubeMusic

@MainActor
final class RadioTests: XCTestCase {
    private let station = FollowSource(id: "11111111-2222-3333-4444-555555555555", kind: "station", title: "Test FM", subtitle: "日本", thumbnail: nil,
                                       stream: "https://radio.example/live", homepage: "https://radio.example/")
    private var opened: [URL] = []
    private var told: [String] = []
    private var moved: URL?
    private var answers: [String] = []

    private func setup() throws -> (PlayerStore, [Song]) {
        for key in ["continuedEpisodes", "continuedEpisode"] { UserDefaults.standard.removeObject(forKey: key) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let library = LibraryStore(root: root)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
            for key in ["continuedEpisodes", "continuedEpisode"] { UserDefaults.standard.removeObject(forKey: key) }
        }
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "audio-fixtures", withExtension: "json"))
        let values = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: source))
        let audio = root.appendingPathComponent("audio.m4a")
        try XCTUnwrap(values["regular"].flatMap { Data(base64Encoded: $0) }).write(to: audio)
        let songs = (1...2).map { Song(id: String(format: "%011d", $0), title: "Track \($0)", artist: "Test", duration: 3) }
        try library.addOnline(songs, favorite: false, playlistID: library.createPlaylist("List"))
        let player = PlayerStore(library: library, connection: Connection(watching: false), introProbe: { _, _ in 0 }, request: { [self] _ in
            let answer = answers.isEmpty ? #"{"ok":true,"url":"https://r1.googlevideo.com/audio"}"# : answers.removeFirst()
            return try JSONDecoder().decode(EngineResponse.self, from: Data(answer.utf8))
        }, streamItem: { [self] url, _ in opened.append(url); return AVPlayerItem(url: audio) },
        stationAddress: { [self] id in told.append(id); return moved })
        return (player, songs)
    }
    private func wait(_ message: String, seconds: Double = 12, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), message)
    }

    // MARK: Playing

    func testStationPlaysWhileMusicWaitsAndPlayingAgainConnectsAnew() async throws {
        let (player, songs) = try setup()
        defer { player.pause() }
        player.start(songs, at: songs[0])
        try await wait("Music must start") { player.playing }
        let live = try XCTUnwrap(URL(string: "https://radio.example/live")), song = try XCTUnwrap(station.broadcast)
        player.start([song], at: song, source: .podcast(station.title))
        XCTAssertEqual(player.parkedMusic?.song.id, songs[0].id)
        try await wait("The station must start") { player.playing && !self.told.isEmpty }
        XCTAssertEqual(opened.last, live, "The address is known, so nothing is looked up first"); XCTAssertEqual(told, [station.id])
        XCTAssertTrue(player.isLive); XCTAssertEqual(player.duration, 0); XCTAssertNil(player.liveWindow, "A station keeps nothing to go back to")
        XCTAssertEqual(player.current?.show, station)
        let before = opened.count
        player.pause()
        XCTAssertFalse(player.playing); XCTAssertNil(player.error)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(opened.count, before, "A paused station must not use any data")
        player.play()
        try await wait("The station must connect again") { player.playing && self.opened.count == before + 1 }
        player.returnToMusic()
        XCTAssertEqual(player.current?.id, songs[0].id); XCTAssertNil(player.parkedMusic); XCTAssertFalse(player.isLive)
    }
    func testLostStationIsLookedUpOnceBeforeItIsReported() async throws {
        let (player, _) = try setup()
        defer { player.pause() }
        moved = URL(string: "https://radio.example/moved")
        let song = try XCTUnwrap(station.broadcast)
        player.start([song], at: song, source: .podcast(station.title))
        // The test sound ends after three seconds, like a connection that breaks.
        try await wait("The second end must be reported", seconds: 25) { player.error != nil }
        XCTAssertEqual(opened.map(\.lastPathComponent), ["live", "moved"])
        XCTAssertFalse(player.playing); XCTAssertEqual(player.error?.contains("Test FM"), true)
    }
    func testThePlayerKnowsWhichPageToOpen() async throws {
        let (player, songs) = try setup()
        defer { player.pause() }
        let answer = #"{"ok":true,"url":"https://r1.googlevideo.com/audio","song":{"id":"talk0000001","title":"Talk","artist":"Channel","duration":3,"show":{"id":"UCaaaaaaaaaaaaaaaaaaaaaa","kind":"channel","title":"Channel","subtitle":"","thumbnail":null}}}"#
        answers = [answer, answer, answer]
        let talk = Song(id: "talk0000001", title: "Talk", artist: "Channel", duration: 3)
        player.start([talk], at: talk, source: .podcast("Channel"))
        try await wait("An episode of an older version must learn its channel") { player.current?.show?.title == "Channel" }
        XCTAssertEqual(player.queuedSong(talk.id)?.show?.kind, "channel")
        var episode = talk
        episode.show = FollowSource(id: "MPSPPL12345", kind: "podcast", title: "Podcast", subtitle: "", thumbnail: nil)
        player.start([episode], at: episode, source: .podcast("Podcast"))
        try await wait("The episode must start") { player.playing }
        XCTAssertEqual(player.current?.show?.title, "Podcast", "The page it was chosen from counts more")
        player.start(songs, at: songs[0])
        try await wait("Music must start") { player.playing }
        XCTAssertNil(player.current?.show, "Music has no such page")
    }

    // MARK: Data

    func testOlderDataIsReadAndOldBannersAreFound() throws {
        let old = Data(#"{"id":"UCaaaaaaaaaaaaaaaaaaaaaa","kind":"publisher","title":"Station","subtitle":"","thumbnail":"https://yt3.googleusercontent.com/a=w1920-h800-p-l90-rj"}"#.utf8)
        var source = try JSONDecoder().decode(FollowSource.self, from: old)
        XCTAssertTrue(source.hasBanner); XCTAssertFalse(source.isStation); XCTAssertNil(source.broadcast); XCTAssertEqual(source.detail, "配信元")
        source.thumbnail = "https://yt3.googleusercontent.com/a=w544-h544-p-l90-rj"
        XCTAssertFalse(source.hasBanner)
        XCTAssertEqual(try JSONDecoder().decode(FollowSource.self, from: JSONEncoder().encode(station)), station)
        let song = try XCTUnwrap(station.broadcast)
        XCTAssertEqual(try JSONDecoder().decode(Song.self, from: JSONEncoder().encode(song)).station, station.address)
        XCTAssertEqual(song.artist, "日本"); XCTAssertEqual(station.introduction, "ラジオ局 · 日本"); XCTAssertEqual(source.introduction, "配信元")
        for stream in [nil, "", "http://radio.example/live", "file:///etc/hosts"] {
            var unsafe = station; unsafe.stream = stream
            XCTAssertNil(unsafe.broadcast, stream ?? "nil")
        }
    }
    func testChosenStationsCanAllBePlayed() {
        XCTAssertEqual(StationGroup.all.map(\.id), ["news", "local", "music", "world"])
        let stations = StationGroup.all.flatMap(\.stations)
        XCTAssertEqual(Set(stations.map(\.id)).count, stations.count); XCTAssertGreaterThan(stations.count, 40)
        for station in stations {
            XCTAssertNotNil(station.broadcast, station.title); XCTAssertNotNil(UUID(uuidString: station.id), station.title)
            XCTAssertNotNil(station.thumbnail, station.title); XCTAssertFalse(station.subtitle.isEmpty, station.title)
        }
        for group in StationGroup.all { XCTAssertNotNil(UIImage(systemName: group.symbol), group.symbol) }
        XCTAssertFalse(StationGroup.matching("ジャズ").isEmpty); XCTAssertFalse(StationGroup.matching("札幌").isEmpty)
        for kind in ["channel", "podcast", "station"] {
            XCTAssertNotNil(UIImage(systemName: FollowSource(id: "", kind: kind, title: "", subtitle: "").symbol), kind)
        }
    }

    // MARK: Search

    private func row(_ number: Int, _ name: String, url: String = "https://radio.example/", codec: String = "MP3", icon: String = "") -> String {
        let id = String(format: "00000000-0000-0000-0000-%012d", number)
        let address = url.hasSuffix("/") ? url + String(number) : url
        return "{\"stationuuid\":\"\(id)\",\"name\":\"\(name)\",\"url_resolved\":\"\(address)\",\"homepage\":\"\",\"favicon\":\"\(icon)\",\"countrycode\":\"JP\",\"codec\":\"\(codec)\"}"
    }
    func testDirectoryOffersOnlyStationsThatPlayAndMovesToAServerThatAnswers() async throws {
        let rows = [row(1, " Alpha FM ", icon: "https://radio.example/a.png"), row(2, "Alpha FM (128 kbps)"), row(3, "Ogg FM", codec: "OGG"), row(4, "Old FM", url: "http://radio.example/old"),
                    row(5, "Picture FM", codec: "AAC,H.264"), row(6, "Beta FM", codec: "AAC+", icon: "http://radio.example/b.png"), row(7, "Same address", url: "https://radio.example/1?x=1"), row(8, "")]
        let body = "[" + rows.joined(separator: ",") + "]"
        var requests: [URLRequest] = []
        let directory = RadioDirectory { request in
            requests.append(request)
            let url = try XCTUnwrap(request.url), works = url.host?.hasPrefix("de2") == true
            let answer = url.path.hasPrefix("/json/url/") ? #"{"ok":true,"url":"https://radio.example/now"}"# : body
            return (Data(answer.utf8), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: works ? 200 : 502, httpVersion: nil, headerFields: nil)))
        }
        let found = try await directory.search("  zzz  ")
        XCTAssertEqual(found.map(\.title), ["Alpha FM", "Beta FM"]); XCTAssertEqual(found.map(\.detail), ["日本", "日本"])
        XCTAssertEqual(found.map(\.thumbnail), ["https://radio.example/a.png", nil])
        XCTAssertEqual(requests.compactMap { $0.url?.host?.prefix(3) }, ["de1", "de2"])
        func value(_ name: String) -> String? {
            requests.last?.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems?.first { $0.name == name }?.value
        }
        XCTAssertEqual(value("name"), "zzz"); XCTAssertEqual(value("is_https"), "true")
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "User-Agent")?.hasPrefix("UTubeMusic/"), true)
        _ = try await directory.search("zzz")
        XCTAssertEqual(requests.count, 2, "The same words must not use any data again")
        let jazz = try await directory.search("ジャズ")
        XCTAssertEqual(requests.count, 3, "The server that answered is asked first"); XCTAssertEqual(value("tag"), "jazz"); XCTAssertNil(value("name"))
        XCTAssertEqual(jazz.prefix(1), StationGroup.matching("ジャズ").prefix(1)); XCTAssertEqual(jazz.suffix(2).map(\.title), ["Alpha FM", "Beta FM"])
        let present = await directory.listened(to: station.id)
        XCTAssertEqual(present?.absoluteString, "https://radio.example/now"); XCTAssertEqual(requests.last?.url?.path, "/json/url/" + station.id)
        let strange = await directory.listened(to: "../search")
        XCTAssertNil(strange); XCTAssertEqual(requests.count, 4)
    }
    func testChosenStationsAreFoundWithoutTheDirectory() async throws {
        var calls = 0
        let directory = RadioDirectory { _ in calls += 1; throw URLError(.notConnectedToInternet) }
        let found = try await directory.search("札幌")
        XCTAssertEqual(found, StationGroup.matching("札幌")); XCTAssertEqual(calls, 1, "Without a connection no other server helps")
        do { _ = try await directory.search("zzz"); XCTFail("Nothing was found") } catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
    }
    func testRadioTabAsksForStationsOnlyWhenTheyAreWanted() async throws {
        let answer = try JSONDecoder().decode(EngineResponse.self, from: Data(#"{"ok":true,"songs":[{"id":"talk0000001","title":"Talk","artist":"Channel","duration":3}]}"#.utf8))
        var videos = 0, words: [String] = [], fails = false
        let state = TalkScreenState(search: SongSearchStore { _ in
            videos += 1
            try await Task.sleep(nanoseconds: 100_000_000)
            return answer
        }, history: SearchHistory(key: "radio-tests"), findStations: { [station] text in
            words.append(text)
            if fails { throw AppFailure("No answer") }
            return [station]
        })
        await state.load()
        state.submit(kind: "station", remember: false); await state.load()
        XCTAssertTrue(words.isEmpty); XCTAssertEqual(videos, 0, "Opening the tab must not use any data")
        state.submit("jazz", kind: "station", remember: false); await state.load()
        XCTAssertEqual(state.stations, [station]); XCTAssertEqual(words, ["jazz"]); XCTAssertEqual(videos, 0); XCTAssertFalse(state.findingStations)
        state.submit("jazz", kind: "talk", remember: false); await state.load()
        XCTAssertEqual(state.stations, [station]); XCTAssertEqual(state.search.results.count, 1)
        state.submit("jazz", kind: "live", remember: false); await state.load()
        XCTAssertTrue(state.stations.isEmpty); XCTAssertEqual(words.count, 2)
        state.submit("https://youtu.be/talk0000001", kind: "talk", remember: false); await state.load()
        XCTAssertEqual(words.count, 2, "A link is not the name of a station")
        fails = true
        state.submit("rock", kind: "talk", remember: false); await state.load()
        XCTAssertNil(state.stationError, "The other results are still there"); XCTAssertEqual(state.search.results.count, 1)
        state.submit("rock", kind: "station", remember: false); await state.load()
        XCTAssertEqual(state.stationError, "No answer"); XCTAssertFalse(state.findingStations)
    }

    // MARK: Logos

    private func picture(_ width: Int, _ height: Int, draw: (CGContext) -> Void) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1; format.opaque = false
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).pngData { draw($0.cgContext) }
    }
    private func solid(_ width: Int, _ height: Int, _ color: UIColor) throws -> Data {
        try picture(width, height) { color.setFill(); $0.fill(CGRect(x: 0, y: 0, width: width, height: height)) }
    }
    private func color(_ image: UIImage, x: Int, y: Int) throws -> [Int] {
        var pixel = [UInt8](repeating: 0, count: 4)
        let source = try XCTUnwrap(image.cgImage)
        let context = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(source, in: CGRect(x: -x, y: y - source.height + 1, width: source.width, height: source.height))
        return pixel.prefix(3).map(Int.init)
    }
    func testEveryLogoBecomesAReadableSquare() throws {
        func tile(_ data: Data) throws -> UIImage { LogoTile.draw(try XCTUnwrap(LogoTile.read(data))) }
        let wide = try tile(solid(600, 200, UIColor(red: 0, green: 0, blue: 1, alpha: 1)))
        XCTAssertEqual(wide.size, CGSize(width: LogoTile.side, height: LogoTile.side))
        let corner = try color(wide, x: 5, y: 5)
        XCTAssertLessThan(corner[0], 40); XCTAssertGreaterThan(corner[2], 215, "The edge color continues above a wide logo")
        func mark(_ color: UIColor) throws -> Data { try picture(300, 300) { color.setFill(); $0.fill(CGRect(x: 75, y: 75, width: 150, height: 150)) } }
        XCTAssertGreaterThan(try color(tile(mark(.black)), x: 5, y: 5)[0], 240, "A dark mark needs a light background")
        XCTAssertLessThan(try color(tile(mark(.white)), x: 5, y: 5)[0], 80, "A white mark would be invisible on white")
        XCTAssertEqual(try XCTUnwrap(LogoTile.read(solid(1600, 1600, .red))).width, LogoTile.side, "A huge logo is read at the size it is shown")
        XCTAssertNil(LogoTile.read(Data("<svg/>".utf8)))
    }
    func testTinyLogosAreReplacedFromTheStationsOwnPage() async throws {
        let small = try solid(32, 32, .red), large = try solid(180, 180, .blue), photo = try solid(1200, 630, .green)
        var asked: [String] = [], pages = 0
        let logos = StationLogos(load: { url in
            asked.append(url.lastPathComponent)
            switch url.lastPathComponent { case "small.png": return small; case "touch.png": return large; case "photo.jpg": return photo; default: return nil }
        }, page: { url in
            pages += 1
            return (#"<link rel="icon" sizes="32x32" href="/small.png"><LINK href='/touch.png' rel='apple-touch-icon'><meta property="og:image" content="https://radio.example/photo.jpg">"#, url)
        })
        var source = station
        source.thumbnail = "https://radio.example/small.png"
        let found = await logos.image(for: source)
        let middle = try color(try XCTUnwrap(found), x: 220, y: 220)
        XCTAssertGreaterThan(middle[2], 215); XCTAssertEqual(asked, ["small.png", "touch.png"])
        _ = await logos.image(for: source)
        XCTAssertEqual(pages, 1, "A logo that was found is kept")
        var drawn = station
        drawn.thumbnail = "https://ui-avatars.com/api/?name=Test"; drawn.homepage = nil
        let nothing = await logos.image(for: drawn)
        XCTAssertNil(nothing); XCTAssertEqual(asked.count, 2)
        var unknown = station
        unknown.thumbnail = "https://radio.example/gone.png"; unknown.homepage = nil
        for _ in 0..<2 { _ = await logos.image(for: unknown) }
        XCTAssertEqual(asked.last, "gone.png"); XCTAssertEqual(asked.count, 3, "A missing logo is not looked for each time the row appears")
        drawn.thumbnail = "https://radio.example/touch.png"
        let listed = await logos.image(for: drawn)
        XCTAssertNotNil(listed); XCTAssertEqual(pages, 1, "A clear logo needs no page")
    }
    func testPagesNameTheirIconsInManyWays() throws {
        let page = try XCTUnwrap(URL(string: "https://radio.example/home/"))
        let text = #"<link rel="shortcut icon" href="/favicon.ico"><link rel="icon" sizes="192x192" href="big.png?a=1&amp;b=2"><link rel="apple-touch-icon" href="https://cdn.example/touch.png"><link rel="stylesheet" href="/a.css"><meta property="og:image" content="https://radio.example/api/nowplaying/1.jpg">"#
        XCTAssertEqual(StationLogos.pictures(in: text, at: page).map(\.absoluteString), ["https://radio.example/home/big.png?a=1&b=2", "https://cdn.example/touch.png"])
    }
}
