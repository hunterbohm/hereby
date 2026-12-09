@preconcurrency import AVFoundation
import Foundation
import HerebyCore

/// What `--demo` shows: invented people and meetings, so every screen can be opened in the Simulator with no Mac, no
/// relay and no microphone. The reviews go through the real seal and open, only the network is faked.
@MainActor
enum DemoData {
    private static let syncSecret = HerebyBox.newSecret()

    static func store(arguments: [String]) -> AppStore {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hereby-demo", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        guard let recordings = try? LocalRecordingStore(directory: folder) else {
            fatalError("The demo cannot write to the temporary folder.")
        }
        let now = Date.now
        let seeded = [coffee(now), walkthrough(now)]
        for recording in seeded {
            try? recordings.save(recording)
            writeHum(to: recordings.audioURL(for: recording.id), seconds: recording.duration)
        }

        let memoryFolder = FileManager.default.temporaryDirectory.appendingPathComponent("hereby-demo-memory", isDirectory: true)
        try? FileManager.default.removeItem(at: memoryFolder)
        guard let memory = try? MemoryStore(directory: memoryFolder) else {
            fatalError("The demo cannot write its meeting memory.")
        }
        let paired = !arguments.contains("--demo-unpaired")

        let keychain = InMemoryKeychainStore()
        if paired {
            try? Pairing(appURL: URL(string: "https://hereby.sh/app")!, relayURL: URL(string: "https://relay.hereby.sh")!,
                         deviceId: "demo", deviceToken: "demo", syncSecret: syncSecret, scope: "iphone").save(to: keychain)
        }
        let defaults = UserDefaults(suiteName: "sh.hereby.ios.demo") ?? .standard
        defaults.removePersistentDomain(forName: "sh.hereby.ios.demo")
        let relay = DemoRelay(inbox: reviews(now), failsOnce: [seeded[1].id], syncSecret: syncSecret,
                              drops: drops(now, coffee: seeded[0]))
        let store = AppStore(sync: HerebySync(relay: relay), keychain: keychain, store: recordings, memory: memory,
                             calendar: CalendarSource(demoEvents: calendarEvents(now)), defaults: defaults,
                             isDemo: true) { DemoRecordingEngine() }
        if paired {
            let archived = archivedReview(now)
            store.beforeLaunch = { try? await memory.archive(archived) }
        }

