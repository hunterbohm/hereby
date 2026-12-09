import Foundation
import Testing
@testable import LMLCore

private let example = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../settings.example.toml").standardized
private let epoch = Date(timeIntervalSince1970: 1_800_000_000)
private func temporary() throws -> URL {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("hereby-settings-\(UUID().uuidString)")
    try PrivateFiles.directory(directory); return directory
}
private func failure(_ toml: String) -> SettingsError? {
    do { _ = try Settings(toml: toml); return nil } catch { return error as? SettingsError }
}

struct SettingsFileTests {
    @Test func aMissingFileGivesNoSettingsAndTheDefaultsKeepMeetingsOnTheMac() throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at: root) }
        #expect(try Settings.load(root.appendingPathComponent("settings.toml")) == nil)
        let defaults = Settings()
        #expect(defaults.sshHost == nil && defaults.mini == nil)
        #expect(defaults.storageRoot == "~/.local/state/live-meeting")
        #expect(defaults.meetingApps == Settings.defaultMeetingApps && defaults.meetingApps.contains("us.zoom"))
        #expect(defaults.micOrder.isEmpty && defaults.retentionDays == 14)
        #expect(try Settings(toml: "# nothing set\n\n") == defaults)
    }
    @Test func theFileLivesUnderXDGConfigHomeOrDotConfig() {
        let home = URL(fileURLWithPath: "/Users/sam")
        #expect(Settings.url(environment: [:], home: home).path == "/Users/sam/.config/hereby/settings.toml")
        #expect(Settings.url(environment: ["XDG_CONFIG_HOME": ""], home: home).path == "/Users/sam/.config/hereby/settings.toml")
        #expect(Settings.url(environment: ["XDG_CONFIG_HOME": "/tmp/conf"], home: home).path == "/tmp/conf/hereby/settings.toml")
    }
    @Test func anInstallFromBeforeTheRenameKeepsItsRecorderTomlUntilSettingsTomlExists() throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("hereby"), environment = ["XDG_CONFIG_HOME": root.path]
        try PrivateFiles.directory(folder)
        try Data("retention_days = 3\n".utf8).write(to: folder.appendingPathComponent("recorder.toml"))
        #expect(Settings.url(environment: environment).lastPathComponent == "recorder.toml")
        #expect(try Settings.load(Settings.url(environment: environment))?.retentionDays == 3)
        try Data("retention_days = 5\n".utf8).write(to: folder.appendingPathComponent("settings.toml"))
        #expect(Settings.url(environment: environment).lastPathComponent == "settings.toml")
        #expect(try Settings.load(Settings.url(environment: environment))?.retentionDays == 5)
    }
    @Test func theExampleFileSetsEverySettingTheMacUses() throws {
        let settings = try #require(try Settings.load(example))
        #expect(settings.mini == Mini(host: "studio", root: "~/.local/state/live-meeting"))
        #expect(settings.meetingApps == ["us.zoom", "com.google.Chrome", "com.apple.FaceTime"])
        #expect(settings.micOrder == ["Shure", "MacBook Pro Microphone"])
        #expect(settings.retentionDays == 14)
        #expect(settings.screenContext)
        #expect(settings.autoUpdate)
    }
    @Test func theMiniSideKeysAreAcceptedForTheHelpersToRead() throws {
        #expect(try Settings(toml: "agent_command = 'claude -p --no-session-persistence --tools \"\"'\n").agentCommand == "claude -p --no-session-persistence --tools \"\"")
        #expect(try Settings(toml: "meeting_notes = \"~/Notes/Meetings\"\n") == Settings())
    }
    @Test func screenContextIsOnUnlessTurnedOffAndMustBeTrueOrFalse() throws {
        #expect(Settings().screenContext)
        #expect(try Settings(toml: "screen_context = false").screenContext == false)
        #expect(throws: SettingsError.self) { try Settings(toml: "screen_context = \"no\"") }
    }
    @Test func autoUpdateIsOnUnlessTurnedOffAndMustBeTrueOrFalse() throws {
        #expect(Settings().autoUpdate)
        #expect(try Settings(toml: "auto_update = false").autoUpdate == false)
        #expect(throws: SettingsError.self) { try Settings(toml: "auto_update = \"off\"") }
    }
    @Test func readsTheTOMLThatSettingsFilesUse() throws {
        let settings = try Settings(toml: """
            ssh_host = 'studio.local'   # a literal string
            mic_order = [
              "Blue \\"Yeti\\"", # quoted
              "R\\u00f8de",
            ]
            retention_days = +1_0\r
            user_name = "Sam" # read by the mini
            """)
        #expect(settings.sshHost == "studio.local")
        #expect(settings.micOrder == ["Blue \"Yeti\"", "Røde"])
        #expect(settings.retentionDays == 10)
    }
    @Test(arguments: [
        ("retention_days = 0", "retention_days", "must be a whole number of days, 1 or more"),
        ("retention_days = -3", "retention_days", "must be a whole number of days, 1 or more"),
        ("retention_days = \"14\"", "retention_days", "must be a whole number of days, 1 or more"),
        ("retention_days = true", "retention_days", "must be a whole number of days, 1 or more"),
        ("ssh_host = \"-oProxyCommand=x\"", "ssh_host", "must be an ssh host with no spaces"),
        ("ssh_host = \"my mini\"", "ssh_host", "must be an ssh host with no spaces"),
        ("storage_root = \"state/lml\"", "storage_root", "must be a path that starts with ~/ or /, with no quotes, $, or backslashes"),
        ("storage_root = \"~/$(id)\"", "storage_root", "must be a path that starts with ~/ or /, with no quotes, $, or backslashes"),
        ("mic_order = \"Shure\"", "mic_order", "must be a list of strings"),
        ("emails = [\"a@example.com\", 3]", "emails", "must be a list of strings"),
        ("user_name = \"  \"", "user_name", "must be a string"),
        ("agent_command = [\"claude\"]", "agent_command", "must be a string"),
        ("meeting_notes = 3", "meeting_notes", "must be a string"),
        ("retention_day = 14", "retention_day", "is not a setting"),
        ("retention_days = 7\nretention_days = 8", "retention_days", "is set twice"),
    ])
    func aBadValueNamesItsField(toml: String, field: String, problem: String) {
        #expect(failure(toml) == SettingsError(field: field, problem: problem))
    }
    @Test func theSharedCasesGiveTheSameAnswersAsTheMini() throws {
        struct Expected: Decodable { var field: String; var problem: String }
        struct Case: Decodable { var name: String; var toml: String; var error: Expected? }
        struct Cases: Decodable { var cases: [Case] }
        let url = try #require(Bundle.module.url(forResource: "settings.cases", withExtension: "json", subdirectory: "Fixtures"))
        let cases = try JSONDecoder().decode(Cases.self, from: Data(contentsOf: url)).cases
        #expect(cases.count > 20)
        for item in cases {
            #expect(failure(item.toml) == item.error.map { SettingsError(field: $0.field, problem: $0.problem) }, "\(item.name)")
        }
    }
    @Test(arguments: [
        ("[mac]\nssh_host = \"mini\"", "line 1: tables are not supported"),
        ("ssh_host \"mini\"", "line 1: expected = after ssh_host"),
        ("\n\nretention_days = 1.5", "line 3: unsupported value 1.5"),
        ("ssh_host = \"mini", "line 1: unterminated string"),
        ("mic_order = [\"a\" \"b\"]", "line 1: expected , or ] in a list"),
        ("ssh_host = \"mini\" extra", "line 1: unexpected text after ssh_host"),
        ("retention_days = 014", "line 1: unsupported value 014"),
        ("user_name = \"a\u{1}b\"", "line 1: control character in a string"),
        ("user_name = 'a\u{7f}b'", "line 1: control character in a string"),
    ])
    func aSyntaxErrorNamesItsLine(toml: String, problem: String) {
        #expect(failure(toml) == SettingsError(problem: problem))
    }
    @Test func aLoadErrorNamesTheFile() throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("settings.toml")
        try Data("retention_days = 0\n".utf8).write(to: url)
        #expect(throws: SettingsError(file: url.path, field: "retention_days", problem: "must be a whole number of days, 1 or more")) { try Settings.load(url) }
        #expect("\(SettingsError(file: url.path, field: "retention_days", problem: "must be a whole number of days, 1 or more"))"
                == "\(url.path): retention_days must be a whole number of days, 1 or more")
    }
}

