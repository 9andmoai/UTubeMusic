import SwiftUI

private struct PositionSlider: View {
    @ObservedObject var clock: PlaybackClock
    let duration: Double
    let seek: (Double) -> Void
    @State private var position: Double = 0
    @State private var scrubbing = false
    var body: some View {
        VStack(spacing: 0) {
            Slider(value: $position, in: 0...max(1, duration)) { editing in
                scrubbing = editing
                if !editing { seek(position) }
            }.tint(Palette.text).accessibilityLabel("曲の再生位置").accessibilityValue(Song.clock(position))
            HStack {
                Text(Song.clock(position)); Spacer(); Text(Song.clock(duration))
            }.font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.secondary)
        }
        .onAppear { position = clock.elapsed }
        .onChange(of: clock.elapsed) { _, value in if !scrubbing { position = value } }
    }
}

/// About the last hour of a broadcast can be heard again.
private struct LiveSlider: View {
    @ObservedObject var clock: PlaybackClock
    let window: () -> ClosedRange<Double>?
    let seek: (Double) -> Void
    let goLive: () -> Void
    @State private var position: Double = 0
    @State private var scrubbing = false
    var body: some View {
        // The window moves along with the broadcast, so read it whenever the position changes.
        let range = window()
        let shown = range ?? 0...1
        let behind = range.map { max(0, $0.upperBound - position) } ?? 0
        let late = behind > 30 // Players always stay some seconds behind a broadcast.
        let value: Double = range == nil ? 1 : min(max(shown.lowerBound, position), shown.upperBound)
        VStack(spacing: 0) {
            Slider(value: Binding(get: { value }, set: { position = $0 }), in: shown) { editing in
                scrubbing = editing
                if !editing { seek(position) }
            }.tint(Palette.text).disabled(range == nil).accessibilityLabel("ライブの再生位置")
                .accessibilityValue(late ? Song.clock(behind) + "前" : "最新")
            HStack {
                Text(late ? "-" + Song.clock(behind) : " ").font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.secondary)
                Spacer()
                Button(action: goLive) {
                    HStack(spacing: 6) {
                        if late { Image(systemName: "forward.end.fill").font(.system(size: 11)).foregroundStyle(Palette.secondary) }
                        LiveBadge().opacity(late ? 0.5 : 1)
                    }.frame(minWidth: 44, minHeight: 44, alignment: .trailing).contentShape(Rectangle())
                }.buttonStyle(.plain).allowsHitTesting(late).accessibilityLabel(late ? "最新の放送へ進む" : "最新の放送を再生中")
            }
        }
        .onAppear { position = clock.elapsed }
        .onChange(of: clock.elapsed) { _, value in if !scrubbing { position = value } }
    }
}

/// A station has no position to choose. This takes the place and the height of the slider.
private struct StationLine: View {
    var body: some View {
        HStack(spacing: 12) {
            line
            LiveBadge()
            line
        }.frame(minHeight: 44)
    }
    private var line: some View { Capsule().fill(Palette.secondary.opacity(0.35)).frame(height: 4).accessibilityHidden(true) }
}

/// One tap from a talk or a broadcast back to the music that was playing before it.
struct ReturnToMusicButton: View {
    var size: CGFloat = 24
    @EnvironmentObject private var player: PlayerStore
    var body: some View {
        IconButton(symbol: "music.note.list", label: "聴いていた音楽に戻る", color: Palette.accent, size: size) { player.returnToMusic() }
            .accessibilityIdentifier("return-to-music")
    }
}

/// The name under the title. It opens the page where the listener can follow.
private struct ShowButton: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title).font(.subheadline).lineLimit(1)
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
            }.foregroundStyle(Palette.secondary).contentShape(Rectangle().inset(by: -12)) // Easy to hit without moving anything.
        }.buttonStyle(.plain).accessibilityLabel(title + "のページを開く").accessibilityIdentifier("open-show")
    }
}

