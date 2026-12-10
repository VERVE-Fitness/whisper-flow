import XCTest
@testable import WhisperFlow

/// A backend whose batch pass records what it was given and can be made slow.
private final class RecordingBackend: TranscriptionBackend, @unchecked Sendable {
    let name = "recording"
    let isPrepared = true
    var delaySeconds: Double = 0
    var result = (text: "Book the freight for Thursday", confidence: Float(0.9))
    private(set) var decoded: [[Float]] = []
    private(set) var finishCalls = 0

    func prepare() async throws {}
    func prepare(onProgress: (@Sendable (String) -> Void)?) async throws {}
    func startStream(onPartial: @escaping @Sendable (TranscriptionPartial) -> Void) async throws {}
    func feed(samples: [Float]) async throws {}
    func finishStream() async throws -> String { finishCalls += 1; return "" }
    func transcribeFile(samples: [Float]) async throws -> String { try await transcribeFileWithConfidence(samples: samples).text }
    func transcribeFileWithConfidence(samples: [Float]) async throws -> (text: String, confidence: Float) {
        decoded.append(samples)
        if delaySeconds > 0 {
            // Ignores cancellation on purpose, like Core ML.
            Thread.sleep(forTimeInterval: delaySeconds)
        }
        return result
    }
}

final class FinalPassTests: XCTestCase {
    func testPaddingPutsAQuarterSecondInFront() {
        let clip = [Float](repeating: 0.5, count: 32_000)   // 2 s
        let out = FinalPass.padded(clip)
        XCTAssertEqual(FinalPass.leadSampleCount, 4_000)
        XCTAssertEqual(out.count, 4_000 + 32_000)
        XCTAssertTrue(out.prefix(4_000).allSatisfy { $0 == 0 })
        XCTAssertEqual(Array(out.suffix(32_000)), clip)
    }

    func testShortClipsArePaddedToOneSecond() {
        let clip = [Float](repeating: 0.5, count: 4_800)    // 0.3 s
        let out = FinalPass.padded(clip)
        XCTAssertEqual(out.count, 16_000)
        XCTAssertTrue(out.prefix(4_000).allSatisfy { $0 == 0 })
        XCTAssertEqual(Array(out[4_000..<8_800]), clip)
        XCTAssertTrue(out.suffix(16_000 - 8_800).allSatisfy { $0 == 0 })
        XCTAssertEqual(FinalPass.padded([]).count, 16_000)
    }

    func testOnlyClipsOfTwoMinutesOrLessGetTheBatchPass() {
        XCTAssertTrue(FinalPass.usesBatch(audioSeconds: 0.4))
        XCTAssertTrue(FinalPass.usesBatch(audioSeconds: 120))
        XCTAssertFalse(FinalPass.usesBatch(audioSeconds: 120.1))
        XCTAssertEqual(FinalPass.timeoutSeconds, 8)
    }

    func testDecodeIsOnePaddedBatchPassAndNoFinish() async throws {
        let backend = RecordingBackend()
        let result = try await FinalPass.decode(samples: [Float](repeating: 0.1, count: 20_000), backend: backend)
        XCTAssertEqual(result.text, "Book the freight for Thursday")
        XCTAssertEqual(backend.decoded.count, 1)
        XCTAssertEqual(backend.decoded.first?.count, 24_000)
        XCTAssertEqual(backend.finishCalls, 0)
    }

