import SwiftUI

struct FollowSource: Identifiable, Codable, Equatable {
    let id: String
    let kind: String
    let title: String
    let subtitle: String
    var thumbnail: String?
    /// A radio station's sound and its own website.
    var stream: String? = nil
    var homepage: String? = nil

    var isStation: Bool { kind == "station" }
    /// Channels have round pictures, podcasts and stations square ones.
    var isRound: Bool { ["artist", "publisher", "channel"].contains(kind) }
    var label: String {
        switch kind {
        case "artist": return "アーティスト"
        case "publisher": return "配信元"
        case "channel": return "チャンネル"
        case "station": return "ラジオ局"
        default: return "ポッドキャスト"
        }
    }
    var detail: String { subtitle.isEmpty ? label : subtitle }
    /// Where there is room for both, and nothing else says that it is a station.
    var introduction: String { isStation && !subtitle.isEmpty ? label + " · " + subtitle : label }
    var symbol: String {
        switch kind {
        case "station": return "radio"
        case "podcast": return "dot.radiowaves.left.and.right"
        default: return "person.crop.circle"
        }
    }
    /// Up to 0.6 a publisher was kept with its wide banner. Cut to a square, that shows nobody.
    var hasBanner: Bool {
        guard isRound, let size = thumbnail?.firstMatch(of: #/=w(\d+)-h(\d+)/#) else { return false }
        return size.output.1 != size.output.2
    }
}

struct FollowSearchResults: View {
    let query: String
    let kind: String
    @State private var results: [FollowSource] = []
    @State private var loading = true
    @State private var error: String?
    @State private var retry = UUID()

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            if loading {
                ProgressView("検索中…").tint(Palette.accent)
            } else if let error {
                EmptyPanel(symbol: "wifi.exclamationmark", title: "検索できませんでした", detail: error)
                TextActionButton("再試行") { retry = UUID() }
            } else if results.isEmpty {
                EmptyPanel(symbol: "magnifyingglass", title: "一致する項目がありません",
                           detail: "別の名前で検索してください。")
            } else {
                ForEach(results) { FollowLink(source: $0, size: 62) }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
            .task(id: retry) {
                loading = true; error = nil
                defer { if !Task.isCancelled { loading = false } }
                do {
                    let response = try await PythonService.shared.request(["op": "follow_search", "kind": kind, "query": query])
                    try Task.checkCancellation()
                    results = response.follows ?? []
                } catch {
                    if !Task.isCancelled { self.error = error.localizedDescription }
                }
            }
    }
}

private struct FollowArtwork: View {
    let source: FollowSource
    let size: CGFloat
    var body: some View {
        Group {
            switch source.kind {
            case "artist": PlaylistArtwork(name: source.title, size: size, cover: source.thumbnail)
            case "station": StationArtwork(source: source, size: size)
            default: FoundArtwork(source: source, size: size)
            }
        }.clipShape(RoundedRectangle(cornerRadius: source.isRound ? size / 2 : 8))
    }
}

/// Covers side by side, like the shelves of the home tab.
struct FollowShelf: View {
    let sources: [FollowSource]
    /// A station has nothing to choose from, so it plays at once.
    let play: (FollowSource) -> Void
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 16) {
                ForEach(sources) { source in
                    if source.isStation {
                        Button { play(source) } label: { cover(source) }.buttonStyle(.plain)
                            .accessibilityLabel(source.title + "、ラジオ局を再生")
                    } else {
                        NavigationLink { FollowDetailView(source: source) } label: { cover(source) }.buttonStyle(.plain)
                    }
                }
            }
        }
    }
    private func cover(_ source: FollowSource) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            FollowArtwork(source: source, size: 146)
            Text(source.title).font(.subheadline.weight(.semibold)).lineLimit(2, reservesSpace: true).multilineTextAlignment(.leading)
            HStack(spacing: 6) {
                if source.isStation { LiveBadge() }
                Text(source.detail).font(.caption).foregroundStyle(Palette.secondary).lineLimit(1)
            }
        }.frame(width: 146, alignment: .leading).foregroundStyle(Palette.text).contentShape(Rectangle())
    }
}

struct FollowLink: View {
    let source: FollowSource
    var size: CGFloat = 52

