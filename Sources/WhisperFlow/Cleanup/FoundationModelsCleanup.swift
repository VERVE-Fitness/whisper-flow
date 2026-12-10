import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Holds at most ONE prepared language model session for the next clean-up.
///
/// Building a session with the ~1,000-token instruction block and prewarming
/// it is most of what made the model path cost two seconds. `prepare` does
/// that while the person is still speaking; `clean` then takes the prepared
/// session if it was built for the same dictionary and is fresh. A session is
/// taken out when used and never put back: one that has answered carries its
/// own question and answer in its transcript, and the next dictation must
/// not see them.
///
/// Typed as `AnyObject` so this holder needs no availability annotation; the
/// only thing ever stored is a `LanguageModelSession`.
actor PreparedSessionHolder {
    static let shared = PreparedSessionHolder()
    /// Older than this and the session is rebuilt rather than trusted.
    static let maximumAgeSeconds: TimeInterval = 120

    private var session: AnyObject?
    private var dictionaryKey = ""
    private var createdAt = Date.distantPast

    func put(_ session: AnyObject, dictionaryKey: String) {
        self.session = session
        self.dictionaryKey = dictionaryKey
        self.createdAt = Date()
    }

    func take(dictionaryKey: String, now: Date = Date()) -> AnyObject? {
        defer { session = nil }
        guard let session, self.dictionaryKey == dictionaryKey,
              now.timeIntervalSince(createdAt) < Self.maximumAgeSeconds else { return nil }
        return session
    }

    var hasSession: Bool { session != nil }
}

/// Cleanup via Apple's on-device Foundation Models (Apple Intelligence).
/// On Macs where Apple Intelligence is disabled this reports unavailable,
/// which is expected — the router then falls through to Ollama/Passthrough.
struct FoundationModelsCleanup: CleanupBackend {
    let name = "foundation-models"
    var holder: PreparedSessionHolder = .shared

    func isAvailable() async -> Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return SystemLanguageModel.default.availability == .available
        }
        #endif
        return false
    }

    /// The instruction block, exactly as before December 2026: prompt, the
    /// dictionary addendum, and the few-shot examples.
    static func instructions(dictionary: [String]) -> String {
        let examples = cleanupFewShot
            .map { "Input: \($0.user)\nOutput: \($0.assistant)" }
            .joined(separator: "\n\n")
        return cleanupSystemPrompt + dictionaryPromptAddendum(dictionary) + "\n\nExamples:\n" + examples
    }

    static func dictionaryKey(_ dictionary: [String]) -> String {
        dictionary.joined(separator: "\u{1F}")
    }

    /// A generous cap on the answer: about 1.6 times the input in tokens plus
    /// a margin for list numbers and punctuation. Counting a token as three
    /// characters overestimates English (nearer four), so this never cuts a
    /// faithful clean-up short; what it stops is a model that has started
    /// answering the dictation instead of tidying it, which the router's
    /// length guard would throw away anyway.
    static func maximumResponseTokens(for raw: String) -> Int {
        let inputTokens = max(1, (raw.count + 2) / 3)
        return Int(Double(inputTokens) * 1.6) + 48
    }

    func prepare(dictionary: [String]) async {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard SystemLanguageModel.default.availability == .available else { return }
            let session = LanguageModelSession(instructions: Self.instructions(dictionary: dictionary))
            session.prewarm()
            await holder.put(session, dictionaryKey: Self.dictionaryKey(dictionary))
        }
        #endif
    }

    func clean(_ raw: String, dictionary: [String] = [], context: String? = nil) async throws -> String {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard SystemLanguageModel.default.availability == .available else {
                throw CleanupError.unavailable(name)
            }
            let prepared = await holder.take(dictionaryKey: Self.dictionaryKey(dictionary)) as? LanguageModelSession
            let session = prepared ?? LanguageModelSession(instructions: Self.instructions(dictionary: dictionary))
            let options = GenerationOptions(samplingMode: .greedy,
                                            maximumResponseTokens: Self.maximumResponseTokens(for: raw))
            let response = try await session.respond(to: wrapTranscript(raw, context: context), options: options)
            let cleaned = response.content
                .replacingOccurrences(of: "<transcript>", with: "")
                .replacingOccurrences(of: "</transcript>", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { throw CleanupError.emptyOutput }
            return cleaned
        }
        #endif
        throw CleanupError.unavailable(name)
    }
}
