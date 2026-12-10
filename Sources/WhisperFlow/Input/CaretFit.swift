import Foundation

/// Fits a finished dictation to the spot it is about to land in.
///
/// Every dictation comes back as a complete sentence: capital letter at the
/// front, full stop at the end. That is right for a new line and wrong in the
/// middle of one. Dictating "the new rack" after "Can you send " used to type
/// "Can you send The new rack." This looks at the text either side of the
/// cursor (captured at key-down, see FocusContext) and changes only two
/// characters at most:
///
/// - The cursor is mid-sentence (the last non-space character before it is a
///   letter, digit, comma or semicolon, on the same line): the first letter
///   goes lowercase, unless the first word is "I" or one of its contractions,
///   an acronym, a known name or term, or not an ordinary English word (which
///   means it is probably a name).
/// - The text after the cursor starts with a lowercase letter: the sentence
///   carries on after the dictation, so one trailing full stop is dropped.
///
/// It never adds or removes spaces: `TextInserter.withLeadingSpaceIfNeeded`
/// already decides the leading space from the character before the caret,
/// and that decision only looks at whether the first character is a space or
/// punctuation, which this never changes.
enum CaretFit {
    private static let pronounI: Set<String> = ["i", "i'm", "i'll", "i've", "i'd", "i\u{2019}m", "i\u{2019}ll", "i\u{2019}ve", "i\u{2019}d"]

    /// - Parameters:
    ///   - before: text before the cursor at key-down, nil when unknown.
    ///   - after: text after the cursor at key-down, nil when unknown.
    ///   - terms: dictionary and screen terms: a first word that is one of
    ///     these keeps its capital.
    ///   - isKnownWord: true for an ordinary English word (lowercase form).
    /// - Returns: the adjusted text, and "none", "lower", "nostop" or
    ///   "lower+nostop" for the usage log.
    static func adjust(_ text: String, before: String?, after: String?, terms: [String] = [],
                       isKnownWord: (String) -> Bool) -> (text: String, code: String) {
        guard !text.isEmpty else { return (text, "none") }
        var result = text
        var lowered = false
        var droppedStop = false

        if let before, isMidSentence(before), let fixed = lowercasedFirstLetter(result, terms: terms, isKnownWord: isKnownWord) {
            result = fixed
            lowered = true
        }

        if let after, startsWithLowercaseLetter(after), result.hasSuffix("."), !result.hasSuffix("..") {
            result.removeLast()
            droppedStop = true
        }

        switch (lowered, droppedStop) {
        case (true, true): return (result, "lower+nostop")
        case (true, false): return (result, "lower")
        case (false, true): return (result, "nostop")
        default: return (result, "none")
        }
    }

    static func isMidSentence(_ before: String) -> Bool {
        guard let lastIndex = before.lastIndex(where: { !$0.isWhitespace }) else { return false }
        // A line break after the last character means a new line starts here.
        if before[before.index(after: lastIndex)...].contains(where: { $0.isNewline }) { return false }
        let last = before[lastIndex]
        return last.isLetter || last.isNumber || last == "," || last == ";"
    }

    static func startsWithLowercaseLetter(_ after: String) -> Bool {
        guard let first = after.first(where: { $0 != " " && $0 != "\t" }) else { return false }
        return first.isLetter && first.isLowercase
    }

    private static func lowercasedFirstLetter(_ text: String, terms: [String], isKnownWord: (String) -> Bool) -> String? {
        guard let first = text.first, first.isLetter, first.isUppercase else { return nil }
        let firstWord = String(text.prefix(while: { $0.isLetter || $0.isNumber || $0 == "'" || $0 == "\u{2019}" }))
        guard !firstWord.isEmpty else { return nil }
        if pronounI.contains(firstWord.lowercased()) { return nil }
        // An acronym: two or more letters, all capitals.
        let letters = firstWord.filter { $0.isLetter }
        if letters.count >= 2 && letters.allSatisfy({ $0.isUppercase }) { return nil }
        // Internal capitals (NetSuite, McDonald) mean a name.
        if letters.dropFirst().contains(where: { $0.isUppercase }) { return nil }
        if terms.contains(where: { $0 == firstWord || $0.hasPrefix(firstWord + " ") }) { return nil }
        // Not an English word: probably a name, leave its capital alone.
        if !isKnownWord(firstWord.lowercased()) { return nil }
        return String(first).lowercased() + text.dropFirst()
    }
}