        let screen = arguments.firstIndex(of: "--demo-screen").flatMap { arguments.dropFirst($0 + 1).first }
        switch screen {
        case "review": store.path = [.review(reviewIds[0])]
        case "detail": store.path = [.recording(seeded[0].id)]
        case "settings": store.showsSettings = true
        case "recorder": store.present(liveSession(store: store, recordings: recordings, now: now))
        default: break
        }
        return store
    }

    // MARK: Up next and meeting memory

    private static let designReviewUID = "7F3A2C10-DEMO-4E1B-9C55-design-review@hereby.example"

    /// The next 2:30 PM at least 20 minutes away, so the kickoff card always shows.
    private static func kickoffStart(_ now: Date) -> Date {
        let calendar = Calendar.current
        var day = calendar.startOfDay(for: now)
        for _ in 0..<2 {
            if let start = calendar.date(bySettingHour: 14, minute: 30, second: 0, of: day), start > now.addingTimeInterval(20 * 60) {
                return start
            }
            day = calendar.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86400)
        }
        return now.addingTimeInterval(3 * 3600)
    }

    private static func designReviewStart(_ now: Date) -> Date {
        Date(timeIntervalSince1970: (now.addingTimeInterval(12 * 60).timeIntervalSince1970 / 60).rounded() * 60)
    }

    /// What this iPhone's calendar holds in the demo.
    private static func calendarEvents(_ now: Date) -> [CalendarEvent] {
        let design = designReviewStart(now)
        let kickoff = kickoffStart(now)
        return [
            CalendarEvent(id: "demo-design-review", icalUID: designReviewUID, title: "Design review", start: design,
                          end: design.addingTimeInterval(30 * 60), attendees: ["Dana Ruiz", "Sam Ortiz"],
                          location: "Studio B"),
            CalendarEvent(id: "demo-customer-kickoff", title: "Customer kickoff", start: kickoff,
                          end: kickoff.addingTimeInterval(45 * 60), attendees: ["Alex Chen"],
                          meetingURL: "https://zoom.us/j/5550100123"),
        ]
    }

    /// The Mac's feed: one brief matched by calendar UID, one by title and start.
    private static func feed(_ now: Date) -> Feed {
        let design = designReviewStart(now)
        let kickoff = kickoffStart(now)
        return Feed(at: now, upcoming: [
            UpcomingBrief(key: "design-review", icalUID: designReviewUID, title: "Design review", start: design,
                          end: design.addingTimeInterval(30 * 60), people: ["Dana Ruiz", "Sam Ortiz"],
                          brief: ["Onboarding screens are the last piece before the beta on the 18th.",
                                  "Dana wants a yes or no on the new empty states."],
                          owed: ["Revised beta timeline to Dana", "Launch-dinner headcount to Sam"]),
            UpcomingBrief(key: "customer-kickoff", title: "customer kickoff", start: kickoff.addingTimeInterval(60),
                          end: kickoff.addingTimeInterval(45 * 60), meetingURL: "https://zoom.us/j/5550100123",
                          people: ["Alex Chen"],
                          brief: ["Alex prefers the middle plan as the default.", "Confirm who signs the order form."],
                          owed: []),
        ])
    }

    private static let archivedId = HerebyBox.newId()

    private static func meetings(_ now: Date, coffee: LocalRecording) -> [MeetingMemory] {
        let roadmap = now.addingTimeInterval(-3 * 3600)
        let vendor = now.addingTimeInterval(-3 * 86400 - 2 * 3600)
        let lines = conversation.enumerated().map { index, text in
            MeetingTranscriptLine(at: coffee.startedAt.addingTimeInterval(4 + Double(index) * 44),
                                  who: index.isMultiple(of: 2) ? "Dana Ruiz" : "You", text: text)
        }
        return [
            MeetingMemory(ref: "demo-roadmap-sync", title: "Roadmap sync", start: roadmap, end: roadmap.addingTimeInterval(1800),
                          people: ["Dana Ruiz", "Sam Ortiz"],
                          summary: ["The beta moves to the 18th so onboarding ships with it.",
                                    "Dana owns the pricing page copy."],
                          decisions: ["Beta on the 18th", "Changelog timing decided next week"],
                          tasks: [MeetingTask(title: "Send Dana the revised beta timeline",
                                              due: DayStamp.string(now.addingTimeInterval(2 * 86400))),
                                  MeetingTask(title: "Draft the beta invite email")],
                          moments: [MeetingMoment(at: roadmap.addingTimeInterval(540), text: "Beta date moves to the 18th")],
                          transcript: [MeetingTranscriptLine(at: roadmap.addingTimeInterval(500), who: "Dana Ruiz",
                                                             text: "If onboarding slips, the beta slips with it."),
                                       MeetingTranscriptLine(at: roadmap.addingTimeInterval(540), who: "Sam Ortiz",
                                                             text: "Then let's call it the 18th and ship them together.")],
                          reviewId: reviewIds[0]),
            MeetingMemory(ref: "demo-coffee", title: "Coffee with Dana", start: coffee.startedAt,
                          end: coffee.endedAt, people: ["Dana Ruiz"],
                          summary: ["Deposit is 25% up front, the rest on delivery.",
                                    "Scope changes after kickoff get re-quoted."],
                          decisions: ["Sam signs off on the copy"],
                          tasks: [MeetingTask(title: "Send the revised timeline", due: "Thursday")],
                          transcript: lines, sid: coffee.id),
            MeetingMemory(ref: "demo-vendor-onboarding", title: "Vendor onboarding", start: vendor,
                          end: vendor.addingTimeInterval(2400), people: ["Alex Chen"],
                          summary: ["Agreed net-30 invoicing and a single point of contact for support."],
                          decisions: ["Net-30 invoicing"],
                          tasks: [MeetingTask(title: "Send Alex the signed order form", done: true)],
                          reviewId: archivedId),
        ]
    }

    private static func archivedReview(_ now: Date) -> ArchivedReview {
        ArchivedReview(
            id: archivedId,
            meeting: ReviewMeeting(title: "Vendor onboarding", date: DayStamp.string(now.addingTimeInterval(-3 * 86400)),
                                   people: ["Alex Chen"], summary: "Agreed net-30 invoicing and one support contact."),
            questions: [ReviewQuestion(id: "q1", text: "Who is the support contact?")],
            tasks: [.init(id: "v1", keep: true, title: "Send Alex the signed order form", due: DayStamp.string(now)),
                    .init(id: "v2", keep: false, title: "Look into a second vendor")],
            answers: ["q1": "Alex Chen"], notes: "Invoices go out on the 1st.",
            approvedAt: now.addingTimeInterval(-3 * 86400 + 3600))
    }

    /// Everything the Mac dropped, sealed as the Mac seals it.
    private static func drops(_ now: Date, coffee: LocalRecording) -> [DropEnvelope] {
        let payloads: [(key: String, payload: DropPayload)] = [("feed", .feed(feed(now)))]
            + meetings(now, coffee: coffee).map { ("meeting:\($0.ref)", .meeting($0)) }
        return payloads.enumerated().compactMap { index, entry in
            guard let id = try? HerebyBox.dropId(secret: syncSecret, key: entry.key),
                  let box = try? HerebyBox.seal(secret: syncSecret, kind: "drop", id: id, value: entry.payload) else { return nil }
            return DropEnvelope(id: id, seq: Int64(index + 1), dropBox: box, updatedAt: now)
        }
    }

    // MARK: Reviews

    private static let reviewIds = [HerebyBox.newId(), HerebyBox.newId()]

    private static func reviews(_ now: Date) -> [InboxItem] {
        let roadmap = Review(
            meeting: ReviewMeeting(
                title: "Roadmap sync", date: DayStamp.string(now.addingTimeInterval(-3 * 3600)),
                people: ["Dana Ruiz", "Sam Ortiz"], project: "Spring launch",
                summary: "Agreed to move the beta to the 18th so onboarding can ship with it. Dana owns the pricing page copy. Sam will confirm the venue for the launch dinner once the headcount is final. Open question on whether the changelog goes out before or after the beta invites."),
            tasks: [
                ReviewTask(id: "t1", title: "Send Dana the revised beta timeline", detail: "She asked for it before her Thursday planning block.",
                           due: DayStamp.string(now.addingTimeInterval(2 * 86400)), project: "Spring launch"),
                ReviewTask(id: "t2", title: "Draft the beta invite email", detail: "Two versions: existing customers and the waitlist.",
                           due: DayStamp.string(now.addingTimeInterval(5 * 86400)), project: "Spring launch"),
                ReviewTask(id: "t3", title: "Confirm headcount for the launch dinner with Sam", project: "Spring launch"),
                ReviewTask(id: "t4", title: "Look into a changelog tool", detail: "Mentioned in passing. Nobody committed to it.")
            ],
            questions: [
                ReviewQuestion(id: "q1", text: "Should the changelog go out before or after the beta invites?",
                               options: ["Before the invites", "After the invites", "Decide next week"])
            ])
        let pricing = Review(
            meeting: ReviewMeeting(
                title: "Pricing check-in", date: DayStamp.string(now.addingTimeInterval(-26 * 3600)), people: ["Alex"],
                summary: "Walked through the three plan names. Alex prefers keeping the middle plan as the default."),
            tasks: [
                ReviewTask(id: "p1", title: "Send Alex the plan comparison table", due: DayStamp.string(now.addingTimeInterval(86400))),
                ReviewTask(id: "p2", title: "Ask billing about annual discounts")
            ],
            questions: [ReviewQuestion(id: "q1", text: "Anything Alex should see before Friday?")])
        return zip(reviewIds, [(roadmap, -1800.0), (pricing, -90_000.0)]).compactMap { id, entry in
            let secret = HerebyBox.newSecret()
            guard let reviewBox = try? HerebyBox.seal(secret: secret, kind: "review", id: id, value: entry.0),
                  let keyBox = try? HerebyBox.seal(secret: syncSecret, kind: "review-key", id: id,
                                                   value: WrappedReviewKey(secret: secret)) else { return nil }
            return InboxItem(id: id, reviewBox: reviewBox, keyBox: keyBox, createdAt: now.addingTimeInterval(entry.1))
        }
    }

    // MARK: Recordings

    private static let conversation = [
        "Thanks for making time. I wanted to walk through the deposit before we get into dates.",
        "Sure. We said twenty five percent up front, and the rest on delivery.",
        "Right. And if the scope changes after kickoff, we re-quote instead of absorbing it.",
        "That works. Can you send the revised timeline by Thursday?",
        "Yes. I'll include the two milestones we talked about.",
        "Great. Then the only open item is who signs off on the copy.",
        "I'd say Sam, since the pricing page is his.",
        "Agreed. Let's check in again next Tuesday."
    ]

    private static func lines(spacing: TimeInterval) -> [SessionLine] {
        conversation.enumerated().map { index, text in
            let start = 4 + Double(index) * spacing
            return SessionLine(t0: start, t1: start + Double(text.count) / 16, text: text)
        }
    }

    private static func coffee(_ now: Date) -> LocalRecording {
        let start = now.addingTimeInterval(-22 * 3600)
        return LocalRecording(
            title: "Coffee with Dana", startedAt: start, endedAt: start.addingTimeInterval(372), duration: 364,
            notes: "- deposit is 25% up front\n- re-quote if scope changes after kickoff\n- timeline to Dana by Thursday\n- Sam signs off on copy",
            marks: [SessionMark(t: 52, at: Timestamp.utc(start.addingTimeInterval(52))),
                    SessionMark(t: 141, at: Timestamp.utc(start.addingTimeInterval(141)))],
            lines: lines(spacing: 44), sync: .synced)
    }

    private static func walkthrough(_ now: Date) -> LocalRecording {
        let start = now.addingTimeInterval(-4 * 86400)
        return LocalRecording(
            title: "Site walkthrough", startedAt: start, endedAt: start.addingTimeInterval(1090), duration: 1082,
            notes: "- loading dock is on the north side\n- power is fine for the demo table",
            marks: [SessionMark(t: 318, at: Timestamp.utc(start.addingTimeInterval(318)))],
            lines: Array(lines(spacing: 120).prefix(5)), sync: .failed("No connection to Hereby Relay."))
    }

    /// The recording screen as it looks twelve minutes into a conversation.
    private static func liveSession(store: AppStore, recordings: LocalRecordingStore, now: Date) -> RecorderSession {
        let start = now.addingTimeInterval(-724)
        let recording = LocalRecording(
            title: "", startedAt: start, duration: 724,
            notes: "- deposit is 25% up front\n- re-quote if scope changes\n- ",
            marks: [SessionMark(t: 312, at: Timestamp.utc(start.addingTimeInterval(312)))],
            lines: Array(conversation.prefix(4).enumerated().map { index, text in
                SessionLine(t0: 640 + Double(index) * 18, t1: 652 + Double(index) * 18, text: text)
            }))
        let brief = feed(now).upcoming[0]
        return RecorderSession(recording: recording, fallbackTitle: "In person, today at \(Format.time(start))",
                               sendsOnStop: store.pairing != nil, engine: DemoRecordingEngine(script: Array(conversation.dropFirst(4))),
                               audioURL: recordings.audioURL(for: recording.id), meetingKey: brief.key, brief: brief.brief,
                               owed: brief.owed) { [weak store] in
            guard let store else { return }
            try store.keep($0)
        }
    }

    /// A quiet hum of the recording's real length, so the player, the scrubber and tap-to-seek all work in the demo.
    private static func writeHum(to url: URL, seconds: TimeInterval) {
        let rate = 8000.0
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let file = try? AVAudioFile(forWriting: url, settings: [
                  AVFormatIDKey: kAudioFormatLinearPCM,
                  AVSampleRateKey: rate,
                  AVNumberOfChannelsKey: 1,
                  AVLinearPCMBitDepthKey: 16,
                  AVLinearPCMIsFloatKey: false,
                  AVLinearPCMIsBigEndianKey: false,
              ], commonFormat: .pcmFormatFloat32, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate) * 10),
              let samples = buffer.floatChannelData?[0] else { return }
        var written = 0.0
        while written < seconds {
            let frames = Int(min(10, seconds - written) * rate)
            for frame in 0..<frames {
                let t = written + Double(frame) / rate
                samples[frame] = Float(0.04 * sin(2 * .pi * 196 * t) * (0.6 + 0.4 * sin(2 * .pi * 0.25 * t)))
            }
            buffer.frameLength = AVAudioFrameCount(frames)
            try? file.write(from: buffer)
            written += 10
        }
        file.close()
    }
}

