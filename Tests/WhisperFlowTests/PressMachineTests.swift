import XCTest
import AppKit
@testable import WhisperFlow

final class PressMachineTests: XCTestCase {
    typealias A = PressMachine.Action

    // MARK: Hold

    func testHoldStartsOnKeyDownConfirmsAfterDebounceFinishesOnRelease() {
        var m = PressMachine(key: .rightOption, style: .hold)
        XCTAssertEqual(m.keyDown(at: 0, commandHeld: false), [.press, .scheduleDebounce])
        XCTAssertEqual(m.debounceFired(), [.start])
        XCTAssertEqual(m.ending, .release)
        XCTAssertEqual(m.keyUp(at: 2), [.finish])
        XCTAssertTrue(m.isIdle)
    }

    func testHoldTapInsideDebounceIsDroppedSilently() {
        var m = PressMachine(key: .rightOption, style: .hold)
        _ = m.keyDown(at: 0, commandHeld: false)
        XCTAssertEqual(m.keyUp(at: 0.08), [.cancel])
        XCTAssertEqual(m.debounceFired(), [], "a late debounce after the release does nothing")
        XCTAssertTrue(m.isIdle)
    }

    func testAnotherKeyWhileHeldCancelsAndTheReleaseDoesNothing() {
        var m = PressMachine(key: .leftOption, style: .hold)
        _ = m.keyDown(at: 0, commandHeld: false)
        XCTAssertEqual(m.otherKeyDown(at: 0.3, isEscape: false), [.cancel])   // Option+e for é
        XCTAssertEqual(m.debounceFired(), [])
        XCTAssertEqual(m.keyUp(at: 0.5), [])
        XCTAssertTrue(m.isIdle)

        _ = m.keyDown(at: 1, commandHeld: false)
        _ = m.debounceFired()
        XCTAssertEqual(m.otherKeyDown(at: 1.3, isEscape: false), [.cancel], "also after the pill is up")
        XCTAssertEqual(m.keyUp(at: 3), [])
    }

    func testStrayKeyAfterOneSecondDoesNotDestroyTheDictation() {
        for style in [PressStyle.hold, .both] {
            var m = PressMachine(style: style)
            _ = m.keyDown(at: 10, commandHeld: false)
            _ = m.debounceFired()
            XCTAssertEqual(m.otherKeyDown(at: 11.0, isEscape: false), [], "\(style): at 1.0 s it is a stray key")
            XCTAssertEqual(m.otherKeyDown(at: 15, isEscape: false), [])
            XCTAssertEqual(m.keyUp(at: 16), [.finish], "\(style): the dictation carries on")

            var n = PressMachine(style: style)
            _ = n.keyDown(at: 10, commandHeld: false)
            _ = n.debounceFired()
            XCTAssertEqual(n.otherKeyDown(at: 10.99, isEscape: false), [.cancel], "\(style): inside the window it is a shortcut")
            XCTAssertEqual(n.keyUp(at: 12), [])

            var e = PressMachine(style: style)
            _ = e.keyDown(at: 10, commandHeld: false)
            _ = e.debounceFired()
            XCTAssertEqual(e.otherKeyDown(at: 40, isEscape: true), [.cancel], "\(style): escape cancels at any time")
        }
        XCTAssertEqual(PressMachine.interruptWindow, 1.0)
        XCTAssertTrue(PressMachine.isShortcut(keyDownAt: 0, otherKeyAt: 0.999))
        XCTAssertFalse(PressMachine.isShortcut(keyDownAt: 0, otherKeyAt: 1.0))
    }

    func testToggleFirstPressCancelsWhateverTheTime() {
        var m = PressMachine(style: .toggle)
        _ = m.keyDown(at: 0, commandHeld: false)
        XCTAssertEqual(m.otherKeyDown(at: 5, isEscape: false), [.cancel])
    }

    func testEscapeCancelsAHold() {
        var m = PressMachine(style: .hold)
        _ = m.keyDown(at: 0, commandHeld: false)
        _ = m.debounceFired()
        XCTAssertEqual(m.otherKeyDown(at: 0.3, isEscape: true), [.cancel])
    }

    func testCommandChordIsHandsFree() {
        var m = PressMachine(key: .rightOption, style: .hold)
        XCTAssertEqual(m.keyDown(at: 0, commandHeld: true), [.press, .start, .enterHandsFree])
        XCTAssertEqual(m.ending, .anyKey)
        XCTAssertEqual(m.keyUp(at: 1), [], "hands-free keeps going after release")
        XCTAssertEqual(m.otherKeyDown(at: 0.3, isEscape: false), [], "the event tap ends hands-free, not the monitor")
        m.handsFreeEnded()
        XCTAssertTrue(m.isIdle)
    }

