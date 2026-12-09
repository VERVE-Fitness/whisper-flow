import Foundation
import AppKit
import ApplicationServices

/// "Auto-learned dictionary": after we insert text, watch the element it went
/// into for a minute. If a run of up to four words of what we inserted is
/// hand-edited into a different run, treat that as a real-world correction and
/// remember it for next time (misheard -> corrected), the same map the
/// deterministic "corrections" path in CleanupRouter already applies, and add
/// the corrected term to the personal dictionary so `NameFixer` catches other
/// near misses of it too. From week 3 the same correction is also offered to
/// Flow as a phrase suggestion, so one person's fix can become the whole
/// team's phrase once somebody accepts it on the settings page.
///
/// Rebuilt in December 2026 because it had learned three corrections in five
/// months. The old version read the element on the main thread straight after
/// the paste (usually before the paste had landed, so the diff came out too
/// long and was thrown away), checked once at 8 s, gave up silently whenever
/// the value was not a plain string (every browser and Electron text area,
/// which is where most dictation goes), and could only see one edited run.
/// Now:
///
/// - all accessibility work is off the main actor, with messaging timeouts;
/// - text is read three ways: `kAXValue`, then `kAXStringForRange` over the
///   whole element, then (once per app) after asking a Chromium or Electron
///   app to expose its tree with `AXManualAccessibility`;
/// - the baseline is taken only once the paste is visible in the element;
/// - the element is watched every 1.5 s for up to a minute;
/// - every separate edit near our insertion is judged on its own, through the
///   same conservative guards as before;
/// - every watch ends with exactly one log line saying how it ended, with no
///   text in it.
///
/// Deliberately isolated in its own file behind a UserDefaults flag so this
/// heuristic-heavy module can be ripped out cleanly if it turns out to be too
/// noisy in practice.
enum CorrectionLearner {
    static let enabledDefaultsKey = "autoLearnEnabled"
    private static let correctionsCap = 200
    /// A correction may cover at most this many words on each side. Beyond
    /// that it is a rewrite, not a mishearing.
    static let maximumRunWords = 4

    static let pastePollSeconds: TimeInterval = 0.15
    static let pasteWaitSeconds: TimeInterval = 1.5
    static let watchPollSeconds: TimeInterval = 1.5
    static let watchSeconds: TimeInterval = 60
    /// Longest text read through kAXStringForRange.
    static let maximumReadChars = 20_000
    private static let messagingTimeout: Float = 0.3

    /// Called on the main actor when a correction is learned, with the
    /// corrected term, so the app can say so on the pill. Set by AppState.
    @MainActor static var onLearned: ((String) -> Void)?

    static var isEnabled: Bool {
        // ON by default: absence of the key reads as false from
        // UserDefaults.bool(forKey:), so register a default explicitly.
        if UserDefaults.standard.object(forKey: enabledDefaultsKey) == nil { return true }
        return UserDefaults.standard.bool(forKey: enabledDefaultsKey)
    }

    // MARK: - Watches

    /// One watch at a time. A new dictation ends the previous watch (it is
    /// evaluated on what it last saw) before the new one starts.
    private final class Watch: @unchecked Sendable {
        private let lock = NSLock()
        private var _stop = false
        var stopRequested: Bool { lock.lock(); defer { lock.unlock() }; return _stop }
        func requestStop() { lock.lock(); _stop = true; lock.unlock() }
    }
    private static let watchLock = NSLock()
    nonisolated(unsafe) private static var currentWatch: Watch?
    /// Processes we have already asked to expose their accessibility tree.
    nonisolated(unsafe) private static var manualAccessibilityAsked = Set<pid_t>()

    /// Call right after TextInserter.insert succeeds with `.inserted`.
    static func observe(insertedText: String) {
        guard isEnabled, !insertedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let watch = Watch()
        watchLock.lock()
        currentWatch?.requestStop()
        currentWatch = watch
        watchLock.unlock()
        Task.detached(priority: .utility) {
            await run(watch: watch, inserted: insertedText)
            clearWatch(watch)
        }
    }

