import Foundation
import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Where a dictation's text must land, frozen when the key is released: the
/// frontmost app and the focused text element at that moment, the character
/// before the caret (for the leading space), and what the landed check
/// compares against. That is the field's character count where the app
/// supports it; only where it does not (and the app is not a terminal) the
/// field text itself, held in memory and never logged.
struct PasteTarget: @unchecked Sendable {
    let pid: pid_t?
    let bundleID: String?
    /// The focused element at key-up. Nil when Accessibility could not say.
    let element: AXUIElement?
    let caretCharacter: String?
    /// How the landed check measures the field.
    let measure: PasteMeasure

    static let none = PasteTarget(pid: nil, bundleID: nil, element: nil, caretCharacter: nil, measure: .none)

    /// Called at key-up on the main actor. The app is read at once; the
    /// Accessibility part runs off the main actor alongside the decode. The
    /// element and caret come first under their own bound (as v2026.12.9
    /// read the caret), so a slow field read later can never lose them.
    @MainActor
    static func freeze() -> Task<PasteTarget, Never> {
        let app = NSWorkspace.shared.frontmostApplication
        let pid = app?.processIdentifier
        let bundleID = app?.bundleIdentifier
        let isTerminal = AppKind.from(bundleID: bundleID) == .terminal
        return Task.detached {
            let focus = try? await withHardTimeout(seconds: FocusContext.overallTimeout) {
                AXRead.focusedElementAndCaret()
            }
            guard let focus else {
                return PasteTarget(pid: pid, bundleID: bundleID, element: nil, caretCharacter: nil, measure: .none)
            }
            let measure = await PasteMeasure.take(element: focus.element, allowValue: !isTerminal)
            return PasteTarget(pid: pid, bundleID: bundleID, element: focus.element,
                               caretCharacter: focus.caret, measure: measure)
        }
    }
}

/// What the landed check compares: a character count (cheap, no text held),
/// or, where the app has no count, the field text. Terminals never have
/// their text read: their value is the whole scrollback.
enum PasteMeasure: @unchecked Sendable {
    case count(Int)
    case value(String)
    case none

    /// Each read gets its own bound.
    static let readTimeout: Double = 0.3

    enum Kind: Equatable { case count, value, none }

    var kind: Kind {
        switch self {
        case .count: return .count
        case .value: return .value
        case .none: return .none
        }
    }

    /// Pure: how to measure, given what the app supports.
    static func kind(countSupported: Bool, isTerminal: Bool) -> Kind {
        if countSupported { return .count }
        return isTerminal ? .none : .value
    }

    static func take(element: AXUIElement, allowValue: Bool) async -> PasteMeasure {
        nonisolated(unsafe) let el = element
        let count = (try? await withHardTimeout(seconds: readTimeout) { AXRead.characterCount(of: el) }) ?? nil
        switch kind(countSupported: count != nil, isTerminal: !allowValue) {
        case .count: return .count(count!)
        case .none: return .none
        case .value:
            let value = (try? await withHardTimeout(seconds: readTimeout) { AXRead.value(of: el) }) ?? nil
            return value.map(PasteMeasure.value) ?? .none
        }
    }

    var countValue: Int? { if case .count(let n) = self { return n }; return nil }
    var textValue: String? { if case .value(let v) = self { return v }; return nil }

    /// The same measurement again, after the paste.
    func readAgain(element: AXUIElement) async -> PasteMeasure {
        nonisolated(unsafe) let el = element
        switch kind {
        case .count:
            let n = (try? await withHardTimeout(seconds: Self.readTimeout) { AXRead.characterCount(of: el) }) ?? nil
            return n.map(PasteMeasure.count) ?? .none
        case .value:
            let v = (try? await withHardTimeout(seconds: Self.readTimeout) { AXRead.value(of: el) }) ?? nil
            return v.map(PasteMeasure.value) ?? .none
        case .none:
            return .none
        }
    }
}

/// Blocking Accessibility helpers. Never call these on the main actor; wrap
/// them in `withHardTimeout`.
enum AXRead {
    struct Snapshot: @unchecked Sendable {
        let element: AXUIElement
        let caret: String?
    }

