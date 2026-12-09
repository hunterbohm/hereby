@preconcurrency import EventKit
import Foundation
import HerebyCore
import Observation
import UIKit
import UserNotifications

enum Route: Hashable {
    case review(String)
    case recording(String)
    /// A meeting the Mac filed, by `MeetingMemory.ref`.
    case meeting(String)
    /// A review approved on this iPhone, by `ArchivedReview.id`.
    case archivedReview(String)
}

/// Everything the screens show and every action they take. One instance for the app's life.
@MainActor @Observable
final class AppStore {
    enum RelayStatus: Equatable {
        case notPaired, syncing, paired, offline
        /// Hereby Relay turned this iPhone away. The text says what to do.
        case refused(String)
    }

    /// Ask past meetings, from the search screen.
    enum PastAskState: Equatable {
        case idle
        case asking(question: String)
        /// The Mac's answer so far.
        case streaming(question: String, text: String)
        /// `onDevice` when this iPhone answered ("On iPhone") instead of the Mac.
        case answered(question: String, text: String, onDevice: Bool)
    }

    static let shared = AppStore.make(arguments: ProcessInfo.processInfo.arguments)

    // What the screens read.
    private(set) var pairing: Pairing?
    private(set) var reviews: [PendingReview] = []
    private(set) var recordings: [LocalRecording] = []
    private(set) var isSyncing = false
    private(set) var lastSync: Date?
    private(set) var syncProblem: RelayStatus?
    private(set) var isPairing = false
    var pairingProblem: String?
    /// A valid incoming pairing link waiting for explicit user confirmation before replacing an existing pairing.
    var pendingReplaceLink: PairingLink?
    private(set) var pendingReplaceRawLink: String?
    private(set) var notifications: UNAuthorizationStatus = .notDetermined
    /// Reviews answered here that the relay may still list until the Mac collects the answer.
    private(set) var answered: Set<String>
    var drafts: [String: ReviewDraft] = [:]

    // Up next and meeting memory.
    /// Merged calendar and Mac briefs, soonest first.
    private(set) var upNext: [UpNextCard] = []
    private(set) var calendarEvents: [CalendarEvent] = []
    private(set) var calendarAccess: EKAuthorizationStatus = .notDetermined
    /// The Mac's newest Up next feed.
    private(set) var feed: Feed?
    /// Meetings the Mac filed, newest first, each with the review approved here for it.
    private(set) var recentMeetings: [MeetingMemory] = []
    /// Reviews approved on this iPhone, newest first.
    private(set) var archivedReviews: [ArchivedReview] = []
    /// Everything remembered in one list, newest first: filed meetings, approved reviews, recordings.
    private(set) var memoryItems: [MemoryItem] = []
    /// Typing here searches as you type; results land in `searchHits`.
    var searchQuery = "" {
        didSet { if searchQuery != oldValue { scheduleSearch() } }
    }
    private(set) var searchHits: [MemoryHit] = []
    private(set) var pastAskState: PastAskState = .idle
    /// Why meetings from the Mac didn't arrive, if they didn't. Reviews still sync.
    private(set) var memoryProblem: String?

    // Where the app is.
    var path: [Route] = []
    var showsSettings = false
    var recorder: RecorderSession?

    let isDemo: Bool
    let memory: MemoryStore
    let calendar: CalendarSource
    let onDeviceHelper: any LiveHelpFallback
    /// Runs before the first sync; `--demo` seeds memory here.
    var beforeLaunch: (@MainActor () async -> Void)?
    private let sync: HerebySync
    private let keychain: any KeychainStore
    private let store: LocalRecordingStore
    private let makeEngine: @MainActor () -> any RecordingEngine
    private let defaults: UserDefaults
    private var activeSync: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var pastAskTask: Task<Void, Never>?
    private var pastAskGeneration = 0
    private var watchers: [Task<Void, Never>] = []

