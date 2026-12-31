import XCTest
@testable import UTubeMusic

final class DataUsageTests: XCTestCase {
    func testMetadataReusesResponseUntilExpiryButStreamLinksAreAlwaysFresh() async throws {
        var calls = 0
        var time = 100.0
        let engine = PythonService(call: { text in
            calls += 1
            if text.contains("resolve") {
                return "{\"ok\":true,\"url\":\"https://r1.googlevideo.com/\(calls)\"}"
            }
            return "{\"ok\":true,\"suggestions\":[\"request-\(calls)\"]}"
        }, now: { time })
        let first = try await engine.request(["op": "suggestions", "query": "test"])
        let cached = try await engine.request(["query": "test", "op": "suggestions"])
        XCTAssertEqual(first.suggestions, ["request-1"])
        XCTAssertEqual(cached.suggestions, first.suggestions)

        time += 901
        let refreshed = try await engine.request(["op": "suggestions", "query": "test"])
        XCTAssertEqual(refreshed.suggestions, ["request-2"])

        let request = ["op": "resolve", "id": "01234567890"]
        let firstStream = try await engine.request(request)
        let secondStream = try await engine.request(request)
        XCTAssertNotEqual(firstStream.url, secondStream.url)
        XCTAssertEqual(calls, 4)
    }
    func testHomeIsReadOnceInSixHoursEvenAfterTheAppRestarts() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var calls = 0
        func open() -> PythonService {
            PythonService(call: { _ in
                calls += 1
                return "{\"ok\":true,\"sections\":[{\"id\":\"home\",\"title\":\"Home \(calls)\",\"items\":[]}]}"
            }, folder: folder)
        }
        func title(_ engine: PythonService, refresh: Bool = false) async throws -> String? {
            try await engine.request(refresh ? ["op": "home", "refresh": "1"] : ["op": "home"]).sections?.first?.title
        }
        let first = try await title(open()), reopened = try await title(open())
        XCTAssertEqual(first, "Home 1"); XCTAssertEqual(reopened, first)
        let refreshed = try await title(open(), refresh: true), afterRefresh = try await title(open())
        XCTAssertEqual(refreshed, "Home 2"); XCTAssertEqual(afterRefresh, refreshed)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -PythonService.homeLifetime - 60)],
                                              ofItemAtPath: folder.appendingPathComponent("home.json").path)
        let expired = try await title(open())
        XCTAssertEqual(expired, "Home 3")
        try Data("broken".utf8).write(to: folder.appendingPathComponent("home.json"))
        let repaired = try await title(open())
        XCTAssertEqual(repaired, "Home 4")
    }
    func testSmallPlacesAskForSmallCovers() throws {
        func size(_ text: String, _ points: CGFloat, scale: CGFloat = 3) throws -> String {
            ArtworkSize.url(try XCTUnwrap(URL(string: text)), points: points, scale: scale).absoluteString
        }
        let cover = "https://yt3.googleusercontent.com/abc-DEF_1"
        XCTAssertEqual(try size(cover + "=s576", 156), cover + "=w480-h480-l80-rj")
        XCTAssertEqual(try size(cover + "=w544-h544-l90-rj", 56), cover + "=w180-h180-l80-rj")
        XCTAssertEqual(try size(cover + "=w544-h544-l90-rj", 72), cover + "=w320-h320-l80-rj")
        XCTAssertEqual(try size(cover + "=s576-c-k", 156, scale: 2), cover + "=w320-h320-c-k")
        // Already small, not square, large on the screen, or in an unknown form: leave the address alone.
        for (text, points) in [(cover + "=w120-h120-l90-rj", 56.0), (cover + "=w1440-h600-p-l90-rj", 156), (cover + "=s576", 340), (cover, 56),
                               ("https://example.com/abc=s576", 56), ("https://i.ytimg.com/pl_c/PLabc/studio_square_thumbnail.jpg", 56)] {
            XCTAssertEqual(try size(text, points), text)
        }
        let video = "https://i.ytimg.com/vi_webp/lYBUbBu4W08/maxresdefault.webp"
        XCTAssertEqual(try size(video, 56), "https://i.ytimg.com/vi/lYBUbBu4W08/mqdefault.jpg")
        XCTAssertEqual(try size("https://i.ytimg.com/vi/lYBUbBu4W08/hq720.jpg?sqp=abc&rs=def", 56), "https://i.ytimg.com/vi/lYBUbBu4W08/mqdefault.jpg")
        XCTAssertEqual(try size(video, 156), video)
    }
}
