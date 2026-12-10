import XCTest
import FluidAudio
@testable import WhisperFlow

/// A backend that returns token timings, so the boost path runs.
private final class TimedBackend: TranscriptionBackend, @unchecked Sendable {
    let name = "timed"
    let isPrepared = true
    var text: String
    var timings: [TokenTiming]
    private(set) var plainCalls = 0
    private(set) var timedCalls = 0

    init(text: String, timings: [TokenTiming]) {
        self.text = text
        self.timings = timings
    }

    func prepare() async throws {}
    func prepare(onProgress: (@Sendable (String) -> Void)?) async throws {}
    func startStream(onPartial: @escaping @Sendable (TranscriptionPartial) -> Void) async throws {}
    func feed(samples: [Float]) async throws {}
    func finishStream() async throws -> String { text }
    func transcribeFile(samples: [Float]) async throws -> String { text }
    func transcribeFileWithConfidence(samples: [Float]) async throws -> (text: String, confidence: Float) {
        plainCalls += 1
        return (text, 0.9)
    }
    func transcribeWithTimings(samples: [Float]) async throws -> (text: String, confidence: Float, timings: [TokenTiming]) {
        timedCalls += 1
        return (text, 0.9, timings)
    }
}

/// A booster that answers what the test says, after an optional delay.
private struct StubBooster: BoostRescorer {
    var spotDelay: Double = 0
    var spotFails = false
    var change: BoostChange?

    func spot(samples: [Float]) async -> BoostEvidence? {
        if spotDelay > 0 { Thread.sleep(forTimeInterval: spotDelay) }
        return spotFails ? nil : BoostEvidence(logProbs: [[0]], frameDuration: 0.04)
    }

    func rescore(text: String, tokenTimings: [TokenTiming], evidence: BoostEvidence) -> BoostChange? {
        change
    }
}

private let oneTiming = [TokenTiming(token: " Tori", tokenId: 1, startTime: 0.3, endTime: 0.5, confidence: 0.9)]
private let samples = [Float](repeating: 0, count: 16_000)

final class BoostTermListTests: XCTestCase {
    private func storage(_ words: [String]) -> UserLexicon.Storage {
        UserLexicon.Storage(dictionary: words, corrections: [:], snippets: [:])
    }

    func testUserTermsComeFirstThenBuiltIns() {
        let list = BoostTermList.make(userDictionary: storage(["Kestrelmont", "Ottoline Varga"]))
        XCTAssertEqual(Array(list.terms.prefix(2)), ["Kestrelmont", "Ottoline Varga"])
        XCTAssertEqual(Array(list.terms.dropFirst(2)), BuiltinLexicon.dictionary.filter { $0.count >= 3 })
    }

    func testShortTermsAreDropped() {
        let list = BoostTermList.make(userDictionary: storage(["AB", "Abc", "  X  "]))
        XCTAssertTrue(list.terms.contains("Abc"))
        XCTAssertFalse(list.terms.contains("AB"))
        XCTAssertFalse(list.terms.contains { $0.trimmingCharacters(in: .whitespaces) == "X" })
    }

    func testDuplicatesIgnoreCaseAndTheUserSpellingWins() {
        let list = BoostTermList.make(userDictionary: storage(["tori", "Bramwell", "BRAMWELL"]))
        XCTAssertEqual(list.terms.filter { $0.lowercased() == "tori" }, ["tori"])
        XCTAssertEqual(list.terms.filter { $0.lowercased() == "bramwell" }, ["Bramwell"])
    }

    func testCappedAt256() {
        let many = (0..<400).map { "Term\($0)" }
        let list = BoostTermList.make(userDictionary: storage(many))
        XCTAssertEqual(list.terms.count, 256)
        XCTAssertEqual(list.terms.first, "Term0")
        XCTAssertEqual(list.terms.last, "Term255")
    }

    func testCommandLineList() {
        let list = BoostTermList.fromCommandLine(CommandLineBoostTerms(raw: " Tori , Pulse,ab,tori"))
        XCTAssertEqual(list.terms, ["Tori", "Pulse"])
    }
}

