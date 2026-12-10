import Foundation
import Synchronization

/// Fans one value sequence out to any number of AsyncStreams. New
/// subscribers get the latest value first.
final class Broadcaster<Element: Sendable>: Sendable {
    private struct State {
        var continuations: [UUID: AsyncStream<Element>.Continuation] = [:]
        var latest: Element?
    }

    private let state: Mutex<State>

    init(initial: Element? = nil) {
        state = Mutex(State(latest: initial))
    }

    var latest: Element? { state.withLock { $0.latest } }

    func stream() -> AsyncStream<Element> {
        AsyncStream(bufferingPolicy: .bufferingNewest(16)) { continuation in
            let id = UUID()
            state.withLock { s in
                s.continuations[id] = continuation
                if let latest = s.latest { continuation.yield(latest) }
            }
            continuation.onTermination = { [weak self] _ in
                _ = self?.state.withLock { $0.continuations.removeValue(forKey: id) }
            }
        }
    }

    func yield(_ value: Element) {
        let targets = state.withLock { s in
            s.latest = value
            return Array(s.continuations.values)
        }
        for c in targets { c.yield(value) }
    }

    func finish() {
        let targets = state.withLock { s in
            defer { s.continuations = [:] }
            return Array(s.continuations.values)
        }
        for c in targets { c.finish() }
    }
}
