import Foundation
import AppKit

/// Deterministic name fixing: a word the recogniser got nearly right becomes
/// the name it was meant to be, when that name is in the personal dictionary
/// or on screen around the cursor.
///
/// This is the job the language model used to be asked to do with a list of
/// names in its prompt. It did it badly in both directions: it missed easy
/// ones, and (5 Sep 2026) a list of product names in the prompt made a small
/// model write product names nobody said. A rule cannot invent: it only ever
/// swaps one heard word for one known name, and only when every check below
/// agrees.
///
/// A word is replaced only when ALL of these hold:
/// - the name is at least 4 characters (short names collide with real words);
/// - the heard word is a near miss: edit distance at most 1 for names up to 5
///   characters, 2 up to 9, 3 beyond, AND it starts with the same letter or
///   sounds the same by the simple key below;
/// - exactly one name is the best match (a tie is left alone);
/// - where the name came from allows it:
///   - a PERSONAL DICTIONARY name may replace a word that is not English at
///     all, or one capitalised mid-sentence (the recogniser already thought
///     it was a name). A lowercase ordinary English word is never replaced:
///     "hole" never becomes "Hall".
///   - a SCREEN name may only replace a word the spell checker does not
///     know. Screens are full of names the speaker did not mean: "Dan" said
///     on purpose must not become the "Dana" in the sidebar. A name in both
///     lists counts as a dictionary name.
///
/// The spell checker is asked only once a unique best name has been found,
/// so a dictation with no near miss costs no spelling checks at all (they
/// run on the main thread).
///
/// It also fixes casing when the heard word IS the name apart from case, the
/// name has internal capitals or is all capitals ("netsuite" -> "NetSuite"),
/// and the lowercase word is not English.
///
/// Names heard as two words ("Nathan Hole" for "Nathan Hall", "net sweet" for
/// "NetSuite") are tried as a pair after the single word, under the same
/// rules applied to both words of the pair.
enum NameFixer {
    static let minimumTermLength = 4

    static func maxDistance(forLength n: Int) -> Int {
        n <= 5 ? 1 : (n <= 9 ? 2 : 3)
    }

    /// Lowercase, "ph" as "f", c/k/q as "k", "z" as "s", doubled letters
    /// dropped, and every vowel after the first letter dropped. Crude on
    /// purpose: it only has to say "these two sound alike" for words that
    /// are already within an edit or two of each other.
    static func phoneticKey(_ word: String) -> String {
        var s = word.lowercased().filter { $0.isLetter }
        s = s.replacingOccurrences(of: "ph", with: "f")
        s = String(s.map { c -> Character in
            switch c {
            case "c", "q": return "k"
            case "z": return "s"
            default: return c
            }
        })
        func dedupe(_ str: String) -> String {
            var out = ""
            for c in str where out.last != c { out.append(c) }
            return out
        }
        s = dedupe(s)
        guard let first = s.first else { return s }
        let vowels: Set<Character> = ["a", "e", "i", "o", "u"]
        s = String(first) + s.dropFirst().filter { !vowels.contains($0) }
        return dedupe(s)
    }

    private struct Term {
        let text: String
        /// Lowercase letters and digits only, spaces removed.
        let key: String
        let phonetic: String
        let isMixedOrAllCaps: Bool
        let fromScreen: Bool
    }

    private struct WordToken {
        let range: Range<String.Index>
        let text: String
        let sentenceInitial: Bool
        /// True when only a single space separates this word from the next.
        var joinsNext: Bool
    }

