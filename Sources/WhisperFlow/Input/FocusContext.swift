import Foundation
import AppKit
import ApplicationServices

/// Reads what is around the cursor in the frontmost focused element, via the
/// Accessibility API: the text before it (spelling context for the cleanup
/// model, as before), the text after it (so `CaretFit` knows whether the
/// sentence carries on), and names from the focused window (for
/// `NameFixer`). Best-effort only -- every part comes back nil or empty on
/// any failure (no focused element, no caret, an app that does not support
/// the parameterized string-for-range query, etc.), same posture as
/// TextInserter.characterBeforeCaret.
///
/// Uses only the Accessibility permission the app already has. No screen
/// recording, no OCR. Nothing read here is ever written to a log or a file:
/// the snapshot lives in memory for one dictation.
enum FocusContext {
    /// How much text before the caret to capture. Large enough to give the
    /// LLM real spelling context (a sentence or two) without bloating the
    /// prompt.
    private static let maxContextChars = 400
    /// How much text after the caret: enough to see how the sentence goes on.
    private static let maxAfterChars = 200

    /// Per-call cap inside the accessibility API. An AX query is a synchronous
    /// round trip into ANOTHER process, and the default timeout is measured in
    /// several seconds; an app that is beachballing, paused in a debugger or
    /// mid-launch keeps the caller waiting for all of it. Nothing here is worth
    /// a third of a second, let alone six, so every element we query is told so
    /// explicitly. On expiry the query returns .cannotComplete, which reads
    /// exactly like "this app can't answer" -- the case this code already
    /// handled by returning nil.
    static let messagingTimeout: Float = 0.3
    /// Cap on the caret read TextInserter does at insert time, in case a
    /// target app answers each individual query just inside the per-call
    /// timeout. That one is on the wait path, so it stays at half a second.
    static let overallTimeout: TimeInterval = 0.5
    /// Cap on the whole key-down snapshot. Higher than the insert-time cap
    /// because it runs while the person is speaking, so it costs no wait.
    static let snapshotTimeout: TimeInterval = 0.6

    /// Limits on the walk of the focused window for names. Hard caps, all
    /// four: a browser window can hold tens of thousands of elements.
    static let windowWalkMaxElements = 300
    static let windowWalkMaxDepth = 12
    static let windowWalkSeconds: TimeInterval = 0.25
    static let windowWalkMaxChars = 6_000
    /// Each element in the walk gets less time than the caret queries: one
    /// slow element must not eat the whole quarter second.
    private static let walkMessagingTimeout: Float = 0.08
    /// The text around the cursor must come back whenever it was readable,
    /// so the walk for names only gets what is left of this much time since
    /// the snapshot started, comfortably inside the 0.6 s hard cap (one slow
    /// element can overrun the walk's deadline by its 0.08 s timeout).
    static let walkBudgetSeconds: TimeInterval = 0.5
    /// Under this much left, the walk is skipped altogether.
    static let walkMinimumSeconds: TimeInterval = 0.05

    /// How long the window walk may take, given when the snapshot started.
    /// Nil means skip it. Pure, for the tests.
    static func walkAllowance(elapsed: TimeInterval) -> TimeInterval? {
        let left = walkBudgetSeconds - elapsed
        guard left >= walkMinimumSeconds else { return nil }
        return min(windowWalkSeconds, left)
    }

    struct Snapshot: Sendable {
        var before: String?
        var after: String?
        var appBundleID: String?
        var appKind: AppKind
        var screenTerms: [String]

        static func empty(bundleID: String?) -> Snapshot {
            Snapshot(before: nil, after: nil, appBundleID: bundleID,
                     appKind: AppKind.from(bundleID: bundleID), screenTerms: [])
        }
    }

    /// Captured ONCE at key-down (see AppState.beginDictation) rather than at
    /// stop time -- by the time recording stops, our own status pill or
    /// transcript window may have taken focus, and re-reading then would see
    /// the wrong element (or none).
    ///
    /// Runs off the main actor and gives up rather than waiting: this used to
    /// be a synchronous main-actor call, so a target app that could not answer
    /// froze the pill, the hotkey tap and the start of the recording itself.
    /// - Parameter bundleID: the frontmost app at key-down, read on the main
    ///   actor by the caller (cheap, and right even when AX fails).
    static func captureSnapshot(bundleID: String?, timeout: TimeInterval = snapshotTimeout) async -> Snapshot {
        do {
            return try await withHardTimeout(seconds: timeout) { blockingSnapshot(bundleID: bundleID) }
        } catch {
            FileHandle.standardError.write(Data("[ax] focus snapshot did not answer within \(timeout)s; dictating without context\n".utf8))
            return .empty(bundleID: bundleID)
        }
    }

