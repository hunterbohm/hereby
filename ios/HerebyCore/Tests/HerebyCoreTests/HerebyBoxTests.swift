import Foundation
import Testing
@testable import HerebyCore

@Suite struct HerebyBoxTests {
    @Test func base64urlHasNoPaddingAndNoPlusOrSlash() throws {
        let bytes = Data([0xFB, 0xFF, 0xFE, 0x3E, 0x3F])
        #expect(HerebyBox.b64u(bytes) == "-__-Pj8")
        #expect(try HerebyBox.unb64u("-__-Pj8") == bytes)
        #expect(try HerebyBox.unb64u("") == Data())
    }

    @Test(arguments: ["a", "not base64!", "ab=c"])
    func textThatIsNotBase64IsRefused(text: String) {
        #expect(throws: HerebyBox.Failure.notBase64) { try HerebyBox.unb64u(text) }
    }

    @Test func aSecretIs32BytesAndAnIdIs16AndNeverStartsWithADash() throws {
        let secret = HerebyBox.newSecret()
        #expect(secret.count == 43)
        #expect(try HerebyBox.unb64u(secret).count == 32)
        #expect(HerebyBox.newSecret() != secret)
        for _ in 0..<500 {
            let id = HerebyBox.newId()
            #expect(id.count == 22 && !id.hasPrefix("-"))
        }
    }

    @Test func accessTokenAndItsHashMatchTheWebForm() throws {
        #expect(try HerebyBox.access(secret: Vector.secret) == Vector.access)
        #expect(try HerebyBox.accessHash(secret: Vector.secret) == Vector.accessHash)
    }

    @Test func aBoxSealedByTheWebFormOpens() throws {
        let key = try HerebyBox.open(secret: Vector.sync, kind: "review-key", id: Vector.id, box: Vector.keyBox,
                                     as: WrappedReviewKey.self)
        #expect(key.secret == Vector.secret)
        let review = try HerebyBox.open(secret: key.secret, kind: "review", id: Vector.id, box: Vector.reviewBox,
                                        as: Review.self)
        #expect(review == Vector.review)
    }

