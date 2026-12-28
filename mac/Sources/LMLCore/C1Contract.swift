import Foundation
import Darwin

// A session folder's files (`meta.json`, `transcript.jsonl`) and how they are written and sent. Hereby's Mac app and
// hereby-import (which links this file from import/Sources/ImportCore) both write sessions the mini files the same way,
// so this file uses Foundation only.

public enum CaptureKind: String, Codable, Sendable {
    case call
    case inPerson = "in_person"
}

/// Whose voice a row holds. `call` is one mixed channel of a whole call, which only hereby-import writes.
public enum Channel: String, Codable, CaseIterable, Sendable {
    case me, them, room, call
    public var other: Channel? {
        switch self {
        case .me: .them
        case .them: .me
        case .room, .call: nil
        }
    }
    public static func channels(for kind: CaptureKind) -> [Channel] { kind == .call ? [.me, .them] : [.room] }
}

public enum SessionID {
    /// `yyyyMMdd-HHmmss-xxxx`: the only names a session folder may have, so a sid is safe in a path or a remote command.
    public static func isValid(_ sid: String) -> Bool {
        sid.range(of: #"^\d{8}-\d{6}-[0-9a-f]{4}$"#, options: .regularExpression) != nil
    }
}

public enum JSON {
    // Building an ISO8601DateFormatter costs far more than using one, and Hereby decodes dates every
    // second. ISO8601DateFormatter is thread-safe once configured.
    nonisolated(unsafe) private static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    nonisolated(unsafe) private static let whole: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f
    }()
    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(fractional.string(from: date))
        }
        return encoder
    }
    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            guard let date = parseDate(value) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid capture date")
            }
            return date
        }
        return decoder
    }
    /// An ISO 8601 date with or without fractional seconds.
    public static func parseDate(_ value: String) -> Date? {
        fractional.date(from: value) ?? whole.date(from: value)
    }
    public static func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        try decoder().decode(type, from: Data(contentsOf: url))
    }
}

public enum PrivateFiles {
    public static func directory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }
    public static func write(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        let file = try FileHandle(forWritingTo: temporary)
        do { try file.write(contentsOf: data); try file.synchronize(); try file.close() }
        catch { try? file.close(); throw error }
        guard rename(temporary.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
    public static func write<T: Encodable>(_ value: T, to url: URL) throws {
        try write(JSON.encoder().encode(value), to: url)
    }
}

/// How every ssh to the mini runs: never prompts, gives up on a dead link, and shares one connection per control socket.
public enum SSHOptions {
    public static let base = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2",
                              "-o", "ControlMaster=auto", "-o", "ControlPersist=120"]
    /// ssh splits option values on spaces, so the socket path (under "Application Support") is quoted.
    public static func with(controlPath: URL) -> [String] {
        base + ["-o", "ControlPath=\"\(controlPath.path)\""]
    }
}

public struct TranscriptPart: Codable, Sendable, Equatable {
    public var t0: Date
    public var t1: Date
    public var text: String
    public var xo: Double
    public var words: [[Double]]?
    public init(t0: Date, t1: Date, text: String, xo: Double, words: [[Double]]? = nil) {
        self.t0 = t0; self.t1 = t1; self.text = text; self.xo = xo; self.words = words
    }
    enum CodingKeys: String, CodingKey { case t0, t1, text, xo, words }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(t0, forKey: .t0); try c.encode(t1, forKey: .t1)
        try c.encode(text, forKey: .text); try c.encode(xo, forKey: .xo)
        try c.encode(words, forKey: .words)
    }
}

public struct TranscriptRow: Codable, Sendable, Equatable {
    public var v = 1
    public var seq: Int?
    public var ch: Channel
    public var ts0: Date
    public var ts1: Date
    public var at: Date
    public var text: String
    public var xo: Double
    public var parts: [TranscriptPart]
}

public enum SessionSource: String, Codable, Sendable { case listener, phone, file }

public struct SessionMeta: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable { case active, closed, crashed, failed }
    public var v = 1
    public var sid: String
    public var kind: CaptureKind = .call
    public var source: SessionSource = .listener
    public var state: State = .active
    public var started_at: Date
    public var ended_at: Date?
    public var heartbeat_at: Date
    public var apps: [String] = []
    public var cal_keys: [String] = []
    public var asr = "speechanalyzer/en_US"
    public var segments = 0
    public var test: Bool
    public var me = "off (no other input client)"
    public var warnings: [String] = []
    public var version = 0
    /// How often the call came back after it was filed. Each time, it is filed again. Absent when it never did.
    public var resumed: Int?
    public init(sid: String, started_at: Date, test: Bool = false, kind: CaptureKind = .call) {
        self.sid = sid; self.started_at = started_at; heartbeat_at = started_at; self.test = test; self.kind = kind
        if kind == .inPerson { me = "room" }
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decodeIfPresent(Int.self, forKey: .v) ?? 1
        sid = try c.decode(String.self, forKey: .sid)
        kind = try c.decodeIfPresent(CaptureKind.self, forKey: .kind) ?? .call
        source = try c.decodeIfPresent(SessionSource.self, forKey: .source) ?? .listener
        state = try c.decode(State.self, forKey: .state)
        started_at = try c.decode(Date.self, forKey: .started_at)
        ended_at = try c.decodeIfPresent(Date.self, forKey: .ended_at)
        heartbeat_at = try c.decode(Date.self, forKey: .heartbeat_at)
        apps = try c.decodeIfPresent([String].self, forKey: .apps) ?? []
        cal_keys = try c.decodeIfPresent([String].self, forKey: .cal_keys) ?? []
        asr = try c.decodeIfPresent(String.self, forKey: .asr) ?? "speechanalyzer/en_US"
        segments = try c.decodeIfPresent(Int.self, forKey: .segments) ?? 0
        test = try c.decodeIfPresent(Bool.self, forKey: .test) ?? false
        me = try c.decodeIfPresent(String.self, forKey: .me) ?? "off (no other input client)"
        warnings = try c.decodeIfPresent([String].self, forKey: .warnings) ?? []
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 0
        resumed = try c.decodeIfPresent(Int.self, forKey: .resumed)
    }
}
