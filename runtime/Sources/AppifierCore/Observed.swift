import Foundation
import Synchronization

/// A value that others can wait on.
final class Observed<Value: Sendable>: Sendable {
    private struct State {
        var value: Value
        var observers: [UUID: AsyncStream<Value>.Continuation] = [:]
    }
    private let state: Mutex<State>

    init(_ value: Value) {
        state = Mutex(State(value: value))
    }

    var value: Value { state.withLock { $0.value } }

    func update(_ change: (inout Value) -> Void) {
        state.withLock { state in
            change(&state.value)
            for observer in state.observers.values { observer.yield(state.value) }
        }
    }

    /// The current value, then every later one.
    func values() -> AsyncStream<Value> {
        AsyncStream { continuation in
            let id = UUID()
            state.withLock { state in
                continuation.yield(state.value)
                state.observers[id] = continuation
            }
            continuation.onTermination = { [weak self] _ in
                self?.state.withLock { _ = $0.observers.removeValue(forKey: id) }
            }
        }
    }

    /// Waits for a value that satisfies the condition.
    @discardableResult
    func first(where condition: (Value) throws -> Bool) async throws -> Value {
        for await value in values() where try condition(value) { return value }
        throw CancellationError()
    }
}