struct SettingsUseTests {
    @Test func theOutboxSendsToTheSettingsHostAndStorageRoot() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let paths = SessionPaths(root: root, test: true)
        let command = Outbox.remoteCommand(paths: paths, mini: Mini(host: "studio", root: "/srv/meetings/"), "live-meeting-done", ["sid", "4"], timeout: 60)
        #expect(command.arguments.suffix(2) == ["studio", "LML_ROOT=\"/srv/meetings-test\" live-meeting-done sid 4"])
        let home = Outbox.remoteCommand(paths: paths, mini: Mini(host: "studio"), "live-meeting-done", ["sid", "4"], timeout: 60)
        #expect(home.arguments.last == "LML_ROOT=\"$HOME/.local/state/live-meeting-test\" live-meeting-done sid 4")
        let live = Outbox.remoteCommand(paths: SessionPaths(root: root), mini: Mini(host: "studio"), "live-meeting-done", ["sid", "4"], timeout: 60)
        #expect(live.arguments.suffix(4) == ["studio", "live-meeting-done", "sid", "4"])
    }
    @Test func aChangedSshHostInTheFileIsTheHostTheOutboxTargetsAndKeepsItsOwnConnection() throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let paths = SessionPaths(root: root)
        let before = try #require(try Settings(toml: "ssh_host = \"mini\"\n").mini)
        let after = try #require(try Settings(toml: "ssh_host = \"studio\"\nstorage_root = \"/srv/meetings\"\n").mini)
        let old = Outbox.remoteCommand(paths: paths, mini: before, "live-meeting-done", ["sid", "4"], timeout: 60)
        let new = Outbox.remoteCommand(paths: paths, mini: after, "live-meeting-done", ["sid", "4"], timeout: 60)
        #expect(old.arguments.suffix(4) == ["mini", "live-meeting-done", "sid", "4"])
        #expect(new.arguments.suffix(4) == ["studio", "live-meeting-done", "sid", "4"])
        #expect(old.arguments.contains("ControlPath=\"\(root.path)/ssh-mini\""))
        #expect(new.arguments.contains("ControlPath=\"\(root.path)/ssh-studio\""))
        #expect(after.shellRoot(test: true) == "/srv/meetings-test")
    }
    @Test func withoutAMiniTheOutboxSendsNothingAndAskRunsOnThisMac() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let paths = SessionPaths(root: root)
        let directory = paths.session("20261013-190012-a3f1")
        try PrivateFiles.directory(directory)
        var meta = SessionMeta(sid: "20261013-190012-a3f1", started_at: epoch); meta.state = .closed; meta.ended_at = epoch
        try PrivateFiles.write(meta, to: directory.appendingPathComponent("meta.json"))
        try PrivateFiles.write(Data("a\n".utf8), to: directory.appendingPathComponent("transcript.jsonl"))
        let runner = StubRunner([])
        let outbox = Outbox(paths: paths, mini: nil, runner: runner)
        let heartbeat = Heartbeat(at: epoch, app_version: "test", state: .idle, sid: nil, mic_ok: true, audio_ok: true)
        try await outbox.tick(at: epoch, heartbeat: heartbeat)
        try await outbox.forget("20261013-190012-a3f1", at: epoch)
        try await outbox.tick(at: epoch)
        #expect(await runner.recorded().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        let checkout = root.appendingPathComponent("repo"), script = checkout.appendingPathComponent("mini/live-meeting-ask")
        try PrivateFiles.directory(script.deletingLastPathComponent())
        try Data("#!/usr/bin/env python3\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let helpers = try #require(MeetingHelpers.resolve(try Settings(toml: "agent_command = \"claude -p --no-session-persistence\"\n"), paths: paths, executable: checkout.appendingPathComponent("mac/.build/debug/hereby")))
        let asking = StubRunner([0], stdout: Data("Friday.\n".utf8))
        #expect(try await ControlActions(paths: paths, helpers: helpers, runner: asking).ask("anything") == "Friday.")
        let command = try #require(await asking.recorded().first)
        #expect(command.executable == "/usr/bin/env" && !command.arguments.contains("/usr/bin/ssh"))
        #expect(command.arguments.contains("LML_ROOT=\(root.path)") && command.arguments.last == script.resolvingSymlinksInPath().path)
    }
    @Test func theDetectorWatchesOnlyTheListedApps() {
        var detector = Detector(ownPID: 1, clients: MeetingClients(prefixes: ["com.apple.FaceTime"]))
        let zoom = ProcessRow(bundle: "us.zoom.xos", input: true, pid: 4)
        let faceTime = ProcessRow(bundle: "com.apple.FaceTime", input: true, pid: 5)
        #expect(detector.update(ProcessSnapshot(procs: [zoom], ts: epoch), schedule: nil) == nil)
        #expect(detector.update(ProcessSnapshot(procs: [faceTime], ts: epoch), schedule: nil) == .arm)
        #expect(MeetingClients().allowed("us.zoom.xos"))
    }
    @Test func aMicOnlyAppRecordsOnlyWhenItIsListed() throws {
        let helper = ProcessSnapshot(procs: [ProcessRow(bundle: "com.granola.app.helper", input: true, pid: 6)], ts: epoch)
        var listed = Detector(ownPID: 1, clients: MeetingClients(prefixes: []))
        #expect(listed.update(helper, schedule: nil) == .arm)
        var unlisted = Detector(ownPID: 1, clients: MeetingClients(prefixes: [], micPrefixes: []))
        #expect(unlisted.update(helper, schedule: nil) == nil)
        #expect(try Settings(toml: "mic_apps = []\n").micApps.isEmpty)
        #expect(try Settings(toml: "meeting_apps = []\n").micApps == ["com.granola.app.helper"])
    }
}

