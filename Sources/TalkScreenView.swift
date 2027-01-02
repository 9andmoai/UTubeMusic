import SwiftUI

/// Radio stations, broadcasts, talks and podcasts live here, apart from the music.
@MainActor
final class TalkScreenState: ObservableObject {
    @Published var query = ""
    @Published private(set) var submitted = ""
    @Published private(set) var kind = "talk"
    @Published private(set) var generation = UUID()
    private var requestedGeneration: UUID?
    @Published private(set) var stations: [FollowSource] = []
    @Published private(set) var findingStations = false
    @Published private(set) var stationError: String?
    private let findStations: (String) async throws -> [FollowSource]
    let search: SongSearchStore
    let history: SearchHistory
    init(search: SongSearchStore? = nil, history: SearchHistory? = nil,
         findStations: @escaping (String) async throws -> [FollowSource] = { try await RadioDirectory.shared.search($0) }) {
        self.findStations = findStations
        self.search = search ?? SongSearchStore()
        self.history = history ?? SearchHistory(key: "recentTalkSearches")
    }
    /// An empty query goes back to the start of the tab.
    func submit(_ text: String? = nil, kind: String? = nil, remember: Bool = true) {
        if let text { query = text }
        submitted = query.trimmingCharacters(in: .whitespacesAndNewlines)
        self.kind = kind ?? (submitted.isEmpty ? "talk" : self.kind)
        if remember { history.add(submitted) }
        generation = UUID()
    }
    /// Coming back to the tab keeps the results that are already there.
    func load() async {
        guard requestedGeneration != generation else { return }
        requestedGeneration = generation
        stations = []; stationError = nil; findingStations = false
        switch kind {
        case "podcast": break // FollowSearchResults looks for them.
        case "station": await loadStations()
        case "talk" where !submitted.isEmpty && !submitted.contains("://"):
            async let found: Void = loadStations(besides: true)
            await search.search(submitted, scope: kind)
            await found
        default: await search.search(submitted, scope: kind)
        }
    }
    /// besides: stations stand above the other results. Once those are on screen, nothing may push them down.
    private func loadStations(besides: Bool = false) async {
        guard !submitted.isEmpty else { return }
        let token = generation
        findingStations = !besides
        do {
            let found = try await findStations(submitted)
            guard generation == token else { return }
            if !besides || search.results.isEmpty { stations = found }
        } catch {
            guard generation == token else { return }
            if !besides {
                if error is CancellationError { requestedGeneration = nil } // Left the tab. Look again when it is back.
                else { stationError = error.localizedDescription }
            }
        }
        findingStations = false
    }
}

private struct TalkGenre: Identifiable {
    var id: String { title }
    let title: String
    let query: String
    let symbol: String
    static let live = [
        TalkGenre(title: "ニュース", query: "ニュース", symbol: "newspaper.fill"),
        TalkGenre(title: "天気・地震", query: "天気 地震", symbol: "cloud.sun.fill"),
        TalkGenre(title: "スポーツ", query: "スポーツ 実況", symbol: "sportscourt.fill"),
        TalkGenre(title: "雑談", query: "雑談", symbol: "bubble.left.and.bubble.right.fill")
    ]
    static let talk = [
        TalkGenre(title: "対談", query: "対談 インタビュー", symbol: "person.2.fill"),
        TalkGenre(title: "落語", query: "落語", symbol: "theatermasks.fill"),
        TalkGenre(title: "朗読", query: "朗読", symbol: "book.fill"),
        TalkGenre(title: "英語", query: "英語 聞き流し", symbol: "character.book.closed.fill")
    ]
}

struct TalkScreenView: View {
    let openDownloads: () -> Void
    @ObservedObject var state: TalkScreenState
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var player: PlayerStore
    @FocusState private var searchFocused: Bool
    @State private var menu: PlayerStore.ContinueEpisode?
    @State private var showsAllContinued = false
    private static let continuedShown = 3
    private static let stationsShown = 3

