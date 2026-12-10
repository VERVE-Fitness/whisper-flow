import Foundation
import AppKit
import CoreGraphics
import ApplicationServices

/// Inserts text at the frontmost app's cursor by round-tripping the general
/// pasteboard and synthesizing Cmd+V, then restoring whatever was previously
/// on the pasteboard. Never activates our own app, so the target app keeps
/// focus throughout.
enum TextInserter {
    enum Outcome: Equatable {
        case inserted
        case copiedOnly   // Accessibility not granted; text left on the clipboard.
        /// Focus had moved off the frozen target and could not be put back.
        /// Nothing was pasted anywhere; the text is on the clipboard.
        case focusLost
    }

    struct Insertion {
        let outcome: Outcome
        /// Resolves to the landed check once its last read is done (up to
        /// about 0.8 s after the paste). Nil when nothing was pasted.
        let pasteCheck: Task<PasteCheck.Outcome, Never>?
    }

    /// Insert `text` into the frozen target if Accessibility is trusted;
    /// otherwise just place it on the clipboard so the user can paste
    /// manually.
    ///
    /// `target` is the app and field frozen at key-up (nil: whatever is
    /// frontmost now, as "Paste last dictation again" wants). If focus has
    /// moved since, it is put back first (see FocusRestore); if that fails,
    /// nothing is pasted anywhere and the text is left on the clipboard.
    /// `clipboard` is the person's clipboard saved at key-up (ClipboardSave);
    /// nil reads the plain string now.
    @MainActor
    static func insert(_ text: String, accessibilityTrusted: Bool,
                       target targetTask: Task<PasteTarget, Never>? = nil,
                       clipboard: ClipboardSave? = nil) async -> Insertion {
        guard accessibilityTrusted else {
            copyToPasteboard(text)
            return Insertion(outcome: .copiedOnly, pasteCheck: nil)
        }

        let target: PasteTarget
        if let targetTask {
            target = await targetTask.value
        } else {
            target = PasteTarget(pid: nil, bundleID: nil, element: nil,
                                 caretCharacter: await characterBeforeCaret(), measure: .none)
        }
        let currentApp = target.bundleID ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let toInsert = withLeadingSpace(text, priorCharacter: target.caretCharacter, currentApp: currentApp)

        if let pid = target.pid {
            let element = target.element
            nonisolated(unsafe) let frozenElement = element
            let result = await FocusRestore.run(
                isOnTarget: { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid },
                attempt: {
                    _ = NSRunningApplication(processIdentifier: pid)?.activate()
                    _ = try? await withHardTimeout(seconds: FocusContext.overallTimeout) {
                        AXRead.restoreFocus(pid: pid, element: frozenElement)
                    }
                },
                sleepMs: { ms in try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000) }
            )
            if result != .alreadyThere {
                FileHandle.standardError.write(Data("[paste] another app was in front at paste time: \(result)\n".utf8))
            }
            guard result.isOnTarget else {
                // Never paste into whatever has focus now.
                copyToPasteboard(toInsert, marked: true)
                return Insertion(outcome: .focusLost, pasteCheck: nil)
            }
        }

        let pasteboard = NSPasteboard.general
        // Never waits on the full snapshot: it is used only if it is already
        // done and nothing has been copied since.
        let full = clipboard?.full
        let source = ClipboardRestoreSource.choose(keyUpChangeCount: clipboard?.changeCount ?? -1,
                                                   fullSnapshotChangeCount: full?.changeCount,
                                                   changeCountAtPaste: pasteboard.changeCount)
        let savedString: String?
        switch source {
        case .full: savedString = nil
        case .keyUpString: savedString = clipboard?.string
        case .currentString: savedString = pasteboard.string(forType: .string)
        }

