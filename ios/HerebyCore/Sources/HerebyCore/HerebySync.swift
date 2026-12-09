import Foundation

/// The iPhone's side of Hereby Relay: everything that leaves the phone is sealed here first, and everything that
/// arrives is opened here.
public struct HerebySync: Sendable {
    private let relay: any RelayClient

    public init(relay: any RelayClient) { self.relay = relay }

    public func pair(_ link: PairingLink, label: String) async throws -> Pairing {
        let claim = try await relay.claim(appURL: link.appURL, code: link.code, label: label)
        return Pairing(appURL: link.appURL, relayURL: link.relayURL, deviceId: claim.deviceId, deviceToken: claim.token,
                       syncSecret: link.syncSecret, scope: claim.scope)
    }

    /// The reviews waiting, newest first. One this iPhone cannot open, such as a review sealed for another pairing, is
    /// left out, so it never hides the ones that do open.
    public func pendingReviews(_ pairing: Pairing) async throws -> [PendingReview] {
        try await relay.inbox(relayURL: pairing.relayURL, deviceToken: pairing.deviceToken)
            .compactMap { Self.open($0, syncSecret: pairing.syncSecret) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    public static func open(_ item: InboxItem, syncSecret: String) -> PendingReview? {
        guard let key = try? HerebyBox.open(secret: syncSecret, kind: "review-key", id: item.id, box: item.keyBox,
                                            as: WrappedReviewKey.self),
              let review = try? HerebyBox.open(secret: key.secret, kind: "review", id: item.id, box: item.reviewBox,
                                               as: Review.self) else { return nil }
        return PendingReview(id: item.id, secret: key.secret, review: review, createdAt: item.createdAt)
    }

    /// Sends the sealed answer. A 409 `already_answered` refusal propagates so the caller never reports "Sent." when
    /// another device already submitted different choices.
    public func send(_ answer: ReviewAnswerPayload, for review: PendingReview, pairing: Pairing) async throws {
        let box = try HerebyBox.seal(secret: review.secret, kind: "answer", id: review.id, value: answer)
        try await relay.answer(relayURL: pairing.relayURL, reviewId: review.id,
                               access: try HerebyBox.access(secret: review.secret), box: box)
    }

    /// A 409 on session upload means this iPhone's unique recording id already landed on an earlier attempt.
    public func upload(_ recording: LocalRecording, pairing: Pairing) async throws {
        let box = try HerebyBox.seal(secret: pairing.syncSecret, kind: "session", id: recording.id, value: recording.payload)
        try await landed {
            try await relay.uploadSession(relayURL: pairing.relayURL, deviceToken: pairing.deviceToken,
                                          id: recording.id, box: box)
        }
    }

    public func registerPush(_ apnsToken: String, environment: APNsEnvironment, pairing: Pairing) async throws {
        try await relay.registerPush(relayURL: pairing.relayURL, deviceToken: pairing.deviceToken, apnsToken: apnsToken,
                                     environment: environment)
    }

    public func unregisterPush(_ pairing: Pairing) async throws {
        try await relay.unregisterPush(relayURL: pairing.relayURL, deviceToken: pairing.deviceToken)
    }

    // MARK: Drops

    /// Every drop after `after`, opened, oldest first, and the seq to ask after next time. A drop this iPhone cannot
    /// open, such as one sealed for another pairing, is left out but still moves the cursor past it.
    public func pullDrops(pairing: Pairing, after: Int64) async throws -> (items: [OpenedDrop], nextCursor: Int64) {
        var cursor = max(0, after)
        var items: [OpenedDrop] = []
        while true {
            let page = try await relay.drops(relayURL: pairing.relayURL, deviceToken: pairing.deviceToken, after: cursor)
            let before = cursor
            for envelope in page.drops.sorted(by: { $0.seq < $1.seq }) {
                cursor = max(cursor, envelope.seq)
                guard let payload = try? HerebyBox.open(secret: pairing.syncSecret, kind: "drop", id: envelope.id,
                                                        box: envelope.dropBox, as: DropPayload.self) else { continue }
                items.append((envelope.id, envelope.seq, payload))
            }
            // A page that moved nothing forward would ask for itself again forever.
            guard page.more, cursor > before else { break }
        }
        return (items, cursor)
    }

    // MARK: Live help

    public enum AskFailure: Error, Equatable, Sendable {
        /// The Mac said nothing before the first-answer deadline, or went quiet mid-answer.
        case noAnswer
        /// The Mac answered with an error.
        case failed(String)
    }

    /// Asks the Mac and yields the answer as it grows; each value is the whole answer so far. The stream ends when the
    /// Mac marks the answer done, and throws `AskFailure.noAnswer` when nothing arrives within `firstTokenTimeout` or
    /// the Mac goes quiet for `stallTimeout` after that. Cancelling the consumer stops the polling.
    public func ask(_ request: PhoneAsk, pairing: Pairing, firstTokenTimeout: Duration = .seconds(8),
                    stallTimeout: Duration = .seconds(30), pollGap: Duration = .milliseconds(250))
        -> AsyncThrowingStream<String, Error> {
        let relay = relay
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let clock = ContinuousClock()
                    var deadline = clock.now + firstTokenTimeout
                    let id = HerebyBox.newId()
                    let box = try HerebyBox.seal(secret: pairing.syncSecret, kind: "ask", id: id, value: request)
                    try await Self.withDeadline(deadline, clock: clock) {
                        try await relay.postAsk(relayURL: pairing.relayURL, deviceToken: pairing.deviceToken, id: id, box: box)
                    }
                    var rev = 0
                    while true {
                        try Task.checkCancellation()
                        let left = clock.now.duration(to: deadline)
                        guard left > .zero else { throw AskFailure.noAnswer }
                        let wait = min(15, max(1, Int(left.components.seconds) + (left.components.attoseconds > 0 ? 1 : 0)))
                        let currentRev = rev
                        guard let update = try await Self.withDeadline(deadline, clock: clock, operation: {
                            try await relay.askAnswer(relayURL: pairing.relayURL, deviceToken: pairing.deviceToken, id: id,
                                                      after: currentRev, wait: wait)
                        }) else {
                            try await Task.sleep(for: pollGap)
                            continue
                        }
                        let answer = try HerebyBox.open(secret: pairing.syncSecret, kind: "ask-answer", id: id,
                                                        box: update.answerBox, as: AskAnswerPayload.self)
                        if let error = answer.error, !error.isEmpty { throw AskFailure.failed(error) }
                        if update.rev > rev {
                            rev = update.rev
                            if !answer.text.isEmpty {
                                deadline = clock.now + stallTimeout
                                continuation.yield(answer.text)
                            }
                        }
                        if update.done { break }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func withDeadline<T: Sendable>(_ deadline: ContinuousClock.Instant, clock: ContinuousClock,
                                                  operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let remaining = clock.now.duration(to: deadline)
        guard remaining > .zero else { throw AskFailure.noAnswer }
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await clock.sleep(for: remaining)
                throw AskFailure.noAnswer
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw AskFailure.noAnswer }
            return first
        }
    }

    /// Asks the Mac to drop every meeting and the feed again, for a new pairing or after a long time away. Nobody
    /// waits for an answer.
    public func requestBackfill(pairing: Pairing) async throws {
        let id = HerebyBox.newId()
        let box = try HerebyBox.seal(secret: pairing.syncSecret, kind: "ask", id: id,
                                     value: PhoneAsk(kind: .backfill, question: ""))
        try await relay.postAsk(relayURL: pairing.relayURL, deviceToken: pairing.deviceToken, id: id, box: box)
    }

    private func landed(_ send: () async throws -> Void) async throws {
        do {
            try await send()
        } catch RelayFailure.refused(status: 409, _) {
            return
        }
    }
}