/// A relay that lives in memory. It answers after a beat, so progress states are visible. Live help is answered as the
/// Mac would: the ask is opened, and the answer streams back sealed, in three revisions.
private final class DemoRelay: RelayClient, @unchecked Sendable {
    private let lock = NSLock()
    private var inbox: [InboxItem]
    private var failsOnce: Set<String>
    private let syncSecret: String
    private let dropped: [DropEnvelope]
    private var asks: [String: PhoneAsk] = [:]

    init(inbox: [InboxItem], failsOnce: Set<String>, syncSecret: String, drops: [DropEnvelope]) {
        self.inbox = inbox
        self.failsOnce = failsOnce
        self.syncSecret = syncSecret
        self.dropped = drops
    }

    private func beat() async { try? await Task.sleep(for: .milliseconds(700)) }

    func claim(appURL: URL, code: String, label: String) async throws -> DeviceClaim {
        await beat()
        return DeviceClaim(deviceId: "demo", token: "demo", scope: "iphone")
    }

    func inbox(relayURL: URL, deviceToken: String) async throws -> [InboxItem] {
        lock.withLock { inbox }
    }

    func answer(relayURL: URL, reviewId: String, access: String, box: SealedBox) async throws {
        await beat()
        lock.withLock { inbox.removeAll { $0.id == reviewId } }
    }