@MainActor
struct NowPlayingView: View {
    @EnvironmentObject private var player: PlayerStore
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var showQueue = false
    @State private var showActions = false
    @State private var showLyrics = false
    @State private var page: FollowSource?
    @StateObject private var lyrics: LyricsStore

    init(lyrics: LyricsStore? = nil) {
        _lyrics = StateObject(wrappedValue: lyrics ?? LyricsStore())
    }

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: 14) {
                    HStack {
                        IconButton(symbol: "chevron.down", label: "再生画面を閉じる") { dismiss() }
                        Spacer()
                        VStack(spacing: 4) {
                            Text("NOW PLAYING").font(.system(size: 10, weight: .bold)).tracking(2.2)
                            Text(player.playbackSource.title).font(.caption2).lineLimit(1).foregroundStyle(Palette.secondary)
                        }.contentShape(Rectangle()).onTapGesture { page = show }
                        Spacer()
                        IconButton(symbol: "ellipsis", label: player.playbackSource.isPodcast ? "エピソードのメニュー" : "曲のメニュー") { showActions = true }
                    }
                    if let song = player.current {
                        SongArtwork(song: song, size: min(geo.size.width - 48, min(max(160, geo.size.height * 0.36), 360)), radius: 16)
                            .shadow(color: .black.opacity(0.35), radius: 30, y: 16).padding(.vertical, 6)
                        HStack(spacing: 16) {
                            VStack(alignment: .leading, spacing: 9) {
                                Text(song.title).font(.system(size: 25, weight: .bold)).tracking(-0.7).lineLimit(2)
                                if let show { ShowButton(title: show.isStation ? show.introduction : show.title) { page = show } }
                                else { Text(song.artist).font(.subheadline).foregroundStyle(Palette.secondary).lineLimit(1) }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                            let favorite = library.song(song.id)?.favorite == true
                            if player.parkedMusic != nil { ReturnToMusicButton() }
                            if !song.isLive {
                                IconButton(symbol: favorite ? "heart.fill" : "heart", label: favorite ? "お気に入りから外す" : "お気に入りに追加", color: favorite ? Palette.accent : Palette.text, size: 24) { library.toggleFavorite(song) }
                            }
                        }
                        if song.station != nil {
                            StationLine()
                        } else if song.isLive {
                            LiveSlider(clock: player.clock, window: { player.liveWindow }, seek: { player.seek($0) }, goLive: { player.goLive() })
                        } else {
                            PositionSlider(clock: player.clock, duration: player.duration) { player.seek($0) }
                        }
                        let talk = song.isLive || player.playbackSource.isPodcast
                        HStack(spacing: 0) {
                            if song.isLive { Spacer(minLength: 0) }
                            if song.station != nil { EmptyView() } // A station keeps nothing to go back to.
                            else if talk {
                                IconButton(symbol: "gobackward.15", label: "15秒戻す", size: 24) { player.skip(-15) }
                            } else {
                                IconButton(symbol: "shuffle", label: player.queue.shuffled ? "シャッフルをオフ" : "シャッフルをオン", color: player.queue.shuffled ? Palette.accent : Palette.secondary) { player.toggleShuffle() }
                            }
                            Spacer(minLength: 0)
                            if !song.isLive {
                                IconButton(symbol: "backward.end.fill", label: "前の曲", size: 29) { player.previous() }
                                Spacer(minLength: 0)
                            }
                            Button { player.toggle() } label: {
                                Image(systemName: player.playbackButtonSymbol)
                                    .font(.system(size: 29, weight: .semibold)).offset(x: player.playbackButtonSymbol == "pause.fill" ? 0 : 2)
                                    .foregroundStyle(.black).frame(width: 76, height: 76).background(Palette.text, in: Circle())
                            }.buttonStyle(.plain).accessibilityLabel(player.playbackButtonLabel)
                            Spacer(minLength: 0)
                            if !song.isLive {
                                IconButton(symbol: "forward.end.fill", label: "次の曲", size: 29) { player.next() }
                                Spacer(minLength: 0)
                            }
                            if song.station != nil { EmptyView() }
                            else if talk {
                                IconButton(symbol: "goforward.30", label: "30秒進める", size: 24) { player.skip(30) }
                            } else {
                                IconButton(symbol: player.queue.repeatMode.symbol, label: player.queue.repeatMode.label + "・切り替え", color: player.queue.repeatMode == .off ? Palette.secondary : Palette.accent) { player.toggleRepeat() }
                            }
                            if song.isLive { Spacer(minLength: 0) }
                        }
                        HStack {
                            Label(status(song), systemImage: library.isAvailable(song) ? "checkmark.circle.fill" : "antenna.radiowaves.left.and.right").font(.caption).foregroundStyle(Palette.secondary)
                            Spacer()
                            IconButton(symbol: "list.bullet", label: "再生キュー") { showQueue = true }
                        }.padding(.top, 4)
                        if song.hasYouTubeSource && !player.playbackSource.isPodcast {
                            LyricsCard(state: player.lyricsSongID.map { lyrics.state(for: $0) } ?? .loading, clock: player.clock) { showLyrics = true }
                                .id(song.id)
                        }
                    } else {
                        EmptyPanel(symbol: "music.note", title: "再生する曲を選んでください", detail: "保存した曲をライブラリから選べます。")
                    }
                }.padding(.horizontal, 24).padding(.bottom, 20)
            }.scrollIndicators(.hidden)
        }.foregroundStyle(Palette.text)
            .background(LinearGradient(colors: [Color(red: 0.27, green: 0.19, blue: 0.22), Palette.background, Palette.background], startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea())
            .sheet(isPresented: $showQueue) { QueueView() }
            .sheet(item: $page) { FollowPage(source: $0) }
            .sheet(isPresented: $showActions) {
                if let song = player.current {
                    SongActionsSheet(song: player.playbackSource.isPodcast ? song : library.song(song.id) ?? song,
                                     playFromContext: { player.play() },
                                     kind: player.playbackSource.isPodcast ? .podcast : .music)
                }
            }
            .loadsLyrics(lyrics)
            .fullScreenCover(isPresented: $showLyrics) { LyricsView(lyrics: lyrics) }
            .appFeedback()
    }
    /// The podcast, channel or station that plays. Music has no such page.
    private var show: FollowSource? { player.playbackSource.isPodcast ? player.current?.show : nil }
    private func status(_ song: Song) -> String {
        if library.isAvailable(song) { return "オフラインで再生" }
        if player.resolvingOnline { return "再生を準備中…" }
        if player.buffering { return "通信待ち…" }
        if song.isLive { return song.station == nil ? "ライブ配信" : "ラジオ放送" }
        return player.alternateAudioID != nil ? "公式音源版で再生" : "オンラインで再生"
    }
}