        let provider = PasteDataProvider(text: toInsert)
        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [.string])
        item.setData(Data(), forType: PasteboardMarkers.transient)
        item.setData(Data(), forType: PasteboardMarkers.concealed)
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
        let ourChangeCount = pasteboard.changeCount

        synthesizeCmdV(keyCode: PasteKey.current())
        let postedAt = Date()
        lastInsertion = (currentApp, postedAt)

        let session = PasteSession()
        let element = target.element
        let measure = target.measure
        let check = Task { @MainActor () -> PasteCheck.Outcome in
            let outcome = await runPasteCheck(element: element, before: measure, provider: provider)
            if outcome == .notLanded {
                // Leave the text where ⌘V finds it, and do not restore.
                session.keepOurs = true
                copyToPasteboard(toInsert, marked: true)
            }
            return outcome
        }

        // Give the person's clipboard back 500 ms after the target read our
        // item, or after 1 s if no read was seen; never over something they
        // copied in between. `provider` stays alive until then.
        Task { @MainActor in
            while Date() < ClipboardRestore.deadline(postedAt: postedAt, readAt: provider.readAt) {
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
            guard ClipboardRestore.shouldRestore(currentChangeCount: pasteboard.changeCount,
                                                 ourChangeCount: ourChangeCount,
                                                 keepOurs: session.keepOurs) else { return }
            if source == .full, let full {
                full.restore(to: pasteboard)
            } else {
                pasteboard.clearContents()
                if let savedString { pasteboard.setString(savedString, forType: .string) }
            }
        }

        return Insertion(outcome: .inserted, pasteCheck: check)
    }

    /// Shared between the landed check and the clipboard restore.
    @MainActor
    private final class PasteSession {
        var keepOurs = false
    }

    /// Measures the target field again at 150 ms and, if that shows no
    /// change, at 500 ms: its character count, or its text only where the
    /// app has no count. Nothing here is logged.
    @MainActor
    private static func runPasteCheck(element: AXUIElement?, before: PasteMeasure,
                                      provider: PasteDataProvider) async -> PasteCheck.Outcome {
        let start = Date()
        func sleepUntil(_ ms: Int) async {
            let waited = Int(Date().timeIntervalSince(start) * 1000)
            if waited < ms { try? await Task.sleep(nanoseconds: UInt64(ms - waited) * 1_000_000) }
        }
        guard let element, before.kind != .none else {
            // Nothing to measure: wait for the target to read the clipboard.
            await sleepUntil(PasteCheck.secondReadMs)
            return PasteCheck.outcome(before: Optional<Int>.none, reads: [], clipboardRead: provider.readAt != nil)
        }
        await sleepUntil(PasteCheck.firstReadMs)
        let first = await before.readAgain(element: element)
        switch before {
        case .count(let b):
            var r: [Int?] = [first.countValue]
            if PasteCheck.needsSecondRead(before: b, first: r[0]) {
                await sleepUntil(PasteCheck.secondReadMs)
                r.append(await before.readAgain(element: element).countValue)
            }
            return PasteCheck.outcome(before: b, reads: r, clipboardRead: provider.readAt != nil)
        case .value(let b):
            var r: [String?] = [first.textValue]
            if PasteCheck.needsSecondRead(before: b, first: r[0]) {
                await sleepUntil(PasteCheck.secondReadMs)
                r.append(await before.readAgain(element: element).textValue)
            }
            return PasteCheck.outcome(before: b, reads: r, clipboardRead: provider.readAt != nil)
        case .none:
            return .unknown
        }
    }

    @MainActor
    private static func copyToPasteboard(_ text: String, marked: Bool = false) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if marked {
            let item = NSPasteboardItem()
            item.setString(text, forType: .string)
            item.setData(Data(), forType: PasteboardMarkers.transient)
            item.setData(Data(), forType: PasteboardMarkers.concealed)
            pasteboard.writeObjects([item])
        } else {
            pasteboard.setString(text, forType: .string)
        }
    }

    /// Post a synthetic Cmd+V (key down then up) to the system HID event tap.
    private static func synthesizeCmdV(keyCode: CGKeyCode) {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }

        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand

        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }

    /// Timestamp and target app of our own last successful insertion, used by
    /// `withLeadingSpaceIfNeeded`'s fallback when Accessibility can't answer
    /// directly (see that function's doc comment).
    private static var lastInsertion: (appBundleID: String?, at: Date)?

    /// How long after our own last insertion a follow-on dictation into the
    /// same app is still treated as "probably right after it" for the
    /// fallback heuristic. Long enough to cover a natural pause between two
    /// push-to-talk sentences, short enough that switching away and back
    /// later doesn't wrongly glue unrelated text.
    private static let continuationWindow: TimeInterval = 20

    /// Prepends a space when it looks like this insertion is landing right
    /// after existing text with nothing separating them. Each dictation is
    /// cleaned and pasted independently — `TextNormalizer` fixes spacing
    /// *within* one utterance, but has no way to see what's already in the
    /// document. Two push-to-talk recordings in a row (release, pause,
    /// press again) each paste a complete, period-terminated block, and
    /// without this check they land glued together with zero space between
    /// them: "First sentence.Second sentence."
    @MainActor
    static func withLeadingSpaceIfNeeded(_ text: String, currentApp: String?) async -> String {
        withLeadingSpace(text, priorCharacter: await characterBeforeCaret(), currentApp: currentApp)
    }

    /// The same decision with the caret read already done.
    @MainActor
    static func withLeadingSpace(_ text: String, priorCharacter: String?, currentApp: String?) -> String {
        guard let first = text.first, !first.isWhitespace else { return text }
        // Punctuation that should never be preceded by a space anyway.
        let noSpaceBefore: Set<Character> = [".", ",", ";", ":", "!", "?", ")", "]", "}", "\u{2019}", "\u{201D}"]
        guard !noSpaceBefore.contains(first) else { return text }

        // The reliable path: Accessibility gave us the actual character.
        // Trust it completely, in either direction.
        if let priorChar = priorCharacter?.first {
            if priorChar.isWhitespace || priorChar.isNewline { return text }
            // Don't add a space right after an opening bracket/quote.
            let noSpaceAfter: Set<Character> = ["(", "[", "{", "\u{201C}", "\u{2018}", "'", "\""]
            if noSpaceAfter.contains(priorChar) { return text }
            return " " + text
        }

        // AX gave no answer -- common in web/Electron text fields (Notion,
        // Slack, browser textareas, many chat/ticket tools), which is most
        // of what people actually dictate into. Without this fallback,
        // "can't tell" silently meant "assume no space needed," which is
        // exactly backwards for the common case this feature exists for:
        // two push-to-talk sentences in a row. Fall back to our own
        // insertion history instead — if OUR last insertion landed in this
        // same frontmost app within the last `continuationWindow` seconds,
        // assume this is the very next dictation with nothing typed in
        // between, and add the space. Wrong only if the user manually typed
        // their own trailing space/newline in that window without switching
        // apps, which is rare and self-correcting (an extra space is far
        // less disruptive than words silently glued together).
        if let last = lastInsertion, last.appBundleID != nil, last.appBundleID == currentApp,
           Date().timeIntervalSince(last.at) < continuationWindow {
            return " " + text
        }

        return text
    }

    /// Reads the single character immediately before the text caret in the
    /// frontmost focused element, via the Accessibility API. Returns nil if
    /// there's no focused element, no caret, we're at the very start of the
    /// field, or the app doesn't support the parameterized string-for-range
    /// query (common in some web/Electron text fields) — any of which means
    /// "can't tell, don't guess."
    ///
    /// Bounded twice over: every element is given a 0.3 s messaging timeout
    /// (an AX query is a synchronous round trip into another process, and the
    /// default wait is several seconds), and the whole read is capped at 0.5 s
    /// off the main actor. A timeout returns nil, which is already the
    /// "can't tell" path -- so an unresponsive app falls through to the
    /// insertion-history heuristic below instead of freezing the insert.
    private static func characterBeforeCaret(timeout: TimeInterval = FocusContext.overallTimeout) async -> String? {
        do {
            return try await withHardTimeout(seconds: timeout) {
                AXRead.focusedElement().flatMap { AXRead.characterBeforeCaret(in: $0) }
            }
        } catch {
            FileHandle.standardError.write(Data("[ax] caret read did not answer within \(timeout)s; using the insertion-history heuristic\n".utf8))
            return nil
        }
    }
}