    func uploadSession(relayURL: URL, deviceToken: String, id: String, box: SealedBox) async throws {
        await beat()
        if lock.withLock({ failsOnce.remove(id) != nil }) { throw RelayFailure.unreachable("demo") }
    }

    func registerPush(relayURL: URL, deviceToken: String, apnsToken: String, environment: APNsEnvironment) async throws {}
    func unregisterPush(relayURL: URL, deviceToken: String) async throws {}

    func drops(relayURL: URL, deviceToken: String, after: Int64) async throws -> DropsPage {
        DropsPage(drops: dropped.filter { $0.seq > after }, more: false)
    }

    func postAsk(relayURL: URL, deviceToken: String, id: String, box: SealedBox) async throws {
        let ask = try HerebyBox.open(secret: syncSecret, kind: "ask", id: id, box: box, as: PhoneAsk.self)
        lock.withLock { asks[id] = ask }
    }

    func askAnswer(relayURL: URL, deviceToken: String, id: String, after: Int, wait: Int) async throws -> AskAnswerUpdate? {
        guard let ask = lock.withLock({ asks[id] }) else { throw RelayFailure.refused(status: 404, code: "not_found") }
        try await Task.sleep(for: .milliseconds(100))
        let words = Self.answer(to: ask).split(separator: " ", omittingEmptySubsequences: false)
        let rev = after + 1
        let shown = rev >= 3 ? words.count : words.count * rev / 3
        let text = words.prefix(max(1, shown)).joined(separator: " ")
        let box = try HerebyBox.seal(secret: syncSecret, kind: "ask-answer", id: id, value: AskAnswerPayload(text: text))
        return AskAnswerUpdate(rev: rev, answerBox: box, done: rev >= 3)
    }

