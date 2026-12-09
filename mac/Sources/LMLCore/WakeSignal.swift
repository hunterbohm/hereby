import Foundation
import Synchronization

/// Single-waiter wakeable sleep backed by a coalesced DispatchSourceTimer.
/// A `signal()` arriving before `wait(for:)` is remembered so wakeups are never lost.
public final class WakeSignal: @unchecked Sendable {
    private struct State {
        var pending = false
        var continuation: CheckedContinuation<Void, Error>?
        var timer: DispatchSourceTimer?
    }
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "hereby.wake-signal", qos: .utility)

    public init() {}

    public func signal() {
        let resume: CheckedContinuation<Void, Error>? = state.withLock { s in
            if let cont = s.continuation {
                s.continuation = nil
                s.timer?.cancel()
                s.timer = nil
                return cont
            }
            s.pending = true
            return nil
        }
        resume?.resume()
    }

    public func wait(for seconds: TimeInterval) async throws {
        try Task.checkCancellation()
        let immediate: Bool = state.withLock { s in
            if s.pending { s.pending = false; return true }
            return seconds <= 0
        }
        if immediate { return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let action: Int = state.withLock { s in
                    if Task.isCancelled { return 2 }
                    if s.pending { s.pending = false; return 1 }
                    s.continuation = cont
                    let timer = DispatchSource.makeTimerSource(queue: queue)
                    let ms = max(1, Int((seconds * 1000).rounded()))
                    let leewayMs = min(2000, max(10, ms / 10))
                    timer.schedule(deadline: .now() + .milliseconds(ms), leeway: .milliseconds(leewayMs))
                    timer.setEventHandler { [weak self] in self?.expire() }
                    s.timer = timer
                    timer.resume()
                    return 0
                }
                if action == 1 { cont.resume() }
                else if action == 2 { cont.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let resume: CheckedContinuation<Void, Error>? = state.withLock { s in
                guard let cont = s.continuation else { return nil }
                s.continuation = nil
                s.timer?.cancel()
                s.timer = nil
                return cont
            }
            resume?.resume(throwing: CancellationError())
        }
    }

    private func expire() {
        let resume: CheckedContinuation<Void, Error>? = state.withLock { s in
            guard let cont = s.continuation else { return nil }
            s.continuation = nil
            s.timer?.cancel()
            s.timer = nil
            return cont
        }
        resume?.resume()
    }
}
