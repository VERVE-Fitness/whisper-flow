import XCTest
import CoreAudio
@testable import WhisperFlow

/// Group 1 of the December 2026 dictation work: the microphone starts on
/// key-down from an engine prepared while idle.
final class StartAtOnceTests: XCTestCase {
    func testPreparedEngineKeyNamesDeviceAndMode() {
        XCTAssertEqual(PreparedEngine.key(deviceUID: "BuiltIn", followsSystemDefault: false), "BuiltIn|pinned")
        XCTAssertEqual(PreparedEngine.key(deviceUID: "BuiltIn", followsSystemDefault: true), "BuiltIn|default")
    }

    func testPreparedEngineIsUsedOnlyForTheSameDeviceAndMode() {
        let pinned = PreparedEngine.key(deviceUID: "BuiltIn", followsSystemDefault: false)
        XCTAssertTrue(PreparedEngine.canUse(preparedKey: pinned, currentKey: pinned))
        // Lid shut since it was prepared: built-in resolves to the default.
        XCTAssertFalse(PreparedEngine.canUse(preparedKey: pinned,
                                             currentKey: PreparedEngine.key(deviceUID: "AirPods", followsSystemDefault: true)))
        // Another microphone picked in Settings.
        XCTAssertFalse(PreparedEngine.canUse(preparedKey: pinned,
                                             currentKey: PreparedEngine.key(deviceUID: "USB", followsSystemDefault: false)))
        XCTAssertFalse(PreparedEngine.canUse(preparedKey: nil, currentKey: pinned))
        XCTAssertFalse(PreparedEngine.canUse(preparedKey: pinned, currentKey: nil))
    }

    func testRebuildBudgetAllowsThreeInFiveSeconds() {
        var budget = RebuildBudget(maxAttempts: 3, window: 5)
        let t0 = Date()
        XCTAssertTrue(budget.claim(now: t0))
        XCTAssertTrue(budget.claim(now: t0.addingTimeInterval(1)))
        XCTAssertTrue(budget.claim(now: t0.addingTimeInterval(2)))
        XCTAssertFalse(budget.claim(now: t0.addingTimeInterval(3)))
        // The first claim has aged out.
        XCTAssertTrue(budget.claim(now: t0.addingTimeInterval(5.1)))
        XCTAssertFalse(budget.claim(now: t0.addingTimeInterval(5.2)))
    }

    func testStartMsIsKeyDownToFirstBuffer() {
        let down = Date()
        XCTAssertEqual(DictationTiming.startMs(keyDownAt: down, firstBufferAt: down.addingTimeInterval(0.042)), 42)
        XCTAssertNil(DictationTiming.startMs(keyDownAt: down, firstBufferAt: nil))
        XCTAssertNil(DictationTiming.startMs(keyDownAt: nil, firstBufferAt: down))
        // Never negative, even with a clock oddity.
        XCTAssertEqual(DictationTiming.startMs(keyDownAt: down, firstBufferAt: down.addingTimeInterval(-0.01)), 0)
    }

    func testStreamGateOpensOnce() {
        let gate = StreamGate()
        XCTAssertFalse(gate.isOpen)
        gate.open()
        XCTAssertTrue(gate.isOpen)
        gate.open()
        XCTAssertTrue(gate.isOpen)
    }

    func testUsageEntryWritesStartMsOnlyWhenKnown() throws {
        var extras = UsageLog.Extras()
        extras.startMs = 37
        let entry = UsageLog.makeEntry(mode: "hotkey", audioSeconds: 1, rawChars: 0, cleanedChars: 0,
                                       sttMs: 0, cleanupMs: 0, cleanupBackend: "-", extras: extras)
        let silent = UsageLog.makeEntry(mode: "hotkey", audioSeconds: 1, rawChars: 0, cleanedChars: 0,
                                        sttMs: 0, cleanupMs: 0, cleanupBackend: "-")
        XCTAssertFalse(String(data: try JSONEncoder().encode(silent), encoding: .utf8)!.contains("start_ms"))
        let json = String(data: try JSONEncoder().encode(entry), encoding: .utf8)!
        XCTAssertTrue(json.contains("\"start_ms\":37"))
    }
}

final class PrepareTransportTests: XCTestCase {
    func testNeverPrepareOnBluetooth() {
        XCTAssertFalse(PreparedEngine.shouldPrepare(isBluetooth: true))
        XCTAssertTrue(PreparedEngine.shouldPrepare(isBluetooth: false))
    }

    func testBluetoothTransportsAreRecognised() {
        let bt = AudioInputDevice(id: 1, uid: "a", name: "AirPods", transportType: kAudioDeviceTransportTypeBluetooth)
        let le = AudioInputDevice(id: 2, uid: "b", name: "Buds", transportType: kAudioDeviceTransportTypeBluetoothLE)
        let builtIn = AudioInputDevice(id: 3, uid: "c", name: "Mac", transportType: kAudioDeviceTransportTypeBuiltIn)
        let usb = AudioInputDevice(id: 4, uid: "d", name: "USB", transportType: kAudioDeviceTransportTypeUSB)
        XCTAssertFalse(PreparedEngine.shouldPrepare(isBluetooth: bt.isBluetooth))
        XCTAssertFalse(PreparedEngine.shouldPrepare(isBluetooth: le.isBluetooth))
        XCTAssertTrue(PreparedEngine.shouldPrepare(isBluetooth: builtIn.isBluetooth))
        XCTAssertTrue(PreparedEngine.shouldPrepare(isBluetooth: usb.isBluetooth))
    }
}