/// Words read from the screen must never reach the boost list. The list
/// type has a private init and two builders: one takes the dictionary's
/// own storage type, the other a command-line wrapper. These tests check
/// that nothing in the boost path names a screen-term type, and that the
/// only builders called in the app are those two, fed from the dictionary.
final class BoostIsolationTests: XCTestCase {
    private func source(_ relative: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }

    private func code(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    func testBoostPathNeverNamesScreenTerms() throws {
        for file in ["Sources/WhisperFlow/STT/DictionaryBoost.swift", "Sources/WhisperFlow/STT/FinalPass.swift"] {
            let text = code(try source(file))
            for banned in ["ContextTerms", "FocusContext", "screenTerms", "snapshot"] {
                XCTAssertFalse(text.contains(banned), "\(file) mentions \(banned)")
            }
        }
    }

    func testTheOnlyWayInIsTheDictionaryStorageOrTheCommandLine() throws {
        let boost = try source("Sources/WhisperFlow/STT/DictionaryBoost.swift")
        XCTAssertTrue(boost.contains("private init(terms: [String])"))
        XCTAssertTrue(boost.contains("static func make(userDictionary: UserLexicon.Storage)"))

        let app = code(try source("Sources/WhisperFlow/AppState.swift"))
        let calls = app.components(separatedBy: "BoostTermList.").dropFirst().map { String($0.prefix(60)) }
        XCTAssertEqual(calls.count, 1)
        XCTAssertTrue(calls[0].hasPrefix("make(userDictionary: UserLexicon.shared.userStorage)"))

        let bench = code(try source("Sources/WhisperFlow/STT/DictationBench.swift"))
        let benchCalls = bench.components(separatedBy: "BoostTermList.").dropFirst()
        XCTAssertTrue(benchCalls.allSatisfy { $0.hasPrefix("fromCommandLine(") })
    }
}

final class BoostSettingTests: XCTestCase {
    func testOnByDefaultAndSaved() {
        let defaults = UserDefaults(suiteName: "BoostSettingTests-\(UUID().uuidString)")!
        XCTAssertTrue(BoostSetting.isEnabled(defaults))
        BoostSetting.setEnabled(false, defaults)
        XCTAssertFalse(BoostSetting.isEnabled(defaults))
    }

    func testStatusLine() {
        XCTAssertNotNil(BoostSetting.statusLine(.downloading))
        XCTAssertNotNil(BoostSetting.statusLine(.loading))
        XCTAssertNil(BoostSetting.statusLine(.ready(terms: 40)))
        XCTAssertNil(BoostSetting.statusLine(.off))
        for line in [BoostSetting.caption] + [.downloading, .loading, .failed].compactMap(BoostSetting.statusLine) {
            XCTAssertFalse(line.contains("\u{2014}") || line.contains("\u{2013}"), line)
        }
    }

    func testTuningParseAndStandard() {
        XCTAssertEqual(BoostTuning.standard.minSimilarity, 0.80, accuracy: 0.0001)
        let t = BoostTuning.parse("minsim=0.6,taper=5,rescue=0,cbw=2,junk=1")
        XCTAssertEqual(t.minSimilarity, 0.6, accuracy: 0.0001)
        XCTAssertEqual(t.shortTermTaperPivot, 5)
        XCTAssertFalse(t.spotterRescue)
        XCTAssertEqual(t.cbw, 2)
    }
}

final class BoostedFinalPassTests: XCTestCase {
    func testNoBoosterUsesThePlainPass() async throws {
        let backend = TimedBackend(text: "a story", timings: oneTiming)
        let out = try await FinalPass.decode(samples: samples, backend: backend)
        XCTAssertEqual(out.text, "a story")
        XCTAssertFalse(out.boosted)
        XCTAssertNil(out.boostMs)
        XCTAssertEqual(backend.plainCalls, 1)
        XCTAssertEqual(backend.timedCalls, 0)
    }

