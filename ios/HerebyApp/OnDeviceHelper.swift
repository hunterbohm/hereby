import Foundation
import HerebyCore
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Answers live help on this iPhone when the Mac can't: unpaired, offline, or silent past the first-answer deadline.
protocol LiveHelpFallback: Sendable {
    func answer(ask: PhoneAsk, brief: [String], localHits: [MemoryHit]) async -> String
}

/// Apple's on-device model when this iPhone has it; otherwise plain extraction from what was heard, the brief and the
/// meetings on this iPhone. It never invents: with nothing to go on it says so.
struct OnDeviceHelper: LiveHelpFallback {
    /// Whether the on-device model is ready right now.
    static var hasModel: Bool {
        #if canImport(FoundationModels)
        if case .available = SystemLanguageModel.default.availability { return true }
        #endif
        return false
    }

    func answer(ask: PhoneAsk, brief: [String], localHits: [MemoryHit]) async -> String {
        guard ask.kind != .backfill else { return "" }
        #if canImport(FoundationModels)
        if Self.hasModel, let text = await modelAnswer(ask: ask, brief: brief, hits: localHits), !text.isEmpty {
            return text
        }
        #endif
        return Self.extract(ask: ask, brief: brief, hits: localHits)
    }

    // MARK: On-device model

    #if canImport(FoundationModels)
    private func modelAnswer(ask: PhoneAsk, brief: [String], hits: [MemoryHit]) async -> String? {
        let session = LanguageModelSession(instructions: """
            You help one person during a live meeting. Answer in at most three short lines, each under 20 words. \
            Use only the transcript, brief and past notes given. If they don't hold the answer, say so plainly.
            """)
        var prompt = "Task: \(Self.task(for: ask))\n"
        if !brief.isEmpty { prompt += "\nBrief:\n" + brief.map { "- \($0)" }.joined(separator: "\n") + "\n" }
        if !ask.lines.isEmpty {
            prompt += "\nTranscript, newest last:\n" + ask.lines.suffix(30).map { "\($0.speaker): \($0.text)" }.joined(separator: "\n") + "\n"
        }
        if !hits.isEmpty {
            prompt += "\nPast notes:\n" + hits.prefix(5).map { "- \($0.item.title): \($0.snippet)" }.joined(separator: "\n") + "\n"
        }
        return try? await session.respond(to: prompt).content.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    #endif

    private static func task(for ask: PhoneAsk) -> String {
        switch ask.kind {
        case .say: "Suggest what to say next."
        case .recap: "Recap what has been said so far."
        case .asked: "List the questions the others asked that still need an answer."
        case .check: "List every number, amount, percentage or date said, so they can be checked."
        case .ask: "Answer this question about the meeting: \(ask.question)"
        case .past: "Answer this question from the past notes: \(ask.question)"
        case .backfill: ""
        }
    }

    // MARK: Extraction

    static func extract(ask: PhoneAsk, brief: [String], hits: [MemoryHit]) -> String {
        let heard = ask.lines.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        switch ask.kind {
        case .say:
            var out: [String] = []
            if let question = questions(in: heard).last { out.append("Answer: “\(clip(question))”") }
            out += brief.prefix(3 - out.count).map { "Bring up: \(clip($0))" }
            if out.isEmpty, let last = heard.last { out.append("Follow up on: “\(clip(last))”") }
            return out.isEmpty ? "Nothing to suggest yet. A few lines of conversation or your Mac's brief will help." : bullets(out)
        case .recap:
            guard !heard.isEmpty else { return "Nothing heard yet." }
            let weighty = heard.filter { hasNumber($0) || commitment($0) }
            return "So far:\n" + bullets(Array((weighty.isEmpty ? heard : weighty).suffix(4)).map { clip($0) })
        case .asked:
            let asked = questions(in: heard)
            return asked.isEmpty ? "No questions heard yet." : bullets(asked.suffix(3).map { clip($0) })
        case .check:
            let numbers = heard.filter(hasNumber)
            return numbers.isEmpty ? "No numbers heard yet." : bullets(numbers.suffix(4).map { clip($0) })
        case .ask:
            let words = keywords(ask.question)
            let ranked = heard.enumerated()
                .map { (index: $0.offset, line: $0.element, score: overlap(words, $0.element)) }
                .filter { $0.score > 0 }
                .sorted { ($0.score, $0.index) > ($1.score, $1.index) }
                .prefix(3)
            if !ranked.isEmpty { return bullets(ranked.sorted { $0.index < $1.index }.map { clip($0.line) }) }
            if !hits.isEmpty { return past(hits) }
            return "Nothing said in this meeting mentions that yet."
        case .past:
            return hits.isEmpty ? "Nothing in the meetings on this iPhone matches that." : past(hits)
        case .backfill:
            return ""
        }
    }

    private static func past(_ hits: [MemoryHit]) -> String {
        bullets(hits.prefix(3).map { hit in
            "\(hit.item.title) (\(hit.item.date.formatted(.dateTime.month(.abbreviated).day()))): \(clip(hit.snippet))"
        })
    }

    private static func bullets(_ lines: [String]) -> String { lines.map { "• \($0)" }.joined(separator: "\n") }

    private static func clip(_ text: String, to limit: Int = 140) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count > limit ? String(flat.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…" : flat
    }

    private static func questions(in lines: [String]) -> [String] {
        lines.flatMap { line in
            line.split(separator: "?", omittingEmptySubsequences: false).dropLast()
                .map { piece -> String in
                    let sentence = piece.split(whereSeparator: { ".!".contains($0) }).last.map(String.init) ?? String(piece)
                    return sentence.trimmingCharacters(in: .whitespaces) + "?"
                }
                .filter { $0.count > 3 }
        }
    }

    private static let numberWords: Set<String> = [
        "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve", "fifteen",
        "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand", "million",
        "billion", "percent", "half", "quarter", "dozen", "dollars", "euros", "pounds",
    ]

    static func hasNumber(_ line: String) -> Bool {
        if line.contains(where: \.isNumber) || line.contains("%") || line.contains("$") { return true }
        return line.lowercased().split(whereSeparator: { !$0.isLetter }).contains { numberWords.contains(String($0)) }
    }

    private static func commitment(_ line: String) -> Bool {
        let lower = line.lowercased()
        return ["agree", "decid", "i'll", "we'll", "let's", "will ", "by monday", "by tuesday", "by wednesday",
                "by thursday", "by friday", "next week", "owner", "owns"].contains { lower.contains($0) }
    }

    private static let stopWords: Set<String> = [
        "the", "and", "for", "that", "this", "what", "when", "where", "who", "why", "how", "did", "does", "was", "were",
        "are", "is", "about", "with", "they", "their", "them", "said", "say", "have", "has", "had", "from", "any", "our",
        "you", "your", "can", "will", "would", "should", "could", "there",
    ]

    private static func keywords(_ text: String) -> Set<String> {
        Set(text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            .filter { $0.count > 2 && !stopWords.contains($0) })
    }

    private static func overlap(_ words: Set<String>, _ line: String) -> Int {
        guard !words.isEmpty else { return 0 }
        let lineWords = line.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        return words.filter { word in lineWords.contains { $0.hasPrefix(word) || word.hasPrefix($0) && $0.count > 3 } }.count
    }
}
