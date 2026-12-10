import XCTest
import AppKit
@testable import WhisperFlow

final class PillFeedbackTests: XCTestCase {
    func testHoldStyleDoesNotPromiseAnyKeyFinishes() {
        XCTAssertEqual(PillState.listeningHint(.release), "Listening…")
        XCTAssertTrue(PillState.listeningHint(.anyKey).contains("any key finishes"))
        XCTAssertTrue(PillState.listeningHint(.anyKey).contains("esc cancels"))
        XCTAssertEqual(PillState.listeningHint(.pressAgain(keyName: "Fn")), "Listening… press Fn to finish, esc cancels")
        XCTAssertFalse(PillState.listeningHint(.pressAgain(keyName: "Fn")).contains("any key"))
        for hint in [ListeningEnd.release, .anyKey, .pressAgain(keyName: "Right Option")].map(PillState.listeningHint) {
            XCTAssertFalse(hint.contains("\u{2014}") || hint.contains("\u{2013}"), "no dashes in UI text")
        }
        XCTAssertEqual(PillState.listening(partial: ""), PillState.listening(partial: "", ending: .release))
    }

    func testPillLeavesQuicklyAfterAPasteAndKeepsFailureTiming() {
        XCTAssertEqual(PillState.inserted.autoHideSeconds, 0.3)
        XCTAssertLessThanOrEqual(PillState.inserted.autoHideSeconds, 0.3)
        XCTAssertEqual(PillState.failed("x").autoHideSeconds, 3.5)
        XCTAssertEqual(PillState.pasteNotLanded.autoHideSeconds, 4.0)
        XCTAssertEqual(PillTiming.workingAfter, 0.25)
    }

    func testLevelMeterScale() {
        XCTAssertEqual(LevelMeter.height(rms: 0), 0)
        XCTAssertEqual(LevelMeter.height(rms: 0.0001), 0)          // -80 dB, below the floor
        XCTAssertEqual(LevelMeter.height(rms: 1), 1)               // 0 dB, above the ceiling
        let speech = LevelMeter.height(rms: 0.02)                  // about -34 dB
        XCTAssertGreaterThan(speech, 0.3)
        XCTAssertLessThan(speech, 0.7)
        XCTAssertLessThan(LevelMeter.height(rms: 0.005), LevelMeter.height(rms: 0.05))
        XCTAssertEqual(LevelMeter.rate, 20)
    }

    @MainActor
    func testLevelModelScrollsNewestToTheRight() {
        let model = PillLevelModel()
        XCTAssertEqual(model.bars.count, PillLevelModel.barCount)
        model.push(rms: 1)
        XCTAssertEqual(model.bars.last, 1)
        XCTAssertEqual(model.bars.first, 0)
        model.push(rms: 0)
        XCTAssertEqual(model.bars[PillLevelModel.barCount - 2], 1)
        model.reset()
        XCTAssertTrue(model.bars.allSatisfy { $0 == 0 })
    }

    @MainActor
    func testSoundsAreOnByDefault() {
        let defaults = UserDefaults(suiteName: "PillFeedbackTests-\(UUID().uuidString)")!
        XCTAssertTrue(DictationSounds.isEnabled(defaults))
        DictationSounds.setEnabled(false, defaults)
        XCTAssertFalse(DictationSounds.isEnabled(defaults))
        XCTAssertNotNil(NSSound(named: NSSound.Name(DictationSounds.startName)))
        XCTAssertNotNil(NSSound(named: NSSound.Name(DictationSounds.stopName)))
    }
}