    init(sync: HerebySync, keychain: any KeychainStore, store: LocalRecordingStore, memory: MemoryStore,
         calendar: CalendarSource, onDeviceHelper: any LiveHelpFallback = OnDeviceHelper(), defaults: UserDefaults,
         isDemo: Bool, makeEngine: @escaping @MainActor () -> any RecordingEngine) {
        self.sync = sync
        self.memory = memory
        self.calendar = calendar
        self.onDeviceHelper = onDeviceHelper
        self.keychain = keychain
        self.store = store
        self.defaults = defaults
        self.isDemo = isDemo
        self.makeEngine = makeEngine
        pairing = try? Pairing.load(from: keychain)
        recordings = store.recordings
        answered = Set(defaults.stringArray(forKey: Self.answeredKey) ?? [])
    }

    private static let answeredKey = "answeredReviews"
    private static let pushTokenKey = "pushToken"
    private static let registeredPushKey = "registeredPush"

    private static func make(arguments: [String]) -> AppStore {
        RecorderSession.endStaleActivities()
        if arguments.contains("--demo") { return DemoData.store(arguments: arguments) }
        let folder = URL.applicationSupportDirectory.appendingPathComponent("Recordings", isDirectory: true)
        guard let store = try? LocalRecordingStore(directory: folder) else {
            fatalError("Hereby cannot open its recordings folder.")
        }
        let memoryFolder = URL.applicationSupportDirectory.appendingPathComponent("Memory", isDirectory: true)
        guard let memory = try? MemoryStore(directory: memoryFolder) else {
            fatalError("Hereby cannot open its meeting memory.")
        }
        return AppStore(sync: HerebySync(relay: HTTPRelayClient()), keychain: SystemKeychainStore(service: "sh.hereby.ios"),
                        store: store, memory: memory, calendar: CalendarSource(), defaults: .standard,
                        isDemo: false) { InPersonRecorder() }
    }

    var status: RelayStatus {
        if pairing == nil { return .notPaired }
        if isSyncing { return .syncing }
        return syncProblem ?? .paired
    }

    /// The reviews still waiting for a yes.
    var waiting: [PendingReview] { reviews.filter { !answered.contains($0.id) } }

    func review(_ id: String) -> PendingReview? { reviews.first { $0.id == id } }
    func recording(_ id: String) -> LocalRecording? { recordings.first { $0.id == id } }
    func audioURL(for id: String) -> URL? { store.existingAudioURL(for: id) }
    func meeting(_ ref: String) -> MeetingMemory? { recentMeetings.first { $0.ref == ref } }
    func archivedReview(_ id: String) -> ArchivedReview? { archivedReviews.first { $0.id == id } }

    /// A meeting by ref, also one older than `recentMeetings` holds, such as a search result.
    func loadMeeting(_ ref: String) async -> MeetingMemory? {
        if let cached = meeting(ref) { return cached }
        return await memory.meeting(ref: ref)
    }

    /// Opens a list row or a search result.
    func open(_ item: MemoryItem) {
        switch item.kind {
        case .meeting: path.append(.meeting(item.itemId))
        case .review: path.append(.archivedReview(item.itemId))
        case .recording: path.append(.recording(item.itemId))
        }
    }

    // MARK: Launch and foreground

    func launched() {
        Task {
            if let beforeLaunch {
                self.beforeLaunch = nil
                await beforeLaunch()
            }
            try? await memory.syncRecordings(recordings)
            await reloadMemory()
            refreshCalendar()
            watch()
            await refreshNotifications()
            if notifications == .authorized, !isDemo { UIApplication.shared.registerForRemoteNotifications() }
            await syncNow()
        }
    }

    // MARK: Sync