    static func key(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// - Parameters:
    ///   - dictionaryTerms: the personal dictionary.
    ///   - screenTerms: names read from around the cursor. Stricter rule
    ///     (see above). Terms longer than two words are ignored in both.
    ///   - isKnownWord: true for an ordinary English word (lowercase form).
    /// - Returns: the fixed text and how many words were changed.
    static func apply(_ text: String, dictionaryTerms: [String], screenTerms: [String],
                      isKnownWord: (String) -> Bool) -> (text: String, fixes: Int) {
        guard !text.isEmpty, !(dictionaryTerms.isEmpty && screenTerms.isEmpty) else { return (text, 0) }
        var seenKeys = Set<String>()
        var terms: [Term] = []
        // Dictionary first, so a name in both lists keeps the dictionary rule.
        for (raw, fromScreen) in dictionaryTerms.map({ ($0, false) }) + screenTerms.map({ ($0, true) }) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = trimmed.split(separator: " ")
            guard !parts.isEmpty, parts.count <= 2 else { continue }
            let k = key(trimmed)
            guard !k.isEmpty, seenKeys.insert(k).inserted else { continue }
            let letters = trimmed.filter { $0.isLetter }
            let mixed = letters.dropFirst().contains(where: { $0.isUppercase })
            let allCaps = letters.count >= 2 && letters.allSatisfy { $0.isUppercase }
            terms.append(Term(text: trimmed, key: k, phonetic: phoneticKey(trimmed),
                              isMixedOrAllCaps: mixed || allCaps, fromScreen: fromScreen))
        }
        guard !terms.isEmpty else { return (text, 0) }
        let exactTerms = Set(terms.map(\.text))

        let words = wordTokens(text)
        var replacements: [(Range<String.Index>, String)] = []
        var i = 0
        while i < words.count {
            let word = words[i]
            if exactTerms.contains(word.text) { i += 1; continue }
            if i + 1 < words.count, word.joinsNext,
               exactTerms.contains(word.text + " " + words[i + 1].text) {
                i += 2; continue
            }
            if let fixed = fixCasing(word, terms: terms, isKnownWord: isKnownWord)
                ?? bestNearMiss(heard: [word], terms: terms, isKnownWord: isKnownWord) {
                replacements.append((word.range, fixed))
                i += 1
                continue
            }
            if i + 1 < words.count, word.joinsNext {
                let next = words[i + 1]
                if !exactTerms.contains(next.text),
                   let fixed = bestNearMiss(heard: [word, next], terms: terms, isKnownWord: isKnownWord) {
                    replacements.append((word.range.lowerBound..<next.range.upperBound, fixed))
                    i += 2
                    continue
                }
            }
            i += 1
        }
        guard !replacements.isEmpty else { return (text, 0) }
        var result = text
        for (range, replacement) in replacements.reversed() {
            result.replaceSubrange(range, with: replacement)
        }
        return (result, replacements.count)
    }

    private static func fixCasing(_ word: WordToken, terms: [Term], isKnownWord: (String) -> Bool) -> String? {
        let lower = word.text.lowercased()
        guard let term = terms.first(where: { $0.isMixedOrAllCaps && !$0.text.contains(" ")
                                              && $0.text.lowercased() == lower && $0.text != word.text }) else { return nil }
        guard !isKnownWord(lower) else { return nil }
        return term.text
    }

    private static func bestNearMiss(heard: [WordToken], terms: [Term], isKnownWord: (String) -> Bool) -> String? {
        let heardText = heard.map(\.text).joined(separator: " ")
        let heardKey = key(heardText)
        guard heardKey.count >= 2 else { return nil }
        let heardPhonetic = phoneticKey(heardText)

        var best: (term: Term, distance: Int)?
        var tie = false
        for term in terms where term.key.count >= minimumTermLength {
            guard term.key != heardKey || term.text != heardText else { continue }
            let limit = maxDistance(forLength: term.key.count)
            guard abs(term.key.count - heardKey.count) <= limit else { continue }
            let d = levenshtein(heardKey, term.key, limit: limit)
            guard d <= limit else { continue }
            guard heardKey.first == term.key.first || heardPhonetic == term.phonetic else { continue }
            if let current = best {
                if d < current.distance { best = (term, d); tie = false }
                else if d == current.distance { tie = true }
            } else {
                best = (term, d)
            }
        }
        guard let best, !tie else { return nil }
        // Same letters, different spacing or case: only a casing fix, which
        // has its own stricter rule above.
        if best.distance == 0 && heard.count == 1 { return nil }
        // Only now, with one candidate in hand, ask the spell checker.
        guard sourceAllows(best.term, heard: heard, isKnownWord: isKnownWord) else { return nil }
        return best.term.text
    }

    /// The per-source rule (see the type comment).
    private static func sourceAllows(_ term: Term, heard: [WordToken], isKnownWord: (String) -> Bool) -> Bool {
        if term.fromScreen {
            // Every heard word that differs from the name's word must be one
            // the spell checker does not know. A word that already matches
            // ("Nathan" in "Nathan Hole") is not being replaced.
            let termWords = term.text.split(separator: " ").map { $0.lowercased() }
            for (index, w) in heard.enumerated() {
                let lower = w.text.lowercased()
                if heard.count == termWords.count, termWords[index] == lower { continue }
                if isKnownWord(lower) { return false }
            }
            return true
        }
        // Dictionary: a lowercase ordinary English word is never replaced; a
        // capitalised one mid-sentence is fair game, because the recogniser
        // already decided it was a name.
        for w in heard {
            let looksLikeName = w.text.first?.isUppercase == true && !w.sentenceInitial
            if !looksLikeName && isKnownWord(w.text.lowercased()) { return false }
        }
        return true
    }

