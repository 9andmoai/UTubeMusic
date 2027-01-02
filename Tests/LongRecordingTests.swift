import XCTest
import AVFoundation
@testable import UTubeMusic

@MainActor
final class LongRecordingTests: XCTestCase {
    private let usual = SoundPieces(url: "https://r1.googlevideo.com/usual", bitrate: 160000, codecs: "mp4a.40.2")
    private let light = SoundPieces(url: "https://r1.googlevideo.com/light", bitrate: 64000, codecs: "mp4a.40.5")
    private var asked: [[String: String]] = []
    private var opened: [URL] = []

    private func setup(piecesOpen: Bool = true) throws -> PlayerStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let library = LibraryStore(root: root)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "audio-fixtures", withExtension: "json"))
        let values = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: source))
        let audio = root.appendingPathComponent("audio.m4a")
        try XCTUnwrap(values["regular"].flatMap { Data(base64Encoded: $0) }).write(to: audio)
        return PlayerStore(library: library, connection: Connection(watching: false), introProbe: { _, _ in
            XCTFail("A long recording must not wait for a check of its silence"); return nil
        }, request: { [self] request in
            asked.append(request)
            return try JSONDecoder().decode(EngineResponse.self, from: Data(#"{"ok":true,"url":"https://r1.googlevideo.com/whole","pieces":[{"url":"https://r1.googlevideo.com/usual","bitrate":160000,"codecs":"mp4a.40.2"},{"url":"https://r1.googlevideo.com/light","bitrate":64000,"codecs":"mp4a.40.5"}]}"#.utf8))
        }, streamItem: { [self] url, _ in
            opened.append(url)
            return AVPlayerItem(url: piecesOpen || url.scheme == "https" ? audio : root.appendingPathComponent("missing.m4a"))
        })
    }
    private func wait(_ message: String, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(10)
        while !condition(), Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), message)
    }
    private func recording(_ seconds: Double = 9726) -> Song { Song(id: "long0000001", title: "Two hours", artist: "Test", duration: seconds) }

    func testTheListNamesBothQualities() throws {
        let list = try XCTUnwrap(SoundPiecesList([light, usual], lightFirst: false))
        XCTAssertEqual(list.text, """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=160000,CODECS="mp4a.40.2"
        https://r1.googlevideo.com/usual
        #EXT-X-STREAM-INF:BANDWIDTH=64000,CODECS="mp4a.40.5"
        https://r1.googlevideo.com/light

        """)
        let weak = try XCTUnwrap(SoundPiecesList([usual, light], lightFirst: true))
        XCTAssertLessThan(try XCTUnwrap(weak.text.range(of: "light")).lowerBound, try XCTUnwrap(weak.text.range(of: "usual")).lowerBound)
        XCTAssertNil(SoundPiecesList([], lightFirst: false))
        for url in ["http://r1.googlevideo.com/a", "https://evil.example/a", "https://r1.googlevideo.com/a\n#EXT"] {
            XCTAssertNil(SoundPiecesList([SoundPieces(url: url, bitrate: 1, codecs: "mp4a.40.2")], lightFirst: false), url)
        }
    }
    func testIOSReadsTheListMadeOnThePhone() async throws {
        let list = try XCTUnwrap(SoundPiecesList([usual, light], lightFirst: false))
        let asset = AVURLAsset(url: list.address)
        let item = AVPlayerItem(asset: asset)
        list.attach(to: item)
        do {
            _ = try await asset.load(.variants)
        } catch {
            // These addresses do not exist, so iOS stops there. A list it cannot read would be an error of AVFoundation.
            XCTAssertEqual((error as NSError).domain, NSURLErrorDomain, "\(error)")
        }
    }
    func testIOSBeginsWithTheFirstQualityOfTheList() async throws {
        for lightFirst in [false, true] {
            let list = try XCTUnwrap(SoundPiecesList([usual, light], lightFirst: lightFirst))
            let reader = ListReader(list)
            let asset = AVURLAsset(url: list.address)
            asset.resourceLoader.setDelegate(reader, queue: .main)
            _ = try? await asset.load(.variants)
            XCTAssertEqual(reader.asked.first, lightFirst ? "light" : "usual")
        }
    }
    func testLongRecordingsPlayInPiecesAndSongsAsOneFile() async throws {
        let player = try setup()
        defer { player.pause() }
        player.start([recording()], at: recording(), source: .search)
        try await wait("The recording must start") { player.playing }
        XCTAssertEqual(asked.last?["pieces"], "1"); XCTAssertEqual(opened.map(\.scheme), ["utubemusic-pieces"])
        player.start([recording()], at: recording(), source: .podcast("Talk"))
        try await wait("The talk must start") { player.playing && self.opened.count == 2 }
        XCTAssertEqual(opened.last?.scheme, "utubemusic-pieces")
    }
    func testSongsAskForNoPieces() async throws {
        let player = try setup()
        defer { player.pause() }
        player.autoSkipIntro = false
        defer { player.autoSkipIntro = true }
        player.start([recording(240)], at: recording(240), source: .search)
        try await wait("The song must be looked up") { !self.asked.isEmpty }
        XCTAssertNil(asked.last?["pieces"])
    }
    func testWithoutUsablePiecesTheWholeFilePlays() async throws {
        let player = try setup(piecesOpen: false)
        defer { player.pause() }
        player.start([recording()], at: recording(), source: .search)
        try await wait("The whole file must take over") { player.playing && self.opened.count == 2 }
        XCTAssertEqual(opened.map(\.scheme), ["utubemusic-pieces", "https"]); XCTAssertNil(player.error)
    }
    func testALargeListGetsMoreTimeBeforeGivingUp() {
        var monitor = PlaybackProgress()
        func observe(_ now: Double, _ patience: Double) -> PlaybackProgress.Action {
            monitor.observe(position: 0, endpoint: 9726, loaded: 0, now: now, wantsPlayback: true, recoveries: 0, patience: patience)
        }
        _ = observe(0, 30)
        XCTAssertEqual(observe(20, 30), .none); XCTAssertEqual(observe(20, 12), .recover); XCTAssertEqual(observe(31, 30), .recover)
    }
    func testSkippingInATalkStaysInsideIt() async throws {
        let player = try setup()
        defer { player.pause() }
        player.start([recording()], at: recording(), source: .podcast("Talk"))
        try await wait("The talk must start") { player.playing && player.duration > 0 }
        player.skip(-15); XCTAssertEqual(player.elapsed, 0, accuracy: 0.01)
        player.pause(); player.skip(1); XCTAssertEqual(player.elapsed, 1, accuracy: 0.5)
        for name in ["gobackward.15", "goforward.30"] { XCTAssertNotNil(UIImage(systemName: name), name) }
    }
}

/// Answers for the two qualities as well, so that nothing leaves the phone.
private final class ListReader: NSObject, AVAssetResourceLoaderDelegate {
    private let list: String
    private(set) var asked: [String] = []
    init(_ list: SoundPiecesList) {
        self.list = list.text.replacingOccurrences(of: "https://r1.googlevideo.com/", with: "utubemusic-pieces://sound/")
    }
    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        let name = request.request.url?.lastPathComponent ?? ""
        if name != "list.m3u8" { asked.append(name) }
        let data = Data((name == "list.m3u8" ? list : "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:5\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXTINF:5.0,\nutubemusic-pieces://sound/piece.ts\n#EXT-X-ENDLIST\n").utf8)
        if let information = request.contentInformationRequest {
            information.contentType = "public.m3u-playlist"
            information.contentLength = Int64(data.count)
            information.isByteRangeAccessSupported = true
        }
        if let wanted = request.dataRequest {
            let start = min(max(0, Int(wanted.requestedOffset)), data.count)
            let end = wanted.requestsAllDataToEndOfResource ? data.count : min(start + wanted.requestedLength, data.count)
            wanted.respond(with: data.subdata(in: start..<end))
        }
        request.finishLoading()
        return true
    }
}