    func testBoostReplacesTheText() async throws {
        let backend = TimedBackend(text: "the tory quote", timings: oneTiming)
        let booster = StubBooster(change: BoostChange(text: "the Tori quote", replacements: 1))
        let out = try await FinalPass.decode(samples: samples, backend: backend, booster: booster)
        XCTAssertEqual(out.text, "the Tori quote")
        XCTAssertTrue(out.boosted)
        XCTAssertNotNil(out.boostMs)
        XCTAssertEqual(out.boostReplacements, 1)
    }

    func testLongClipsRunUnboosted() async throws {
        let backend = TimedBackend(text: "the tory quote", timings: oneTiming)
        let booster = StubBooster(change: BoostChange(text: "the Tori quote", replacements: 1))
        let long = [Float](repeating: 0.1, count: Int(AudioCapture.targetSampleRate * (BoostTuning.maxAudioSeconds + 1)))
        let out = try await FinalPass.decode(samples: long, backend: backend, booster: booster)
        XCTAssertEqual(out.text, "the tory quote")
        XCTAssertFalse(out.boosted)
        XCTAssertNil(out.boostMs)
    }

    func testNoChangeKeepsTheBatchText() async throws {
        let backend = TimedBackend(text: "plain words", timings: oneTiming)
        let out = try await FinalPass.decode(samples: samples, backend: backend, booster: StubBooster())
        XCTAssertEqual(out.text, "plain words")
        XCTAssertTrue(out.boosted)
        XCTAssertEqual(out.boostReplacements, 0)
    }

    func testSlowBoostFallsBackToTheBatchText() async throws {
        let backend = TimedBackend(text: "plain words", timings: oneTiming)
        let booster = StubBooster(spotDelay: 0.5, change: BoostChange(text: "changed", replacements: 1))
        let t0 = Date()
        let out = try await FinalPass.decode(samples: samples, backend: backend, booster: booster, boostTimeout: 0.1)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.4)
        XCTAssertEqual(out.text, "plain words")
        XCTAssertFalse(out.boosted)
    }

    func testFailedSpotFallsBackToTheBatchText() async throws {
        let backend = TimedBackend(text: "plain words", timings: oneTiming)
        let booster = StubBooster(spotFails: true, change: BoostChange(text: "changed", replacements: 1))
        let out = try await FinalPass.decode(samples: samples, backend: backend, booster: booster)
        XCTAssertEqual(out.text, "plain words")
        XCTAssertFalse(out.boosted)
    }

    func testNoTimingsMeansNoBoost() async throws {
        let backend = TimedBackend(text: "plain words", timings: [])
        let booster = StubBooster(change: BoostChange(text: "changed", replacements: 1))
        let out = try await FinalPass.decode(samples: samples, backend: backend, booster: booster)
        XCTAssertEqual(out.text, "plain words")
        XCTAssertFalse(out.boosted)
        XCTAssertNil(out.boostMs)
    }

    func testBoostStaysInsideTheOverallTimeout() async {
        let backend = TimedBackend(text: "plain words", timings: oneTiming)
        let booster = StubBooster(spotDelay: 1.0)
        do {
            _ = try await FinalPass.decode(samples: samples, backend: backend, booster: booster,
                                           timeout: 0.15, boostTimeout: 5)
            XCTFail("expected the overall timeout")
        } catch CleanupError.timedOut {
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testUsageRowCarriesBoostNumbersOnly() throws {
        var extras = UsageLog.Extras()
        extras.boosted = true
        extras.boostMs = 82
        let entry = UsageLog.makeEntry(mode: "hotkey", audioSeconds: 2, rawChars: 10, cleanedChars: 10,
                                       sttMs: 100, cleanupMs: 0, cleanupBackend: "-",
                                       rawText: "", cleanedText: "", extras: extras)
        let json = String(data: try JSONEncoder().encode(entry), encoding: .utf8)!
        XCTAssertTrue(json.contains("\"boosted\":true"))
        XCTAssertTrue(json.contains("\"boost_ms\":82"))
    }
}
