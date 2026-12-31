import Combine
import Network

/// Whether the iPhone is connected at all. It says nothing about how fast the connection is.
@MainActor
final class Connection {
    static let shared = Connection()
    let changes = CurrentValueSubject<Bool, Never>(true)
    var online: Bool { changes.value }
    private let monitor = NWPathMonitor()

    init(watching: Bool = true) {
        guard watching else { return }
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status != .unsatisfied
            Task { @MainActor [weak self] in self?.update(online) }
        }
        monitor.start(queue: .main)
    }
    func update(_ online: Bool) { if changes.value != online { changes.send(online) } }
}
