import XCTest
import SwiftUI
import AVFoundation
@testable import UTubeMusic

@MainActor
final class ScreenCaptureTests: XCTestCase {
    func testKeyboardHidesChromeExpandsSuggestionsAndRestoresPlaybackControls() async throws {
        let (library, player, music, song) = try playableLibrary()
        defer { player.pause() }
        let response = try JSONDecoder().decode(EngineResponse.self, from: Data(#"{"ok":true,"suggestions":["安室奈美恵","安室奈美恵 Love Story","安室奈美恵 CAN YOU CELEBRATE?","安室奈美恵 Hero"]}"#.utf8))
        let empty = try JSONDecoder().decode(EngineResponse.self, from: Data(#"{"ok":true,"songs":[]}"#.utf8))
        let state = SearchScreenState(suggestionRequest: { _ in response }, search: SongSearchStore { _ in empty })
        var frames: [String: CGRect] = [:]
        let view = RootView(initialTab: 1, searchState: state)
            .environmentObject(library).environmentObject(player).environmentObject(music)
            .onPreferenceChange(PlayerLayoutFrames.self) { frames = $0 }
        try await render(view, name: "native-search-restored", prepare: { window in
            XCTAssertGreaterThan(frames["chrome"]?.height ?? 0, 100)
            let ready = Date().addingTimeInterval(4)
            while !player.playing && Date() < ready { try await Task.sleep(nanoseconds: 50_000_000) }
            XCTAssertTrue(player.playing)
            func fields(_ view: UIView) -> [UITextField] {
                (view as? UITextField).map { [$0] } ?? view.subviews.flatMap(fields)
            }
            let field = try XCTUnwrap(fields(window).first)
            XCTAssertTrue(field.becomeFirstResponder())
            state.query = "安室"
            let deadline = Date().addingTimeInterval(4)
            while frames["suggestion-安室奈美恵"] == nil && Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
            window.layoutIfNeeded()
            XCTAssertNil(frames["chrome"], "Typing must remove both navigation and mini player from layout")
            let row = try XCTUnwrap(frames["suggestion-安室奈美恵"])
            let third = try XCTUnwrap(frames["suggestion-安室奈美恵 CAN YOU CELEBRATE?"])
            let content = try XCTUnwrap(frames["content"])
            XCTAssertGreaterThanOrEqual(row.width, 340); XCTAssertGreaterThanOrEqual(row.height, 55)
            XCTAssertLessThan(third.maxY, content.maxY, "At least the first three full-width choices must be visible")
            XCTAssertEqual(player.current?.id, song.id); XCTAssertTrue(player.playing, "Hiding controls must not stop music")
            self.capture(window, name: "native-search-keyboard", keyboard: true)
            window.endEditing(true)
            let restore = Date().addingTimeInterval(3)
            while frames["chrome"] == nil && Date() < restore { try await Task.sleep(nanoseconds: 50_000_000) }
            XCTAssertGreaterThan(frames["chrome"]?.height ?? 0, 100)
            XCTAssertEqual(state.query, "安室"); XCTAssertEqual(player.current?.id, song.id)
        })
    }
    func testCaptureSyncedLyrics() async throws {
        let (library, player, music, song) = try playableLibrary()
        defer { player.pause() }
        let fixture = Song(id: "01234567890", title: "Midnight Signals", artist: "UTube Music Demo", duration: song.duration, fileName: song.fileName, audioTimingVersion: 1)
        try library.save(fixture, playlistIDs: [])
        player.start([fixture], at: fixture)
        let response = try JSONDecoder().decode(EngineResponse.self, from: Data(#"{"ok":true,"lyrics":{"source":"画面確認用の歌詞","lines":[{"text":"夜の街に灯がともる","start":0,"end":5},{"text":"窓の向こうを見上げて","start":5,"end":10},{"text":"新しい風を待つ","start":10,"end":13},{"text":"静かな空へ手を伸ばす","start":16,"end":19},{"text":"朝が来るまで歩いていこう","start":19,"end":23}]}}"#.utf8))
        let lyrics = try XCTUnwrap(response.lyrics)
        XCTAssertEqual(lyrics.activeLine(at: 10), 2)
        XCTAssertNil(lyrics.activeLine(at: 14))
        XCTAssertEqual(lyrics.activeLine(at: 5), 1)
        var requests: [String] = []
        let store = LyricsStore { request in
            requests.append(request["id"] ?? "")
            return response
        }
        let view = NowPlayingView(lyrics: store).environmentObject(library).environmentObject(player).environmentObject(music)
        try await render(view, name: "native-inline-lyrics", scrollToBottom: true, prepare: { _ in
            player.pause()
            player.seek(11)
            try await Task.sleep(nanoseconds: 450_000_000)
            XCTAssertEqual(lyrics.activeLine(at: player.elapsed), 2)
            guard case .loaded = store.state(for: fixture.id) else { return XCTFail("Inline lyrics must load without opening full screen") }
        })
        try await render(LyricsView(lyrics: store).environmentObject(library).environmentObject(player).environmentObject(music),
                         name: "native-lyrics")
        XCTAssertEqual(requests, [fixture.id], "Inline and full-screen lyrics should share one request")
    }
    func testCaptureIntroSkip() async throws {
        let (library, player, music, song) = try playableLibrary()
        defer { player.pause() }
        try library.setIntroSkip(song.id, seconds: 1)
        try await render(IntroSkipSheet(song: library.song(song.id)!).environmentObject(library).environmentObject(player).environmentObject(music), name: "native-intro-skip")
    }
    func testCaptureLoudnessSettings() async throws {
        let (library, player, music, _) = try playableLibrary()
        defer { player.pause() }
        try await render(SettingsView().environmentObject(library).environmentObject(player).environmentObject(music), name: "native-settings")
    }
    func testCaptureBulkDownloadSelection() async throws {
        let (library, player, music, old) = try playableLibrary()
        defer { player.pause() }
        let ids = ["00000000001", "00000000002", "00000000003"]
        for (index, id) in ids.enumerated() {
            try library.save(Song(id: id, title: "お気に入りの曲 \(index + 1)", artist: "画面確認用", duration: old.duration, fileName: old.fileName, favorite: true), playlistIDs: [])
        }
        try await render(NavigationStack { LibraryView(initialFilter: 3, initialSelection: true, initialSelectedIDs: Set(ids.prefix(2))) }
            .environmentObject(library).environmentObject(player).environmentObject(music), name: "native-download-selection")
    }
    func testCaptureDownloadedLibrary() async throws {
        let (library, player, music, _) = try playableLibrary()
        defer { player.pause() }
        try await render(NavigationStack { LibraryView(initialFilter: 3) }.environmentObject(library).environmentObject(player).environmentObject(music), name: "native-download-library")
    }
    func testCaptureDownloadRemovalMenu() async throws {
        let (library, player, music, old) = try playableLibrary()
        defer { player.pause() }
        let song = Song(id: "00000000001", title: old.title, artist: old.artist, duration: old.duration,
                        fileName: old.fileName, favorite: true)
        try library.save(song, playlistIDs: [])
        try await render(SongActionsSheet(song: song).environmentObject(library).environmentObject(player).environmentObject(music), name: "native-download-menu")
    }
    private func render<V: View>(_ view: V, name: String, scrollToBottom: Bool = false, prepare: ((UIWindow) async throws -> Void)? = nil, inspect: ((UIWindow) -> Void)? = nil) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844) // iPhone 14 viewport.
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = UIHostingController(rootView: view.preferredColorScheme(.dark).tint(Palette.accent))
        window.makeKeyAndVisible()
        defer { window.endEditing(true); window.isHidden = true; previous?.makeKey() }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        window.layoutIfNeeded()
        try await prepare?(window)
        window.layoutIfNeeded()
        if scrollToBottom {
            func scrolls(_ view: UIView) -> [UIScrollView] {
                let own = (view as? UIScrollView).map { [$0] } ?? []
                return own + view.subviews.flatMap(scrolls)
            }
            let candidates = scrolls(window).filter { $0.isScrollEnabled && !$0.isHidden && $0.contentSize.height > $0.bounds.height + 20 && $0.contentSize.width <= $0.bounds.width + 2 }
            for scroll in candidates { print("Scroll candidate:", type(of: scroll), scroll.accessibilityIdentifier ?? "nil", scroll.bounds, scroll.contentSize) }
            let scroll = try XCTUnwrap(candidates.last(where: { $0.accessibilityIdentifier == "search-scroll" }) ?? candidates.last)
            for _ in 0..<3 {
                window.layoutIfNeeded()
                let end = max(-scroll.adjustedContentInset.top, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                scroll.setContentOffset(CGPoint(x: 0, y: end), animated: false)
                try await Task.sleep(nanoseconds: 250_000_000)
            }
            window.layoutIfNeeded()
            print("Scrolled to:", scroll.contentOffset, "size:", scroll.contentSize, "viewport:", scroll.bounds.size)
            XCTAssertGreaterThan(scroll.contentOffset.y, 0, "The actual search scroll view must move")
        }
        inspect?(window)
        capture(window, name: name)
    }
    private func capture(_ window: UIWindow, name: String, keyboard: Bool = false) {
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
        let image = renderer.image { context in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            if keyboard, let scene = window.windowScene {
                for overlay in scene.windows.filter({ $0 !== window && !$0.isHidden && $0.windowLevel > window.windowLevel }).sorted(by: { $0.windowLevel < $1.windowLevel }) {
                    context.cgContext.saveGState()
                    let origin = overlay.convert(CGPoint.zero, to: window)
                    context.cgContext.translateBy(x: origin.x, y: origin.y)
                    overlay.drawHierarchy(in: overlay.bounds, afterScreenUpdates: true)
                    context.cgContext.restoreGState()
                }
            }
        }
        XCTAssertGreaterThan(image.size.width, 300)
        let attachment = XCTAttachment(image: image)
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
    private func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    func testCaptureNativeHome() async throws {
        let library = LibraryStore(root: try root())
        let player = PlayerStore(library: library, introProbe: { _, _ in nil })
        let music = MusicService(library: library)
        let catalog = CatalogStore { _ in
            let data = Data(#"{"ok":true,"sections":[{"id":"public","title":"見つけるプレイリスト","items":[{"id":"PLpreview01","kind":"playlist","title":"Chill & Relax","subtitle":"画面確認用","thumbnail":null},{"id":"MPREb_preview","kind":"album","title":"Piano Collection","subtitle":"画面確認用","thumbnail":null}]}]}"#.utf8)
            return try JSONDecoder().decode(EngineResponse.self, from: data)
        }
        try await render(RootView(homeCatalog: catalog).environmentObject(library).environmentObject(player).environmentObject(music), name: "native-home")
    }
    /// Music waits while a broadcast plays from a local file.
    private func talkingPlayer() async throws -> (LibraryStore, PlayerStore, MusicService, Song) {
        let (library, old, music, song) = try playableLibrary()
        old.pause()
        let keys = ["continuedEpisodes", "continuedEpisode"]
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
        addTeardownBlock { for key in keys { UserDefaults.standard.removeObject(forKey: key) } }
        let audio = try XCTUnwrap(library.file(song.fileName))
        let response = try JSONDecoder().decode(EngineResponse.self, from: Data(#"{"ok":true,"url":"https://r1.googlevideo.com/live","live":true}"#.utf8))
        let player = PlayerStore(library: library, introProbe: { _, _ in nil }, request: { _ in response }, streamItem: { _, _ in AVPlayerItem(url: audio) })
        player.start([song], at: song)
        var broadcast = Song(id: "live0000001", title: "【ライブ】最新ニュースを24時間配信中", artist: "画面確認用ニュース", duration: 0)
        broadcast.live = true
        player.start([broadcast], at: broadcast, source: .podcast(broadcast.artist))
        let ready = Date().addingTimeInterval(5)
        while !(player.playing && !player.continuedEpisodes.isEmpty), Date() < ready { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertTrue(player.isLive); XCTAssertNotNil(player.parkedMusic)
        return (library, player, music, song)
    }
    func testCaptureTalkTabAndReturnToMusic() async throws {
        let (library, player, music, song) = try await talkingPlayer()
        defer { player.pause() }
        try library.toggleFollow(FollowSource(id: "MPSPPLpreview", kind: "publisher", title: "朝の歴史ラジオ", subtitle: "画面確認用", thumbnail: nil))
        try library.toggleFollow(FollowSource(id: "preview-station", kind: "station", title: "みなと町FM", subtitle: "画面確認用", thumbnail: nil, stream: "https://radio.example/live"))
        let state = TalkScreenState(search: SongSearchStore { _ in throw AppFailure("Opening the tab must not search") })
        var frames: [String: CGRect] = [:]
        try await render(RootView(initialTab: 3, talkState: state).environmentObject(library).environmentObject(player).environmentObject(music)
            .onPreferenceChange(PlayerLayoutFrames.self) { frames = $0 }, name: "native-talk")
        XCTAssertGreaterThan(frames["chrome"]?.height ?? 0, 100)
        player.returnToMusic()
        XCTAssertEqual(player.current?.id, song.id); XCTAssertNil(player.parkedMusic)
    }
    func testCaptureTalkTabBeforeAnythingWasHeard() async throws {
        for key in ["continuedEpisodes", "continuedEpisode"] { UserDefaults.standard.removeObject(forKey: key) }
        let library = LibraryStore(root: try root())
        let player = PlayerStore(library: library, introProbe: { _, _ in nil })
        let music = MusicService(library: library)
        let state = TalkScreenState(search: SongSearchStore { _ in throw AppFailure("Opening the tab must not search") })
        try await render(RootView(initialTab: 3, talkState: state).environmentObject(library).environmentObject(player).environmentObject(music), name: "native-talk-start")
        XCTAssertNil(state.search.error)
    }
    func testCaptureTalkResults() async throws {
        let (library, player, music, _) = try await talkingPlayer()
        defer { player.pause() }
        let response = try JSONDecoder().decode(EngineResponse.self, from: Data(#"{"ok":true,"songs":[{"id":"live0000002","title":"駅伝を一緒に応援するライブ","artist":"画面確認用スポーツ","duration":0,"live":true},{"id":"talk0000002","title":"監督が語る、チーム作りの10年","artist":"画面確認用インタビュー","duration":4210},{"id":"talk0000003","title":"名作落語を聴く夜","artist":"画面確認用寄席","duration":9726}]}"#.utf8))
        let state = TalkScreenState(search: SongSearchStore { _ in response }, history: SearchHistory(key: "talk-capture"), findStations: { _ in [] })
        state.submit("駅伝", remember: false)
        try await render(RootView(initialTab: 3, talkState: state).environmentObject(library).environmentObject(player).environmentObject(music), name: "native-results-talk")
        XCTAssertEqual(state.search.results.count, 3)
    }
    func testCaptureLivePlayer() async throws {
        let (library, player, music, _) = try await talkingPlayer()
        defer { player.pause() }
        try await render(NowPlayingView().environmentObject(library).environmentObject(player).environmentObject(music), name: "native-live")
    }
    func testCapturePodcastPlayer() async throws {
        let (library, player, music, song) = try playableLibrary()
        defer { player.pause() }
        var episode = song
        episode.show = FollowSource(id: "MPSPPLpreview", kind: "podcast", title: "画面確認用の番組", subtitle: "", thumbnail: nil)
        player.start([episode], at: episode, source: .podcast("画面確認用の番組"))
        XCTAssertNotNil(player.current?.show)
        try await render(NowPlayingView().environmentObject(library).environmentObject(player).environmentObject(music), name: "native-podcast")
    }
    // MARK: Radio, with real stations and channels, because their pictures are part of the design

    private func feeds() throws -> [String: EngineResponse] {
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "radio-fixtures", withExtension: "json"))
        return try JSONDecoder().decode([String: EngineResponse].self, from: Data(contentsOf: source))
    }
    private func station(_ title: String) throws -> FollowSource {
        try XCTUnwrap(StationGroup.all.flatMap(\.stations).first { $0.title == title })
    }
    /// The pictures come from the internet. Read them first, so that the screen has them at once.
    private func readPictures(_ sources: [FollowSource], of songs: [Song] = []) async {
        let addresses = (sources.filter { !$0.isStation }.map(\.thumbnail) + songs.map(\.thumbnail)).compactMap { $0.flatMap(URL.init(string:)) }
        await withTaskGroup(of: Void.self) { group in
            for source in sources where source.isStation { group.addTask { _ = await StationLogos.shared.image(for: source) } }
            for address in addresses { group.addTask { _ = await ArtworkCache.shared.data(for: address) } }
        }
    }
    private func listeningPlayer(_ station: FollowSource) async throws -> (LibraryStore, PlayerStore, MusicService) {
        let (library, old, music, song) = try playableLibrary()
        old.pause()
        let keys = ["continuedEpisodes", "continuedEpisode"]
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
        addTeardownBlock { for key in keys { UserDefaults.standard.removeObject(forKey: key) } }
        let audio = try XCTUnwrap(library.file(song.fileName))
        let player = PlayerStore(library: library, introProbe: { _, _ in nil }, request: { _ in throw AppFailure("A station needs no lookup") },
                                 streamItem: { _, _ in AVPlayerItem(url: audio) }, stationAddress: { _ in nil })
        player.start([song], at: song)
        let broadcast = try XCTUnwrap(station.broadcast)
        player.start([broadcast], at: broadcast, source: .podcast(station.title))
        let ready = Date().addingTimeInterval(5)
        while !(player.playing && !player.continuedEpisodes.isEmpty), Date() < ready { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertTrue(player.playing); XCTAssertNotNil(player.parkedMusic)
        return (library, player, music)
    }
    private func followEverything(_ library: LibraryStore) async throws {
        let feeds = try self.feeds()
        let sources = [try station("湘南ビーチFM"), try XCTUnwrap(feeds["channel"]?.follow), try XCTUnwrap(feeds["podcast"]?.follow), try station("KEXP")]
        for source in sources { try library.toggleFollow(source) }
        await readPictures(sources)
    }
    func testCaptureRadioTab() async throws {
        let (library, player, music) = try await listeningPlayer(try station("湘南ビーチFM"))
        defer { player.pause() }
        try await followEverything(library)
        let state = TalkScreenState(search: SongSearchStore { _ in throw AppFailure("Opening the tab must not search") }, findStations: { _ in throw AppFailure("Opening the tab must not search") })
        let view = RootView(initialTab: 3, talkState: state).environmentObject(library).environmentObject(player).environmentObject(music)
        try await render(view, name: "native-radio")
        try await render(view, name: "native-radio-bottom", scrollToBottom: true)
    }
    func testCaptureStationList() async throws {
        let group = try XCTUnwrap(StationGroup.all.first { $0.id == "local" })
        let (library, player, music) = try await listeningPlayer(group.stations[1])
        defer { player.pause() }
        await readPictures(group.stations)
        try await render(NavigationStack { StationGroupView(group: group) }.environmentObject(library).environmentObject(player).environmentObject(music), name: "native-stations")
    }
    /// Every chosen logo at once, to look for one that is cut off, blurred or missing.
    func testCaptureEveryLogo() async throws {
        let stations = StationGroup.all.flatMap(\.stations)
        await readPictures(stations)
        for station in stations {
            let logo = await StationLogos.shared.image(for: station)
            if logo == nil { print("Missing logo:", station.title) }
        }
        let grid = LazyVGrid(columns: Array(repeating: GridItem(.fixed(56), spacing: 6), count: 6), spacing: 6) {
            ForEach(stations) { StationArtwork(source: $0, size: 56).clipShape(RoundedRectangle(cornerRadius: 10)) }
        }.padding(.vertical, 60).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).background(Palette.background)
        try await render(grid, name: "native-logos")
    }
    func testCaptureStationPlayerAndItsPage() async throws {
        let station = try self.station("湘南ビーチFM")
        let (library, player, music) = try await listeningPlayer(station)
        defer { player.pause() }
        await readPictures([station])
        try await render(NowPlayingView().environmentObject(library).environmentObject(player).environmentObject(music), name: "native-station-player")
        let page = FollowPage(source: station, request: { _ in throw AppFailure("A station has no list to read") })
        try await render(page.environmentObject(library).environmentObject(player).environmentObject(music), name: "native-station-page")
    }
    func testCaptureChannelAndPodcastPages() async throws {
        let (library, player, music, _) = try playableLibrary()
        defer { player.pause() }
        for (name, feed) in try feeds() {
            let source = try XCTUnwrap(feed.follow)
            await readPictures([source], of: (feed.songs ?? []).map(\.song))
            if name == "channel" { try library.toggleFollow(source) }
            let page = FollowPage(source: source, request: { values in
                XCTAssertEqual(values["kind"], source.kind)
                return feed
            })
            try await render(page.environmentObject(library).environmentObject(player).environmentObject(music), name: "native-\(name)-page")
        }
    }
    func testCaptureRadioResults() async throws {
        let (library, player, music) = try await listeningPlayer(try station("湘南ビーチFM"))
        defer { player.pause() }
        let feed = try XCTUnwrap(feeds()["channel"]), stations = StationGroup.matching("ニュース") + (StationGroup.all.first?.stations ?? [])
        await readPictures(Array(stations.prefix(3)), of: (feed.songs ?? []).map(\.song))
        let state = TalkScreenState(search: SongSearchStore { _ in try await Task.sleep(nanoseconds: 100_000_000); return feed }, history: SearchHistory(key: "radio-capture"), findStations: { _ in stations })
        state.submit("ニュース", remember: false)
        try await render(RootView(initialTab: 3, talkState: state).environmentObject(library).environmentObject(player).environmentObject(music), name: "native-results-radio")
        XCTAssertFalse(state.stations.isEmpty); XCTAssertFalse(state.search.results.isEmpty)
    }
    func testCaptureTheWayFromMusicToRadio() async throws {
        let (library, player, music, _) = try playableLibrary()
        defer { player.pause() }
        let response = try JSONDecoder().decode(EngineResponse.self, from: Data(#"{"ok":true,"suggestions":["安室奈美恵","安室奈美恵 Love Story","安室奈美恵 Hero"]}"#.utf8))
        let empty = try JSONDecoder().decode(EngineResponse.self, from: Data(#"{"ok":true,"songs":[]}"#.utf8))
        let state = SearchScreenState(suggestionRequest: { _ in response }, search: SongSearchStore { _ in empty })
        try await render(RootView(initialTab: 1, searchState: state).environmentObject(library).environmentObject(player).environmentObject(music), name: "native-search-radio", prepare: { window in
            func fields(_ view: UIView) -> [UITextField] { (view as? UITextField).map { [$0] } ?? view.subviews.flatMap(fields) }
            XCTAssertTrue(try XCTUnwrap(fields(window).first).becomeFirstResponder())
            state.query = "安室"
            try await Task.sleep(nanoseconds: 2_000_000_000)
        })
    }
    func testCaptureSavedSongs() async throws {
        let (library, player, music, _) = try playableLibrary()
        defer { player.pause() }
        try await render(NavigationStack { CollectionView() }.environmentObject(library).environmentObject(player).environmentObject(music), name: "native-saved-songs")
    }
    func testCaptureNativePlayer() async throws {
        let library = LibraryStore(root: try root())
        let url = library.root.appendingPathComponent("preview-silence.wav")
        do {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 22050, channels: 1))
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 22050))
            buffer.frameLength = 22050
            if let samples = buffer.floatChannelData?[0] { for i in 0..<22050 { samples[i] = 0 } }
            for _ in 0..<60 { try file.write(from: buffer) }
        }
        let song = Song(id: "local-preview", title: "UTube Music 再生テスト", artist: "画面確認用の無音データ", duration: 60, fileName: url.lastPathComponent, favorite: true)
        try library.save(song, playlistID: nil)
        let player = PlayerStore(library: library, introProbe: { _, _ in nil })
        player.start([song], at: song)
        defer { player.pause() }
        try await render(NowPlayingView().environmentObject(library).environmentObject(player), name: "native-player")
    }
    private func playableLibrary() throws -> (LibraryStore, PlayerStore, MusicService, Song) {
        let library = LibraryStore(root: try root())
        let url = library.root.appendingPathComponent("layout-silence.wav")
        do {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 22050, channels: 1))
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 22050))
            buffer.frameLength = 22050
            if let samples = buffer.floatChannelData?[0] { for i in 0..<22050 { samples[i] = 0 } }
            for _ in 0..<60 { try file.write(from: buffer) }
        }
        let song = Song(id: "local-layout", title: "お気に入りのピアノ", artist: "画面確認用の無音データ", duration: 60, fileName: url.lastPathComponent, favorite: true)
        let list = try library.createPlaylist("夜に聴きたい曲")
        try library.save(song, playlistID: list)
        let player = PlayerStore(library: library, introProbe: { _, _ in nil })
        player.start([song], at: song)
        return (library, player, MusicService(library: library), song)
    }
    func testCaptureSearchDuringPlaybackAndLastGenreAbovePlayer() async throws {
        let (library, player, music, _) = try playableLibrary()
        defer { player.pause() }
        var frames: [String: CGRect] = [:]
        let view = RootView(initialTab: 1).environmentObject(library).environmentObject(player).environmentObject(music)
            .onPreferenceChange(PlayerLayoutFrames.self) { frames = $0 }
        try await render(view, name: "native-search-bottom", scrollToBottom: true) { _ in
            guard let content = frames["content"], let chrome = frames["chrome"], let piano = frames["genre-7"] else {
                XCTFail("Missing measured layout regions: \(frames.keys)"); return
            }
            XCTAssertLessThanOrEqual(content.maxY, chrome.minY + 1)
            XCTAssertGreaterThan(chrome.height, 100, "Mini player and navigation must reserve their full height")
            XCTAssertLessThanOrEqual(piano.maxY, chrome.minY - 12, "Piano button must be visible without overscrolling")
            XCTAssertGreaterThan(piano.minY, content.minY)
        }
    }
    func testCaptureSearchPlaying() async throws {
        let (library, player, music, _) = try playableLibrary()
        defer { player.pause() }
        try await render(RootView(initialTab: 1).environmentObject(library).environmentObject(player).environmentObject(music), name: "native-search-playing")
    }
    func testCaptureSaveChoices() async throws {
        let (library, player, music, song) = try playableLibrary()
        defer { player.pause() }
        try library.createPlaylist("通学のおとも")
        try await render(SaveSongSheet(song: song).environmentObject(library).environmentObject(player).environmentObject(music), name: "native-save")
    }
    func testCaptureLibraryPlaying() async throws {
        let (library, player, music, _) = try playableLibrary()
        defer { player.pause() }
        try await render(RootView(initialTab: 2).environmentObject(library).environmentObject(player).environmentObject(music), name: "native-library")
    }
    func testCaptureRemoteAlbum() async throws {
        let (library, player, music, _) = try playableLibrary()
        defer { player.pause() }
        let data = Data(#"{"ok":true,"collection":{"id":"MPREb_preview","kind":"album","title":"Piano Collection","subtitle":"画面確認用","thumbnail":null},"songs":[{"id":"00000000001","title":"Morning Light","artist":"画面確認用","duration":180},{"id":"00000000002","title":"Quiet Room","artist":"画面確認用","duration":210},{"id":"00000000003","title":"After Hours","artist":"画面確認用","duration":190}]}"#.utf8)
        let response = try JSONDecoder().decode(EngineResponse.self, from: data)
        let item = try XCTUnwrap(response.collection)
        let store = CatalogStore { _ in response }
        await store.open(item)
        try await render(NavigationStack { RemoteCollectionView(item: item, store: store) }.environmentObject(library).environmentObject(player).environmentObject(music), name: "native-album")
    }
    func testCaptureBatchSave() async throws {
        let (library, player, music, song) = try playableLibrary()
        defer { player.pause() }
        try await render(BatchSaveSheet(title: "Piano Collection", sourceID: "MPREb_preview", songs: [song], onSaved: {}).environmentObject(library).environmentObject(player).environmentObject(music), name: "native-batch-save")
    }
    func testCaptureFavoritesAddButton() async throws {
        let (library, player, music, _) = try playableLibrary()
        defer { player.pause() }
        try await render(NavigationStack { CollectionView(favorites: true) }.environmentObject(library).environmentObject(player).environmentObject(music), name: "native-favorites-add")
    }
    func testCapturePlaylistAddButton() async throws {
        let (library, player, music, _) = try playableLibrary()
        defer { player.pause() }
        let playlist = try XCTUnwrap(library.playlists.first)
        try await render(NavigationStack { PlaylistDetailView(playlistID: playlist.id) }.environmentObject(library).environmentObject(player).environmentObject(music), name: "native-playlist-add")
    }
    func testCaptureAddSearchWithDestination() async throws {
        let (library, player, music, _) = try playableLibrary()
        defer { player.pause() }
        let playlist = try XCTUnwrap(library.playlists.first)
        try await render(NavigationStack { AddSongsView(destination: .playlist(playlist.id)) }.environmentObject(library).environmentObject(player).environmentObject(music), name: "native-add-search")
    }
    func testCaptureAddSavedSongs() async throws {
        let (library, player, music, _) = try playableLibrary()
        defer { player.pause() }
        let target = try library.createPlaylist("通学のおとも")
        try await render(NavigationStack { AddSongsView(destination: .playlist(target), initialMode: 1) }.environmentObject(library).environmentObject(player).environmentObject(music), name: "native-add-saved")
    }
    func testCapturePreviewControlsAndBanner() async throws {
        let (library, player, music, song) = try playableLibrary()
        defer { player.pause() }
        player.togglePreview(song)
        let view = PlayerScaffold {
            VStack(alignment: .leading, spacing: 18) {
                Text("曲を試し聞き").font(.largeTitle.bold())
                Text("保存する前に、再生ボタンで確認できます。")
                    .font(.subheadline).foregroundStyle(Palette.secondary)
                SongRow(song: song, trailing: "arrow.down.circle", allowsPreview: true, action: {}, more: {})
                Spacer()
            }.padding(20).background(Palette.background)
        } chrome: { PreviewBanner(preview: player.preview) }
        try await render(view.environmentObject(library).environmentObject(player).environmentObject(music), name: "native-preview")
        XCTAssertNotNil(player.preview.song)
        XCTAssertFalse(player.playing)
    }
}