    var body: some View {
        NavigationLink { FollowDetailView(source: source) } label: {
            HStack(spacing: 12) {
                FollowArtwork(source: source, size: size)
                VStack(alignment: .leading, spacing: 4) {
                    Text(source.title).font(.headline)
                    Text(source.detail).font(.caption).foregroundStyle(Palette.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(Palette.secondary)
            }.frame(minHeight: 56).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

/// The real cover of a podcast, or the real picture of a channel. Asks for it when it is not known or has moved.
private struct FoundArtwork: View {
    let source: FollowSource
    let size: CGFloat
    /// False while the page that shows it is loading, which brings the picture along.
    var asks = true
    @EnvironmentObject private var library: LibraryStore
    @State private var image: UIImage?
    @State private var shown: String?
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                PlaylistArtwork(name: source.title, size: size)
            }
        }
        .frame(width: size, height: size)
        .clipped().clipShape(RoundedRectangle(cornerRadius: source.isRound ? size / 2 : 8))
        .accessibilityHidden(true)
        .task(id: (source.thumbnail ?? source.id) + (asks ? "" : " waits")) {
            if image != nil, shown == source.thumbnail { return } // The same picture must not blink.
            image = nil
            if let current = source.thumbnail, !source.hasBanner, let original = await loadImage(current) {
                if !Task.isCancelled { image = original; shown = current }
                return
            }
            guard asks, !Task.isCancelled,
                  let response = try? await PythonService.shared.request(["op": "follow_cover", "id": source.id, "kind": source.kind]),
                  let url = response.cover, url != source.thumbnail,
                  let replacement = await loadImage(url), !Task.isCancelled else { return }
            image = replacement; shown = url
            library.updateFollowCover(url, id: source.id)
        }
    }

    private func loadImage(_ value: String) async -> UIImage? {
        guard let url = URL(string: value), let data = await ArtworkCache.shared.data(for: url, points: size, scale: displayScale) else { return nil }
        return UIImage(data: data)
    }
}

struct FollowDetailView: View {
    let source: FollowSource
    var request: ([String: String]) async throws -> EngineResponse = { try await PythonService.shared.request($0) }
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var player: PlayerStore
    @State private var feed: EngineResponse?
    @State private var loading = false
    @State private var error: String?
    @State private var order = EpisodeOrder.newest
    @State private var songMenu: Song?

    private enum EpisodeOrder: String, CaseIterable, Identifiable {
        case newest = "新しい順"
        case oldest = "古い順"
        var id: Self { self }
    }

    private var displayed: FollowSource { feed?.follow ?? source }
    private var isArtist: Bool { source.kind == "artist" }
    private var onAir: [Song] { (feed?.songs ?? []).filter { $0.live == true }.map(\.song) }
    private var playsHere: Bool { player.current?.id == source.id && player.playbackButtonSymbol == "pause.fill" }
    private var followed: Bool { library.follows.contains { $0.id == source.id } }
    private var tracks: [Song] {
        let songs = (feed?.songs ?? []).filter { $0.live != true }.map(\.song)
        return isArtist || order == .newest ? songs : Array(songs.reversed())
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                Group {
                    switch displayed.kind {
                    case "artist": PlaylistArtwork(name: displayed.title, size: 170, cover: displayed.thumbnail)
                    case "station": StationArtwork(source: displayed, size: 170).clipShape(RoundedRectangle(cornerRadius: 8))
                    default: FoundArtwork(source: displayed, size: 170, asks: feed != nil || error != nil)
                    }
                }.frame(maxWidth: .infinity)
                HStack(spacing: 12) {
                    Text(displayed.title).font(.title.bold())
                    Spacer(minLength: 0)
                    if isArtist, let first = tracks.first {
                        Button { play(first) } label: {
                            Image(systemName: "play.fill").font(.title3.bold())
                                .foregroundStyle(.black).frame(width: 52, height: 52)
                                .background(Palette.accent, in: Circle())
                                .contentShape(Circle())
                        }.buttonStyle(.plain).accessibilityLabel("人気曲を先頭から再生")
                    }
                }
                if let publisher = feed?.publisher { FollowLink(source: publisher) }
                HStack {
                    Text(displayed.introduction).foregroundStyle(Palette.secondary)
                    Spacer()
                    TextActionButton(followed ? "フォロー解除" : "フォローする") {
                        do { try library.toggleFollow(displayed) }
                        catch { library.message = error.localizedDescription }
                    }
                }
                if let station = source.broadcast {
                    PrimaryButton(title: playsHere ? "一時停止" : "聴く", symbol: playsHere ? "pause.fill" : "play.fill") {
                        if player.current?.id == station.id { player.toggle() } else { play(station) }
                    }
                }
                if loading { ProgressView("更新中…").tint(Palette.accent) }
                if let error {
                    Text(error).foregroundStyle(Palette.secondary)
                    TextActionButton("再試行") { Task { await refresh(again: true) } }
                }
                if let shows = feed?.follows, !shows.isEmpty {
                    Text("番組").font(.headline)
                    ForEach(shows) { FollowLink(source: $0) }
                }
                if isArtist && !tracks.isEmpty {
                    popularSongs
                }
                if let releases = feed?.items, !releases.isEmpty {
                    CatalogShelf(title: "公開リリース", items: releases)
                }
                if !onAir.isEmpty {
                    Text("配信中").font(.headline)
                    ForEach(onAir) { song in
                        SongRow(song: song, actionLabel: song.title + "、ライブ配信を再生") { play(song) } more: { songMenu = song }
                    }
                }
                if !isArtist, let first = tracks.first {
                    Picker("再生順", selection: $order) {
                        ForEach(EpisodeOrder.allCases) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented)
                    PrimaryButton(title: "上から連続再生", symbol: "play.fill") { play(first) }
                    ForEach(tracks) { episode in
                        SongRow(song: episode, subtitle: player.episodeLabel(episode),
                                actionLabel: "\(episode.title)を再生") {
                            play(episode)
                        } more: { songMenu = episode }
                    }
                }
                if let feed, (feed.songs ?? []).isEmpty && (feed.items ?? []).isEmpty && (feed.follows ?? []).isEmpty {
                    Text("公開コンテンツがありません").foregroundStyle(Palette.secondary)
                }
            }.padding(20)
        }
        .foregroundStyle(Palette.text)
        .background(Palette.background)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            if !source.isStation {
                ToolbarItem(placement: .topBarTrailing) { IconButton(symbol: "arrow.clockwise", label: "更新") { Task { await refresh(again: true) } }.disabled(loading) }
            }
        }
        .task { await refresh() }
        .refreshable { await refresh(again: true) }
        .sheet(item: $songMenu) { song in
            SongActionsSheet(song: song, playFromContext: { play(song) }, kind: isArtist ? .music : .podcast, opensShow: false)
        }
        .appFeedback()
    }

    private var popularSongs: some View {
        let songs = tracks
        let pageSize = 3
        let pages = stride(from: 0, to: songs.count, by: pageSize).map {
            Array(songs[$0..<min($0 + pageSize, songs.count)])
        }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("人気曲").font(.headline)
                Spacer()
                if let first = songs.first {
                    TextActionButton("すべて再生", font: .caption) { play(first) }
                }
            }
            ScrollView(.horizontal, showsIndicators: pages.count > 1) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(pages, id: \.first?.id) { page in
                        VStack(spacing: 0) {
                            ForEach(page) { song in
                                let saved = library.song(song.id)
                                SongRow(song: saved ?? song, actionLabel: "\(song.title)を再生", action: { play(song) }) {
                                    songMenu = saved ?? song
                                }
                            }
                        }.containerRelativeFrame(.horizontal) { width, _ in
                            max(1, width - (pages.count > 1 ? 24 : 0))
                        }
                    }
                }.scrollTargetLayout()
            }.scrollTargetBehavior(.viewAligned)
        }
    }

    private func play(_ song: Song) {
        guard !isArtist else { player.start(tracks, at: song, source: .collection(displayed.title)); return }
        // The player leads back to this page. A broadcast has no end, so nothing would ever follow it.
        let list = (song.isLive ? [song] : tracks).map { song -> Song in
            var song = song
            song.show = displayed
            return song
        }
        player.start(list, at: song, source: .podcast(displayed.title))
    }

    /// again: replace what was read a few minutes ago.
    private func refresh(again: Bool = false) async {
        guard !loading, !source.isStation else { return } // Everything about a station is known.
        loading = true; error = nil
        defer { loading = false }
        do {
            var values = ["op": "follow_feed", "id": source.id, "kind": source.kind]
            if again { values["refresh"] = "1" }
            let response = try await request(values)
            try Task.checkCancellation()
            feed = response
            if let picture = response.follow?.thumbnail { library.updateFollowCover(picture, id: source.id) }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

/// The page of what is playing, opened from the player.
struct FollowPage: View {
    let source: FollowSource
    var request: ([String: String]) async throws -> EngineResponse = { try await PythonService.shared.request($0) }
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            FollowDetailView(source: source, request: request).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .topBarLeading) { Button("閉じる") { dismiss() } } }
        }.tint(Palette.text).presentationDragIndicator(.visible)
    }
}

/// Stations below each other. A tap plays one, and its menu leads to its page.
struct StationList: View {
    let stations: [FollowSource]
    @EnvironmentObject private var player: PlayerStore
    @State private var menu: Song?
    var body: some View {
        LazyVStack(spacing: 4) {
            ForEach(stations) { station in
                if let song = station.broadcast {
                    SongRow(song: song, actionLabel: station.title + "、ラジオ局を再生") { play(song) } more: { menu = song }
                }
            }
        }.sheet(item: $menu) { song in SongActionsSheet(song: song, playFromContext: { play(song) }, kind: .podcast) }
    }
    private func play(_ song: Song) { player.start([song], at: song, source: .podcast(song.title)) }
}

struct StationGroupView: View {
    let group: StationGroup
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text(group.title).font(.title.bold())
                StationList(stations: group.stations)
            }.padding(20)
        }.foregroundStyle(Palette.text).background(Palette.background)
            .toolbar(.visible, for: .navigationBar).navigationBarTitleDisplayMode(.inline).appFeedback()
    }
}
