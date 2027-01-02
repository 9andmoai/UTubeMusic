import AVFoundation
import MediaPlayer
import UIKit

enum PlaybackSource: Equatable {
    case library, search, collection(String), podcast(String)

    var isPodcast: Bool { if case .podcast = self { return true }; return false }

    var title: String {
        switch self {
        case .library: return "このiPhoneのライブラリ"
        case .search: return "検索結果"
        case .collection(let title), .podcast(let title): return title
        }
    }
}

/// The position changes twice a second. Only the small views that show it observe this object.
@MainActor
final class PlaybackClock: ObservableObject {
    @Published fileprivate(set) var elapsed: Double = 0
}

@MainActor
final class PlayerStore: ObservableObject {
    @Published private(set) var current: Song?
    @Published private(set) var playing = false
    let clock = PlaybackClock()
    private(set) var elapsed: Double {
        get { clock.elapsed }
        set { if clock.elapsed != newValue { clock.elapsed = newValue } }
    }
    @Published private(set) var duration: Double = 0
    @Published private(set) var queue = PlaybackQueue()
    @Published private(set) var playbackSource = PlaybackSource.library
    @Published private(set) var resolvingOnline = false
    private var catalogSongs: [String: Song] = [:]
    @Published var error: String?
    @Published var normalizeVolume = UserDefaults.standard.object(forKey: "normalizeVolume") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(normalizeVolume, forKey: "normalizeVolume")
            player.volume = normalizeVolume ? normalizedVolume : 1
            preview.normalizationEnabled = normalizeVolume
            if !normalizeVolume, preparingVolume {
                volumeTask?.cancel(); preparingVolume = false
                if playAfterVolume { play() }
            } else if normalizeVolume, !preparingVolume, let current, let item = player.currentItem, item !== onlineItem,
                      library.isAvailable(current), current.loudnessFileName != current.fileName, let url = library.file(current.fileName) {
                // Keep playing while measuring; only the volume changes when the result arrives.
                measureVolume(current, url: url, item: item)
            }
        }
    }
    @Published var autoSkipIntro = UserDefaults.standard.object(forKey: "autoSkipIntro") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoSkipIntro, forKey: "autoSkipIntro") }
    }
    @Published private(set) var preparingIntro = false
    private var introTask: Task<Void, Never>?
    private var playAfterIntro = false
    private let introProbe: (URL, [String: String]) async -> Double?
    private var normalizedVolume: Float = 1
    private var volumeTask: Task<Void, Never>?
    @Published private(set) var preparingVolume = false
    private var playAfterVolume = false
    private var needsStartPosition = false
    private var seekingStart = false
    private var waitingForStartReadiness = false
    private var playAfterStart = false
    private var startSeekGeneration = UUID()
    var preparingStartPosition: Bool { seekingStart || waitingForStartReadiness }
    /// Playing now, or starting as soon as the current preparation finishes.
    private var intendsToPlay: Bool {
        wantsPlayback || resolvingOnline || playAfterStart || (preparingIntro && playAfterIntro) || (preparingVolume && playAfterVolume)
    }
    var playbackButtonSymbol: String { playing || intendsToPlay ? "pause.fill" : "play.fill" }
    var playbackButtonLabel: String { playbackButtonSymbol == "pause.fill" ? "一時停止" : "再生" }
    @Published private(set) var alternateAudioID: String?
    private var alternateIntroOffset: Double?
    private let recentIntroOffsets = NSCache<NSString, NSNumber>()
    var lyricsSongID: String? {
        guard !playbackSource.isPodcast, !resolvingOnline, let current, current.hasYouTubeSource else { return nil }
        return alternateAudioID ?? current.id
    }
    var playbackVolume: Float { player.volume }
    private let player = AVPlayer()
    private let request: ([String: String]) async throws -> EngineResponse
    private let streamItem: (URL, [String: Any]) -> AVPlayerItem
    private let stationAddress: (String) async -> URL?
    private let library: LibraryStore
    private let connection: Connection
    @Published private(set) var buffering = false
    private var wantsPlayback = false
    private var playbackWatch: Task<Void, Never>?
    private var progress = PlaybackProgress()
    private var recoveryAttempts = 0
    private var stable = 0.0
    private var heard = 0.0
    private var lastTick: TimeInterval?
    /// With the screen off nobody watches the position. While sound flows, wake the phone less often.
    private(set) var inBackground = false
    private var watchInterval: Double {
        inBackground && player.timeControlStatus == .playing && (isLive || duration - elapsed > 10) ? 2 : 0.5
    }
    private var lastStall: TimeInterval?
    private var sinceStall: Double? { lastStall.map { ProcessInfo.processInfo.systemUptime - $0 } }
    private var startedAutomatically = false
    private var skippedFailures = 0
    private weak var failedItem: AVPlayerItem?
    private var pendingSeek: (token: UUID, deadline: TimeInterval)?
    private var transition = UIBackgroundTaskIdentifier.invalid
    private struct ReadyStream {
        let response: EngineResponse
        let resolvedAt = Date()
        var intro: Double?
        var introChecked = false
    }
    private var readyStreams: [String: ReadyStream] = [:]
    private var preparing: (key: String, task: Task<ReadyStream?, Never>)?
    private var reported: (id: String, duration: Double, moving: Bool, elapsed: Double, at: TimeInterval)?
    private var artworkTask: Task<Void, Never>?
    private var onlineItem: AVPlayerItem?
    /// From here on a recording plays in short pieces. Opening it as one file takes longer the longer it is.
    static let longRecording = 600.0
    private var pieces: SoundPiecesList?
    private var wholeFileOnly: String?
    private var poorConnection: Bool { sinceStall.map { $0 < LoadAhead.recentStall } ?? false }
    private var sourceAudioDuration: Double?
    private var onlineDurationObservation: NSKeyValueObservation?
    private var finishedItem: AVPlayerItem?
    private var resumePosition: Double?
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var streamTask: Task<Void, Never>?
    private var streamGeneration = UUID()
    private var durationTask: Task<Void, Never>?
    private var notifications: [NSObjectProtocol] = []
    private var resumeAfterInterruption = false
    private var artwork: MPMediaItemArtwork?
    lazy var preview = PreviewController(suspendMain: { [weak self] in
        guard let self else { return false }
        let resume = self.intendsToPlay; self.pause(); return resume
    }, resumeMain: { [weak self] in self?.play() }, onError: { [weak self] message in self?.error = message })

    func togglePreview(_ song: Song) {
        let saved = library.song(song.id)
        let local = saved.flatMap { library.isAvailable($0) ? library.file($0.fileName) : nil }
        preview.normalizationEnabled = normalizeVolume
        preview.toggle(song, localURL: local)
    }

    init(library: LibraryStore, connection: Connection? = nil,
         introProbe: @escaping (URL, [String: String]) async -> Double? = { await IntroSilence.remote($0, headers: $1) },
         request: @escaping ([String: String]) async throws -> EngineResponse = { try await PythonService.shared.request($0) },
         streamItem: @escaping (URL, [String: Any]) -> AVPlayerItem = { AVPlayerItem(asset: AVURLAsset(url: $0, options: $1)) },
         stationAddress: @escaping (String) async -> URL? = { await RadioDirectory.shared.listened(to: $0) }) {
        recentIntroOffsets.countLimit = 128
        self.introProbe = introProbe
        self.request = request; self.streamItem = streamItem; self.stationAddress = stationAddress
        self.library = library
        self.connection = connection ?? Connection.shared
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        do { try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default) }
        catch { self.error = error.localizedDescription }
        observeTime()
        for (name, value) in [(UIApplication.didEnterBackgroundNotification, true), (UIApplication.willEnterForegroundNotification, false)] {
            notifications.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.setBackground(value)
                }
            })
        }
        notifications.append(NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in
                guard let self, let item = note.object as? AVPlayerItem, item === self.player.currentItem,
                      self.preview.song == nil else { return }
                self.finishPlayback(item)
            }
        })
        notifications.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in
                guard let self else { return }
                if type == AVAudioSession.InterruptionType.began.rawValue {
                    self.resumeAfterInterruption = self.intendsToPlay; self.pause()
                } else if self.resumeAfterInterruption && AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
                    self.play()
                }
                if type != AVAudioSession.InterruptionType.began.rawValue { self.resumeAfterInterruption = false }
            }
        })
        notifications.append(NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                Task { @MainActor in self?.pause() }
            }
        })
        notifications.append(NotificationCenter.default.addObserver(forName: .AVPlayerItemPlaybackStalled, object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in
                guard let self, let item = note.object as? AVPlayerItem, item === self.onlineItem else { return }
                self.lastStall = ProcessInfo.processInfo.systemUptime
                if self.wantsPlayback { self.beginTransition() } // In silence iOS would suspend the app before the sound returns.
            }
        })
        notifications.append(NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in
                guard let self, let item = note.object as? AVPlayerItem, item === self.player.currentItem else { return }
                self.handleFailure("この曲を最後まで再生できませんでした。再保存を試してください。")
            }
        })
        configureCommands()
    }
    private func observeTime() {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        guard !inBackground else { return } // The playback watch is enough.
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.tick(time.seconds)
            }
        }
    }
    func setBackground(_ value: Bool) {
        guard inBackground != value else { return }
        inBackground = value
        observeTime()
        if player.currentItem != nil { tick(player.currentTime().seconds) }
    }
    /// In the background the position is up to two seconds old. Read it before using or showing it.
    private func syncPosition() {
        if inBackground, player.currentItem?.status == .readyToPlay { follow(player.currentTime().seconds) }
    }
    private func follow(_ seconds: Double) {
        if let pendingSeek, ProcessInfo.processInfo.systemUptime > pendingSeek.deadline { self.pendingSeek = nil }
        if seconds.isFinite, !needsStartPosition, !seekingStart, pendingSeek == nil { elapsed = max(0, seconds) }
    }

    // MARK: Music that waits while a talk or a broadcast plays

    struct ParkedMusic {
        let queue: PlaybackQueue
        let catalogSongs: [String: Song]
        let queueSources: [String: PlaybackSource]
        let source: PlaybackSource
        let song: Song
        let position: Double?
    }
    @Published private(set) var parkedMusic: ParkedMusic?

    private func parkMusic() {
        // From one talk to the next, the music that already waits keeps waiting.
        guard let current, !playbackSource.isPodcast else { return }
        syncPosition()
        parkedMusic = ParkedMusic(queue: queue, catalogSongs: catalogSongs, queueSources: queueSources,
                                  source: playbackSource, song: current, position: startPosition)
        queue.repeatMode = .off // Repeating was chosen for the music.
    }
    func returnToMusic() {
        guard let parked = parkedMusic else { return }
        preview.stop(resume: false)
        parkedMusic = nil; error = nil
        queue = parked.queue; catalogSongs = parked.catalogSongs; queueSources = parked.queueSources
        playbackSource = parked.source
        load(parked.song, resumeAt: parked.position)
    }

    // MARK: Broadcasts

    var isLive: Bool { current?.isLive == true }
    /// The part of a broadcast that can be heard now. YouTube keeps about the last hour, a radio station nothing.
    var liveWindow: ClosedRange<Double>? {
        guard isLive, current?.station == nil, let range = player.currentItem?.seekableTimeRanges.last?.timeRangeValue else { return nil }
        let start = range.start.seconds, end = range.end.seconds
        guard start.isFinite, end.isFinite, end > start else { return nil }
        return start...end
    }
    func goLive() {
        guard let window = liveWindow else { return }
        seek(window.upperBound); play()
    }
    /// A broadcast can end between the search and the tap. Then its recording plays.
    private func setLive(_ value: Bool) {
        guard let id = current?.id, isLive != value else { return }
        current?.live = value ? true : nil
        catalogSongs[id]?.live = current?.live
        let position = value ? 0 : episodePosition(id)
        if position > 0, needsStartPosition, resumePosition == nil { resumePosition = position; elapsed = position }
    }

    func start(_ songs: [Song], at song: Song, shuffle: Bool = false, source: PlaybackSource = .library) {
        let available = songs.compactMap { candidate -> Song? in
            let saved = library.song(candidate.id)
            if var saved, library.isPlayable(saved) {
                saved.show = candidate.show ?? saved.show
                return saved
            }
            if source != .library, candidate.hasYouTubeSource || candidate.station != nil {
                var stream = candidate
                stream.onlineOnly = true
                return stream
            }
            return saved == nil && library.isPlayable(candidate) ? candidate : nil
        }
        guard let selected = available.first(where: { $0.id == song.id }) else {
            error = "音声ファイルが見つかりません。検索からオンライン再生を試してください。"
            return
        }
        if source.isPodcast { parkMusic() }
        else if let parked = parkedMusic { queue.repeatMode = parked.queue.repeatMode; parkedMusic = nil }
        catalogSongs = source != .library ? Dictionary(available.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }) : [:]
        queueSources = Dictionary(uniqueKeysWithValues: Set(available.map(\.id)).map { ($0, source) })
        playbackSource = source
        error = nil
        queue.start(available.map(\.id), at: song.id, shuffle: shuffle)
        load(selected)
    }

    func queuedSong(_ id: String) -> Song? {
        if var saved = library.song(id), library.isPlayable(saved) {
            saved.show = catalogSongs[id]?.show ?? saved.show
            return saved
        }
        return catalogSongs[id]
    }
    private var currentStartOffset: Double {
        guard let current else { return 0 }
        if playbackSource.isPodcast { return 0 }
        if alternateAudioID != nil {
            return autoSkipIntro ? min(alternateIntroOffset ?? 0, max(0, duration - 0.5)) : 0
        }
        return (queuedSong(current.id) ?? current).startOffset(duration: duration, automatic: autoSkipIntro)
    }

    func play() {
        preview.stop(resume: false)
        guard let current else { return }
        if resolvingOnline { return }
        guard let playable = player.currentItem, playable !== failedItem else {
            error = nil; load(current, resumeAt: startPosition); return
        }
        if preparingIntro { playAfterIntro = true; return }
        if preparingVolume { playAfterVolume = true; return }
        if seekingStart { playAfterStart = true; return }
        if needsStartPosition {
            let offset = resumePosition ?? currentStartOffset
            if offset > 0, let item = player.currentItem {
                if item.status != .readyToPlay {
                    waitingForStartReadiness = true; playAfterStart = true; return
                }
                needsStartPosition = false
                let token = UUID(); startSeekGeneration = token
                seekingStart = true; playAfterStart = true
                player.seek(to: CMTime(seconds: offset, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak item] success in
                    Task { @MainActor in
                        guard let self, let item, self.player.currentItem === item, self.startSeekGeneration == token else { return }
                        self.seekingStart = false
                        let resume = self.playAfterStart; self.playAfterStart = false
                        guard success else { self.pause(); self.error = "設定した開始位置に移動できませんでした。再生をやり直してください。"; return }
                        self.elapsed = offset; self.updateNowPlaying()
                        if resume { self.play() }
                    }
                }
                return
            }
            needsStartPosition = false
        }
        if duration > 0 && elapsed >= duration - 0.005 {
            seek(currentStartOffset)
            if needsStartPosition { play(); return }
        }
        // After a long pause the broadcast has moved on and the old position is gone.
        if let window = liveWindow, player.currentTime().seconds < window.lowerBound { seek(window.upperBound) }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            wantsPlayback = true; playAfterStart = false; finishedItem = nil
            player.play(); setPlaying(true); startPlaybackWatch(); updateNowPlaying()
        } catch { pauseMain(); self.error = error.localizedDescription }
    }
    private func pauseMain() {
        wantsPlayback = false; setBuffering(false); playbackWatch?.cancel(); playbackWatch = nil; progress.reset()
        playAfterIntro = false; playAfterStart = false; playAfterVolume = false
        player.pause(); setPlaying(false); endTransition(); updateNowPlaying()
    }
    // Publishing an unchanged value would redraw every screen that shows the player.
    private func setPlaying(_ value: Bool) { if playing != value { playing = value } }
    private func setBuffering(_ value: Bool) { if buffering != value { buffering = value } }
    private func setDuration(_ value: Double) {
        if duration != value { duration = value }
        if current != nil, current?.duration != value { current?.duration = value }
    }
    private func tick(_ seconds: Double) {
        follow(seconds)
        setPlaying(player.rate > 0)
        checkpoint()
        if player.timeControlStatus == .playing {
            let now = ProcessInfo.processInfo.systemUptime, passed = max(0, now - (lastTick ?? now))
            lastTick = now
            endTransition(); skippedFailures = 0; stable += passed; heard += passed
            if stable >= 30 { recoveryAttempts = 0 } // 30 seconds without trouble.
        } else { stable = 0; lastTick = nil }
        prepareNext()
        refreshNowPlaying()
    }
    /// iOS suspends the app soon after sound stops. Ask for time to start the next song in the background.
    private func beginTransition() {
        guard transition == .invalid else { return }
        transition = UIApplication.shared.beginBackgroundTask(withName: "Start the next song") { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.endTransition()
            }
        }
    }
    private func endTransition() {
        guard transition != .invalid else { return }
        let finished = transition; transition = .invalid
        UIApplication.shared.endBackgroundTask(finished)
    }
    func pause() {
        streamGeneration = UUID()
        streamTask?.cancel()
        if resolvingOnline { preparingIntro = false }
        resolvingOnline = false
        preview.stop(resume: false)
        pauseMain()
        if current?.station != nil { closeStation() }
    }
    /// A paused station would go on sending sound that nobody hears. Playing connects again, to what is on air then.
    private func closeStation() {
        statusObservation = nil; onlineDurationObservation = nil; onlineItem = nil
        player.replaceCurrentItem(with: nil)
    }
    func toggle() {
        if preview.song != nil { preview.stop(resume: false) }
        else { playing || intendsToPlay ? pause() : play() }
    }
    func skip(_ seconds: Double) { syncPosition(); seek(elapsed + seconds) }
    func seek(_ seconds: Double) {
        preview.stop(resume: false)
        let window = liveWindow
        guard seconds.isFinite, !isLive || window != nil else { return }
        let resume = playAfterStart
        resetStartPreparation(); progress.reset(); finishedItem = nil
        elapsed = min(max(window?.lowerBound ?? 0, seconds), window?.upperBound ?? max(0, duration))
        if let item = player.currentItem, item.status == .readyToPlay {
            let token = UUID()
            pendingSeek = (token, ProcessInfo.processInfo.systemUptime + 10)
            let tolerance = isLive ? CMTime(seconds: 2, preferredTimescale: 600) : .zero
            player.seek(to: CMTime(seconds: elapsed, preferredTimescale: 600), toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
                Task { @MainActor in if let self, self.pendingSeek?.token == token { self.pendingSeek = nil } }
            }
            if resume { play() }
        } else {
            // Nothing to move yet. Start from this position once the audio is ready.
            resumePosition = elapsed; needsStartPosition = true
            if resume || wantsPlayback {
                wantsPlayback = false; playbackWatch?.cancel(); playbackWatch = nil
                player.pause(); play()
            }
        }
        updateNowPlaying()
    }
    /// Where to continue after loading the current song again. nil means its usual starting point.
    private var startPosition: Double? { needsStartPosition ? resumePosition : elapsed }
    func next(automatically: Bool = false) {
        preview.stop(resume: false)
        // Skip missing files, without recursion or an infinite repeat loop.
        var inspected = Set<String>()
        while let id = queue.advance(automatically: automatically) {
            guard inspected.insert(id).inserted else { break }
            if automatically, id == current?.id, replay() { return }
            if let song = queuedSong(id), library.isPlayable(song) { load(song, automatic: automatically); return }
        }
        pause()
        if automatically { seek(duration) }
    }
    /// Repeating a song needs neither a new link nor a second download.
    private func replay() -> Bool {
        guard let current, let item = player.currentItem, item === finishedItem, item !== failedItem, item.status == .readyToPlay else { return false }
        // It may have been saved while it was playing. Then use the file.
        if item === onlineItem, let saved = library.song(current.id), library.isAvailable(saved) { return false }
        beginTransition()
        playbackWatch?.cancel(); playbackWatch = nil
        stable = 0; lastTick = nil; recoveryAttempts = 0; startedAutomatically = true
        seek(currentStartOffset); play()
        return true
    }
    func previous() {
        preview.stop(resume: false)
        syncPosition()
        let offset = currentStartOffset
        if isLive { if queue.index == 0 { return } } // A broadcast has no beginning to go back to.
        else if elapsed > offset + 3 || queue.index == 0 { seek(offset); return }
        if let id = queue.previous(), let song = queuedSong(id), library.isPlayable(song) { load(song) }
        else { seek(offset) }
    }
    /// Play a song further down the queue now.
    func jump(to id: String) {
        guard queue.upcoming.contains(id), let song = queuedSong(id), library.isPlayable(song) else { return }
        preview.stop(resume: false)
        queue.jump(to: id); load(song)
    }
    func toggleShuffle() { queue.toggleShuffle() }
    func toggleRepeat() { queue.repeatMode = queue.repeatMode.next }
    private var queueSources: [String: PlaybackSource] = [:]
    struct ContinueEpisode: Codable, Identifiable {
        var id: String { song.id }
        let song: Song
        let show: String
    }
    static let continuedLimit = 6
    @Published private(set) var continuedEpisodes = PlayerStore.savedEpisodes()

    nonisolated private static func savedEpisodes() -> [ContinueEpisode] {
        let defaults = UserDefaults.standard, decoder = JSONDecoder()
        if let data = defaults.data(forKey: "continuedEpisodes"), let saved = try? decoder.decode([ContinueEpisode].self, from: data) { return saved }
        // Up to 0.5.2 only the last episode was remembered.
        guard let data = defaults.data(forKey: "continuedEpisode"), let last = try? decoder.decode(ContinueEpisode.self, from: data) else { return [] }
        return [last]
    }
    private func setContinued(_ episodes: [ContinueEpisode]) {
        continuedEpisodes = Array(episodes.prefix(Self.continuedLimit))
        UserDefaults.standard.set(try? JSONEncoder().encode(continuedEpisodes), forKey: "continuedEpisodes")
        UserDefaults.standard.removeObject(forKey: "continuedEpisode")
    }
    private func remember(_ song: Song, show: String) {
        guard continuedEpisodes.first?.song.id != song.id || continuedEpisodes.first?.song.live != song.live else { return }
        setContinued([ContinueEpisode(song: song, show: show)] + continuedEpisodes.filter { $0.song.id != song.id })
    }
    /// Heard to the end, where to continue, or the length.
    func episodeLabel(_ song: Song) -> String {
        if UserDefaults.standard.bool(forKey: "episode.finished." + song.id) { return "再生済み" }
        let position = episodePosition(song.id)
        return position > 0 ? "続きから · " + Song.clock(position) : song.timeLabel
    }
    func episodePosition(_ id: String) -> Double {
        UserDefaults.standard.double(forKey: "episode.position." + id)
    }
    private func checkpoint() {
        guard case let .podcast(show) = playbackSource, let current, playing,
              !needsStartPosition, !seekingStart else { return }
        // A broadcast moves on by itself, so there is no position to keep.
        if isLive { remember(current, show: show); return }
        guard elapsed.isFinite, elapsed >= 1, abs(episodePosition(current.id) - elapsed) >= 3 else { return }
        objectWillChange.send() // Lists show this saved position.
        UserDefaults.standard.removeObject(forKey: "episode.finished." + current.id)
        UserDefaults.standard.set(elapsed, forKey: "episode.position." + current.id)
        remember(current, show: show)
    }
    func enqueue(_ song: Song, next: Bool = false) {
        var playable = library.song(song.id) ?? song
        if !library.isAvailable(playable) && playable.hasYouTubeSource { playable.onlineOnly = true }
        guard library.isPlayable(playable) else { return }
        let source: PlaybackSource = library.song(song.id) == nil ? .search : .library
        if current == nil { start([playable], at: playable, source: source); return }
        catalogSongs[song.id] = playable
        if queueSources[song.id] == nil { queueSources[song.id] = source }
        queue.schedule(song.id, next: next)
    }
    func remove(_ id: String) {
        if parkedMusic?.song.id == id { parkedMusic = nil }
        let wasCurrent = current?.id == id, resume = intendsToPlay
        catalogSongs.removeValue(forKey: id)
        queue.remove(id)
        if wasCurrent {
            introTask?.cancel(); preparingIntro = false; resetStartPreparation(); pause(); volumeTask?.cancel(); preparingVolume = false; artworkTask?.cancel(); player.replaceCurrentItem(with: nil); current = nil; elapsed = 0; duration = 0
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil; reported = nil
            if let next = queue.current, let song = queuedSong(next), library.isPlayable(song) { load(song, autoplay: resume) }
        }
    }
    func refreshAfterAudioRepair() {
        guard let current, let updated = library.song(current.id), library.isAvailable(updated),
              updated.fileName != current.fileName || updated.duration != current.duration else { return }
        load(updated, autoplay: intendsToPlay, resumeAt: startPosition.map { min($0, updated.duration) })
    }
    func releaseRemovedDownload(_ id: String) {
        if preview.song?.id == id { preview.stop(resume: current?.id != id) }
        guard current?.id == id else { return }
        introTask?.cancel(); preparingIntro = false; resetStartPreparation(); pause()
        volumeTask?.cancel(); preparingVolume = false
        durationTask?.cancel(); statusObservation = nil
        player.replaceCurrentItem(with: nil)
        alternateAudioID = nil; alternateIntroOffset = nil
        current = library.song(id)
        elapsed = 0; duration = current?.duration ?? 0; needsStartPosition = true
        updateNowPlaying()
        // Keep queue position, shuffle order and repeat mode. The next play
        // resolves the online audio instead of continuing an unlinked local file.
    }
    private func finishStartReadiness() {
        guard waitingForStartReadiness else { return }
        waitingForStartReadiness = false
        if playAfterStart { play() }
    }
    private func resetStartPreparation() {
        resumePosition = nil; startSeekGeneration = UUID(); waitingForStartReadiness = false; seekingStart = false; playAfterStart = false; needsStartPosition = false; pendingSeek = nil
    }
    private func load(_ song: Song, autoplay: Bool = true, resumeAt: Double? = nil, recovering: Bool = false, automatic: Bool = false) {
        if autoplay { beginTransition() }
        playbackWatch?.cancel(); playbackWatch = nil; wantsPlayback = false; setBuffering(false); progress.reset()
        onlineItem = nil; pieces = nil; onlineDurationObservation = nil; sourceAudioDuration = nil; finishedItem = nil; stable = 0; lastTick = nil
        if !recovering {
            heard = 0; recoveryAttempts = 0; startedAutomatically = automatic
            if !automatic { skippedFailures = 0 }
        }
        preview.stop(resume: false)
        let song = queuedSong(song.id) ?? song
        alternateAudioID = nil; alternateIntroOffset = nil
        resolvingOnline = false
        introTask?.cancel(); preparingIntro = false; playAfterIntro = false
        playbackSource = queueSources[song.id] ?? playbackSource
        resetStartPreparation(); resumePosition = song.isLive ? nil : resumeAt ?? (playbackSource.isPodcast ? episodePosition(song.id) : nil); needsStartPosition = true
        streamGeneration = UUID(); streamTask?.cancel()
        volumeTask?.cancel(); preparingVolume = false; playAfterVolume = false
        normalizedVolume = 1; player.volume = 1
        if !library.isAvailable(song), song.onlineOnly == true {
            loadOnline(song, autoplay: autoplay, recovering: recovering); return
        }
        preparing?.task.cancel(); preparing = nil
        guard let url = library.file(song.fileName), library.isAvailable(song) else { pause(); error = "音声ファイルが見つかりません。"; return }
        statusObservation = nil
        durationTask?.cancel()
        player.pause()
        let item = AVPlayerItem(url: url)
        current = song; elapsed = resumePosition ?? 0; duration = song.duration
        if song.audioTimingVersion == 1, duration.isFinite, duration > 0 {
            item.forwardPlaybackEndTime = CMTime(seconds: duration, preferredTimescale: 44100)
        } else {
            durationTask = Task { [weak self, weak item] in
                do {
                    let timing = try await AudioTiming.read(url)
                    try Task.checkCancellation()
                    guard let self, let item, self.player.currentItem === item, self.current?.id == song.id else { return }
                    self.setDuration(timing.duration)
                    item.forwardPlaybackEndTime = CMTime(seconds: timing.duration, preferredTimescale: 44100)
                    if let fileName = song.fileName {
                        do { try self.library.updateAudioDuration(song.id, expectedFileName: fileName,
                                                                  duration: timing.duration) }
                        catch { self.library.message = error.localizedDescription }
                    }
                    self.updateNowPlaying()
                } catch is CancellationError { }
                catch {
                    guard let self, let item, self.player.currentItem === item else { return }
                    self.pause(); self.error = error.localizedDescription
                }
            }
        }
        loadArtwork(song)
        player.replaceCurrentItem(with: item)
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            let failed = item.status == .failed
            let detail = item.error?.localizedDescription
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                if failed { self.handleFailure(detail ?? "この曲を再生できません。") }
                else if item.status == .readyToPlay { self.finishStartReadiness() }
            }
        }
        setPlaying(false)
        if !playbackSource.isPodcast, autoSkipIntro, song.introSkipSeconds == nil, song.detectedIntroSeconds == nil {
            preparingIntro = true; playAfterIntro = autoplay
            introTask = Task { [weak self, weak item] in
                let result = try? await IntroSilence.read(url)
                guard !Task.isCancelled, let self, let item, self.player.currentItem === item else { return }
                if let result { try? self.library.cacheDetectedIntro(song.id, seconds: result, fileName: song.fileName) }
                self.preparingIntro = false
                if self.playAfterIntro { self.play() }
            }
        }
        if normalizeVolume, song.loudnessFileName != song.fileName {
            preparingVolume = true; playAfterVolume = autoplay
            measureVolume(song, url: url, item: item)
        } else {
            normalizedVolume = Loudness.volume(lufs: song.measuredLoudness)
            player.volume = normalizeVolume ? normalizedVolume : 1
            if autoplay { play() } else { updateNowPlaying() }
        }
    }
    private func measureVolume(_ song: Song, url: URL, item: AVPlayerItem) {
        volumeTask?.cancel()
        volumeTask = Task { [weak self, weak item] in
            let lufs: Double?, measured: Bool
            do { lufs = try await Loudness.read(url); measured = true }
            catch { lufs = nil; measured = false }
            guard !Task.isCancelled, let self, let item, self.player.currentItem === item else { return }
            self.normalizedVolume = Loudness.volume(lufs: lufs)
            self.player.volume = self.normalizeVolume ? self.normalizedVolume : 1
            if measured, let name = song.fileName {
                try? self.library.cacheLoudness(song.id, fileName: name, lufs: lufs)
                self.current?.measuredLoudness = lufs; self.current?.loudnessFileName = name
            }
            guard self.preparingVolume else { return }
            self.preparingVolume = false
            if self.playAfterVolume { self.play() }
            self.checkpoint()
            self.updateNowPlaying()
        }
    }
    private func loadArtwork(_ song: Song) {
        artworkTask?.cancel(); artwork = nil
        if let url = library.file(song.artworkName), let image = UIImage(contentsOfFile: url.path) {
            artwork = Self.mediaArtwork(image); return
        }
        if let show = song.show, show.isStation {
            artworkTask = Task { [weak self] in
                guard let image = await StationLogos.shared.image(for: show), !Task.isCancelled, let self, self.current?.id == song.id else { return }
                self.artwork = Self.mediaArtwork(image)
                self.updateNowPlaying()
            }
            return
        }
        guard let url = song.thumbnail.flatMap(URL.init(string:)) else { return }
        artworkTask = Task { [weak self] in
            guard let data = await ArtworkCache.shared.data(for: url), let image = UIImage(data: data),
                  !Task.isCancelled, let self, self.current?.id == song.id else { return }
            self.artwork = Self.mediaArtwork(image)
            self.updateNowPlaying()
        }
    }
    // The system asks for the image on its own thread.
    nonisolated private static func mediaArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    // MARK: Online streams

    private static func streamURL(_ response: EngineResponse) -> URL? {
        guard let text = response.url, let url = URL(string: text), url.scheme == "https",
              url.host?.hasSuffix(".googlevideo.com") == true else { return nil }
        return url
    }
    private static func streamRequest(_ song: Song, podcast: Bool) -> [String: String] {
        var values = ["op": "resolve", "id": song.id, "allow_official_audio": podcast ? "0" : "1", "links_only": "1"]
        if song.isLive { values["live"] = "1" }
        else if song.duration >= longRecording { values["pieces"] = "1" }
        return values
    }
    private func streamKey(_ id: String, podcast: Bool) -> String { (podcast ? "podcast " : "music ") + id }
    private func readyStream(_ key: String) -> ReadyStream? {
        // Links last about six hours but stop working when the connection changes. Recovery then asks for a new one.
        guard let ready = readyStreams[key], (0..<3600).contains(Date().timeIntervalSince(ready.resolvedAt)) else { return nil }
        return ready
    }
    private func keep(_ ready: ReadyStream, for key: String) {
        guard ready.response.live != true else { return } // By the next time the broadcast may have ended.
        readyStreams[key] = ready
        if readyStreams.count > 4, let oldest = readyStreams.min(by: { $0.value.resolvedAt < $1.value.resolvedAt }) {
            readyStreams[oldest.key] = nil
        }
    }
    private func needsIntro(_ song: Song, podcast: Bool, response: EngineResponse) -> Bool {
        // Reading ahead for silence would only delay a long recording.
        !podcast && autoSkipIntro && song.duration < Self.longRecording &&
            (response.audio_source_id != nil || (song.introSkipSeconds == nil && song.detectedIntroSeconds == nil))
    }
    private func findIntro(_ ready: ReadyStream, song: Song, url: URL) async -> ReadyStream {
        guard !ready.introChecked else { return ready }
        var ready = ready
        let source = (ready.response.audio_source_id ?? song.id) as NSString
        if let cached = recentIntroOffsets.object(forKey: source) {
            ready.intro = cached.doubleValue
        } else {
            ready.intro = await introProbe(url, ready.response.headers ?? [:])
            if let value = ready.intro, value.isFinite, (0...8).contains(value) {
                recentIntroOffsets.setObject(NSNumber(value: value), forKey: source)
            }
        }
        ready.introChecked = true
        return ready
    }
    /// Look up the next song during the last minute of this one, so it can start without a gap.
    /// A poor connection needs more time.
    private func prepareNext() {
        guard wantsPlayback, !resolvingOnline, duration > 0, duration - elapsed <= (poorConnection ? 180 : 60),
              let id = queue.upNext, let song = queuedSong(id), !library.isAvailable(song), song.onlineOnly == true else { return }
        let podcast = (queueSources[id] ?? playbackSource).isPodcast, key = streamKey(id, podcast: podcast)
        guard preparing?.key != key, readyStream(key) == nil else { return }
        preparing?.task.cancel()
        let task = Task<ReadyStream?, Never> { [weak self, request] in
            guard let response = try? await request(Self.streamRequest(song, podcast: podcast)), !Task.isCancelled,
                  let self, let url = Self.streamURL(response) else { return nil }
            var ready = ReadyStream(response: response)
            if self.needsIntro(song, podcast: podcast, response: response) {
                ready = await self.findIntro(ready, song: song, url: url)
            }
            guard !Task.isCancelled else { return nil }
            self.keep(ready, for: key)
            return ready
        }
        preparing = (key, task)
    }
    private func handleFailure(_ message: String) {
        // play() loads a failed song again, so a paused song that lost its connection needs no message.
        failedItem = player.currentItem
        guard let current, intendsToPlay else { return }
        let online = onlineItem != nil && player.currentItem === onlineItem
        // If the pieces cannot be opened, the second attempt uses the whole file.
        if online, pieces != nil, connection.online, player.currentItem?.status == .failed { wholeFileOnly = current.id }
        if online, recoveryAttempts == 0 {
            recoveryAttempts += 1
            load(current, resumeAt: startPosition, recovering: true)
        } else {
            stopAfterFailure(online ? stationFailure ?? "オンライン再生に失敗しました。通信を確認して再生し直してください。" : message)
        }
    }
    private var stationFailure: String? {
        guard let current, current.station != nil else { return nil }
        return "「\(current.title)」につながりませんでした。放送が止まっているか、局が引っ越した可能性があります。"
    }
    /// One broken song must not end the music. Give up after three in a row.
    /// Without a connection every online song would fail, so stay at this one unless the next is saved.
    private func stopAfterFailure(_ message: String) {
        if startedAutomatically, skippedFailures < 3, queue.repeatMode != .one, let current, let next = queue.upNext, next != current.id,
           connection.online || queuedSong(next).map(library.isAvailable) == true {
            skippedFailures += 1
            error = "「\(current.title)」を再生できなかったため、次の曲へ進みました。"
            self.next(automatically: true)
        } else {
            pause(); error = connection.online ? message : "通信が切れているため、止めました。つながってから再生ボタンを押すと、続きから再生します。"
        }
    }
    private func loadOnline(_ song: Song, autoplay: Bool, recovering: Bool) {
        let token = streamGeneration
        let podcast = playbackSource.isPodcast, key = streamKey(song.id, podcast: podcast)
        durationTask?.cancel(); statusObservation = nil
        player.pause(); player.replaceCurrentItem(with: nil)
        current = song; elapsed = resumePosition ?? 0; duration = song.duration; setPlaying(false)
        loadArtwork(song)
        if recovering { readyStreams.removeAll() }
        let prepared = !recovering && preparing?.key == key ? preparing?.task : nil
        if prepared == nil { preparing?.task.cancel() }
        preparing = nil
        // play() looks up the audio when the listener asks for it.
        guard autoplay else { updateNowPlaying(); return }
        resolvingOnline = true; updateNowPlaying()
        if let address = song.station { openStation(song, at: address, recovering: recovering); return }
        streamTask = Task { [weak self] in
            do {
                guard let self else { return }
                var found = self.readyStream(key)
                if found == nil, let prepared { found = await prepared.value; try Task.checkCancellation() }
                if found == nil { found = ReadyStream(response: try await self.request(Self.streamRequest(song, podcast: podcast))) }
                guard var ready = found, let url = Self.streamURL(ready.response) else { throw AppFailure("音声の取得先を確認できません。") }
                self.keep(ready, for: key)
                try Task.checkCancellation()
                guard self.streamGeneration == token else { return }
                let response = ready.response
                let alternate = response.audio_source_id
                let usesAlternate = alternate != nil
                if self.needsIntro(song, podcast: podcast, response: response) {
                    self.preparingIntro = true
                    ready = await self.findIntro(ready, song: song, url: url)
                    guard !Task.isCancelled, self.streamGeneration == token else { return }
                    self.keep(ready, for: key)
                    if let result = ready.intro, result.isFinite, (0...8).contains(result) {
                        if usesAlternate {
                            self.alternateIntroOffset = result
                        } else {
                            self.current?.detectedIntroSeconds = result
                            if var candidate = self.catalogSongs[song.id] {
                                candidate.detectedIntroSeconds = result
                                self.catalogSongs[song.id] = candidate
                            }
                            try? self.library.cacheDetectedIntro(song.id, seconds: result, fileName: nil)
                        }
                    }
                    self.preparingIntro = false
                }
                var options: [String: Any] = [:]
                if let agent = response.headers?.first(where: { $0.key.lowercased() == "user-agent" })?.value { options[AVURLAssetHTTPUserAgentKey] = agent }
                self.normalizedVolume = Loudness.sourceVolume(response.loudness_db ?? (usesAlternate ? nil : song.sourceLoudnessDB))
                self.player.volume = self.normalizeVolume ? self.normalizedVolume : 1
                if !usesAlternate, self.library.song(song.id) != nil {
                    try? self.library.cacheSourceLoudness(song.id, db: response.loudness_db)
                }
                let pieces = self.wholeFileOnly == song.id ? nil
                    : SoundPiecesList(response.pieces ?? [], lightFirst: recovering || self.poorConnection)
                let item = self.streamItem(pieces?.address ?? url, options)
                pieces?.attach(to: item); self.pieces = pieces
                self.alternateAudioID = alternate
                self.setLive(response.live == true)
                if podcast, self.current?.show == nil, let show = response.song?.show {
                    // An episode remembered by an older version does not know its channel yet.
                    self.current?.show = show
                    self.catalogSongs[song.id]?.show = show
                }
                self.open(item, duration: self.isLive ? 0 : response.song?.duration ?? song.duration, sound: response.audio_duration)
            } catch is CancellationError {} catch {
                guard let self, self.streamGeneration == token else { return }
                self.resolvingOnline = false; self.preparingIntro = false
                self.stopAfterFailure(error.localizedDescription)
            }
        }
    }
    /// A station's address is known before it plays, so there is nothing to look up first.
    private func openStation(_ song: Song, at known: URL, recovering: Bool) {
        let token = streamGeneration, ask = self.stationAddress
        streamTask = Task { [weak self] in
            var address = known
            if recovering, let present = await ask(song.id) { address = present } // It may have moved.
            guard let self, !Task.isCancelled, self.streamGeneration == token else { return }
            self.open(self.streamItem(address, [:]), duration: 0, sound: nil)
            if !recovering { _ = await ask(song.id) }
        }
    }
    private func open(_ item: AVPlayerItem, duration length: Double, sound: Double?) {
        onlineItem = item; sourceAudioDuration = OnlineTiming.valid(sound)
        duration = length
        // Rounded video/catalog metadata must not force an audio end time.
        onlineDurationObservation = item.observe(\.duration, options: [.initial, .new]) { [weak self, weak item] _, _ in
            Task { @MainActor in
                guard let self, let item, self.player.currentItem === item else { return }
                self.refreshOnlineTiming(item)
            }
        }
        loadAhead(item)
        player.replaceCurrentItem(with: item)
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                if item.status == .failed { self.handleFailure("") }
                else if item.status == .readyToPlay {
                    self.refreshOnlineTiming(item)
                    self.finishStartReadiness()
                }
            }
        }
        refreshOnlineTiming(item)
        resolvingOnline = false
        play()
    }
    private func loadAhead(_ item: AVPlayerItem) {
        guard !isLive else { return } // There is nothing ahead of a broadcast. iOS keeps the right distance itself.
        let seconds = LoadAhead.seconds(heard: heard, waiting: item !== player.currentItem || player.timeControlStatus != .playing, sinceStall: sinceStall)
        if item.preferredForwardBufferDuration != seconds { item.preferredForwardBufferDuration = seconds }
    }
    private func refreshOnlineTiming(_ item: AVPlayerItem) {
        guard item === player.currentItem, item === onlineItem else { return }
        guard !isLive else { refreshNowPlaying(); return }
        let media = OnlineTiming.valid(item.duration.seconds)
        if let end = OnlineTiming.endpoint(stream: sourceAudioDuration, media: media) {
            setDuration(end)
        }
        // Retain the prior DASH header repair only when AAC-format timing provides
        // an independent bound and the container is demonstrably longer.
        let bound: Double? = {
            guard let sourceAudioDuration, let media, media-sourceAudioDuration > max(1, sourceAudioDuration*0.1) else { return nil }
            return sourceAudioDuration
        }()
        let target = bound.map { CMTime(seconds: $0, preferredTimescale: 44100) } ?? .invalid
        if CMTimeCompare(item.forwardPlaybackEndTime, target) != 0 { item.forwardPlaybackEndTime = target }
        refreshNowPlaying()
    }
    private func finishPlayback(_ item: AVPlayerItem) {
        guard item === player.currentItem, finishedItem !== item, wantsPlayback, preview.song == nil else { return }
        if current?.station != nil { handleFailure(""); return } // A station never ends. The connection did.
        if isLive {
            // The broadcast is over. Playing it again asks for it anew and finds the recording.
            finishedItem = item; failedItem = item
            if queue.upNext == nil { pauseMain() } else { next(automatically: true) }
            return
        }
        if playbackSource.isPodcast, let current {
            UserDefaults.standard.set(true, forKey: "episode.finished." + current.id)
            UserDefaults.standard.removeObject(forKey: "episode.position." + current.id)
            setContinued(continuedEpisodes.filter { $0.song.id != current.id })
        }
        finishedItem = item; next(automatically: true)
    }
    private func startPlaybackWatch() {
        guard playbackWatch == nil, let item = player.currentItem else { return }
        playbackWatch = Task { [weak self, weak item] in
            while !Task.isCancelled {
                let interval = self?.watchInterval ?? 0.5
                do { try await Task.sleep(for: .seconds(interval), tolerance: .seconds(interval / 4)) } catch { return }
                guard let self, let item, self.player.currentItem === item, self.wantsPlayback else { return }
                if self.inBackground { self.tick(item.currentTime().seconds) }
                if item === self.onlineItem { self.refreshOnlineTiming(item); self.loadAhead(item) }
                self.setBuffering(self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate)
                if self.buffering { self.beginTransition() }
                let endpoint = item === self.onlineItem ? OnlineTiming.endpoint(stream: self.sourceAudioDuration, media: item.duration.seconds) : OnlineTiming.valid(self.duration)
                let loaded = item === self.onlineItem ? item.loadedTimeRanges.reduce(0) { $0 + $1.timeRangeValue.duration.seconds } : nil
                let action = self.progress.observe(position: item.currentTime().seconds, endpoint: endpoint, loaded: loaded,
                    now: ProcessInfo.processInfo.systemUptime,
                    wantsPlayback: self.wantsPlayback && !self.preparingVolume && !self.preparingIntro && !self.preparingStartPosition,
                    recoveries: self.recoveryAttempts,
                    patience: self.pieces != nil && item.status != .readyToPlay ? 30 : 12) // The list of a very long recording is large.
                switch action {
                case .finish: self.finishPlayback(item); return
                case .recover, .failed:
                    guard item === self.onlineItem, let song = self.current else { continue }
                    // A new link does not help without a connection. Keep waiting for it.
                    guard self.connection.online else { self.progress.reset(); continue }
                    self.lastStall = ProcessInfo.processInfo.systemUptime
                    guard action == .recover else {
                        self.stopAfterFailure(self.stationFailure ?? "オンライン再生が進まないため停止しました。通信を確認して再生し直してください。"); return
                    }
                    let position = max(0, item.currentTime().seconds)
                    self.recoveryAttempts += 1
                    self.load(song, resumeAt: position, recovering: true); return
                case .none: break
                }
            }
        }
    }
    /// The lock screen advances the position itself. Report again only when it would be wrong.
    private func refreshNowPlaying() {
        guard let current, let reported else { updateNowPlaying(); return }
        let expected = reported.elapsed + (reported.moving ? ProcessInfo.processInfo.systemUptime - reported.at : 0)
        if reported.id != current.id || reported.moving != (playing && !buffering) ||
            abs(reported.duration - duration) > 0.01 || abs(expected - elapsed) > 1 { updateNowPlaying() }
    }
    private func updateNowPlaying() {
        syncPosition()
        guard let current else { return }
        let moving = playing && !buffering
        reported = (current.id, duration, moving, elapsed, ProcessInfo.processInfo.systemUptime)
        var info: [String: Any] = [MPMediaItemPropertyTitle: current.title,
                                  MPMediaItemPropertyArtist: current.artist,
                                  MPNowPlayingInfoPropertyIsLiveStream: isLive,
                                  MPNowPlayingInfoPropertyPlaybackRate: moving ? 1.0 : 0.0,
                                  MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue]
        if !isLive {
            info[MPMediaItemPropertyPlaybackDuration] = duration
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
    private func configureCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in Task { @MainActor in self?.play() }; return .success }
        center.pauseCommand.addTarget { [weak self] _ in Task { @MainActor in self?.pause() }; return .success }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in Task { @MainActor in self?.toggle() }; return .success }
        center.nextTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.next() }; return .success }
        center.previousTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.previous() }; return .success }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let seconds = event.positionTime
            Task { @MainActor in self?.seek(seconds) }
            return .success
        }
    }
}
