import XCTest
@testable import UTubeMusic

final class EngineLaneTests: XCTestCase {
    /// Records the calls and holds the ones a test wants to be stuck.
    private final class Engine: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        private var gates: [Int: DispatchSemaphore] = [:]
        private let stuck: (Int, String) -> Bool
        init(stuck: @escaping (Int, String) -> Bool) { self.stuck = stuck }
        var calls: [String] { lock.lock(); defer { lock.unlock() }; return values }
        func release(_ number: Int) { lock.lock(); let gate = gates[number]; lock.unlock(); gate?.signal() }
        func releaseAll() { lock.lock(); let all = gates.values; lock.unlock(); all.forEach { $0.signal() } }
        func answer(_ text: String) -> String {
            lock.lock()
            values.append(text)
            let number = values.count, gate = DispatchSemaphore(value: 0), hold = stuck(number, text)
            if hold { gates[number] = gate }
            lock.unlock()
            if hold { _ = gate.wait(timeout: .now() + 20) }
            return "{\"ok\":true,\"url\":\"https://r1.googlevideo.com/\(number)\"}"
        }
    }
    private func makeService(_ engine: Engine, _ patience: EngineLane.Patience) -> PythonService {
        PythonService(call: { engine.answer($0) }, patience: { _ in patience })
    }
    private func wait(_ message: String, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(10)
        while !condition(), Date() < end { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), message)
    }

    func testStuckCallIsAskedAgainWithoutWaitingForIt() async throws {
        let engine = Engine { number, _ in number == 1 }
        defer { engine.releaseAll() }
        let service = makeService(engine, .init(turn: 0.3, attempts: 2))
        let response = try await service.request(["op": "resolve", "id": "00000000001"])
        XCTAssertEqual(response.url, "https://r1.googlevideo.com/2")
        XCTAssertEqual(engine.calls.count, 2)
    }
    func testSlowFirstAnswerStillCountsWhileAskingAgain() async throws {
        let engine = Engine { number, _ in number <= 2 }
        defer { engine.releaseAll() }
        let service = makeService(engine, .init(turn: 0.3, attempts: 2))
        let song = Task { try await service.request(["op": "resolve", "id": "00000000001"]) }
        try await wait("The second attempt must start") { engine.calls.count == 2 }
        engine.release(1)
        let response = try await song.value
        XCTAssertEqual(response.url, "https://r1.googlevideo.com/1")
    }
    func testGivesUpWithAMessageAndTheNextSongStarts() async throws {
        let engine = Engine { _, text in text.contains("00000000001") }
        defer { engine.releaseAll() }
        let service = makeService(engine, .init(turn: 0.2, attempts: 2))
        do { _ = try await service.request(["op": "resolve", "id": "00000000001"]); XCTFail("Nothing answered") }
        catch { XCTAssertEqual(error.localizedDescription, EngineLane.tooSlow) }
        _ = try await service.request(["op": "resolve", "id": "00000000002"])
        XCTAssertEqual(engine.calls.count, 3)
    }
    func testSearchGoesOnWhileALongListLoadsAndTheListIsStillUsed() async throws {
        let engine = Engine { _, text in text.contains("collection") }
        defer { engine.releaseAll() }
        let service = makeService(engine, .init(turn: 0.2, grace: 15))
        let list = Task { try await service.request(["op": "collection", "id": "list"]) }
        try await wait("The list must start loading") { engine.calls.count == 1 }
        let search = try await service.request(["op": "follow_feed", "id": "artist"])
        XCTAssertEqual(search.url, "https://r1.googlevideo.com/2")
        engine.release(1)
        let answer = try await list.value
        XCTAssertEqual(answer.url, "https://r1.googlevideo.com/1")
    }
    func testManyStuckCallsAskForARestartUntilTheyReturn() async throws {
        let engine = Engine { _, text in text.contains("stuck") }
        defer { engine.releaseAll() }
        let service = makeService(engine, .init(turn: 0.1))
        for number in 1...4 {
            do { _ = try await service.request(["op": "resolve", "id": "stuck\(number)"]); XCTFail("Nothing answered") }
            catch { XCTAssertEqual(error.localizedDescription, EngineLane.tooSlow) }
        }
        do { _ = try await service.request(["op": "resolve", "id": "next"]); XCTFail("No more threads may be used up") }
        catch { XCTAssertEqual(error.localizedDescription, EngineLane.unresponsive) }
        XCTAssertEqual(engine.calls.count, 4)
        engine.releaseAll()
        var recovered = false
        for _ in 0..<100 where !recovered {
            recovered = (try? await service.request(["op": "resolve", "id": "next"])) != nil
            if !recovered { try await Task.sleep(nanoseconds: 20_000_000) }
        }
        XCTAssertTrue(recovered, "The app must recover when the stuck calls return")
    }
    func testLeavingASongSoonFreesTheTurn() async throws {
        let engine = Engine { number, _ in number == 1 }
        defer { engine.releaseAll() }
        let lane = EngineLane(label: "test"), decoder = JSONDecoder()
        func job(_ name: String) -> EngineLane.Job {
            .init(patience: .init(turn: 15, attempts: 2)) { try decoder.decode(EngineResponse.self, from: Data(engine.answer(name).utf8)) }
        }
        let first = job("first"), left = expectation(description: "The song that was left"), next = expectation(description: "The next song")
        lane.submit(first) { result in
            if case .failure(let error) = result { XCTAssertTrue(error is CancellationError) } else { XCTFail("Nothing answered") }
            left.fulfill()
        }
        try await wait("The first call must start") { engine.calls.count == 1 }
        lane.submit(job("second")) { result in
            XCTAssertEqual(try? result.get().url, "https://r1.googlevideo.com/2"); next.fulfill()
        }
        lane.cancel(first, grace: 0.2)
        await fulfillment(of: [left, next], timeout: 10)
        XCTAssertEqual(engine.calls, ["first", "second"])
    }
}