    static func focusedElement() -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        _ = AXUIElementSetMessagingTimeout(systemWide, FocusContext.messagingTimeout)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else { return nil }
        let element = focusedRef as! AXUIElement
        _ = AXUIElementSetMessagingTimeout(element, FocusContext.messagingTimeout)
        return element
    }

    static func focusedElementAndCaret() -> Snapshot? {
        guard let element = focusedElement() else { return nil }
        return Snapshot(element: element, caret: characterBeforeCaret(in: element))
    }

    /// kAXNumberOfCharactersAttribute: a number, cheap, no text. Nil when
    /// the element does not support it.
    static func characterCount(of element: AXUIElement) -> Int? {
        _ = AXUIElementSetMessagingTimeout(element, FocusContext.messagingTimeout)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &ref) == .success,
              let number = ref as? NSNumber else { return nil }
        return number.intValue
    }

    static func value(of element: AXUIElement) -> String? {
        _ = AXUIElementSetMessagingTimeout(element, FocusContext.messagingTimeout)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    static func characterBeforeCaret(in element: AXUIElement) -> String? {
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rangeRef, CFGetTypeID(rangeRef) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(rangeRef as! AXValue, .cfRange, &range), range.location > 0 else { return nil }
        var priorRange = CFRange(location: range.location - 1, length: 1)
        guard let priorRangeValue = AXValueCreate(.cfRange, &priorRange) else { return nil }
        var stringRef: CFTypeRef?
        let err = AXUIElementCopyParameterizedAttributeValue(
            element, kAXStringForRangeParameterizedAttribute as CFString, priorRangeValue, &stringRef
        )
        guard err == .success, let string = stringRef as? String, !string.isEmpty else { return nil }
        return string
    }

    /// One attempt to put focus back: bring the app forward, raise the
    /// element's window, focus the element.
    static func restoreFocus(pid: pid_t, element: AXUIElement?) {
        let app = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(app, FocusContext.messagingTimeout)
        _ = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        guard let element else { return }
        _ = AXUIElementSetMessagingTimeout(element, FocusContext.messagingTimeout)
        var windowRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &windowRef) == .success,
           let windowRef, CFGetTypeID(windowRef) == AXUIElementGetTypeID() {
            let window = windowRef as! AXUIElement
            _ = AXUIElementSetMessagingTimeout(window, FocusContext.messagingTimeout)
            _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            _ = AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        }
        _ = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    }
}

/// Getting the frozen target app back before the paste. Pure driver so the
/// order and the limits are testable.
///
/// `isOnTarget` means only "the target app is frontmost". When it already
/// is, nothing else happens: no Accessibility reads or writes at all, so the
/// person's caret is never moved (element identity is unreliable in web and
/// Electron views, and setting focus on a live field can move the caret).
/// When another app is in front, `attempt` brings the target back (activate
/// the app, then put focus on the frozen element), up to 3 tries 25 ms apart.
enum FocusRestore {
    static let tries = 3
    static let gapMs = 25

    enum Result: Equatable {
        case alreadyThere
        case restored
        case failed

        var isOnTarget: Bool { self != .failed }
    }

    static func run(isOnTarget: () async -> Bool,
                    attempt: () async -> Void,
                    sleepMs: (Int) async -> Void) async -> Result {
        if await isOnTarget() { return .alreadyThere }
        for _ in 0..<tries {
            await attempt()
            await sleepMs(gapMs)
            if await isOnTarget() { return .restored }
        }
        return .failed
    }
}

/// Did the paste land? The focused field's value is read at 150 ms and at
/// 500 ms after the paste and compared with what it held at key-up.
enum PasteCheck {
    static let firstReadMs = 150
    static let secondReadMs = 500

    enum Outcome: String, Equatable {
        case landed
        case notLanded = "not_landed"
        case unknown
    }

