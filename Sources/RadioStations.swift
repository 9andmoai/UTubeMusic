import Foundation

/// Stations chosen by hand. scripts/check_stations.py listens to all of them before a release.
struct StationGroup: Decodable, Identifiable {
    let id: String
    let title: String
    let symbol: String
    let stations: [FollowSource]

    static let all: [StationGroup] = {
        guard let url = Bundle.main.url(forResource: "stations", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([StationGroup].self, from: data)) ?? []
    }()
    /// Chosen stations by name, place or genre, in Japanese too.
    static func matching(_ text: String) -> [FollowSource] {
        all.flatMap(\.stations).filter { $0.title.localizedStandardContains(text) || $0.subtitle.localizedStandardContains(text) }
    }
}

extension FollowSource {
    /// The iPhone opens only encrypted addresses.
    var address: URL? {
        guard isStation, let stream, let url = URL(string: stream), url.scheme == "https", url.host != nil else { return nil }
        return url
    }
    /// A station plays like a broadcast that never ends.
    var broadcast: Song? {
        guard address != nil else { return nil }
        var song = Song(id: id, title: title, artist: detail, duration: 0, thumbnail: thumbnail)
        song.live = true
        song.show = self
        return song
    }
}

extension Song {
    /// Set for a radio station only. Its sound does not come from YouTube.
    var station: URL? { show?.address }
}

/// Looks for stations in radio-browser.info, a free public directory that needs no account.
actor RadioDirectory {
    static let shared = RadioDirectory()
    static let servers = ["de1", "de2", "fi1", "all"]
    private static let limit = 40
    private static let lifetime: TimeInterval = 900
    /// The directory names its genres in English.
    private static let genres = ["ニュース": "news", "ジャズ": "jazz", "クラシック": "classical", "アニメ": "anime", "ロック": "rock",
                                 "ポップス": "pop", "スポーツ": "sports", "トーク": "talk", "ボサノバ": "bossa nova", "ボサノヴァ": "bossa nova",
                                 "レゲエ": "reggae", "ヒップホップ": "hip hop", "テクノ": "techno", "ハウス": "house", "アンビエント": "ambient",
                                 "ブルース": "blues", "カントリー": "country", "シティポップ": "city pop", "j-pop": "jpop"]
    /// Listed under the name and website of a station in Kamakura, but sends something else.
    private static let mislabelled: Set<String> = ["405566fa-dd30-437e-b20b-934fcdbe768f"]

    private struct Entry: Decodable {
        let stationuuid: String
        let name: String
        let url_resolved: String?
        let homepage: String?
        let favicon: String?
        let countrycode: String?
        let codec: String?
    }
    private struct Address: Decodable { let url: String? }

    private let fetch: (URLRequest) async throws -> (Data, URLResponse)
    private var preferred = 0
    private var answers: [String: (stations: [FollowSource], at: TimeInterval)] = [:]

    init(fetch: ((URLRequest) async throws -> (Data, URLResponse))? = nil) {
        if let fetch { self.fetch = fetch; return }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 6
        configuration.timeoutIntervalForResource = 12
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration)
        self.fetch = { try await session.data(for: $0) }
    }

    /// Volunteers run the servers, so one of them can be away. Stay with the one that answered last.
    private func ask(_ path: String, _ values: [String: String] = [:]) async throws -> Data {
        var problem: Error = AppFailure("ラジオ局の一覧につながりませんでした。通信を確認して再試行してください。")
        for step in 0..<Self.servers.count {
            try Task.checkCancellation()
            let index = (preferred + step) % Self.servers.count
            var address = URLComponents()
            address.scheme = "https"; address.host = Self.servers[index] + ".api.radio-browser.info"; address.path = path
            if !values.isEmpty { address.queryItems = values.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
            guard let url = address.url else { break }
            var request = URLRequest(url: url)
            request.setValue("UTubeMusic/0.7", forHTTPHeaderField: "User-Agent") // The directory asks every app to say its name.
            do {
                let (data, response) = try await fetch(request)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { continue }
                preferred = index
                return data
            } catch let error as URLError where error.code == .notConnectedToInternet {
                problem = AppFailure("インターネットにつながっていません。")
                break
            } catch is CancellationError { throw CancellationError() } catch { continue }
        }
        throw problem
    }

    func search(_ text: String) async throws -> [FollowSource] {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, words.count <= 100 else { return [] }
        if let answer = answers[words], ProcessInfo.processInfo.systemUptime - answer.at < Self.lifetime { return answer.stations }
        let chosen = StationGroup.matching(words)
        var values = ["hidebroken": "true", "is_https": "true", "order": "clickcount", "reverse": "true", "limit": String(Self.limit)]
        if let genre = Self.genres[words.lowercased()] { values["tag"] = genre } else { values["name"] = words }
        let entries: [Entry]
        do { entries = try JSONDecoder().decode([Entry].self, from: try await ask("/json/stations/search", values)) }
        catch {
            // The chosen stations are in the app and need no directory.
            guard !chosen.isEmpty, !(error is CancellationError) else { throw error }
            return chosen
        }
        let stations = Self.distinct(chosen + entries.compactMap(Self.station))
        answers[words] = (stations, ProcessInfo.processInfo.systemUptime)
        return stations
    }

    private static func station(_ entry: Entry) -> FollowSource? {
        let title = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
        // The iPhone plays MP3 and AAC, but not Ogg.
        let codec = (entry.codec ?? "").uppercased()
        guard !title.isEmpty, !mislabelled.contains(entry.stationuuid), codec.hasPrefix("MP3") || codec.hasPrefix("AAC"), !codec.contains("H.264") else { return nil }
        let country = entry.countrycode.flatMap { $0.count == 2 ? Locale(identifier: "ja_JP").localizedString(forRegionCode: $0) : nil }
        let picture = entry.favicon.flatMap { $0.hasPrefix("https://") ? $0 : nil }
        let source = FollowSource(id: entry.stationuuid, kind: "station", title: title, subtitle: country ?? "", thumbnail: picture,
                                  stream: entry.url_resolved, homepage: entry.homepage.flatMap { $0.isEmpty ? nil : $0 })
        return source.address == nil ? nil : source
    }
    /// Many stations are listed once for every quality.
    private static func distinct(_ stations: [FollowSource]) -> [FollowSource] {
        var ids = Set<String>(), names = Set<String>(), streams = Set<String>()
        return stations.filter { station in
            let name = station.title.lowercased()
                .replacingOccurrences(of: #"[(\[][^)\]]*(?:kbps|kbit|k\b|mp3|aac|hls)[^)\]]*[)\]]"#, with: "", options: .regularExpression)
                .filter { $0.isLetter || $0.isNumber }
            let stream = station.stream?.split(separator: "?").first.map(String.init) ?? ""
            guard !ids.contains(station.id), !streams.contains(stream), name.isEmpty || !names.contains(name) else { return false }
            ids.insert(station.id); streams.insert(stream); names.insert(name)
            return true
        }
    }

    /// Tells the directory that somebody listens, as it asks every app to do. Its answer is the station's present address.
    func listened(to id: String) async -> URL? {
        guard UUID(uuidString: id) != nil, let data = try? await ask("/json/url/" + id),
              let text = try? JSONDecoder().decode(Address.self, from: data).url,
              let url = URL(string: text), url.scheme == "https" else { return nil }
        return url
    }
}