    private static func wordTokens(_ text: String) -> [WordToken] {
        var tokens: [WordToken] = []
        var index = text.startIndex
        var sawTerminator = true
        var gapIsSingleSpace = false
        while index < text.endIndex {
            let c = text[index]
            if c.isLetter || c.isNumber {
                var end = text.index(after: index)
                while end < text.endIndex {
                    let d = text[end]
                    // An apostrophe ends the word, so "Giusepe's" is fixed as
                    // "Giusepe" and keeps its "'s".
                    if d.isLetter || d.isNumber { end = text.index(after: end); continue }
                    break
                }
                if !tokens.isEmpty { tokens[tokens.count - 1].joinsNext = gapIsSingleSpace }
                tokens.append(WordToken(range: index..<end, text: String(text[index..<end]),
                                        sentenceInitial: sawTerminator, joinsNext: false))
                sawTerminator = false
                gapIsSingleSpace = false
                index = end
                var gap = ""
                while index < text.endIndex, !(text[index].isLetter || text[index].isNumber) {
                    gap.append(text[index])
                    if ".?!\n:".contains(text[index]) { sawTerminator = true }
                    index = text.index(after: index)
                }
                gapIsSingleSpace = gap == " "
            } else {
                if ".?!\n".contains(c) { sawTerminator = true }
                index = text.index(after: index)
            }
        }
        return tokens
    }

    /// Edit distance with an early exit once every cell in a row is past
    /// `limit`, so a long screen-term list costs little.
    static func levenshtein(_ a: String, _ b: String, limit: Int = .max) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var curr = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            curr[0] = i
            var rowMin = curr[0]
            for j in 1...b.count {
                curr[j] = a[i - 1] == b[j - 1] ? prev[j - 1] : 1 + min(prev[j - 1], prev[j], curr[j - 1])
                rowMin = min(rowMin, curr[j])
            }
            if rowMin > limit { return rowMin }
            swap(&prev, &curr)
        }
        return prev[b.count]
    }
}

/// The production `isKnownWord`: macOS's own spelling dictionary.
///
/// NSSpellChecker is AppKit and belongs on the main thread. The stop pipeline
/// awaits the clean-up from the main actor, so the main queue is free while
/// this runs and a hop to it is cheap; on the main thread it is called
/// directly. NameFixer asks only about words that are already the unique near
/// miss of a known name (and casing candidates), so a typical dictation
/// makes no calls at all.
///
/// The hop to the main thread is bounded (December 2026): if the main thread
/// has not answered within `mainHopTimeout`, the word counts as known, so no
/// screen term replaces it, and the clean-up carries on. Before, it was a
/// `DispatchQueue.main.sync` with no limit, so a busy main thread held up the
/// whole dictation.
enum SpellCheck {
    static let mainHopTimeout: TimeInterval = 0.150

    static func isKnownWord(_ word: String) -> Bool {
        guard !word.isEmpty else { return true }
        if Thread.isMainThread { return checkOnMain(word) }
        return bounded(on: .main, timeout: mainHopTimeout, fallback: true) { checkOnMain(word) }
    }

    /// Runs `body` on `queue` and waits at most `timeout` for it; past that,
    /// returns `fallback` and leaves `body` to finish on its own.
    static func bounded<T>(on queue: DispatchQueue, timeout: TimeInterval, fallback: T,
                           _ body: @escaping () -> T) -> T {
        let done = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var answer: T?
        queue.async {
            let value = body()
            lock.lock(); answer = value; lock.unlock()
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success else { return fallback }
        lock.lock(); defer { lock.unlock() }
        return answer ?? fallback
    }

    private static func checkOnMain(_ word: String) -> Bool {
        let checker = NSSpellChecker.shared
        let range = checker.checkSpelling(of: word, startingAt: 0, language: "en", wrap: false,
                                          inSpellDocumentWithTag: 0, wordCount: nil)
        return range.location == NSNotFound
    }
}