    private static func answer(to ask: PhoneAsk) -> String {
        switch ask.kind {
        case .say:
            "• Confirm the beta still lands on the 18th.\n• You owe Sam the launch-dinner headcount; say when it's coming.\n• Ask Dana for a yes or no on the empty states."
        case .recap:
            "• Deposit is 25% up front, the rest on delivery.\n• Scope changes after kickoff get re-quoted.\n• The revised timeline goes out by Thursday."
        case .asked:
            "• “Can you send the revised timeline by Thursday?”\n• “Who signs off on the copy?”"
        case .check:
            "• Deposit: 25% up front, balance on delivery.\n• Beta date: the 18th.\n• Timeline due Thursday."
        case .ask:
            "Sam signs off on the copy, and the revised timeline goes to Dana by Thursday."
        case .past:
            "• Roadmap sync (today): the beta moved to the 18th so onboarding ships with it.\n• Vendor onboarding: you agreed net-30 invoicing; invoices go out on the 1st."
        case .backfill:
            ""
        }
    }
}

/// Plays a scripted conversation instead of listening, so the recording screen can be driven without a microphone.
final class DemoRecordingEngine: RecordingEngine, @unchecked Sendable {
    private let lock = NSLock()
    private let script: [String]
    private var playing: Task<Void, Never>?
    private var paused = false

    init(script: [String] = [
        "Okay, we're recording. Let's start with where the beta stands.",
        "Onboarding is the last piece. It should land by the eighteenth.",
        "Then the invites go out the day after. Who writes them?",
        "I can take a first pass tonight."
    ]) {
        self.script = script
    }

    func start(writingTo url: URL, onEvent: @escaping @MainActor @Sendable (RecorderEvent) -> Void) async throws {
        let script = script
        let task = Task { @MainActor [weak self] in
            onEvent(.transcript(.listening))
            var clock = 730.0
            for text in script {
                try? await Task.sleep(for: .milliseconds(1400))
                var shown = ""
                let start = clock
                for word in text.split(separator: " ") {
                    while self?.lock.withLock({ self?.paused }) == true {
                        try? await Task.sleep(for: .milliseconds(200))
                        if Task.isCancelled { return }
                    }
                    if Task.isCancelled { return }
                    shown += shown.isEmpty ? String(word) : " \(word)"
                    onEvent(.partial(shown))
                    onEvent(.level(Double.random(in: 0.35...0.9)))
                    try? await Task.sleep(for: .milliseconds(240))
                    clock += 0.24
                }
                onEvent(.line(SessionLine(t0: start, t1: clock, text: text)))
                onEvent(.partial(""))
                onEvent(.level(0.08))
                clock += 1.4
            }
        }
        lock.withLock { playing = task }
    }

    func pause() { lock.withLock { paused = true } }
    func resume() throws { lock.withLock { paused = false } }

    func stop() async {
        lock.withLock { playing }?.cancel()
    }
}