struct MicOrderSaveTests {
    @Test func savingReplacesOnlyTheMicOrderAndKeepsEveryOtherLineAndComment() throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("settings.toml")
        let before = """
        # Who I am
        user_name = "the user"
        # Mics, most wanted first
        mic_order = [
            "Yeti",   # the desk mic
            "AirPods",
        ] # trailing note
        retention_days = 7

        """
        try before.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try Settings.save(micOrder: ["Blue \"Yeti\" X", "Røde\\NT"], to: file)
        let after = try String(contentsOf: file, encoding: .utf8)
        #expect(after == """
        # Who I am
        user_name = "the user"
        # Mics, most wanted first
        mic_order = ["Blue \\"Yeti\\" X", "Røde\\\\NT"] # trailing note
        retention_days = 7

        """)
        let settings = try #require(try Settings.load(file))
        #expect(settings.micOrder == ["Blue \"Yeti\" X", "Røde\\NT"] && settings.retentionDays == 7)
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
    }

    @Test func savingAddsTheMicOrderToAFileWithoutOneOrMakesTheFile() throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("settings.toml")
        try "retention_days = 3".write(to: file, atomically: true, encoding: .utf8)
        try Settings.save(micOrder: ["Shure"], to: file)
        #expect(try String(contentsOf: file, encoding: .utf8) == "retention_days = 3\nmic_order = [\"Shure\"]\n")
        let fresh = root.appendingPathComponent("new/hereby/settings.toml")
        try Settings.save(micOrder: ["Shure", "MacBook"], to: fresh)
        #expect(try Settings.load(fresh)?.micOrder == ["Shure", "MacBook"])
    }

    @Test func savingWritesThroughASymlinkAndLeavesABrokenFileAlone() throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("dotfiles.toml"), link = root.appendingPathComponent("settings.toml")
        try "mic_order = [\"Yeti\"]\n".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        try Settings.save(micOrder: ["Shure"], to: link)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target.path)
        #expect(try Settings.load(target)?.micOrder == ["Shure"])
        let broken = "mic_order = [\"Yeti\"\nnot a setting\n"
        try broken.write(to: target, atomically: true, encoding: .utf8)
        #expect(throws: SettingsError.self) { try Settings.save(micOrder: ["Shure"], to: link) }
        #expect(try String(contentsOf: target, encoding: .utf8) == broken)
    }
}
