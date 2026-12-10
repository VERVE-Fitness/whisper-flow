import Foundation
import AppKit
import os

private let hkLog = Logger(subsystem: "com.niallwogan.whisperflow", category: "hotkeys")

/// The dictation key, in the style the person chose (Settings > Dictation):
///
/// - **Hold** (default): listens while the key is held, stops the instant it
///   is released.
/// - **Toggle**: press once to start, press again to finish.
/// - **Both**: a press under 400 ms toggles, a longer one is hold to talk.
/// - **Hands-free chord** (Hold and Both, Right Option only):
///   ⌘ + the key keeps listening after both are let go; any later key press
///   finishes it, Escape discards it. ⌘ can also join mid-dictation.
///
/// A press only counts when the key is pressed alone. If any other key goes
/// down within 1 s of it (a shortcut), the dictation is dropped without a
/// trace; later stray keys are ignored. Either way the key passes through
/// untouched (NSEvent monitors only watch; the event tap
/// exists only for the hands-free chord). Escape cancels in every style.
///
/// The key is identified by key code AND its side-specific modifier bit, so
/// the other Option, Command or Control key is never touched. The state
/// machine itself is `PressMachine`. Requires Accessibility trust; AppState
/// only calls `install()` once trust is granted.
@MainActor
final class HotkeyManager {
    private static let leftCommandKeyCode: UInt16 = 55
    private static let rightCommandKeyCode: UInt16 = 54
    private static let escapeKeyCode: Int64 = 53

    /// Called the instant the key goes down: the microphone starts here so
    /// the first word is never clipped. Nothing is shown or heard until
    /// `onStart` confirms the press; `onCancel` throws it away silently.
    var onPress: (() -> Void)?
    /// Kept for AppState's wiring; the machine now reports a throw-away as
    /// `onCancel` whether or not the press was confirmed.
    var onDiscard: (() -> Void)?
    /// Called exactly once when a dictation is confirmed. Always preceded by
    /// `onPress`.
    var onStart: (() -> Void)?
    /// The dictation ends and should be inserted.
    var onFinish: (() -> Void)?
    /// The dictation is thrown away: Escape, or another key pressed with the
    /// dictation key. No paste, no sound, no usage row.
    var onCancel: (() -> Void)?
    /// How the dictation ends has changed (hands-free, or a Both tap became a
    /// toggle), so the pill's hint changes.
    var onHandsFree: (() -> Void)?

    private var machine = PressMachine(key: DictationKey.current(), style: PressStyle.current())

    /// True while the current dictation ends on a key press rather than on
    /// release.
    var isHandsFree: Bool { machine.state == .handsFree }
    var listeningEnd: ListeningEnd { machine.ending }
    var currentKey: DictationKey { machine.key }
    var currentStyle: PressStyle { machine.style }

    private var globalFlagsMonitor: Any?
    private var localFlagsMonitor: Any?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var isInstalled = false

    private var downAt: Date?
    private var debounceWorkItem: DispatchWorkItem?
    /// The global and local monitors are meant to be mutually exclusive
    /// (global fires when another app is frontmost, local when we are), but
    /// AppKit can hand the SAME physical key event to both -- each delivery
    /// independently reads the state machine as "recording" and calls
    /// onFinish, producing two full stop-clean-insert cycles for one key
    /// release (observed 2026-07-08: "which type of site..." typed twice,
    /// both log entries carrying identical audio_seconds/rms -- same captured
    /// buffer, processed twice). NSEvent.timestamp reflects the underlying
    /// hardware event, so a duplicate delivery of the same physical event
    /// carries the identical timestamp, unlike a real second key press.
    private var lastHandledFlagsTimestamp: TimeInterval?
    private var lastHandledKeyTimestamp: TimeInterval?

    private var eventTap: CFMachPort?
    private var eventTapSource: CFRunLoopSource?
    private var drainKeyCode: Int64?

