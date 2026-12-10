import Foundation
import AppKit

/// Which key starts a dictation. Settings > Dictation > Dictation key,
/// stored in UserDefaults `dictationKey`.
enum DictationKey: String, CaseIterable, Identifiable {
    case rightOption = "right_option"
    case leftOption = "left_option"
    case rightCommand = "right_command"
    case rightControl = "right_control"
    case fn

    static let defaultsKey = "dictationKey"
    var id: String { rawValue }

    static func current(_ defaults: UserDefaults = .standard) -> DictationKey {
        defaults.string(forKey: defaultsKey).flatMap(DictationKey.init(rawValue:)) ?? .rightOption
    }

    /// The name people see.
    var displayName: String {
        switch self {
        case .rightOption: return "Right Option"
        case .leftOption: return "Left Option"
        case .rightCommand: return "Right Command"
        case .rightControl: return "Right Control"
        case .fn: return "Fn"
        }
    }

    var keyCode: UInt16 {
        switch self {
        case .rightOption: return 61
        case .leftOption: return 58
        case .rightCommand: return 54
        case .rightControl: return 62
        case .fn: return 63
        }
    }

    /// True while this exact key is physically down. The side-specific bits
    /// (NX_DEVICE*KEYMASK) keep the other Option, Command or Control key from
    /// ever counting.
    func isDown(_ flags: NSEvent.ModifierFlags) -> Bool {
        let raw = flags.rawValue
        switch self {
        case .rightOption: return raw & 0x40 != 0     // NX_DEVICERALTKEYMASK
        case .leftOption: return raw & 0x20 != 0      // NX_DEVICELALTKEYMASK
        case .rightCommand: return raw & 0x10 != 0    // NX_DEVICERCMDKEYMASK
        case .rightControl: return raw & 0x2000 != 0  // NX_DEVICERCTLKEYMASK
        case .fn: return flags.contains(.function)
        }
    }

    /// ⌘ plus the key starts a hands-free dictation: Right Option only.
    /// With the others ⌘ + key + letter is an everyday shortcut (⌘⌥Esc,
    /// ⌘⌥V in Finder, ⌘⌥I for dev tools), and the hands-free event tap would
    /// swallow the letter. Right Command is ⌘ itself. For every other key,
    /// hands free is the Toggle or Both style.
    var allowsCommandChord: Bool { self == .rightOption }
}

/// How the key behaves. Stored in UserDefaults `pressStyle`.
enum PressStyle: String, CaseIterable, Identifiable {
    /// Talk while it is held; let go and the text goes in.
    case hold
    /// Press once to start, press again to finish.
    case toggle
    /// A quick press (under 400 ms) toggles; a longer one is hold to talk.
    case both

    static let defaultsKey = "pressStyle"
    var id: String { rawValue }

    static func current(_ defaults: UserDefaults = .standard) -> PressStyle {
        defaults.string(forKey: defaultsKey).flatMap(PressStyle.init(rawValue:)) ?? .hold
    }

    var displayName: String {
        switch self {
        case .hold: return "Hold"
        case .toggle: return "Toggle"
        case .both: return "Both"
        }
    }
}

/// What the person is told while listening, under an empty partial.
enum ListeningEnd: Equatable {
    /// Let go of the key to finish.
    case release
    /// Hands-free chord: any key finishes, escape cancels.
    case anyKey
    /// Toggle: press the key again to finish.
    case pressAgain(keyName: String)

    var hint: String {
        switch self {
        case .release: return "Listening…"
        case .anyKey: return "Listening… any key finishes, esc cancels"
        case .pressAgain(let key): return "Listening… press \(key) to finish, esc cancels"
        }
    }
}

/// The key's behaviour as a pure state machine, so every style is testable
/// without a keyboard. HotkeyManager feeds it events and carries out the
/// actions it returns.
struct PressMachine {
    static let debounce: TimeInterval = 0.150
    /// In Both, a press shorter than this toggles.
    static let toggleThreshold: TimeInterval = 0.400
    /// Another key this soon after the dictation key goes down means a
    /// shortcut, and the dictation is dropped. After it, stray keys are
    /// ignored and the dictation carries on.
    static let interruptWindow: TimeInterval = 1.0

    enum Action: Equatable {
        /// Start the microphone (key down; nothing shown yet).
        case press
        /// Call `debounceFired()` after `PressMachine.debounce`.
        case scheduleDebounce
        /// The press is real: show the pill.
        case start
        /// Stop and type the text.
        case finish
        /// Throw the dictation away silently: no pill, no sound, no paste,
        /// no usage row.
        case cancel
        /// Switch to the hands-free chord (any key finishes, through the
        /// event tap).
        case enterHandsFree
        /// The way this dictation ends has changed (pill hint).
        case endingChanged
    }

    enum State: Equatable {
        case idle
        /// Key down, inside the 150 ms debounce (Hold, Both).
        case pending(downAt: TimeInterval)
        /// Confirmed, key still down (Hold, Both).
        case holding(downAt: TimeInterval)
        /// Toggle: key down for the first press, not confirmed until it is let go.
        case arming
        /// Toggle or Both: recording with the key up; the next clean press ends it.
        case latched
        /// The finishing press of a latched dictation is down.
        case latchedPress(interrupted: Bool)
        /// The hands-free chord: the event tap ends it.
        case handsFree
        /// A press was interrupted and thrown away; wait for the key to come up.
        case ignoringUntilUp
    }

