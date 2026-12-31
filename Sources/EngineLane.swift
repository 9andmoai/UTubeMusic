import Foundation

/// Runs one call at a time. A call that does not answer loses its turn instead of blocking everything behind it.
final class EngineLane: @unchecked Sendable {
    struct Patience {
        /// Seconds until the next call may start.
        var turn: TimeInterval
        /// How often to ask. An earlier attempt can still win.
        var attempts = 1
        /// Further seconds to wait for a late answer after the last turn.
        var grace: TimeInterval = 0
    }
    final class Job: @unchecked Sendable {
        fileprivate let work: () throws -> EngineResponse
        fileprivate let patience: Patience
        fileprivate var attempts = 0
        fileprivate var turn: UUID?
        fileprivate var cancelled = false
        fileprivate var answer: ((Result<EngineResponse, Error>) -> Void)?
        init(patience: Patience, work: @escaping () throws -> EngineResponse) { self.patience = patience; self.work = work }
    }
    static let tooSlow = "取得に時間がかかりすぎたため、中止しました。通信を確認して再試行してください。"
    static let unresponsive = "音声取得エンジンが応答しません。アプリを終了して、開き直してください。"

    private let queue: DispatchQueue
    private let lock = NSLock()
    private var waiting: [Job] = []
    private var current: UUID?
    private var abandoned = 0 // Python cannot be stopped from outside. Each of these still holds a thread.
    private let abandonedLimit = 4

    init(label: String) { queue = DispatchQueue(label: label, qos: .userInitiated, attributes: .concurrent) }

    func submit(_ job: Job, answer: @escaping (Result<EngineResponse, Error>) -> Void) {
        lock.lock()
        let cancelled = job.cancelled
        if !cancelled { job.answer = answer; waiting.append(job) }
        lock.unlock()
        if cancelled { answer(.failure(CancellationError())) } else { advance() }
    }
    /// A waiting call never starts. A running one may still answer, but only holds its turn a little longer.
    func cancel(_ job: Job, grace: TimeInterval = 5) {
        lock.lock()
        job.cancelled = true
        let queued = waiting.contains { $0 === job }
        waiting.removeAll { $0 === job }
        let answer = queued ? take(job) : nil, turn = job.turn
        lock.unlock()
        answer?(.failure(CancellationError()))
        if let turn { queue.asyncAfter(deadline: .now() + grace) { self.expire(job, turn) } }
    }
    private func take(_ job: Job) -> ((Result<EngineResponse, Error>) -> Void)? {
        defer { job.answer = nil }
        return job.answer
    }
    private func advance() {
        lock.lock()
        guard current == nil, !waiting.isEmpty else { lock.unlock(); return }
        let job = waiting.removeFirst()
        guard abandoned < abandonedLimit else {
            let answer = take(job)
            lock.unlock()
            answer?(.failure(AppFailure(Self.unresponsive)))
            advance(); return
        }
        let turn = UUID()
        current = turn; job.turn = turn; job.attempts += 1
        lock.unlock()
        queue.async { self.finish(job, turn, Result { try job.work() }) }
        queue.asyncAfter(deadline: .now() + job.patience.turn) { self.expire(job, turn) }
    }
    private func finish(_ job: Job, _ turn: UUID, _ result: Result<EngineResponse, Error>) {
        lock.lock()
        let late = current != turn
        if late { abandoned -= 1 } else { current = nil }
        if job.turn == turn { job.turn = nil }
        var failed = false
        if case .failure = result { failed = true }
        let askedAgain = job.turn != nil || waiting.contains { $0 === job }
        // An old failure must not end the newer attempt. An old success can.
        let answer = late && failed && askedAgain ? nil : take(job)
        if answer != nil { waiting.removeAll { $0 === job } }
        lock.unlock()
        answer?(result); advance()
    }
    private func expire(_ job: Job, _ turn: UUID) {
        lock.lock()
        guard current == turn else { lock.unlock(); return }
        current = nil; abandoned += 1
        let again = job.attempts < job.patience.attempts && !job.cancelled
        let grace = job.cancelled ? 0 : job.patience.grace
        if again { waiting.insert(job, at: 0) }
        lock.unlock()
        if !again {
            if grace > 0 { queue.asyncAfter(deadline: .now() + grace) { self.giveUp(job) } } else { giveUp(job) }
        }
        advance()
    }
    private func giveUp(_ job: Job) {
        lock.lock()
        let answer = take(job), cancelled = job.cancelled
        lock.unlock()
        answer?(.failure(cancelled ? CancellationError() : AppFailure(Self.tooSlow)))
    }
}