    func install() {
        guard !isInstalled else { return }
        isInstalled = true

        let flags: (NSEvent) -> Void = { [weak self] event in self?.handleFlagsChanged(event) }
        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { flags($0) }
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            flags(event)
            return event
        }
        // Watches only: these monitors cannot swallow or change a key.
        let keys: (NSEvent) -> Void = { [weak self] event in self?.handleKeyDown(event) }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { keys($0) }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            keys(event)
            return event
        }
        hkLog.info("key monitors installed (global: \(self.globalFlagsMonitor != nil))")
    }

    /// Force back to idle and tear down the event tap, regardless of current
    /// state. Called by AppState if a dictation errors out from underneath a
    /// hands-free session, so a stuck tap never keeps swallowing keystrokes.
    func reset() {
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        teardownEventTap()
        machine.reset()
    }

    func uninstall() {
        for monitor in [globalFlagsMonitor, localFlagsMonitor, globalKeyMonitor, localKeyMonitor] {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
        globalFlagsMonitor = nil
        localFlagsMonitor = nil
        globalKeyMonitor = nil
        localKeyMonitor = nil
        reset()
        isInstalled = false
    }

    // MARK: - Events in

    private func handleFlagsChanged(_ event: NSEvent) {
        // Drop a redundant delivery of the identical physical event (see
        // lastHandledFlagsTimestamp's doc comment).
        guard event.timestamp != lastHandledFlagsTimestamp else {
            hkLog.info("suppressed duplicate flagsChanged delivery (same hardware timestamp)")
            return
        }
        lastHandledFlagsTimestamp = event.timestamp

        // A change of key or style in Settings applies from the next press.
        if machine.isIdle {
            machine.key = DictationKey.current()
            machine.style = PressStyle.current()
        }
        let key = machine.key
        let flags = event.modifierFlags
        let keyDown = key.isDown(flags)

        if event.keyCode == key.keyCode {
            if keyDown {
                downAt = Date()
                let commandHeld = key.allowsCommandChord && flags.contains(.command)
                perform(machine.keyDown(at: event.timestamp, commandHeld: commandHeld))
            } else {
                if case .holding = machine.state {
                    let heldFor = downAt.map { Date().timeIntervalSince($0) }
                    hkLog.info("key up after \(heldFor.map { String(format: "%.2f", $0) } ?? "?")s held")
                }
                perform(machine.keyUp(at: event.timestamp))
            }
        } else if event.keyCode == Self.leftCommandKeyCode || event.keyCode == Self.rightCommandKeyCode {
            if flags.contains(.command) && keyDown {
                perform(machine.commandJoined())
            }
        }
    }

    private func handleKeyDown(_ event: NSEvent) {
        guard event.timestamp != lastHandledKeyTimestamp else { return }
        lastHandledKeyTimestamp = event.timestamp
        perform(machine.otherKeyDown(at: event.timestamp, isEscape: Int64(event.keyCode) == Self.escapeKeyCode))
    }

    // MARK: - Actions out

    private func perform(_ actions: [PressMachine.Action]) {
        for action in actions {
            switch action {
            case .press:
                onPress?()
            case .scheduleDebounce:
                debounceWorkItem?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.perform(self.machine.debounceFired())
                }
                debounceWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + PressMachine.debounce, execute: work)
            case .start:
                debounceWorkItem?.cancel()
                debounceWorkItem = nil
                hkLog.info("dictation start (\(self.machine.style.rawValue, privacy: .public))")
                onStart?()
            case .finish:
                hkLog.info("dictation finish")
                onFinish?()
            case .cancel:
                debounceWorkItem?.cancel()
                debounceWorkItem = nil
                hkLog.info("dictation dropped (tap, interrupted press or esc)")
                onCancel?()
            case .enterHandsFree:
                // AppState may have refused the press (reset() already ran).
                if machine.state == .handsFree { setupEventTap() }
            case .endingChanged:
                onHandsFree?()
            }
        }
    }

    // MARK: - Any-key-finish / Escape-cancel while hands-free

    private func setupEventTap() {
        guard eventTap == nil else { return }
        drainKeyCode = nil

        let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue)
                 | (CGEventMask(1) << CGEventType.keyUp.rawValue)

        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let manager = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()
            return MainActor.assumeIsolated {
                manager.handleTapEvent(type: type, event: event)
            }
        }

        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                          place: .headInsertEventTap,
                                          options: .defaultTap,
                                          eventsOfInterest: mask,
                                          callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque())
        else {
            // Tap creation failed (permission edge). Hands-free dictation can
            // still be finished by clicking the pill.
            return
        }

        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        eventTapSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func teardownEventTap() {
        drainKeyCode = nil
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source = eventTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        eventTap = nil
        eventTapSource = nil
    }

    private func handleTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)

        case .keyDown:
            guard machine.state == .handsFree else { return Unmanaged.passUnretained(event) }
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            machine.handsFreeEnded()
            drainKeyCode = keyCode
            if keyCode == Self.escapeKeyCode {
                hkLog.info("hands-free cancel (esc)")
                onCancel?()
            } else {
                hkLog.info("hands-free finish (key)")
                onFinish?()
            }
            return nil

        case .keyUp:
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            if let drain = drainKeyCode, drain == keyCode {
                drainKeyCode = nil
                teardownEventTap()
                return nil
            }
            return Unmanaged.passUnretained(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }
}