struct QueueView: View {
    @EnvironmentObject private var player: PlayerStore
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                if let song = player.current {
                    Section("再生中") { SongRow(song: song, trailing: player.playing ? "pause.fill" : "play.fill") { player.toggle() } more: { player.toggle() } }
                }
                Section("次に再生") {
                    if player.queue.upcoming.isEmpty { Text("次の曲はありません").foregroundStyle(Palette.secondary) }
                    ForEach(player.queue.upcoming, id: \.self) { id in
                        if let song = player.queuedSong(id) {
                            Button { player.jump(to: id) } label: {
                                HStack(spacing: 12) {
                                    SongArtwork(song: song, size: 44)
                                    VStack(alignment: .leading, spacing: 5) { Text(song.title).font(.subheadline); Text(song.artist).font(.caption).foregroundStyle(Palette.secondary) }
                                    Spacer(minLength: 0)
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityLabel("\(song.title)、\(song.artist)を再生")
                                .swipeActions { Button("外す", role: .destructive) { player.remove(id) } }
                        }
                    }
                }
                Section { Text(player.queue.repeatMode.label).font(.caption).foregroundStyle(Palette.secondary) }
            }.scrollContentBackground(.hidden).background(Palette.background)
                .navigationTitle("再生キュー").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("閉じる") { dismiss() } } }
        }
    }
}