    private static func clearWatch(_ watch: Watch) {
        watchLock.lock()
        if currentWatch === watch { currentWatch = nil }
        watchLock.unlock()
    }

    private static func run(watch: Watch, inserted: String) async {
        var polls = 0
        var app = "?"
        func finish(_ result: String, learned: Int = 0) {
            FileHandle.standardError.write(Data("[auto-learn] app=\(app) result=\(result) polls=\(polls) learned=\(learned)\n".utf8))
        }

        guard let (element, pid) = focusedElement() else { return finish("no_element") }
        app = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "?"

        // Baseline: only once our paste is visible in the element.
        let wanted = collapseWhitespace(inserted)
        var baseline: String?
        var readAnything = false
        let pasteDeadline = Date().addingTimeInterval(pasteWaitSeconds)
        repeat {
            polls += 1
            if let text = readText(element, pid: pid) {
                readAnything = true
                if collapseWhitespace(text).contains(wanted) { baseline = text; break }
            }
            if watch.stopRequested { break }
            try? await Task.sleep(nanoseconds: UInt64(pastePollSeconds * 1_000_000_000))
        } while Date() < pasteDeadline
        guard readAnything else { return finish("unreadable") }
        guard let baseline else { return finish("paste_not_seen") }

        // Watch.
        var lastGood = baseline
        var endedEarly = false
        let tail = Array(tokenize(inserted).suffix(3)).map { $0.lowercased() }
        let watchDeadline = Date().addingTimeInterval(watchSeconds)
        watching: while Date() < watchDeadline {
            // Sleep in short slices so a new dictation ends this watch promptly.
            let wake = Date().addingTimeInterval(watchPollSeconds)
            while Date() < wake {
                if watch.stopRequested { break watching }
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            polls += 1
            guard isAlive(element) else { endedEarly = true; break }
            guard let text = readText(element, pid: pid) else { endedEarly = true; break }
            // Sent: the field emptied out (or lost most of its text).
            if text.count * 2 < baseline.count { endedEarly = true; break }
            if !isFocused(element) {
                let words = tokenize(text).map { $0.lowercased() }
                if !tail.isEmpty && !containsRun(words, tail) { endedEarly = true; break }
            }
            lastGood = text
        }

        let evaluation = evaluate(baseline: baseline, after: lastGood, inserted: inserted)
        if !evaluation.corrections.isEmpty {
            for correction in evaluation.corrections { store(correction) }
            finish("learned", learned: evaluation.corrections.count)
            return
        }
        if let reason = evaluation.rejections.first { return finish("rejected:\(reason)") }
        finish(endedEarly ? "gone" : "no_change")
    }

    private static func store(_ correction: Evaluation.Correction) {
        UserLexicon.shared.setCorrection(misheard: correction.from, corrected: correction.to)
        UserLexicon.shared.capCorrections(at: correctionsCap)
        if !UserLexicon.shared.dictionary.contains(where: { $0.caseInsensitiveCompare(correction.to) == .orderedSame }) {
            UserLexicon.shared.addDictionaryWord(correction.to)
        }
        suggest(heard: correction.from, typed: correction.to)
        let term = correction.to
        Task { @MainActor in onLearned?(term) }
    }

    /// Tells Flow what this Mac learned, so the person can turn it into a
    /// phrase for everyone on the settings page. Nothing here changes what
    /// this Mac does: the correction is already stored locally, and a
    /// suggestion stays a suggestion until a human accepts it.
    ///
    /// Fire and forget on purpose. A Mac with no connection, or a server that
    /// is down, simply keeps the correction to itself. The log lines say
    /// whether it went, never what it was.
    static func suggest(heard: String, typed: String, client: FlowClient = .shared) {
        guard client.isConnected else { return }
        Task {
            do {
                try await client.suggestPhrase(heard: heard, typed: typed)
                FileHandle.standardError.write(Data("[auto-learn] suggestion sent to Flow\n".utf8))
            } catch {
                FileHandle.standardError.write(Data("[auto-learn] could not send the suggestion: \(error.localizedDescription)\n".utf8))
            }
        }
    }

    // MARK: - Accessibility (never on the main actor)

    private static func focusedElement() -> (AXUIElement, pid_t)? {
        let systemWide = AXUIElementCreateSystemWide()
        _ = AXUIElementSetMessagingTimeout(systemWide, messagingTimeout)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else { return nil }
        let element = focusedRef as! AXUIElement
        _ = AXUIElementSetMessagingTimeout(element, messagingTimeout)
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success else { return nil }
        // Never watch a password field.
        var subroleRef: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef)
        if (subroleRef as? String) == (kAXSecureTextFieldSubrole as String) { return nil }
        return (element, pid)
    }