    private var queryHint: String {
        switch state.kind {
        case "podcast": return "番組名・配信元名"
        case "station": return "局名・ジャンル"
        case "live": return "番組、話題、YouTubeリンク"
        default: return "番組、ラジオ局、話題"
        }
    }
    private var follows: [FollowSource] {
        library.follows.filter { source in
            switch state.kind {
            case "station": return source.isStation
            case "live": return source.kind == "channel"
            case "podcast": return ["podcast", "publisher"].contains(source.kind)
            default: return source.kind != "artist"
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !searchFocused {
                HStack {
                    Text("ラジオ").font(.largeTitle.bold())
                    Spacer()
                    IconButton(symbol: "arrow.down.circle", label: "保存の状況", action: openDownloads)
                }.padding(.horizontal, 20).padding(.vertical, 16)
            }
            HStack(spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Palette.secondary)
                    TextField(queryHint, text: $state.query)
                        .focused($searchFocused)
                        .accessibilityIdentifier("talk-search-field")
                        .font(.subheadline).autocorrectionDisabled().textInputAutocapitalization(.never).submitLabel(.search)
                        .onSubmit { submit() }
                    if !state.query.isEmpty {
                        IconButton(symbol: "xmark.circle.fill", label: "検索をクリア", color: Palette.secondary, size: 17) {
                            state.query = ""
                            if !searchFocused { submit() } // While typing, keep the keyboard for the next words.
                        }
                    }
                }.padding(.leading, 15).padding(.trailing, 4).frame(minHeight: 52)
                    .background(Palette.raised, in: RoundedRectangle(cornerRadius: 13))
                if searchFocused { TextActionButton("完了") { searchFocused = false } }
            }.padding(.horizontal, 20).padding(.top, searchFocused ? 8 : 0)
            if !searchFocused {
                HStack {
                    Text(["podcast", "station"].contains(state.kind) ? queryHint : "ラジオ局・ライブ・ポッドキャスト").font(.caption2).foregroundStyle(Palette.secondary)
                    Spacer()
                    TextActionButton("検索") { submit(kind: state.kind) }
                }.padding(.horizontal, 22)
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            chip("すべて", kind: "talk"); chip("ラジオ局", kind: "station"); chip("ライブ", kind: "live"); chip("ポッドキャスト", kind: "podcast")
                        }.padding(.horizontal, 20)
                    }.onChange(of: state.kind, initial: true) { _, kind in proxy.scrollTo(kind, anchor: .center) }
                }.padding(.bottom, 12)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        Color.clear.frame(height: 0).id("talk-top")
                        if searchFocused {
                            SearchHistoryList(history: state.history) { submit($0) }
                        } else if state.submitted.isEmpty {
                            browse
                        } else if state.kind == "podcast" {
                            FollowSearchResults(query: state.submitted, kind: "podcast").id(state.generation)
                        } else if state.kind == "station" {
                            stationResults
                        } else {
                            if state.kind == "talk", !state.stations.isEmpty {
                                HStack {
                                    SectionTitle(title: "ラジオ局")
                                    if state.stations.count > Self.stationsShown {
                                        TextActionButton("すべて表示", font: .caption) { submit(kind: "station", remember: false) }
                                    }
                                }
                                StationList(stations: Array(state.stations.prefix(Self.stationsShown)))
                                SectionTitle(title: "動画とライブ")
                            }
                            TalkSearchResults(search: state.search, live: state.kind == "live") { play($0) } more: { song in
                                menu = PlayerStore.ContinueEpisode(song: song, show: song.artist)
                            }
                        }
                    }.padding(.horizontal, 20).padding(.bottom, 32)
                }.scrollIndicators(.hidden).scrollDismissesKeyboard(.interactively).accessibilityIdentifier("talk-scroll")
                    .onChange(of: state.generation) { _, _ in proxy.scrollTo("talk-top", anchor: .top) }
            }
        }.foregroundStyle(Palette.text)
            .preference(key: SearchEditingPreference.self, value: searchFocused)
            .onDisappear { searchFocused = false }
            .task(id: state.generation) { await state.load() }
            .sheet(item: $menu) { episode in
                SongActionsSheet(song: episode.song, playFromContext: { play(episode.song, show: episode.show) }, kind: .podcast)
            }
    }

    @ViewBuilder private var stationResults: some View {
        if state.findingStations {
            ProgressView("探しています…").tint(Palette.accent).frame(maxWidth: .infinity).padding(.vertical, 50)
        } else if let error = state.stationError {
            EmptyPanel(symbol: "wifi.exclamationmark", title: "読み込めませんでした", detail: error + "\n上の検索ボタンから再試行できます。")
        } else if state.stations.isEmpty {
            EmptyPanel(symbol: "magnifyingglass", title: "見つかりませんでした",
                       detail: "全国放送の局は、多くがほかのアプリに放送を出していません。番組名で「ポッドキャスト」を探すと見つかることがあります。")
        } else {
            StationList(stations: state.stations)
        }
    }

    @ViewBuilder private var browse: some View {
        let continued = player.continuedEpisodes
        if !follows.isEmpty {
            SectionTitle(title: "フォロー中")
            FollowShelf(sources: follows) { station in
                if let song = station.broadcast { play(song) }
            }
        }
        if state.kind == "talk", !continued.isEmpty {
            HStack {
                SectionTitle(title: "続きから")
                if continued.count > Self.continuedShown {
                    TextActionButton(showsAllContinued ? "閉じる" : "すべて表示", font: .caption) { showsAllContinued.toggle() }
                }
            }
            VStack(spacing: 4) {
                ForEach(showsAllContinued ? continued : Array(continued.prefix(Self.continuedShown))) { episode in
                    TalkRow(song: episode.song, show: episode.show) { play(episode.song, show: episode.show) } more: { menu = episode }
                }
            }
        }
        if state.kind == "podcast", follows.isEmpty {
            EmptyPanel(symbol: "dot.radiowaves.left.and.right", title: queryHint + "で探す", detail: "フォローした番組はここに並びます。")
        }
        if ["talk", "station"].contains(state.kind) {
            SectionTitle(title: "ラジオ局", caption: "地域の局から、世界の放送まで")
            stationCards
        }
        if ["talk", "live"].contains(state.kind) {
            SectionTitle(title: "ライブで聴く", caption: "いま配信中の番組へ")
            cards(TalkGenre.live, kind: "live")
        }
        if state.kind == "talk" {
            SectionTitle(title: "じっくり聴く", caption: "ジャンルを選んで、好きな話へ")
            cards(TalkGenre.talk, kind: "talk")
        }
    }

    private var stationCards: some View {
        let groups = StationGroup.all
        return VStack(spacing: 12) {
            ForEach(0..<groups.count / 2, id: \.self) { row in
                HStack(spacing: 12) { stationCard(groups, row * 2); stationCard(groups, row * 2 + 1) }
            }
        }
    }
    private func stationCard(_ groups: [StationGroup], _ index: Int) -> some View {
        NavigationLink { StationGroupView(group: groups[index]) } label: {
            BrowseCard(title: groups[index].title, symbol: groups[index].symbol, index: index)
        }.buttonStyle(.plain).accessibilityLabel(groups[index].title + "の局を見る")
    }
    private func cards(_ genres: [TalkGenre], kind: String) -> some View {
        VStack(spacing: 12) {
            ForEach(0..<genres.count / 2, id: \.self) { row in
                HStack(spacing: 12) { card(genres, row * 2, kind: kind); card(genres, row * 2 + 1, kind: kind) }
            }
        }
    }
    private func card(_ genres: [TalkGenre], _ index: Int, kind: String) -> some View {
        // A card is not something the listener typed, so it stays out of the recent searches.
        Button { submit(genres[index].query, kind: kind, remember: false) } label: {
            BrowseCard(title: genres[index].title, symbol: genres[index].symbol, index: index)
        }.buttonStyle(.plain).accessibilityLabel(kind == "live" ? genres[index].title + "のライブ配信を探す" : genres[index].title + "を探す")
    }

    private func chip(_ title: String, kind: String) -> some View {
        Button { submit(kind: kind, remember: false) } label: {
            Text(title).font(.system(size: 13, weight: .semibold)).padding(.horizontal, 18).frame(minHeight: 44)
                .background(state.kind == kind ? Palette.text : Palette.raised, in: Capsule()).contentShape(Capsule())
                .foregroundStyle(state.kind == kind ? Color.black : Palette.text)
        }.buttonStyle(.plain).id(kind).accessibilityAddTraits(state.kind == kind ? .isSelected : [])
    }

    private func submit(_ text: String? = nil, kind: String? = nil, remember: Bool = true) {
        searchFocused = false
        state.submit(text, kind: kind, remember: remember)
    }

    /// Search results have nothing to do with each other, so only the chosen one plays.
    private func play(_ song: Song, show: String? = nil) {
        player.start([song], at: song, source: .podcast(show ?? song.show?.title ?? song.artist))
    }
}