    @Test func whatIsSealedOpensAndEverySealIsDifferent() throws {
        let first = try HerebyBox.seal(secret: Vector.secret, kind: "review", id: Vector.id, value: Vector.review)
        let second = try HerebyBox.seal(secret: Vector.secret, kind: "review", id: Vector.id, value: Vector.review)
        #expect(first != second)
        #expect(try HerebyBox.unb64u(first.iv).count == 12)
        #expect(try HerebyBox.open(secret: Vector.secret, kind: "review", id: Vector.id, box: first, as: Review.self)
            == Vector.review)
    }

    @Test func aChangedByteAnywhereStopsTheBoxOpening() throws {
        let box = try HerebyBox.seal(secret: Vector.secret, kind: "answer", id: Vector.id, value: ["keep": true])
        var body = try HerebyBox.unb64u(box.ct)
        for index in [0, body.count / 2, body.count - 1] {
            body[index] ^= 1
            let tampered = SealedBox(iv: box.iv, ct: HerebyBox.b64u(body))
            #expect(throws: HerebyBox.Failure.wrongKeyOrTampered) {
                try HerebyBox.open(secret: Vector.secret, kind: "answer", id: Vector.id, box: tampered, as: [String: Bool].self)
            }
            body[index] ^= 1
        }
    }

    @Test func aBoxOpensOnlyUnderItsOwnKindIdAndSecret() throws {
        let box = try HerebyBox.seal(secret: Vector.secret, kind: "review", id: Vector.id, value: Vector.review)
        #expect(throws: HerebyBox.Failure.wrongKeyOrTampered) {
            try HerebyBox.open(secret: Vector.secret, kind: "answer", id: Vector.id, box: box, as: Review.self)
        }
        #expect(throws: HerebyBox.Failure.wrongKeyOrTampered) {
            try HerebyBox.open(secret: Vector.secret, kind: "review", id: HerebyBox.newId(), box: box, as: Review.self)
        }
        #expect(throws: HerebyBox.Failure.wrongKeyOrTampered) {
            try HerebyBox.open(secret: HerebyBox.newSecret(), kind: "review", id: Vector.id, box: box, as: Review.self)
        }
    }

    @Test func aBoxTooShortToHoldATagIsMalformed() {
        #expect(throws: HerebyBox.Failure.malformedBox) {
            try HerebyBox.open(secret: Vector.secret, kind: "review", id: Vector.id,
                               box: SealedBox(iv: Vector.reviewBox.iv, ct: "AAAA"), as: Review.self)
        }
        #expect(throws: HerebyBox.Failure.malformedBox) {
            try HerebyBox.open(secret: Vector.secret, kind: "review", id: Vector.id,
                               box: SealedBox(iv: "AAAA", ct: Vector.reviewBox.ct), as: Review.self)
        }
    }

    /// Always verifies the exact `hereby-review` wire contract and `box.mjs` golden answer vector in default `swift test`,
    /// and additionally runs `hereby-review`'s own Node `openAnswer` reader whenever `HEREBY_REVIEW_REPO` is configured.
    @Test func herebyReviewAcceptsAnAnswerSwiftSealed() throws {
        var draft = ReviewDraft(review: Vector.review)
        draft.tasks[0].title = "Send the  proposal today"
        draft.tasks[0].note = "after lunch"
        draft.answers["q1"] = "Next week"
        draft.notes = "Thanks"
        let answer = draft.payload(for: Vector.review, now: Date(timeIntervalSince1970: 1_796_000_000))
        let golden = try HerebyBox.open(secret: Vector.secret, kind: "answer", id: Vector.id,
                                        box: Vector.answerBox, as: ReviewAnswerPayload.self)
        #expect(golden == answer)
        let box = try HerebyBox.seal(secret: Vector.secret, kind: "answer", id: Vector.id, value: answer)
        let reopened = try HerebyBox.open(secret: Vector.secret, kind: "answer", id: Vector.id,
                                          box: box, as: ReviewAnswerPayload.self)
        #expect(reopened == golden)
        let encoded = try JSONEncoder().encode(answer)
        let wire = try #require(try JSONSerialization.jsonObject(with: encoded) as? NSDictionary)
        #expect(wire == [
            "submitted_at": "2026-11-30T00:53:20Z",
            "tasks": [["id": "t1", "keep": true, "title": "Send the proposal today", "due": "2026-12-12", "note": "after lunch"]],
            "answers": ["q1": "Next week"],
            "notes": "Thanks"
        ] as NSDictionary)

        #if os(macOS)
        if let repoPath = ProcessInfo.processInfo.environment["HEREBY_REVIEW_REPO"] {
            let repo = URL(fileURLWithPath: repoPath)
            let script = """
                const [dist, review, secret, id, iv, ct] = process.argv.slice(1);
                const { openAnswer } = await import(dist + "relay.js");
                const { parseReview } = await import(dist + "review.js");
                process.stdout.write(JSON.stringify(await openAnswer(parseReview(JSON.parse(review)), id, secret, { iv, ct })));
                """
            let node = Process()
            node.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            node.arguments = ["node", "--input-type=module", "-e", script,
                              repo.appendingPathComponent("dist/src/").absoluteString,
                              String(decoding: try JSONEncoder().encode(Vector.review), as: UTF8.self),
                              Vector.secret, Vector.id, box.iv, box.ct]
            let output = Pipe()
            node.standardOutput = output
            try node.run()
            node.waitUntilExit()
            #expect(node.terminationStatus == 0)
            let filed = try #require(try JSONSerialization.jsonObject(with: output.fileHandleForReading.readDataToEndOfFile()) as? NSDictionary)
            #expect(filed == wire)
        }
        #endif
    }

    /// Always verifies the exact `hereby-review` session wire contract and `box.mjs` golden `_`-prefixed session vector
    /// in default `swift test`, and additionally runs `hereby-review`'s Node `writeC1Session` when `HEREBY_REVIEW_REPO` is set.
    @Test func herebyReviewAcceptsAnInPersonSessionSwiftSealed() throws {
        let id = Vector.sessionId
        let started = Date(timeIntervalSince1970: 1_796_000_000)
        let recording = LocalRecording(
            id: id, title: "Coffee with Dana", startedAt: started,
            endedAt: started.addingTimeInterval(600), duration: 600,
            notes: "- send revised quote Friday",
            marks: [SessionMark(t: 12, at: Timestamp.utc(started.addingTimeInterval(12)), note: "Deposit terms")],
            lines: [SessionLine(t0: 10, t1: 15, speaker: "room", text: "Deposit is twenty five percent up front.")],
            sync: .pendingSync
        )
        let golden = try HerebyBox.open(secret: Vector.sync, kind: "session", id: id,
                                        box: Vector.sessionBox, as: InPersonSessionPayload.self)
        #expect(golden == recording.payload)
        let box = try HerebyBox.seal(secret: Vector.sync, kind: "session", id: id, value: recording.payload)
        let reopened = try HerebyBox.open(secret: Vector.sync, kind: "session", id: id,
                                          box: box, as: InPersonSessionPayload.self)
        #expect(reopened == golden)

        #if os(macOS)
        if let repoPath = ProcessInfo.processInfo.environment["HEREBY_REVIEW_REPO"] {
            let repo = URL(fileURLWithPath: repoPath)
            let script = """
                const [dist, secret, id, iv, ct] = process.argv.slice(1);
                const { mkdtempSync, readFileSync, rmSync } = await import("node:fs");
                const { tmpdir } = await import("node:os");
                const { join } = await import("node:path");
                const { box } = await import(dist + "relay.js");
                const { writeC1Session } = await import(dist + "ios.js");
                const out = mkdtempSync(join(tmpdir(), "hereby-ios-c1-"));
                try {
                  const opened = await box.open(secret, "session", id, { iv, ct });
                  const saved = writeC1Session(out, opened, id);
                  const meta = JSON.parse(readFileSync(join(saved.dir, "meta.json"), "utf8"));
                  const row = JSON.parse(readFileSync(join(saved.dir, "transcript.jsonl"), "utf8").trim());
                  const mark = JSON.parse(readFileSync(join(saved.dir, "marks.jsonl"), "utf8").trim());
                  const notes = readFileSync(join(saved.dir, "notes.md"), "utf8").trim();
                  process.stdout.write(JSON.stringify({ sid: saved.sid, meta, row, mark, notes }));
                } finally {
                  rmSync(out, { recursive: true, force: true });
                }
                """
            let node = Process()
            node.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            node.arguments = ["node", "--input-type=module", "-e", script,
                              repo.appendingPathComponent("dist/src/").absoluteString,
                              Vector.sync, id, box.iv, box.ct]
            let output = Pipe()
            node.standardOutput = output
            try node.run()
            node.waitUntilExit()
            #expect(node.terminationStatus == 0)
            let res = try #require(try JSONSerialization.jsonObject(with: output.fileHandleForReading.readDataToEndOfFile()) as? [String: Any])
            let sid = try #require(res["sid"] as? String)
            #expect(sid.range(of: #"^\d{8}-\d{6}-[0-9a-f]{4}$"#, options: .regularExpression) != nil)
            let meta = try #require(res["meta"] as? [String: Any])
            #expect(meta["source"] as? String == "phone")
            #expect(meta["kind"] as? String == "in_person")
            #expect(meta["state"] as? String == "closed")
            let row = try #require(res["row"] as? [String: Any])
            #expect(row["ch"] as? String == "room")
            #expect(row["text"] as? String == "Deposit is twenty five percent up front.")
            let mark = try #require(res["mark"] as? [String: Any])
            #expect(mark["note"] as? String == "Deposit terms")
            #expect(res["notes"] as? String == "- send revised quote Friday")
        }
        #endif
    }
}