    var key: DictationKey
    var style: PressStyle
    private(set) var state: State = .idle

    init(key: DictationKey = .rightOption, style: PressStyle = .hold) {
        self.key = key
        self.style = style
    }

    var isIdle: Bool { state == .idle }

    var ending: ListeningEnd {
        switch state {
        case .handsFree: return .anyKey
        case .latched, .latchedPress, .arming: return .pressAgain(keyName: key.displayName)
        default: return style == .toggle ? .pressAgain(keyName: key.displayName) : .release
        }
    }

    private var chordAllowed: Bool { key.allowsCommandChord && style != .toggle }

    mutating func keyDown(at time: TimeInterval, commandHeld: Bool) -> [Action] {
        switch state {
        case .idle:
            if commandHeld && chordAllowed {
                state = .handsFree
                return [.press, .start, .enterHandsFree]
            }
            switch style {
            case .hold, .both:
                state = .pending(downAt: time)
                return [.press, .scheduleDebounce]
            case .toggle:
                state = .arming
                return [.press]
            }
        case .latched:
            state = .latchedPress(interrupted: false)
            return []
        default:
            return []
        }
    }

    mutating func debounceFired() -> [Action] {
        guard case .pending(let downAt) = state else { return [] }
        state = .holding(downAt: downAt)
        return [.start]
    }

    mutating func keyUp(at time: TimeInterval) -> [Action] {
        switch state {
        case .pending:
            if style == .both {
                // A quick tap in Both starts a toggled dictation.
                state = .latched
                return [.start, .endingChanged]
            }
            state = .idle
            return [.cancel]
        case .holding(let downAt):
            if style == .both && time - downAt < Self.toggleThreshold {
                state = .latched
                return [.endingChanged]
            }
            state = .idle
            return [.finish]
        case .arming:
            state = .latched
            return [.start]
        case .latchedPress(let interrupted):
            if interrupted {
                state = .latched
                return []
            }
            state = .idle
            return [.finish]
        case .ignoringUntilUp:
            state = .idle
            return []
        case .idle, .latched, .handsFree:
            return []
        }
    }

    /// True when another key at `time` means the dictation key was part of
    /// a shortcut: it came within `interruptWindow` of the key going down.
    static func isShortcut(keyDownAt: TimeInterval, otherKeyAt: TimeInterval) -> Bool {
        otherKeyAt - keyDownAt < interruptWindow
    }

    /// Any other key went down (an NSEvent keyDown monitor, so it is seen,
    /// never swallowed or changed). `time` is the event's timestamp, the
    /// same clock as `keyDown(at:)`.
    mutating func otherKeyDown(at time: TimeInterval, isEscape: Bool) -> [Action] {
        switch state {
        case .pending(let downAt), .holding(let downAt):
            // Soon after the key went down: it was a modifier in a shortcut,
            // not a dictation. Later, the person has been talking for a
            // while; a stray key must not throw that away. Escape always
            // cancels.
            guard isEscape || Self.isShortcut(keyDownAt: downAt, otherKeyAt: time) else { return [] }
            state = .ignoringUntilUp
            return [.cancel]
        case .arming:
            // Toggle's first press is still down and nothing is confirmed.
            state = .ignoringUntilUp
            return [.cancel]
        case .latched:
            if isEscape {
                state = .idle
                return [.cancel]
            }
            return []
        case .latchedPress:
            if isEscape {
                state = .ignoringUntilUp
                return [.cancel]
            }
            state = .latchedPress(interrupted: true)
            return []
        case .idle, .handsFree, .ignoringUntilUp:
            return []
        }
    }

    /// ⌘ went down while the dictation key is held.
    mutating func commandJoined() -> [Action] {
        guard chordAllowed else { return [] }
        switch state {
        case .pending:
            state = .handsFree
            return [.start, .enterHandsFree, .endingChanged]
        case .holding:
            state = .handsFree
            return [.enterHandsFree, .endingChanged]
        default:
            return []
        }
    }

    /// The event tap finished or cancelled the hands-free dictation.
    mutating func handsFreeEnded() {
        if state == .handsFree { state = .idle }
    }

    mutating func reset() {
        state = .idle
    }
}

/// The lines Settings and the menu show about the keys, naming the key the
/// person chose.
enum KeyHelp {
    static func lines(key: DictationKey, style: PressStyle) -> [(title: String, detail: String)] {
        let name = key.displayName
        var out: [(String, String)] = []
        switch style {
        case .hold:
            out.append(("Hold \(name)", "Talk while you hold it. Let go and the text is typed where the cursor is."))
        case .toggle:
            out.append(("Press \(name)", "Press once to start and again to finish. Escape throws it away."))
        case .both:
            out.append(("Tap or hold \(name)", "A quick press starts it and the next press finishes it. Hold it longer to talk while you hold it."))
        }
        if key.allowsCommandChord && style != .toggle {
            out.append(("Command and \(name)", "Hands free. Any key finishes it, escape throws it away."))
        } else if style == .hold {
            out.append(("Hands free", "With \(name), hands free is the Toggle or Both style. Command and \(name) is left for your own shortcuts."))
        }
        out.append(("Pressed with another key", "If another key goes down within a second of \(name), it is a shortcut: it works as normal and nothing is recorded. After that, a stray key is ignored and the dictation carries on."))
        return out
    }
}