private struct TalkRow: View {
    let song: Song
    let show: String
    let action: () -> Void
    let more: () -> Void
    @EnvironmentObject private var player: PlayerStore
    private var subtitle: String {
        if song.station != nil { return song.artist } // Its title is the name of the station already.
        return song.isLive || song.duration <= 0 ? show : player.episodeLabel(song) + " · " + show
    }
    var body: some View {
        SongRow(song: song, subtitle: subtitle, actionLabel: song.title + (song.isLive ? "、ライブ配信を再生" : "を再生"), action: action, more: more)
    }
}

private struct TalkSearchResults: View {
    @ObservedObject var search: SongSearchStore
    let live: Bool
    let play: (Song) -> Void
    let more: (Song) -> Void
    var body: some View {
        LazyVStack(spacing: 4) {
            if search.searching {
                ProgressView("探しています…").tint(Palette.accent).frame(maxWidth: .infinity).padding(.vertical, 50)
            } else if let error = search.error {
                EmptyPanel(symbol: "wifi.exclamationmark", title: "読み込めませんでした", detail: error + "\n上の検索ボタンから再試行できます。")
            } else {
                ForEach(search.results) { song in
                    TalkRow(song: song, show: song.artist) { play(song) } more: { more(song) }
                }
                if search.hasMore {
                    SearchMoreButton(loading: search.loadingMore, error: search.moreError) { Task { await search.loadMore() } }
                } else if search.results.isEmpty {
                    EmptyPanel(symbol: "magnifyingglass", title: live ? "いま配信中のものはありません" : "見つかりませんでした",
                               detail: live ? "別の言葉で探すか、「すべて」を選んでください。" : "別の言葉で探してください。")
                }
            }
        }
    }
}
