import Foundation

/// The "Tidy-up" setting. Fast is the default: rules first, and the language
/// model only for the two things rules cannot do. Always is the behaviour
/// before December 2026, kept for anyone who prefers it.
enum CleanupMode: String, CaseIterable, Sendable {
    case fast
    case alwaysModel

    static let defaultsKey = "cleanupMode"

    /// Read on every dictation, so a change in Settings applies to the next one.
    static var current: CleanupMode {
        get {
            UserDefaults.standard.string(forKey: defaultsKey).flatMap(CleanupMode.init(rawValue:)) ?? .fast
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey) }
    }

    var label: String {
        switch self {
        case .fast: return "Fast (rules first)"
        case .alwaysModel: return "Always use the model"
        }
    }
}

/// Decides, before anything slow happens, whether a dictation needs the
/// language model at all.
///
/// Measured on the owner's Mac, Oct to Dec 2026, 189 dictations: the on-device
/// model took 2,043 ms median and returned its input unchanged in about two
/// thirds of them. When it did change words it was mostly number formatting
/// and name fixes, which the deterministic passes in `CleanupRouter.finalize`
/// already do. Fillers it removed four times in three months, because Parakeet
/// rarely writes them down.
///
/// What rules genuinely cannot do is (1) a spoken correction that is not on a
/// sentence or clause boundary ("on tuesday no wait wednesday"), where only
/// language understanding knows how far back the correction reaches, and (2)
/// turning a spoken list into a numbered one. Those two go to the model;
/// everything else takes the rules path, which costs microseconds.
///
/// Pure and cheap on purpose: the app runs it on every streaming partial
/// while the person is still speaking, to warm the model up early.
enum CleanupPlan {
    enum Decision: Equatable, Sendable {
        case rules
        case model(reason: String)

        var needsModel: Bool {
            if case .model = self { return true }
            return false
        }
    }

    static func decide(_ raw: String) -> Decision {
        if CleanupRouter.containsCorrectionCue(raw),
           CleanupRouter.containsCorrectionCue(CleanupRouter.stripStandaloneCorrections(raw)) {
            return .model(reason: "correction_cue")
        }
        if isSpokenList(raw) { return .model(reason: "spoken_list") }
        return .rules
    }

    /// "first ... second", "number one ... number two", or "bullet point".
    /// Whole words only, so "secondary" is not "second".
    static func isSpokenList(_ raw: String) -> Bool {
        let words = raw.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        let set = Set(words)
        if (set.contains("first") || set.contains("firstly")),
           (set.contains("second") || set.contains("secondly")) { return true }
        func hasPair(_ a: String, _ b: String) -> Bool {
            guard words.count >= 2 else { return false }
            for i in 0..<(words.count - 1) where words[i] == a && words[i + 1] == b { return true }
            return false
        }
        if hasPair("number", "one") && hasPair("number", "two") { return true }
        if hasPair("number", "1") && hasPair("number", "2") { return true }
        if hasPair("bullet", "point") || hasPair("bullet", "points") { return true }
        return false
    }
}

/// The rules path's own two passes. Everything else the rules path does is
/// the shared `CleanupRouter.finalize` chain, which the model path runs too.
///
/// Both passes are deliberately narrow. A word is only removed when it is
/// unambiguously not content: "um" is never a word anybody means to type, but
/// "like" and "so" often are, so they are not here. Only a short function
/// word said twice in a row is collapsed; "that that" and "had had" are real
/// English and are left alone.
enum RuleCleanup {
    static let fillers: Set<String> = ["um", "uh", "uhm", "umm", "erm", "er", "hmm", "mmm", "mm"]
    static let collapsibleRepeats: Set<String> = ["the", "i", "to", "and", "a", "of", "in", "we", "it"]
    /// Short words that a comma after them belongs to, not to a filler that
    /// follows: "Yes, um, I agree" keeps "Yes," rather than becoming "Yes I agree".
    private static let interjections: Set<String> = ["yes", "yeah", "no", "okay", "ok", "so", "well", "oh",
                                                     "right", "sure", "hi", "hey", "thanks", "now"]

    static func apply(_ text: String) -> String {
        collapseRepeats(removeFillers(text))
    }

    /// A word with whatever punctuation is stuck to it, as the recogniser
    /// writes it: "Um," is lead "", core "Um", trail ",".
    private struct Token {
        var lead: String
        var core: String
        var trail: String
        var text: String { lead + core + trail }
        var endsSentence: Bool { trail.contains(where: { ".?!".contains($0) }) }
    }

    private static func tokens(_ line: String) -> [Token] {
        line.split(separator: " ", omittingEmptySubsequences: true).map { piece in
            let s = String(piece)
            let chars = Array(s)
            var start = 0
            while start < chars.count, !(chars[start].isLetter || chars[start].isNumber) { start += 1 }
            var end = chars.count
            while end > start, !(chars[end - 1].isLetter || chars[end - 1].isNumber) { end -= 1 }
            return Token(lead: String(chars[0..<start]), core: String(chars[start..<end]),
                         trail: String(chars[end..<chars.count]))
        }
    }

    private static func perLine(_ text: String, _ body: ([Token]) -> [Token]) -> String {
        text.components(separatedBy: "\n").map { line -> String in
            let leadingSpace = line.prefix(while: { $0 == " " })
            return String(leadingSpace) + body(tokens(line)).map(\.text).joined(separator: " ")
        }.joined(separator: "\n")
    }

    static func removeFillers(_ text: String) -> String {
        perLine(text) { input in
            var out: [Token] = []
            var capitaliseNext = false
            for var token in input {
                let isFiller = token.lead.isEmpty && fillers.contains(token.core.lowercased())
                if !isFiller {
                    if capitaliseNext, let first = token.core.first, first.isLetter {
                        token.core = String(first).uppercased() + token.core.dropFirst()
                    }
                    capitaliseNext = false
                    out.append(token)
                    continue
                }
                let sentenceStart = out.last.map { $0.endsSentence } ?? true
                if token.endsSentence {
                    // "and then um." -> "and then." The terminator moves onto
                    // the word before, replacing a comma that was only there
                    // for the pause. A filler that is a whole sentence ("Um.")
                    // simply goes.
                    if !sentenceStart, var previous = out.popLast() {
                        let terminator = token.trail.filter { ".?!".contains($0) }
                        previous.trail = previous.trail.replacingOccurrences(of: ",", with: "") + terminator
                        out.append(previous)
                    }
                    continue
                }
                if sentenceStart {
                    // "Um, I think" -> "I think": the comma was the filler's,
                    // and the sentence still needs its capital.
                    if token.core.first?.isUppercase == true { capitaliseNext = true }
                    continue
                }
                // Mid-sentence: "I think, um, we should" -> "I think we should".
                // Both commas were the recogniser marking the pause.
                if token.trail.contains(","), var previous = out.last, previous.trail == ",",
                   !interjections.contains(previous.core.lowercased()) {
                    previous.trail = ""
                    out[out.count - 1] = previous
                }
            }
            return out
        }
    }

    static func collapseRepeats(_ text: String) -> String {
        perLine(text) { input in
            var out: [Token] = []
            for token in input {
                if var previous = out.last,
                   token.lead.isEmpty,
                   previous.trail.isEmpty || previous.trail == ",",
                   previous.core.lowercased() == token.core.lowercased(),
                   collapsibleRepeats.contains(token.core.lowercased()) {
                    previous.trail = token.trail
                    out[out.count - 1] = previous
                    continue
                }
                out.append(token)
            }
            return out
        }
    }
}