    private static func isFocused(_ element: AXUIElement) -> Bool {
        let systemWide = AXUIElementCreateSystemWide()
        _ = AXUIElementSetMessagingTimeout(systemWide, messagingTimeout)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef else { return false }
        return CFEqual(focusedRef, element)
    }

    private static func isAlive(_ element: AXUIElement) -> Bool {
        var roleRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
        return err != .invalidUIElement
    }

    /// kAXValue, then kAXStringForRange over the whole element, then, once per
    /// app, the same again after asking it to expose its accessibility tree.
    private static func readText(_ element: AXUIElement, pid: pid_t) -> String? {
        if let text = readOnce(element) { return text }
        watchLock.lock()
        let firstAsk = manualAccessibilityAsked.insert(pid).inserted
        watchLock.unlock()
        guard firstAsk else { return nil }
        // Chromium and Electron build their accessibility tree only for
        // assistive apps that ask for it; this attribute is the standard way
        // to ask. Setting it on an app that does not know it is a no-op.
        let app = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(app, messagingTimeout)
        _ = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        return readOnce(element)
    }

    private static func readOnce(_ element: AXUIElement) -> String? {
        var valueRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success,
           let value = valueRef as? String, !value.isEmpty {
            return value
        }
        var countRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &countRef) == .success,
              let count = countRef as? Int, count > 0 else { return nil }
        var range = CFRange(location: 0, length: min(count, maximumReadChars))
        guard let rangeValue = AXValueCreate(.cfRange, &range) else { return nil }
        var stringRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString,
                                                         rangeValue, &stringRef) == .success,
              let string = stringRef as? String, !string.isEmpty else { return nil }
        return string
    }

    // MARK: - Pure evaluation

    struct Evaluation: Equatable {
        var corrections: [Correction]
        /// The guard that turned each rejected edit down, in order.
        var rejections: [String]

        struct Correction: Equatable {
            let from: String
            let to: String
        }
    }

    /// Above this many words the diff only looks at a window around our
    /// insertion.
    static let maximumDiffWords = 3_000
    /// Words either side of our insertion that an edit may touch and still be
    /// looked at.
    static let insertionMargin = 2

    /// Every separate edit near our insertion, each through the same guards
    /// as `diffWordRunChange`. Pure, so it can be tested without an app.
    static func evaluate(baseline: String, after: String, inserted: String) -> Evaluation {
        var result = Evaluation(corrections: [], rejections: [])
        guard baseline != after else { return result }
        var before = tokenize(baseline)
        var now = tokenize(after)
        let insertedTokens = tokenize(inserted).map { $0.lowercased() }
        guard !insertedTokens.isEmpty, !before.isEmpty, !now.isEmpty else { return result }

        // Where our insertion sits in the baseline (the last occurrence: the
        // paste went in where the cursor was, which is usually the end of
        // what has been written so far).
        let lowerBefore = before.map { $0.lowercased() }
        guard var insStart = lastIndex(of: insertedTokens, in: lowerBefore) else {
            result.rejections.append("paste_not_found")
            return result
        }
        var insEnd = insStart + insertedTokens.count

        // A long document: diff only a window around the insertion, anchored
        // on the words both versions agree on at either end.
        if before.count > maximumDiffWords || now.count > maximumDiffWords {
            let p = commonPrefix(before, now)
            let s = commonSuffix(before, now, limit: min(before.count, now.count) - p)
            let windowStart = max(p, insStart - 500)
            let beforeEnd = min(before.count - s, insEnd + 500)
            let nowEnd = beforeEnd + (now.count - before.count)
            guard windowStart <= beforeEnd, windowStart <= nowEnd, nowEnd <= now.count,
                  beforeEnd - windowStart <= maximumDiffWords, nowEnd - windowStart <= maximumDiffWords else {
                result.rejections.append("too_large")
                return result
            }
            before = Array(before[windowStart..<beforeEnd])
            now = Array(now[windowStart..<nowEnd])
            insStart -= windowStart
            insEnd -= windowStart
        }

        let insertedSet = Set(insertedTokens)
        for hunk in diffHunks(before, now) {
            // Only edits that touch our insertion are ours to learn from.
            let touchStart = hunk.before.lowerBound
            let touchEnd = max(hunk.before.upperBound, hunk.before.lowerBound + 1)
            guard touchEnd > insStart - insertionMargin, touchStart < insEnd + insertionMargin else { continue }
            let fromWords = Array(before[hunk.before])
            let toWords = Array(now[hunk.after])
            switch judge(fromWords: fromWords, toWords: toWords, insertedWords: insertedSet) {
            case .success(let c): result.corrections.append(Evaluation.Correction(from: c.from, to: c.to))
            case .failure(let reason): result.rejections.append(reason.rawValue)
            }
        }
        return result
    }

    /// Why an edit was not learned. The raw values are what the log says.
    enum Rejection: String, Error {
        case insertOrDelete = "insert_or_delete"
        case tooLong = "too_long"
        case notOurs = "not_ours"
        case tooShort = "too_short"
        case stopWords = "stop_words"
        case notAName = "not_a_name"
        case notANeighbour = "not_a_neighbour"
    }

    /// The conservative guards, shared by the single-run and multi-edit diffs.
    static func judge(fromWords: [String], toWords: [String], insertedWords: Set<String>) -> Result<(from: String, to: String), Rejection> {
        // A pure insertion or a pure deletion is not a correction of something
        // we typed, and a run longer than four words is somebody rewriting the
        // sentence.
        guard !fromWords.isEmpty, !toWords.isEmpty else { return .failure(.insertOrDelete) }
        guard fromWords.count <= maximumRunWords, toWords.count <= maximumRunWords else { return .failure(.tooLong) }
        let from = fromWords.joined(separator: " ")
        let to = toWords.joined(separator: " ")
        // Every word of the run has to be one we put there: an edit to text
        // the person typed themselves is none of our business.
        guard fromWords.allSatisfy({ insertedWords.contains($0.lowercased()) }) else { return .failure(.notOurs) }
        guard from.count >= 3, to.count >= 3 else { return .failure(.tooShort) }
        // At least one word of the run has to carry meaning; "the and" is not
        // a phrase anyone says on purpose.
        guard fromWords.contains(where: { !stopWords.contains($0.lowercased()) }) else { return .failure(.stopWords) }
        // Proper-noun constraint: a learned correction is applied globally to
        // every future dictation, so learning a common word ("there" to
        // "their") would silently rewrite it forever, and no stop-word list is
        // long enough to make that safe. Names and product terms are where
        // auto-learn earns its keep, and they arrive capitalised; ordinary
        // words do not.
        guard toWords[0].first?.isUppercase == true else { return .failure(.notAName) }
        // The two runs have to be near neighbours. A person replacing one idea
        // with a different one is not correcting a mishearing.
        guard levenshtein(from.lowercased(), to.lowercased()) <= max(from.count, to.count) / 2 else {
            return .failure(.notANeighbour)
        }
        return .success((from: from, to: to))
    }

    /// Finds the run of words from `inserted` that was hand-edited into a
    /// different run in `after`. Up to four words on each side, so "vervey
    /// pulse" becoming "VERVE Pulse" is learned as one correction rather than
    /// thrown away as two ambiguous changes.
    ///
    /// Deliberately conservative: bails (returns nil) on any ambiguity rather
    /// than risk learning garbage. The edit is located by trimming the words
    /// the two versions agree on at each end, so unrelated typing elsewhere in
    /// the document widens the run past four words and is dropped. The
    /// watch itself uses `evaluate`, which can see several separate edits;
    /// this is the single-run form it grew out of.
    static func diffWordRunChange(before: String, after: String, inserted: String) -> (from: String, to: String)? {
        guard before != after else { return nil }
        let beforeWords = tokenize(before)
        let afterWords = tokenize(after)
        guard !beforeWords.isEmpty, !afterWords.isEmpty else { return nil }
        let prefix = commonPrefix(beforeWords, afterWords)
        let suffix = commonSuffix(beforeWords, afterWords, limit: min(beforeWords.count, afterWords.count) - prefix)
        let fromWords = Array(beforeWords[prefix..<(beforeWords.count - suffix)])
        let toWords = Array(afterWords[prefix..<(afterWords.count - suffix)])
        let insertedWords = Set(tokenize(inserted).map { $0.lowercased() })
        if case .success(let c) = judge(fromWords: fromWords, toWords: toWords, insertedWords: insertedWords) { return c }
        return nil
    }

    // MARK: - Diff helpers

    struct Hunk: Equatable {
        let before: Range<Int>
        let after: Range<Int>
    }

    /// Word-level diff (longest common subsequence, case-insensitive), as a
    /// list of the places the two versions differ. Trims the shared start and
    /// end first, so the table is only as big as the edited middle.
    static func diffHunks(_ a: [String], _ b: [String]) -> [Hunk] {
        let la = a.map { $0.lowercased() }
        let lb = b.map { $0.lowercased() }
        let p = commonPrefix(la, lb)
        let s = commonSuffix(la, lb, limit: min(la.count, lb.count) - p)
        let midA = Array(la[p..<(la.count - s)])
        let midB = Array(lb[p..<(lb.count - s)])
        if midA.isEmpty && midB.isEmpty { return [] }
        if midA.isEmpty || midB.isEmpty {
            return [Hunk(before: p..<(p + midA.count), after: p..<(p + midB.count))]
        }
        let n = midA.count, m = midB.count
        // The table is n by m. Past a million cells the edit is no small fix
        // anyway: report it as one change, which the length guard turns down.
        guard n * m <= 1_000_000 else {
            return [Hunk(before: p..<(p + n), after: p..<(p + m))]
        }
        var table = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                table[i][j] = midA[i] == midB[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var hunks: [Hunk] = []
        var i = 0, j = 0
        var openA: Int?, openB: Int?
        func close() {
            if let oa = openA, let ob = openB {
                hunks.append(Hunk(before: (p + oa)..<(p + i), after: (p + ob)..<(p + j)))
            }
            openA = nil; openB = nil
        }
        while i < n || j < m {
            if i < n, j < m, midA[i] == midB[j] {
                close()
                i += 1; j += 1
            } else {
                if openA == nil { openA = i; openB = j }
                if j >= m || (i < n && table[i + 1][j] >= table[i][j + 1]) { i += 1 } else { j += 1 }
            }
        }
        close()
        return hunks
    }

    private static func commonPrefix(_ a: [String], _ b: [String]) -> Int {
        var p = 0
        while p < a.count, p < b.count, a[p].lowercased() == b[p].lowercased() { p += 1 }
        return p
    }

    private static func commonSuffix(_ a: [String], _ b: [String], limit: Int) -> Int {
        var s = 0
        while s < limit, a[a.count - 1 - s].lowercased() == b[b.count - 1 - s].lowercased() { s += 1 }
        return s
    }

    private static func lastIndex(of needle: [String], in haystack: [String]) -> Int? {
        guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
        for i in stride(from: haystack.count - needle.count, through: 0, by: -1)
        where Array(haystack[i..<(i + needle.count)]) == needle {
            return i
        }
        return nil
    }

    private static func containsRun(_ haystack: [String], _ needle: [String]) -> Bool {
        lastIndex(of: needle, in: haystack) != nil
    }

    static func collapseWhitespace(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func tokenize(_ s: String) -> [String] {
        s.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    private static let stopWords: Set<String> = ["the", "and", "for", "that", "this", "with", "have", "from", "were", "was", "are", "is"]

    private static func levenshtein(_ a: String, _ b: String) -> Int {
        NameFixer.levenshtein(a, b)
    }
}