    /// Fetches the reviews waiting and sends every recording that still owes the Mac an upload.
    /// If a sync is already running, callers await that run instead of returning early with stale state.
    func syncNow() async {
        refreshCalendar()
        guard pairing != nil else { return }
        if let activeSync {
            await activeSync.value
            return
        }
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            defer { self.activeSync = nil }
            await self.runSyncPass()
        }
        activeSync = task
        await task.value
    }

    private func runSyncPass() async {
        guard let pairing else { return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            let pending = try await sync.pendingReviews(pairing)
            reviews = pending
            answered.formIntersection(pending.map(\.id))
            defaults.set(Array(answered), forKey: Self.answeredKey)
            drafts = drafts.filter { draft in pending.contains { $0.id == draft.key } }
            lastSync = .now
            syncProblem = nil
        } catch {
            syncProblem = Self.status(for: error)
        }
        await pullMemory(pairing)
        for owed in store.retryQueue() { await upload(owed.id) }
        await registerPushIfNeeded()
    }

    /// Asks the Mac to drop everything again when this pairing is new or long idle, then applies every drop since the
    /// cursor. A failure here leaves reviews alone; it shows only as `memoryProblem`.
    private func pullMemory(_ pairing: Pairing) async {
        if await memory.needsBackfill(now: .now) {
            do {
                try await sync.requestBackfill(pairing: pairing)
                await memory.setNeedsBackfill(false)
            } catch {
                await memory.setNeedsBackfill(true)
            }
        }
        do {
            let pulled = try await sync.pullDrops(pairing: pairing, after: await memory.cursor())
            try await memory.apply(drops: pulled.items, maxSeq: pulled.nextCursor, now: .now)
            memoryProblem = nil
        } catch {
            memoryProblem = Self.explain(error)
        }
        await reloadMemory()
    }

    /// Reads what the screens show of meeting memory again.
    func reloadMemory() async {
        feed = await memory.cachedFeed()
        recentMeetings = await memory.recentMeetings(limit: 50)
        archivedReviews = await memory.archivedReviews()
        memoryItems = await memory.recentItems(limit: 100)
        refreshUpNext()
        if !searchQuery.isEmpty { scheduleSearch(delay: .zero) }
    }

    func upload(_ id: String) async {
        guard let pairing, let recording = store.recording(id), recording.sync != .syncing, recording.sync != .synced,
              recording.sync != .recording else { return }
        setSync(id, .syncing)
        do {
            try await sync.upload(recording, pairing: pairing)
            setSync(id, .synced)
        } catch {
            setSync(id, .failed(Self.explain(error)))
        }
    }

    private func setSync(_ id: String, _ state: LocalRecording.SyncState) {
        try? store.update(id) { $0.sync = state }
        recordings = store.recordings
    }

    // MARK: Pairing

    /// Handles a `hereby://pair` deep link. Always requires explicit user confirmation before pairing (even on an
    /// unpaired iPhone) so an untrusted external link cannot silently connect and upload queued notes and transcripts.
    func receivePairingURL(_ text: String) async {
        showsSettings = true
        do {
            let parsed = try PairingLink(text)
            pairingProblem = nil
            pendingReplaceLink = parsed
            pendingReplaceRawLink = text
        } catch PairingLink.Failure.notAPairingLink {
            pairingProblem = "That isn't a Hereby pairing code."
        } catch {
            pairingProblem = "That pairing code is incomplete. Show a new one on your Mac."
        }
    }

    func confirmReplacePairing() async {
        guard let raw = pendingReplaceRawLink else { return }
        pendingReplaceLink = nil
        pendingReplaceRawLink = nil
        await pair(with: raw, replacingExisting: true)
    }

    func cancelReplacePairing() {
        pendingReplaceLink = nil
        pendingReplaceRawLink = nil
    }

    func pair(with text: String, replacingExisting: Bool = false) async {
        guard !isPairing else { return }
        let link: PairingLink
        do {
            link = try PairingLink(text)
        } catch PairingLink.Failure.notAPairingLink {
            pairingProblem = "That isn't a Hereby pairing code."
            return
        } catch {
            pairingProblem = "That pairing code is incomplete. Show a new one on your Mac."
            return
        }
        if pairing != nil && !replacingExisting {
            pairingProblem = nil
            pendingReplaceLink = link
            pendingReplaceRawLink = text
            return
        }
        isPairing = true
        defer { isPairing = false }
        let previous = pairing
        do {
            let fresh = try await sync.pair(link, label: UIDevice.current.name)
            try fresh.save(to: keychain)
            if let previous { try? await sync.unregisterPush(previous) }
            defaults.removeObject(forKey: Self.registeredPushKey)
            pairing = fresh
            pairingProblem = nil
            syncProblem = nil
            pendingReplaceLink = nil
            pendingReplaceRawLink = nil
        } catch let failure as RelayFailure where failure.isPermanent {
            pairingProblem = "That code has expired or was already used. Show a new one on your Mac."
            return
        } catch {
            pairingProblem = Self.explain(error)
            return
        }
        await registerPush()
        await syncNow()
    }

    /// Unpairs here even when the relay cannot be told, so a lost connection never keeps the secret on the phone.
    func unpair() async {
        guard let pairing else { return }
        pastAskTask?.cancel()
        pastAskState = .idle
        try? await memory.wipeAll()
        try? await sync.unregisterPush(pairing)
        try? Pairing.forget(in: keychain)
        self.pairing = nil
        reviews = []
        drafts = [:]
        answered = []
        defaults.removeObject(forKey: Self.answeredKey)
        defaults.removeObject(forKey: Self.registeredPushKey)
        syncProblem = nil
        memoryProblem = nil
        lastSync = nil
        path = []
        await reloadMemory()
    }

    // MARK: Reviews

    func draft(for review: PendingReview) -> ReviewDraft { drafts[review.id] ?? ReviewDraft(review: review.review) }

    enum SendOutcome: Equatable {
        case sent
        /// Another device or the web form already submitted a different answer; Relay kept the first one.
        case alreadyAnswered
        /// The review was collected or removed before the answer arrived.
        case gone
        case failed(String)
    }

    func send(_ review: PendingReview) async -> SendOutcome {
        guard let pairing else { return .failed("This iPhone isn't paired.") }
        let answer = draft(for: review).payload(for: review.review)
        do {
            try await sync.send(answer, for: review, pairing: pairing)
        } catch RelayFailure.refused(status: 409, _) {
            settle(review.id)
            return .alreadyAnswered
        } catch RelayFailure.refused(status: 404, _) {
            settle(review.id)
            return .gone
        } catch {
            return .failed(Self.explain(error))
        }
        settle(review.id)
        // Approved reviews stay on this iPhone after the relay lets them go.
        try? await memory.archive(review: review, answer: answer, at: .now)
        await reloadMemory()
        return .sent
    }

    private func settle(_ id: String) {
        answered.insert(id)
        defaults.set(Array(answered), forKey: Self.answeredKey)
        drafts[id] = nil
    }

    /// A notification tap lands here: wait for any in-flight sync, fetch fresh if needed, then open that review.
    func openReview(_ id: String) async {
        showsSettings = false
        if let activeSync { await activeSync.value }
        if !waiting.contains(where: { $0.id == id }) {
            await syncNow()
        }
        if waiting.contains(where: { $0.id == id }) {
            path = [.review(id)]
        }
    }

    // MARK: Recording

    /// Starts recording, from an Up next card when there is one: its title names the recording, and its key and brief
    /// go with every live-help ask.
    func startRecording(for card: UpNextCard? = nil) {
        guard recorder == nil else { return }
        let started = Date.now
        let recording = LocalRecording(title: card?.title ?? "", startedAt: started)
        let fallback = "In person, \(started.formatted(.dateTime.month(.abbreviated).day())) at \(Format.time(started))"
        present(RecorderSession(recording: recording, fallbackTitle: fallback, sendsOnStop: pairing != nil,
                                engine: makeEngine(), audioURL: store.audioURL(for: recording.id),
                                meetingKey: card?.eventKey, brief: card?.brief ?? [], owed: card?.owed ?? []) { [weak self] in
            guard let self else { return }
            try self.keep($0)
        })
    }

    func present(_ session: RecorderSession) {
        session.onAskLiveHelp = { [weak self, weak session] kind, question in
            guard let self, let session else { return }
            self.askLiveHelp(kind: kind, question: question, session: session)
        }
        recorder = session
        Task { await session.begin() }
    }

    func stopRecording() async {
        guard let session = recorder else { return }
        do {
            let finished = try await session.finish()
            recorder = nil
            if let finished { await upload(finished.id) }
        } catch {
            // RecorderSession.saveProblem explains the disk error; keep the sheet open so nothing is lost.
        }
    }

    func keep(_ recording: LocalRecording) throws {
        try store.save(recording)
        recordings = store.recordings
        // Searchable once stopped; while recording, saves come every few seconds.
        if recording.sync != .recording {
            Task {
                try? await memory.index(recording: recording)
                await reloadMemory()
            }
        }
    }

    func deleteRecording(_ id: String) {
        path.removeAll { $0 == .recording(id) }
        try? store.delete(id)
        recordings = store.recordings
        Task {
            try? await memory.removeRecording(id: id)
            await reloadMemory()
        }
    }

    // MARK: Up next

    func requestCalendarAccess() async {
        _ = await calendar.requestAccess()
        refreshCalendar()
    }

    func refreshCalendar() {
        calendarAccess = calendar.authorizationStatus
        let now = Date.now
        calendarEvents = calendar.upcomingEvents(from: now, to: now.addingTimeInterval(upNextHorizon))
        refreshUpNext(now: now)
    }

    func refreshUpNext(now: Date = .now) {
        upNext = HerebyCore.upNext(events: calendarEvents, feed: feed, now: now)
    }

    /// Keeps Up next current: every minute, and whenever the calendar changes.
    private func watch() {
        guard watchers.isEmpty else { return }
        watchers.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                self?.refreshUpNext()
            }
        })
        let changes = calendar.changes
        watchers.append(Task { [weak self] in
            for await _ in changes {
                self?.refreshCalendar()
            }
        })
    }

    // MARK: Search and Ask past meetings

    private func scheduleSearch(delay: Duration = .milliseconds(120)) {
        searchTask?.cancel()
        let query = searchQuery
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            searchHits = []
            return
        }
        searchTask = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let self else { return }
            let hits = await self.memory.search(query, limit: 30)
            guard !Task.isCancelled, self.searchQuery == query else { return }
            self.searchHits = hits
        }
    }

    /// Asks the Mac about earlier meetings; this iPhone answers from its own memory when the Mac can't.
    func askPastMeetings(_ question: String) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return }
        pastAskGeneration &+= 1
        let generation = pastAskGeneration
        pastAskTask?.cancel()
        pastAskState = .asking(question: question)
        pastAskTask = Task { [weak self] in
            guard let self else { return }
            let result = await self.answer(PhoneAsk(kind: .past, question: question), brief: []) { text in
                guard !Task.isCancelled, self.pastAskGeneration == generation else { return }
                self.pastAskState = .streaming(question: question, text: text)
            }
            guard !Task.isCancelled, self.pastAskGeneration == generation else { return }
            self.pastAskState = .answered(question: question, text: result.text, onDevice: result.onDevice)
        }
    }

    func clearPastAsk() {
        pastAskGeneration &+= 1
        pastAskTask?.cancel()
        pastAskState = .idle
    }

    // MARK: Live help

    /// Live help during a recording. The Mac answers through Hereby Relay with the meeting's brief; when this iPhone
    /// isn't paired, is offline, or hears nothing in 8 seconds, it answers itself, labeled "On iPhone".
    func askLiveHelp(kind: AskKind, question: String = "", session: RecorderSession) {
        session.liveHelpGeneration &+= 1
        let generation = session.liveHelpGeneration
        session.liveHelpTask?.cancel()
        session.liveHelpState = .asking(kind)
        let request = PhoneAsk(kind: kind, question: question, sid: session.id, key: session.meetingKey,
                               lines: session.recentLines())
        let brief = session.brief + session.owed.map { "You owe: \($0)" }
        session.liveHelpTask = Task { [weak self, weak session] in
            guard let self else { return }
            let result = await self.answer(request, brief: brief) { text in
                guard !Task.isCancelled, let session, session.liveHelpGeneration == generation else { return }
                session.liveHelpState = .streaming(kind, text: text)
            }
            guard !Task.isCancelled, let session, session.liveHelpGeneration == generation else { return }
            session.liveHelpState = .answered(kind, text: result.text, onDevice: result.onDevice)
        }
    }

    /// The Mac's answer when it gives one in time, else this iPhone's.
    private func answer(_ request: PhoneAsk, brief: [String],
                        progress: (String) -> Void) async -> (text: String, onDevice: Bool) {
        if let pairing {
            var latest = ""
            do {
                for try await text in sync.ask(request, pairing: pairing, firstTokenTimeout: .seconds(8)) {
                    guard !Task.isCancelled else { return ("", false) }
                    latest = text
                    progress(text)
                }
            } catch {
                // Falls through to this iPhone unless the Mac already said something.
            }
            if !latest.isEmpty || Task.isCancelled { return (latest, false) }
        }
        var hits: [MemoryHit] = []
        if request.kind == .past || request.kind == .ask {
            hits = await memory.searchQuestion(request.question, limit: 5)
        }
        return (await onDeviceHelper.answer(ask: request, brief: brief, localHits: hits), true)
    }

    // MARK: Notifications

    func refreshNotifications() async {
        notifications = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    func enableNotifications() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        await refreshNotifications()
        if notifications == .authorized { UIApplication.shared.registerForRemoteNotifications() }
    }

    func pushTokenArrived(_ token: String) async {
        defaults.set(token, forKey: Self.pushTokenKey)
        await registerPush()
    }

    private func registerPush() async {
        guard let pairing, let token = defaults.string(forKey: Self.pushTokenKey) else { return }
        #if DEBUG
        let environment = APNsEnvironment.sandbox
        #else
        let environment = APNsEnvironment.production
        #endif
        let marker = "\(pairing.deviceId):\(environment.rawValue):\(token)"
        do {
            try await sync.registerPush(token, environment: environment, pairing: pairing)
            defaults.set(marker, forKey: Self.registeredPushKey)
        } catch {
            // Retried on the next syncNow() once connectivity returns.
        }
    }

    private func registerPushIfNeeded() async {
        guard let pairing, let token = defaults.string(forKey: Self.pushTokenKey) else { return }
        #if DEBUG
        let environment = APNsEnvironment.sandbox
        #else
        let environment = APNsEnvironment.production
        #endif
        let marker = "\(pairing.deviceId):\(environment.rawValue):\(token)"
        if defaults.string(forKey: Self.registeredPushKey) != marker {
            await registerPush()
        }
    }

    // MARK: Words for failures

    private static func status(for error: Error) -> RelayStatus {
        switch error {
        case RelayFailure.unreachable: .offline
        default: .refused(explain(error))
        }
    }

    static func explain(_ error: Error) -> String {
        switch error {
        case RelayFailure.unreachable:
            "No connection to Hereby Relay."
        case RelayFailure.refused(_, "no_plan"), RelayFailure.refused(_, "plan_ended"):
            "Your plan doesn't include Hereby Relay, or it lapsed."
        case RelayFailure.refused(status: 401, _), RelayFailure.refused(status: 403, _):
            "Hereby Relay no longer accepts this iPhone. Pair it again from your Mac."
        case RelayFailure.refused(status: 429, _):
            "Hereby Relay is busy. Try again in a minute."
        case RelayFailure.refused(let status, let code):
            "Hereby Relay refused this (\(status) \(code))."
        case RelayFailure.badResponse:
            "Hereby Relay gave an answer this app can't read."
        default:
            error.localizedDescription
        }
    }
}