    /// `before` and `reads` are the field's measure (character count, or
    /// text where the app has no count) at key-up and after the paste, in
    /// order; nil means it could not be read. `clipboardRead` is whether the
    /// target asked for our clipboard item: an app that read it did receive
    /// the paste, even if its field does not show it yet (web views update
    /// late), so that can only be landed or unknown, never not_landed.
    /// Saying "Didn't paste" there would invite a second ⌘V and a doubled
    /// dictation. With nothing to measure (terminals, unreadable fields) the
    /// clipboard read is the only evidence: landed if it happened, else
    /// unknown.
    static func outcome<T: Equatable>(before: T?, reads: [T?], clipboardRead: Bool) -> Outcome {
        guard let before else { return clipboardRead ? .landed : .unknown }
        if reads.contains(where: { $0 != nil && $0 != before }) { return .landed }
        if !reads.isEmpty, reads.allSatisfy({ $0 == before }), !clipboardRead { return .notLanded }
        return .unknown
    }

    /// The first read decides early when it already shows a change.
    static func needsSecondRead<T: Equatable>(before: T?, first: T?) -> Bool {
        guard let before else { return false }
        return first == nil || first == before
    }
}

/// When to put the person's own clipboard back.
enum ClipboardRestore {
    static let afterReadSeconds: TimeInterval = 0.5
    static let withoutReadSeconds: TimeInterval = 1.0

    static func deadline(postedAt: Date, readAt: Date?) -> Date {
        if let readAt { return readAt.addingTimeInterval(afterReadSeconds) }
        return postedAt.addingTimeInterval(withoutReadSeconds)
    }

    /// Restore only if the clipboard still holds our item: anything the
    /// person copied in between wins.
    static func shouldRestore(currentChangeCount: Int, ourChangeCount: Int, keepOurs: Bool) -> Bool {
        !keepOurs && currentChangeCount == ourChangeCount
    }
}

/// Everything on the clipboard, every item and every type, so a dictation
/// gives back an image, a file or rich text exactly as it found it.
struct ClipboardSnapshot: @unchecked Sendable {
    struct Item: Equatable {
        var entries: [(type: NSPasteboard.PasteboardType, data: Data)]
        static func == (a: Item, b: Item) -> Bool {
            a.entries.map(\.type) == b.entries.map(\.type) && a.entries.map(\.data) == b.entries.map(\.data)
        }
    }

    let items: [Item]
    let changeCount: Int

    /// Reads every type of every item. Can be slow (a large image, or an
    /// app such as Excel that promises many formats and renders each one on
    /// request), so the app runs it off the main actor (see ClipboardSave).
    /// Returns nil if the clipboard changed while it was being read.
    static func capture(_ pasteboard: NSPasteboard = .general) -> ClipboardSnapshot? {
        let before = pasteboard.changeCount
        let items = (pasteboard.pasteboardItems ?? []).map { item in
            Item(entries: item.types.compactMap { type in item.data(forType: type).map { (type, $0) } })
        }
        guard pasteboard.changeCount == before else { return nil }
        return ClipboardSnapshot(items: items, changeCount: before)
    }

    @MainActor
    func restore(to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        let restored: [NSPasteboardItem] = items.compactMap { item in
            guard !item.entries.isEmpty else { return nil }
            let out = NSPasteboardItem()
            for entry in item.entries { out.setData(entry.data, forType: entry.type) }
            return out
        }
        if !restored.isEmpty { pasteboard.writeObjects(restored) }
    }
}

/// The person's clipboard, saved at key-up without ever holding up the
/// paste. The change count and the plain string are read on the main actor
/// (cheap, as before December 2026). The full all-types snapshot is read in
/// a detached task with a 0.25 s limit.
///
/// Reading NSPasteboard off the main thread is acceptable here: reads go to
/// the pasteboard server and AppKit does not require the main thread for
/// them, this task never writes, and a read that overlaps a change (ours at
/// paste time or the person's) is caught by the change count check in
/// `ClipboardSnapshot.capture` and thrown away.
final class ClipboardSave: @unchecked Sendable {
    static let fullCaptureLimit: Double = 0.25

    let changeCount: Int
    let string: String?
    private let lock = NSLock()
    private var _full: ClipboardSnapshot?