    func testDecodeGivesUpOnAStuckDecoderOnTime() async {
        let backend = RecordingBackend()
        backend.delaySeconds = 2
        let t0 = Date()
        do {
            _ = try await FinalPass.decode(samples: [0.1], backend: backend, timeout: 0.2)
            XCTFail("a stuck decoder must time out")
        } catch {
            guard case CleanupError.timedOut = error else { return XCTFail("wrong error \(error)") }
        }
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1.0)
    }

    func testBatchTextWinsAndPartialIsTheFallback() {
        XCTAssertEqual(FinalPass.choose(batch: "Book the freight for Thursday", partial: "Book the freight")?.source, .batch)
        XCTAssertEqual(FinalPass.choose(batch: "Book the freight", partial: "")?.text, "Book the freight")
        // Batch failed or timed out.
        let fallback = FinalPass.choose(batch: nil, partial: "Book the freight")
        XCTAssertEqual(fallback?.text, "Book the freight")
        XCTAssertEqual(fallback?.source, .partial)
        XCTAssertEqual(FinalPass.choose(batch: "  ", partial: "Book the freight")?.source, .partial)
        // Nothing at all: the "Didn't catch that" path.
        XCTAssertNil(FinalPass.choose(batch: nil, partial: ""))
        XCTAssertNil(FinalPass.choose(batch: "", partial: "   "))
    }

    func testWordFloorStillAppliesWhenBothTextsExist() {
        // The batch pass dropped most of what the live words heard.
        let choice = FinalPass.choose(batch: "trainer", partial: "The VERVE Tori Functional Trainer")
        XCTAssertEqual(choice?.source, .partial)
    }
}

final class ReleaseFlushTests: XCTestCase {
    func testFlushEndsOnTheNextBufferOrAtOneHundredMs() {
        XCTAssertFalse(ReleaseFlush.shouldEnd(msSinceRelease: 0, bufferSinceRelease: false))
        XCTAssertFalse(ReleaseFlush.shouldEnd(msSinceRelease: 99, bufferSinceRelease: false))
        XCTAssertTrue(ReleaseFlush.shouldEnd(msSinceRelease: 100, bufferSinceRelease: false))
        XCTAssertTrue(ReleaseFlush.shouldEnd(msSinceRelease: 12, bufferSinceRelease: true))
        XCTAssertEqual(ReleaseFlush.maximumMs, 100)
    }

    func testQuietModeIsAHiddenEscapeHatch() {
        let defaults = UserDefaults(suiteName: "ReleaseFlushTests-\(UUID().uuidString)")!
        XCTAssertEqual(ReleaseFlush.mode(defaults), .flush)
        defaults.set("quiet", forKey: ReleaseFlush.defaultsKey)
        XCTAssertEqual(ReleaseFlush.mode(defaults), .quiet)
        defaults.set("something else", forKey: ReleaseFlush.defaultsKey)
        XCTAssertEqual(ReleaseFlush.mode(defaults), .flush)
        XCTAssertEqual(ReleaseFlush.defaultsKey, "releaseTailMode")
    }
}

final class SpellCheckBoundTests: XCTestCase {
    func testAnswerComesBackWhenTheQueueIsFree() {
        let queue = DispatchQueue(label: "free")
        XCTAssertFalse(SpellCheck.bounded(on: queue, timeout: 0.15, fallback: true) { false })
    }

    func testABusyQueueCountsAsKnownAfterTheTimeout() {
        let queue = DispatchQueue(label: "busy")
        queue.async { Thread.sleep(forTimeInterval: 1.0) }
        let t0 = Date()
        let known = SpellCheck.bounded(on: queue, timeout: 0.15, fallback: true) { false }
        XCTAssertTrue(known)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.5)
        XCTAssertEqual(SpellCheck.mainHopTimeout, 0.150)
    }
}

final class DictationBenchTests: XCTestCase {
    func testMedian() {
        XCTAssertEqual(DictationBench.median([]), 0)
        XCTAssertEqual(DictationBench.median([5]), 5)
        XCTAssertEqual(DictationBench.median([9, 1, 5]), 5)
        XCTAssertEqual(DictationBench.median([4, 1, 3, 2]), 2)
    }

    func testUsageEntryWritesDecodeMs() throws {
        var extras = UsageLog.Extras()
        extras.decodeMs = 310
        let entry = UsageLog.makeEntry(mode: "hotkey", audioSeconds: 1, rawChars: 0, cleanedChars: 0,
                                       sttMs: 0, cleanupMs: 0, cleanupBackend: "-", extras: extras)
        XCTAssertTrue(String(data: try JSONEncoder().encode(entry), encoding: .utf8)!.contains("\"decode_ms\":310"))
    }
}