    /// The accessibility round trips themselves. Synchronous by nature (the
    /// API has no async form); never call it on the main actor.
    static func blockingSnapshot(bundleID: String?) -> Snapshot {
        let started = Date()
        var snapshot = Snapshot.empty(bundleID: bundleID)
        let systemWide = AXUIElementCreateSystemWide()
        _ = AXUIElementSetMessagingTimeout(systemWide, messagingTimeout)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else { return snapshot }
        let element = focusedRef as! AXUIElement
        _ = AXUIElementSetMessagingTimeout(element, messagingTimeout)

        // Never read around the cursor in a password field.
        if !isSecure(element) {
            (snapshot.before, snapshot.after) = readAroundCaret(element)
        }
        // Before December 2026 this read only the text before the cursor; if
        // the walk for names pushed the whole snapshot past its hard cap,
        // that text would be lost too. So the walk gets only the time left.
        var window: [String] = []
        if let allowance = walkAllowance(elapsed: Date().timeIntervalSince(started)) {
            window = windowStrings(from: element, seconds: allowance)
        }
        snapshot.screenTerms = ContextTerms.extract(before: snapshot.before, after: snapshot.after, window: window)
        return snapshot
    }

    private static func isSecure(_ element: AXUIElement) -> Bool {
        var roleRef: CFTypeRef?
        var subroleRef: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
        _ = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef)
        let secure = kAXSecureTextFieldSubrole as String
        return (roleRef as? String) == secure || (subroleRef as? String) == secure
    }

    private static func readAroundCaret(_ element: AXUIElement) -> (String?, String?) {
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rangeRef, CFGetTypeID(rangeRef) == AXValueGetTypeID() else { return (nil, nil) }
        var range = CFRange()
        guard AXValueGetValue(rangeRef as! AXValue, .cfRange, &range) else { return (nil, nil) }

        var before: String?
        if range.location > 0 {
            let length = min(range.location, maxContextChars)
            before = string(in: element, CFRange(location: range.location - length, length: length))
        }

        var after: String?
        let afterStart = range.location + max(0, range.length)
        var total = CFIndex(-1)
        var countRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &countRef) == .success,
           let n = countRef as? Int {
            total = n
        }
        let afterLength = total >= 0 ? min(maxAfterChars, max(0, total - afterStart)) : maxAfterChars
        if afterLength > 0 {
            after = string(in: element, CFRange(location: afterStart, length: afterLength))
        }
        return (before, after)
    }

    private static func string(in element: AXUIElement, _ range: CFRange) -> String? {
        var r = range
        guard let value = AXValueCreate(.cfRange, &r) else { return nil }
        var stringRef: CFTypeRef?
        let err = AXUIElementCopyParameterizedAttributeValue(
            element, kAXStringForRangeParameterizedAttribute as CFString, value, &stringRef)
        guard err == .success, let s = stringRef as? String, !s.isEmpty else { return nil }
        return s
    }

    /// Breadth-first over the focused window, reading value, title and
    /// description only, inside the four hard caps above. Secure text fields
    /// are skipped outright.
    static func windowStrings(from element: AXUIElement, seconds: TimeInterval = windowWalkSeconds) -> [String] {
        let deadline = Date().addingTimeInterval(seconds)
        // The window lookup itself is part of the walk's time.
        _ = AXUIElementSetMessagingTimeout(element, walkMessagingTimeout)
        var windowRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &windowRef) == .success,
              let windowRef, CFGetTypeID(windowRef) == AXUIElementGetTypeID() else { return [] }
        let window = windowRef as! AXUIElement

        let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXValueAttribute, kAXTitleAttribute,
                          kAXDescriptionAttribute, kAXChildrenAttribute] as CFArray
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var head = 0
        var visited = 0
        var kept = 0
        var strings: [String] = []
        let secure = kAXSecureTextFieldSubrole as String

        while head < queue.count, visited < windowWalkMaxElements, kept < windowWalkMaxChars, Date() < deadline {
            let (node, depth) = queue[head]
            head += 1
            visited += 1
            _ = AXUIElementSetMessagingTimeout(node, walkMessagingTimeout)
            var valuesRef: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(node, attributes, AXCopyMultipleAttributeOptions(rawValue: 0), &valuesRef) == .success,
                  let values = valuesRef as? [AnyObject], values.count == 6 else { continue }
            let role = values[0] as? String
            let subrole = values[1] as? String
            if role == secure || subrole == secure { continue }
            for v in values[2...4] {
                guard let s = v as? String else { continue }
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let room = windowWalkMaxChars - kept
                guard room > 0 else { break }
                let piece = String(trimmed.prefix(room))
                strings.append(piece)
                kept += piece.count
            }
            if depth < windowWalkMaxDepth, let children = values[5] as? [AXUIElement] {
                for child in children where queue.count < windowWalkMaxElements * 2 {
                    queue.append((child, depth + 1))
                }
            }
        }
        return strings
    }
}