    init(changeCount: Int, string: String?) {
        self.changeCount = changeCount
        self.string = string
    }

    /// The full snapshot if it finished in time. Never waits.
    var full: ClipboardSnapshot? { lock.lock(); defer { lock.unlock() }; return _full }

    fileprivate func setFull(_ snapshot: ClipboardSnapshot) {
        lock.lock(); _full = snapshot; lock.unlock()
    }

    @MainActor
    static func begin(_ pasteboard: NSPasteboard = .general) -> ClipboardSave {
        let save = ClipboardSave(changeCount: pasteboard.changeCount, string: pasteboard.string(forType: .string))
        nonisolated(unsafe) let pb = pasteboard
        Task.detached(priority: .userInitiated) {
            // A capture that runs past the limit is dropped even if it
            // finishes later: the string-only restore covers it.
            if let snapshot = try? await withHardTimeout(seconds: fullCaptureLimit, { ClipboardSnapshot.capture(pb) }) {
                save.setFull(snapshot)
            }
        }
        return save
    }
}

/// What goes back on the clipboard after the paste.
enum ClipboardRestoreSource: Equatable {
    /// Every item and type, from the full snapshot.
    case full
    /// The plain string saved at key-up (the snapshot was not ready).
    case keyUpString
    /// Something was copied after key-up: the plain string on the clipboard
    /// at paste time.
    case currentString

    /// Pure: which saved copy to put back.
    static func choose(keyUpChangeCount: Int, fullSnapshotChangeCount: Int?, changeCountAtPaste: Int) -> ClipboardRestoreSource {
        guard changeCountAtPaste == keyUpChangeCount else { return .currentString }
        if fullSnapshotChangeCount == changeCountAtPaste { return .full }
        return .keyUpString
    }
}

/// Marks from nspasteboard.org: clipboard managers skip transient items and
/// do not show or store concealed ones, so a dictation does not end up in
/// someone's clipboard history.
enum PasteboardMarkers {
    static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
}

/// Supplies our text lazily so we can see the moment the target reads it.
final class PasteDataProvider: NSObject, NSPasteboardItemDataProvider {
    let text: String
    private let lock = NSLock()
    private var _readAt: Date?

    init(text: String) { self.text = text }

    var readAt: Date? { lock.lock(); defer { lock.unlock() }; return _readAt }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem,
                    provideDataForType type: NSPasteboard.PasteboardType) {
        item.setString(text, forType: type)
        lock.lock()
        if _readAt == nil { _readAt = Date() }
        lock.unlock()
    }

    func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {}
}

/// The key code that types "v" with ⌘ held on the current keyboard layout,
/// so ⌘V is a paste on AZERTY, Dvorak and the rest. Falls back to 9 (the V
/// position on US QWERTY).
enum PasteKey {
    static let fallback: CGKeyCode = 9

    /// Pure search: the fallback first if it already types "v", then every
    /// key code. `translate` gives the character a key code types with ⌘.
    static func keyCode(for character: String = "v", translate: (CGKeyCode) -> String?) -> CGKeyCode {
        if translate(fallback)?.lowercased() == character { return fallback }
        for code in CGKeyCode(0)..<CGKeyCode(128) where translate(code)?.lowercased() == character {
            return code
        }
        return fallback
    }

    @MainActor
    static func current() -> CGKeyCode {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return fallback
        }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        return data.withUnsafeBytes { buffer -> CGKeyCode in
            guard let base = buffer.baseAddress else { return fallback }
            let layout = base.assumingMemoryBound(to: UCKeyboardLayout.self)
            return keyCode { code in
                var deadKeyState: UInt32 = 0
                var length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                // ⌘ held: layouts such as "Dvorak - QWERTY ⌘" switch to QWERTY
                // for shortcuts, and this asks the same question the target
                // app's menu will.
                let modifiers = UInt32((cmdKey >> 8) & 0xFF)
                let status = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), modifiers,
                                            UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit),
                                            &deadKeyState, chars.count, &length, &chars)
                guard status == noErr, length > 0 else { return nil }
                return String(utf16CodeUnits: chars, count: length)
            }
        }
    }
}