    func testCommandJoiningMidHoldSwitchesToHandsFree() {
        var m = PressMachine(style: .hold)
        _ = m.keyDown(at: 0, commandHeld: false)
        XCTAssertEqual(m.commandJoined(), [.start, .enterHandsFree, .endingChanged])
        var n = PressMachine(style: .hold)
        _ = n.keyDown(at: 0, commandHeld: false)
        _ = n.debounceFired()
        XCTAssertEqual(n.commandJoined(), [.enterHandsFree, .endingChanged])
    }

    func testOnlyRightOptionHasTheCommandChord() {
        XCTAssertTrue(DictationKey.rightOption.allowsCommandChord)
        for key in DictationKey.allCases where key != .rightOption {
            XCTAssertFalse(key.allowsCommandChord)
            for style in PressStyle.allCases {
                var m = PressMachine(key: key, style: style)
                XCTAssertFalse(m.keyDown(at: 0, commandHeld: true).contains(.enterHandsFree), "\(key) \(style)")
                XCTAssertFalse(m.commandJoined().contains(.enterHandsFree), "\(key) \(style)")
                _ = m.debounceFired()
                XCTAssertFalse(m.commandJoined().contains(.enterHandsFree), "\(key) \(style)")
            }
        }
    }

    func testRightCommandHasNoChord() {
        var m = PressMachine(key: .rightCommand, style: .hold)
        XCTAssertFalse(DictationKey.rightCommand.allowsCommandChord)
        XCTAssertEqual(m.keyDown(at: 0, commandHeld: true), [.press, .scheduleDebounce])
        XCTAssertEqual(m.commandJoined(), [])
    }

    // MARK: Toggle

    func testTogglePressStartsAndNextPressFinishes() {
        var m = PressMachine(key: .fn, style: .toggle)
        XCTAssertEqual(m.keyDown(at: 0, commandHeld: false), [.press])
        XCTAssertEqual(m.keyUp(at: 0.05), [.start], "even a quick tap counts in Toggle")
        XCTAssertEqual(m.ending, .pressAgain(keyName: "Fn"))
        XCTAssertEqual(m.otherKeyDown(at: 0.3, isEscape: false), [], "typing does not end a toggle")
        XCTAssertEqual(m.keyDown(at: 5, commandHeld: false), [])
        XCTAssertEqual(m.keyUp(at: 5.1), [.finish])
        XCTAssertTrue(m.isIdle)
    }

    func testToggleInterruptedFirstPressIsDropped() {
        var m = PressMachine(style: .toggle)
        _ = m.keyDown(at: 0, commandHeld: false)
        XCTAssertEqual(m.otherKeyDown(at: 0.3, isEscape: false), [.cancel])
        XCTAssertEqual(m.keyUp(at: 0.2), [])
        XCTAssertTrue(m.isIdle)
    }

    func testToggleInterruptedSecondPressIsIgnored() {
        var m = PressMachine(style: .toggle)
        _ = m.keyDown(at: 0, commandHeld: false)
        _ = m.keyUp(at: 0.1)
        _ = m.keyDown(at: 3, commandHeld: false)
        XCTAssertEqual(m.otherKeyDown(at: 0.3, isEscape: false), [])
        XCTAssertEqual(m.keyUp(at: 3.2), [], "a shortcut does not finish the dictation")
        XCTAssertEqual(m.keyDown(at: 4, commandHeld: false), [])
        XCTAssertEqual(m.keyUp(at: 4.1), [.finish])
    }

    func testEscapeCancelsAToggle() {
        var m = PressMachine(style: .toggle)
        _ = m.keyDown(at: 0, commandHeld: false)
        _ = m.keyUp(at: 0.1)
        XCTAssertEqual(m.otherKeyDown(at: 0.3, isEscape: true), [.cancel])
        XCTAssertTrue(m.isIdle)
    }

    func testToggleIgnoresTheCommandChord() {
        var m = PressMachine(key: .rightOption, style: .toggle)
        XCTAssertEqual(m.keyDown(at: 0, commandHeld: true), [.press])
        XCTAssertEqual(m.commandJoined(), [])
    }

    // MARK: Both

    func testBothQuickTapToggles() {
        var m = PressMachine(style: .both)
        _ = m.keyDown(at: 0, commandHeld: false)
        XCTAssertEqual(m.keyUp(at: 0.1), [.start, .endingChanged], "under the debounce, still a toggle start")
        XCTAssertEqual(m.keyDown(at: 2, commandHeld: false), [])
        XCTAssertEqual(m.keyUp(at: 2.1), [.finish])
    }

