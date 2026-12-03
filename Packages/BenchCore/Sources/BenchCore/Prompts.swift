import Foundation

/// The fixed conversation every prompt is cut from (prompts/conversation.json).
///
/// Prompts are not filler text: they are a system message, a user message
/// carrying the first N words of a long set of notes, a short assistant
/// reply, and a final user question. N is chosen per model so that the
/// rendered chat template has the target number of tokens. Every model
/// therefore sees the same conversation, cut at the same place in words,
/// and the exact token count it got is recorded (docs/DECISIONES.md, 4).
public struct ConversationSpec: Codable, Sendable, Equatable {
    public var system: String
    public var notesIntro: String
    public var notes: String
    public var assistantAck: String
    public var finalQuestion: String

    enum CodingKeys: String, CodingKey {
        case system, notes
        case notesIntro = "notes_intro"
        case assistantAck = "assistant_ack"
        case finalQuestion = "final_question"
    }

    public static func load(from url: URL) throws -> ConversationSpec {
        try JSONDecoder().decode(ConversationSpec.self, from: Data(contentsOf: url))
    }

    public var noteWords: [Substring] { notes.split(whereSeparator: { $0 == " " || $0 == "\n" }) }

    public struct Message: Equatable, Sendable {
        public enum Role: String, Sendable { case system, user, assistant }
        public var role: Role
        public var content: String
    }

    public func messages(noteWordCount n: Int) -> [Message] {
        let words = noteWords
        let excerpt = words.prefix(max(0, min(n, words.count))).joined(separator: " ")
        return [
            Message(role: .system, content: system),
            Message(role: .user, content: notesIntro + "\n\n" + excerpt),
            Message(role: .assistant, content: assistantAck),
            Message(role: .user, content: finalQuestion),
        ]
    }
}

public struct PromptFitError: Error, CustomStringConvertible {
    public var target: Int
    public var achieved: Int
    public var description: String {
        "cannot fit prompt to \(target) tokens (best: \(achieved)); prompts/conversation.json is too short or the template too long"
    }
}

public enum PromptFitter {
    /// Allowed distance from the target, in tokens.
    public static func tolerance(for target: Int) -> Int { max(8, target / 50) }

    /// Largest number of note words whose rendered prompt has at most
    /// `target` tokens. `tokenCount(n)` renders and tokenizes the prompt with
    /// n words. Throws if the best fit is further than `tolerance` away.
    public static func fit(
        target: Int, maxWords: Int, tokenCount: (Int) async throws -> Int
    ) async throws -> (words: Int, tokens: Int) {
        var lo = 0
        var hi = maxWords
        var best = (words: 0, tokens: try await tokenCount(0))
        if best.tokens > target { throw PromptFitError(target: target, achieved: best.tokens) }
        while lo <= hi {
            let mid = (lo + hi) / 2
            let t = try await tokenCount(mid)
            if t <= target {
                if mid >= best.words { best = (mid, t) }
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        if target - best.tokens > tolerance(for: target) {
            throw PromptFitError(target: target, achieved: best.tokens)
        }
        return best
    }
}
