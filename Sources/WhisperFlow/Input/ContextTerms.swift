import Foundation

/// Pulls candidate names out of the text around the cursor and in the focused
/// window, for `NameFixer`. Pure, so the rules can be tested without an app.
///
/// What counts as a candidate:
/// - a capitalised word that is not the first word of a sentence ("met with
///   Nathan"), or a run of up to three of them ("Nathan Hall", "Clayton Gym
///   Supplies");
/// - a CamelCase word ("NetSuite", "iPhone"), wherever it is;
/// - an all-capitals word of 2 to 6 letters ("VERVE", "CRM"), wherever it is;
/// - at least 3 characters, and not on the stoplist of window furniture and
///   calendar words ("Send", "Reply", "Monday", "January").
///
/// Terms from the text right before and after the cursor rank first: that is
/// the conversation the person is writing into. Terms from the rest of the
/// window follow, most frequent first. At most 80.
///
/// The result lives in memory for one dictation and is never written anywhere.
enum ContextTerms {
    static let maximumTerms = 80
    static let minimumLength = 3

    static let stoplist: Set<String> = [
        // Window furniture.
        "file", "edit", "view", "window", "help", "format", "insert", "tools", "go", "history",
        "bookmarks", "send", "cancel", "search", "reply", "forward", "delete", "archive", "save",
        "open", "close", "new", "done", "back", "next", "previous", "settings", "preferences",
        "share", "copy", "paste", "undo", "redo", "print", "home", "inbox", "sent", "drafts",
        "junk", "trash", "more", "options", "menu", "attach", "add", "remove", "update", "submit",
        "ok", "yes", "no", "all", "none", "filter", "sort", "move", "flag", "mark", "read",
        "unread", "message", "messages", "chat", "chats", "calendar", "contacts", "people",
        "files", "activity", "notifications", "favorites", "favourites", "recent", "today",
        "tomorrow", "yesterday", "now", "untitled", "loading", "subject", "from", "to", "cc", "bcc",
        // Days and months.
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "mon", "tue", "tues", "wed", "thu", "thur", "thurs", "fri", "sat", "sun",
        "january", "february", "march", "april", "may", "june", "july", "august", "september",
        "october", "november", "december", "jan", "feb", "mar", "apr", "jun", "jul", "aug",
        "sep", "sept", "oct", "nov", "dec", "am", "pm",
        // Words that are capitalised mid-sentence for reasons other than names.
        "the", "and", "but", "for", "you", "your", "this", "that", "with", "are", "was", "has",
        "have", "not", "can", "will", "our", "its", "his", "her", "they", "them", "what", "when",
        "where", "who", "why", "how", "hi", "hey", "hello", "thanks", "thank", "regards", "cheers",
        "dear", "best", "kind", "sir", "madam", "mr", "mrs", "ms", "dr", "i'm", "i'll", "i've", "i'd",
    ]

    /// - Parameters:
    ///   - before: text just before the cursor.
    ///   - after: text just after the cursor.
    ///   - window: strings read from the focused window, each its own piece.
    static func extract(before: String?, after: String?, window: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        func add(_ term: String) {
            guard result.count < maximumTerms, seen.insert(term).inserted else { return }
            result.append(term)
        }
        for term in candidates(in: before ?? "") + candidates(in: after ?? "") { add(term) }

        var counts: [String: Int] = [:]
        var firstSeen: [String: Int] = [:]
        var order = 0
        for piece in window {
            for term in candidates(in: piece) {
                counts[term, default: 0] += 1
                if firstSeen[term] == nil { firstSeen[term] = order; order += 1 }
            }
        }
        let ranked = counts.keys.sorted {
            let (a, b) = (counts[$0]!, counts[$1]!)
            return a != b ? a > b : firstSeen[$0]! < firstSeen[$1]!
        }
        for term in ranked { add(term) }
        return result
    }

    private struct Word {
        let text: String
        let sentenceInitial: Bool
        /// Only a single space (or a single space after a comma-free gap)
        /// separates this word from the one before it.
        let joinsPrevious: Bool
    }

    static func candidates(in text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let words = splitWords(text)
        var out: [String] = []
        var run: [Word] = []
        func flushRun() {
            defer { run.removeAll() }
            var members = run
            // The first word of a sentence is capitalised by grammar, not
            // because it is a name. Drop it unless it carries its own signal.
            if let first = members.first, first.sentenceInitial, !isCamel(first.text), !isAllCaps(first.text) {
                members.removeFirst()
            }
            while let first = members.first, isStop(first.text) { members.removeFirst() }
            while let last = members.last, isStop(last.text) { members.removeLast() }
            guard !members.isEmpty else { return }
            let joined = members.map(\.text).joined(separator: " ")
            guard joined.count >= minimumLength else { return }
            out.append(joined)
        }
        for word in words {
            // Shouting ("IMPORTANT") is not a name; short acronyms are.
            let shouting = word.text.count > 6 && word.text.allSatisfy { !$0.isLetter || $0.isUppercase }
            let capitalised = word.text.first?.isUppercase == true && !shouting
            if capitalised {
                if !run.isEmpty, (!word.joinsPrevious || run.count == 3) { flushRun() }
                run.append(word)
            } else {
                if !run.isEmpty { flushRun() }
                // iPhone, eBay: CamelCase that starts lowercase.
                if isCamel(word.text), word.text.count >= minimumLength { out.append(word.text) }
            }
        }
        if !run.isEmpty { flushRun() }
        return out
    }

    private static func isStop(_ word: String) -> Bool {
        stoplist.contains(word.lowercased()) || word.count < 2
    }

    static func isCamel(_ word: String) -> Bool {
        let letters = Array(word.filter { $0.isLetter })
        guard letters.count >= 3 else { return false }
        for i in 1..<letters.count where letters[i].isUppercase && letters[i - 1].isLowercase { return true }
        return false
    }

    static func isAllCaps(_ word: String) -> Bool {
        let letters = word.filter { $0.isLetter }
        return (2...6).contains(letters.count) && letters.count == word.count && letters.allSatisfy { $0.isUppercase }
    }

    private static func splitWords(_ text: String) -> [Word] {
        var words: [Word] = []
        var current = ""
        var gap = ""
        var sentenceInitial = true
        func flushWord() {
            guard !current.isEmpty else { return }
            // "Nathan's" is Nathan.
            if current.hasSuffix("'s") || current.hasSuffix("\u{2019}s") { current.removeLast(2) }
            let joins = !words.isEmpty && gap == " "
            words.append(Word(text: current, sentenceInitial: sentenceInitial, joinsPrevious: joins))
            current = ""
            gap = ""
            sentenceInitial = false
        }
        for c in text {
            if c.isLetter || c.isNumber || ((c == "'" || c == "\u{2019}") && !current.isEmpty) {
                current.append(c)
            } else {
                flushWord()
                gap.append(c)
                if ".?!\n:|•·".contains(c) { sentenceInitial = true }
            }
        }
        flushWord()
        return words
    }
}