final class LoadAheadTests: XCTestCase {
    func testLoadsMoreForAListenerWhoStaysAndAfterAStall() {
        XCTAssertEqual(LoadAhead.seconds(heard: 0, waiting: true, sinceStall: 1), 8, "Start quickly even on a poor connection")
        XCTAssertEqual(LoadAhead.seconds(heard: 5, waiting: false, sinceStall: nil), 8)
        XCTAssertEqual(LoadAhead.seconds(heard: 20, waiting: false, sinceStall: nil), 60)
        XCTAssertEqual(LoadAhead.seconds(heard: 1, waiting: false, sinceStall: 599), 180)
        XCTAssertEqual(LoadAhead.seconds(heard: 1, waiting: false, sinceStall: 600), 8)
    }
    func testArrivingSoundIsNotThrownAway() {
        var monitor = PlaybackProgress()
        func observe(_ loaded: Double, _ now: Double) -> PlaybackProgress.Action {
            monitor.observe(position: 40, endpoint: 300, loaded: loaded, now: now, wantsPlayback: true, recoveries: 0)
        }
        XCTAssertEqual(observe(41, 0), .none)
        XCTAssertEqual(observe(42, 10), .none)
        XCTAssertEqual(observe(43, 20), .none, "Slow is not stuck")
        XCTAssertEqual(observe(43, 31), .none)
        XCTAssertEqual(observe(43, 33), .recover)
    }
}

@MainActor
final class SaveQueueTests: XCTestCase {
    private var asked: [String] = []
    private func makeRoot() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func song(_ number: Int) -> Song {
        Song(id: String(format: "%011d", number), title: "Track \(number)", artist: "Test", duration: 3)
    }
    private func makeService(_ root: URL, _ connection: Connection, _ answer: @escaping () throws -> Void = {}) -> MusicService {
        MusicService(library: LibraryStore(root: root), connection: connection, request: { [self] request in
            asked.append(request["id"] ?? "")
            try answer()
            throw AppFailure("取得できません")
        })
    }
    private func wait(_ message: String, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(10)
        while !condition(), Date() < end { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), message)
    }
    /// The list is written shortly after a change.
    private func settle() async throws { try await Task.sleep(nanoseconds: 200_000_000) }

    func testWaitingSongsReturnAfterTheAppEnds() async throws {
        let root = makeRoot(), away = Connection(watching: false), connection = Connection(watching: false)
        away.update(false)
        let music = makeService(root, away), library = music.library
        let list = try library.createPlaylist("List")
        try library.addOnline(song(2), favorite: false, playlistIDs: [list])
        try library.addOnline(song(3), favorite: false, playlistIDs: [list])
        music.save(song(1), favorite: true, playlistIDs: [list])
        music.downloadSavedSongs([song(2), song(3)])
        music.save(song(4), favorite: false, playlistIDs: [])
        XCTAssertTrue(music.offline)
        music.cancel(try XCTUnwrap(music.jobs.last?.id))
        try await settle()
        // Song 3 was saved just before the app ended.
        try Data([1]).write(to: root.appendingPathComponent("saved.m4a"))
        var saved = song(3); saved.fileName = "saved.m4a"
        try library.save(saved, playlistIDs: [])
        XCTAssertTrue(asked.isEmpty, "Nothing can be saved without a connection")

        let next = makeService(root, connection)
        XCTAssertEqual(next.jobs.map(\.song.id), [song(1).id, song(2).id])
        XCTAssertEqual(next.jobs.map(\.requiresRegistration), [false, true])
        XCTAssertEqual(next.jobs[0].playlistIDs, [list]); XCTAssertTrue(next.jobs[0].song.favorite)
        try await settle()
        XCTAssertFalse(next.jobs.contains { $0.error != nil }, "Wait until the app is open")
        next.resume()
        try await wait("Both songs must be tried") { next.jobs.allSatisfy { $0.error == "取得できません" } }
        try await settle()

        let last = makeService(root, connection)
        XCTAssertEqual(last.jobs.map(\.error), ["取得できません", "取得できません"], "Problems stay visible until they are closed")
        last.jobs.forEach { last.dismiss($0.id) }
        try await settle()
        XCTAssertTrue(makeService(root, connection).jobs.isEmpty)
    }
    func testLosingTheConnectionKeepsTheListWaiting() async throws {
        let connection = Connection(watching: false)
        var lose = true
        let music = makeService(makeRoot(), connection) { if lose { lose = false; connection.update(false) } }
        music.save(song(1), favorite: false, playlistIDs: []); music.save(song(2), favorite: false, playlistIDs: [])
        try await wait("The song must return to the list") { music.offline && self.asked.count == 1 && music.jobs[0].phase == SaveJob.waiting }
        try await settle()
        XCTAssertEqual(asked, [song(1).id]); XCTAssertTrue(music.jobs.allSatisfy { $0.error == nil })
        connection.update(true)
        try await wait("Saving must continue by itself") { music.jobs.allSatisfy { $0.error != nil } }
        XCTAssertEqual(asked, [song(1).id, song(1).id, song(2).id])
    }
}