    func testBothShortPressAfterConfirmTogglesAndLongPressHolds() {
        var m = PressMachine(style: .both)
        _ = m.keyDown(at: 0, commandHeld: false)
        _ = m.debounceFired()
        XCTAssertEqual(m.keyUp(at: 0.399), [.endingChanged])
        XCTAssertEqual(m.ending, .pressAgain(keyName: "Right Option"))
        _ = m.keyDown(at: 3, commandHeld: false)
        XCTAssertEqual(m.keyUp(at: 3.1), [.finish])

        var n = PressMachine(style: .both)
        _ = n.keyDown(at: 0, commandHeld: false)
        _ = n.debounceFired()
        XCTAssertEqual(n.keyUp(at: 0.4), [.finish])
        XCTAssertEqual(PressMachine.toggleThreshold, 0.4)
    }

    func testBothInterruptedPressIsDropped() {
        var m = PressMachine(style: .both)
        _ = m.keyDown(at: 0, commandHeld: false)
        XCTAssertEqual(m.otherKeyDown(at: 0.3, isEscape: false), [.cancel])
        XCTAssertEqual(m.keyUp(at: 0.1), [])
        XCTAssertTrue(m.isIdle)
    }

    func testResetGoesIdle() {
        var m = PressMachine(style: .toggle)
        _ = m.keyDown(at: 0, commandHeld: false)
        _ = m.keyUp(at: 0.1)
        m.reset()
        XCTAssertTrue(m.isIdle)
        XCTAssertEqual(m.keyDown(at: 1, commandHeld: false), [.press])
    }
}

final class DictationKeyTests: XCTestCase {
    func testDefaultsAndStoredValues() {
        let d = UserDefaults(suiteName: "DictationKeyTests-\(UUID().uuidString)")!
        XCTAssertEqual(DictationKey.current(d), .rightOption)
        XCTAssertEqual(PressStyle.current(d), .hold)
        d.set("fn", forKey: "dictationKey")
        d.set("both", forKey: "pressStyle")
        XCTAssertEqual(DictationKey.current(d), .fn)
        XCTAssertEqual(PressStyle.current(d), .both)
        d.set("nonsense", forKey: "dictationKey")
        XCTAssertEqual(DictationKey.current(d), .rightOption)
    }

    func testSideSpecificBitsKeepTheOtherSideOut() {
        let rightOption = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | 0x40)
        let leftOption = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | 0x20)
        XCTAssertTrue(DictationKey.rightOption.isDown(rightOption))
        XCTAssertFalse(DictationKey.rightOption.isDown(leftOption))
        XCTAssertTrue(DictationKey.leftOption.isDown(leftOption))
        XCTAssertFalse(DictationKey.leftOption.isDown(rightOption))
        XCTAssertTrue(DictationKey.rightCommand.isDown(NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | 0x10)))
        XCTAssertFalse(DictationKey.rightCommand.isDown(NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | 0x08)))
        XCTAssertTrue(DictationKey.rightControl.isDown(NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.control.rawValue | 0x2000)))
        XCTAssertTrue(DictationKey.fn.isDown(.function))
        XCTAssertEqual(DictationKey.allCases.map(\.keyCode), [61, 58, 54, 62, 63])
    }

    func testHelpTextNamesTheChosenKeyAndHasNoDashes() {
        for key in DictationKey.allCases {
            for style in PressStyle.allCases {
                let lines = KeyHelp.lines(key: key, style: style)
                XCTAssertTrue(lines.first!.title.contains(key.displayName))
                for line in lines {
                    XCTAssertFalse((line.title + line.detail).contains("\u{2014}"))
                    XCTAssertFalse((line.title + line.detail).contains("\u{2013}"))
                    if key != .rightOption {
                        XCTAssertFalse((line.title + line.detail).contains("Right Option"))
                    }
                }
            }
        }
        XCTAssertTrue(KeyHelp.lines(key: .rightOption, style: .hold).contains { $0.title == "Command and Right Option" })
        XCTAssertTrue(KeyHelp.lines(key: .rightOption, style: .both).contains { $0.title == "Command and Right Option" })
        for key in DictationKey.allCases where key != .rightOption {
            for style in PressStyle.allCases {
                XCTAssertFalse(KeyHelp.lines(key: key, style: style).contains { $0.title.hasPrefix("Command and") },
                               "\(key) \(style) must not offer the Command chord")
            }
            XCTAssertTrue(KeyHelp.lines(key: key, style: .hold).contains { $0.detail.contains("Toggle or Both") })
        }
    }

    func testUsageEntryWritesKeyAndStyle() throws {
        var extras = UsageLog.Extras()
        extras.key = DictationKey.leftOption.rawValue
        extras.pressStyle = PressStyle.both.rawValue
        let entry = UsageLog.makeEntry(mode: "hotkey", audioSeconds: 1, rawChars: 0, cleanedChars: 0,
                                       sttMs: 0, cleanupMs: 0, cleanupBackend: "-", extras: extras)
        let json = String(data: try JSONEncoder().encode(entry), encoding: .utf8)!
        XCTAssertTrue(json.contains("\"key\":\"left_option\""))
        XCTAssertTrue(json.contains("\"press_style\":\"both\""))
    }
}
