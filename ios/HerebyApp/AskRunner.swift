import Foundation
import Observation

/// One ask at a time, as a card shows it. `Subject` is what the card is labeled with: the question for past meetings,
/// the kind for live help.
enum AskState<Subject: Equatable & Sendable>: Equatable {
    case idle
    /// Asked; nothing back yet.
    case asking(Subject)
    /// The Mac's answer so far.
    case streaming(Subject, text: String)
    /// `onDevice` when this iPhone answered ("On iPhone") instead of the Mac.
    case answered(Subject, text: String, onDevice: Bool)
    case failed(Subject, String)

    var subject: Subject? {
        switch self {
        case .idle: nil
        case .asking(let subject), .streaming(let subject, _), .answered(let subject, _, _), .failed(let subject, _): subject
        }
    }

    var isBusy: Bool {
        switch self {
        case .asking, .streaming: true
        case .idle, .answered, .failed: false
        }
    }
}

/// Runs one ask and keeps its state. A new ask replaces the one before, and nothing a replaced ask says lands.
@MainActor @Observable
final class AskRunner<Subject: Equatable & Sendable> {
    typealias Answer = @MainActor (_ progress: (String) -> Void) async -> (text: String, onDevice: Bool)

    private(set) var state: AskState<Subject> = .idle
    @ObservationIgnored private var task: Task<Void, Never>?

    func run(_ subject: Subject, answer: @escaping Answer) {
        task?.cancel()
        state = .asking(subject)
        task = Task { [weak self] in
            let result = await answer { text in
                guard !Task.isCancelled, let self else { return }
                self.state = .streaming(subject, text: text)
            }
            guard !Task.isCancelled, let self else { return }
            self.state = .answered(subject, text: result.text, onDevice: result.onDevice)
        }
    }

    func fail(_ subject: Subject, _ reason: String) {
        cancel()
        state = .failed(subject, reason)
    }

    /// Stops the ask in flight; the card keeps what it last showed.
    func cancel() {
        task?.cancel()
        task = nil
    }

    /// Stops the ask in flight and empties the card.
    func clear() {
        cancel()
        state = .idle
    }
}
