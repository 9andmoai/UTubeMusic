import SwiftUI

struct SearchSuggestions: View {
    let query: String
    let select: (String) -> Void
    private let searchRadio: ((String) -> Void)?
    private let request: ([String: String]) async throws -> EngineResponse
    @State private var values: [String] = []
    @State private var loading = false
    init(query: String, request: @escaping ([String: String]) async throws -> EngineResponse = { try await PythonService.shared.request($0) },
         searchRadio: ((String) -> Void)? = nil, select: @escaping (String) -> Void) {
        self.query = query; self.request = request; self.searchRadio = searchRadio; self.select = select
    }
    private var words: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(values, id: \.self) { value in
                Button { select(value) } label: {
                    HStack(spacing: 14) {
                        Image(systemName: "magnifyingglass").foregroundStyle(Palette.secondary).frame(width: 22)
                        Text(value).font(.subheadline).multilineTextAlignment(.leading).lineLimit(2)
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.left").font(.caption).foregroundStyle(Palette.secondary)
                    }.padding(.horizontal, 12).padding(.vertical, 10)
                        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(value)
                    .accessibilityIdentifier("search-suggestion-" + value)
                    .background { GeometryReader { geo in
                        Color.clear.preference(key: PlayerLayoutFrames.self, value: ["suggestion-" + value: geo.frame(in: .named("player-layout"))])
                    } }
            }
            if loading { ProgressView().frame(maxWidth: .infinity, minHeight: 44).accessibilityLabel("検索候補を取得中") }
            else if values.isEmpty {
                Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "曲名やアーティストを入力してください" : "キーボードの検索ボタンでも検索できます")
                    .font(.caption).foregroundStyle(Palette.secondary).padding(.vertical, 16)
            }
            // The way from the music to the radio tab. It asks for nothing until it is chosen.
            if let searchRadio, !loading, !words.isEmpty, !words.contains("://") {
                Button { searchRadio(words) } label: {
                    HStack(spacing: 14) {
                        Image(systemName: "radio").foregroundStyle(Palette.secondary).frame(width: 22)
                        Text("「\(words)」をラジオで探す").font(.subheadline).multilineTextAlignment(.leading).lineLimit(2)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(Palette.secondary)
                    }.padding(.horizontal, 12).padding(.vertical, 10)
                        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityIdentifier("search-in-radio")
            }
        }.foregroundStyle(Palette.text)
            .task(id: query) {
                values = []
                let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, !text.contains("://") else { loading = false; return }
                loading = true
                defer { if !Task.isCancelled { loading = false } }
                do {
                    try await Task.sleep(nanoseconds: 400_000_000)
                    let response = try await request(["op": "suggestions", "query": text])
                    try Task.checkCancellation()
                    var seen = Set<String>()
                    values = (response.suggestions ?? []).filter { seen.insert($0).inserted }
                } catch { }
            }
    }
}

/// Recent searches kept on this device only.
@MainActor
final class SearchHistory: ObservableObject {
    static let limit = 10
    @Published private(set) var items: [String]
    private let defaults: UserDefaults
    private let key: String
    init(defaults: UserDefaults = .standard, key: String = "recentSearches") {
        self.defaults = defaults
        self.key = key
        items = Array((defaults.stringArray(forKey: key) ?? []).prefix(Self.limit))
    }
    func add(_ text: String) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.contains("://"), value.count <= 100 else { return }
        items.removeAll { $0.caseInsensitiveCompare(value) == .orderedSame }
        items.insert(value, at: 0)
        items = Array(items.prefix(Self.limit)); save()
    }
    func remove(_ text: String) { items.removeAll { $0 == text }; save() }
    func clear() { items = []; save() }
    private func save() { defaults.set(items, forKey: key) }
}

struct SearchHistoryList: View {
    @ObservedObject var history: SearchHistory
    let select: (String) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !history.items.isEmpty {
                HStack {
                    Text("最近の検索").font(.subheadline.weight(.bold))
                    Spacer()
                    TextActionButton("すべて削除", font: .caption) { history.clear() }.foregroundStyle(Palette.secondary)
                }
                ForEach(history.items, id: \.self) { value in
                    HStack(spacing: 0) {
                        Button { select(value) } label: {
                            HStack(spacing: 14) {
                                Image(systemName: "clock.arrow.circlepath").foregroundStyle(Palette.secondary).frame(width: 22)
                                Text(value).font(.subheadline).lineLimit(1)
                                Spacer(minLength: 0)
                            }.padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 52, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel(value).accessibilityIdentifier("search-history-" + value)
                        IconButton(symbol: "xmark", label: value + "を履歴から削除", color: Palette.secondary, size: 13) { history.remove(value) }
                    }
                }
            }
        }.foregroundStyle(Palette.text)
    }
}
