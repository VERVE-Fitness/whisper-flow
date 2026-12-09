import XCTest
@testable import WhisperFlow

/// The run diff is the only part of auto-learn that can be tested without an
/// accessibility API and a live document, and it is the part that decides
/// what gets written into the lexicon and sent to Flow. Every guard has a
/// test, because a false positive here rewrites every future dictation.
final class CorrectionRunDiffTests: XCTestCase {
    private func diff(before: String, after: String, inserted: String? = nil) -> (from: String, to: String)? {
        CorrectionLearner.diffWordRunChange(before: before, after: after, inserted: inserted ?? before)
    }

    func testASingleWordCorrectionIsStillLearned() {
        let d = diff(before: "The tory rack ships Monday",
                     after: "The Tori rack ships Monday")
        XCTAssertEqual(d?.from, "tory")
        XCTAssertEqual(d?.to, "Tori")
    }

    /// The reason this changed: two words replaced by two words used to be
    /// two ambiguous diffs and was thrown away.
    func testATwoWordRunIsLearnedAsOneCorrection() {
        let d = diff(before: "we sell vervey pulls to gyms",
                     after: "we sell VERVE Pulse to gyms")
        XCTAssertEqual(d?.from, "vervey pulls")
        XCTAssertEqual(d?.to, "VERVE Pulse")
    }

    /// The run is the minimal one: a word both versions agree on is trimmed
    /// off the end rather than carried into the correction, so "vervey pulse"
    /// becoming "VERVE Pulse" is learned as the one word that actually
    /// changed.
    func testWordsBothVersionsAgreeOnAreTrimmedOffTheRun() {
        let d = diff(before: "we sell vervey pulse to gyms",
                     after: "we sell VERVE Pulse to gyms")
        XCTAssertEqual(d?.from, "vervey")
        XCTAssertEqual(d?.to, "VERVE")
    }

    /// Runs of different lengths on each side are the common case for a
    /// mishearing: one heard word is really two.
    func testTwoWordsBecomingOneAndOneBecomingTwoAreBothLearned() {
        XCTAssertEqual(diff(before: "the verve pulse dashboard", after: "the VERVEPulse dashboard")?.from,
                       "verve pulse")
        let split = diff(before: "the vervepulse dashboard", after: "the VERVE Pulse dashboard")
        XCTAssertEqual(split?.from, "vervepulse")
        XCTAssertEqual(split?.to, "VERVE Pulse")
    }

    func testARunLongerThanFourWordsIsARewriteAndIsIgnored() {
        XCTAssertEqual(CorrectionLearner.maximumRunWords, 4)
        XCTAssertNil(diff(before: "one two three four five six",
                          after: "One Two Three Four Five six"))
    }

    func testNothingIsLearnedWhenTheTextDidNotChange() {
        XCTAssertNil(diff(before: "The Tori rack", after: "The Tori rack"))
    }

    /// Somebody typing more of their own document is not correcting us.
    func testAPureInsertionOrDeletionIsNotACorrection() {
        XCTAssertNil(diff(before: "The Tori rack", after: "The Tori rack ships Monday"))
        XCTAssertNil(diff(before: "The Tori rack ships Monday", after: "The Tori rack"))
    }

    /// An edit to words we never inserted belongs to the person, not to us.
    func testOnlyWordsWeInsertedCanBeLearned() {
        XCTAssertNil(diff(before: "their tory rack", after: "their Tori rack", inserted: "rack"))
    }

    /// The proper-noun guard: a learned correction applies to every future
    /// dictation, and rewriting ordinary English forever is unrecoverable.
    func testALowerCaseReplacementIsNeverLearned() {
        XCTAssertNil(diff(before: "we were there today", after: "we were their today"))
        XCTAssertNil(diff(before: "the functional trainor", after: "the functional trainer"))
    }

    func testAllStopWordsOnTheHeardSideAreIgnored() {
        XCTAssertNil(diff(before: "and the rack", after: "And The rack"))
    }

    /// Replacing one idea with a different one is not a mishearing.
    func testAFarAwayReplacementIsNotAMishearing() {
        XCTAssertNil(diff(before: "we shipped the treadmill", after: "we shipped the Kettlebell"))
    }

    func testVeryShortRunsAreIgnored() {
        XCTAssertNil(diff(before: "the ab rack", after: "the Ab rack"))
    }
}

/// The suggestion half of the contract: the path, the method and the body
/// that Flow's `phrases/suggest` endpoint will read. Built against the
/// contract while the endpoint is being written, with a stubbed client, so
/// nothing here reaches the network or the keychain.
final class PhraseSuggestionClientTests: XCTestCase {
    private var savedServer: String?

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
        savedServer = UserDefaults.standard.string(forKey: FlowClient.serverDefaultsKey)
        UserDefaults.standard.set("https://flow.test", forKey: FlowClient.serverDefaultsKey)
    }

    override func tearDown() {
        if let savedServer { UserDefaults.standard.set(savedServer, forKey: FlowClient.serverDefaultsKey) }
        else { UserDefaults.standard.removeObject(forKey: FlowClient.serverDefaultsKey) }
        StubURLProtocol.reset()
        super.tearDown()
    }

    private func client() -> FlowClient {
        FlowClient(session: StubURLProtocol.session(), token: "test-token")
    }

    func testASuggestionPostsHeardAndTypedToTheContractPath() async throws {
        StubURLProtocol.stub("/api/public/whisper/phrases/suggest", json: #"{"ok":true}"#)
        try await client().suggestPhrase(heard: "vervey pulse", typed: "VERVE Pulse")

        let request = try XCTUnwrap(StubURLProtocol.seenRequests.last)
        XCTAssertEqual(request.url?.path, "/api/public/whisper/phrases/suggest")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
        XCTAssertNotNil(request.value(forHTTPHeaderField: "X-WhisperFlow-Version"))

        let body = try XCTUnwrap(StubURLProtocol.lastBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["heard", "typed"])
        XCTAssertEqual(json["heard"] as? String, "vervey pulse")
        XCTAssertEqual(json["typed"] as? String, "VERVE Pulse")
    }

    /// One attempt, no retry queue: a suggestion that does not arrive is not
    /// worth holding a dictation open for.
    func testAFailedSuggestionIsNotRetried() async {
        StubURLProtocol.stub("/api/public/whisper/phrases/suggest", status: 500, json: "")
        do {
            try await client().suggestPhrase(heard: "vervey pulse", typed: "VERVE Pulse")
            XCTFail("expected the 500 to throw")
        } catch {
            XCTAssertEqual(StubURLProtocol.seenRequests.count, 1)
        }
    }

}

/// The watch's evaluation: every separate edit near our insertion, each
/// judged on its own by the same guards. Pure, so no accessibility needed.
final class CorrectionEvaluateTests: XCTestCase {
    private typealias C = CorrectionLearner.Evaluation.Correction

    func testTwoSeparateFixesAreEachLearned() {
        let inserted = "Ask giusepe to send the vervey pulse quote to kasy today"
        let e = CorrectionLearner.evaluate(baseline: "Hi team. " + inserted + ".",
                                           after: "Hi team. Ask Giuseppe to send the VERVE Pulse quote to Kasey today.",
                                           inserted: inserted)
        XCTAssertEqual(e.corrections, [C(from: "giusepe", to: "Giuseppe"),
                                       C(from: "vervey", to: "VERVE"),
                                       C(from: "kasy", to: "Kasey")])
        XCTAssertEqual(e.rejections, [])
    }

    /// One good fix and one rewrite: the fix is learned, the rewrite is not,
    /// and the rewrite does not spoil the fix (the old single-run diff saw
    /// one big change and threw both away).
    func testAGoodFixSurvivesABadEditElsewhereInTheInsertion() {
        let inserted = "send the tory rack to the gym on monday and the bench later"
        let e = CorrectionLearner.evaluate(baseline: inserted,
                                           after: "send the Tori rack to the gym on monday and something completely different was written here instead",
                                           inserted: inserted)
        XCTAssertEqual(e.corrections, [C(from: "tory", to: "Tori")])
        XCTAssertEqual(e.rejections, ["too_long"])
    }

    func testEditsToTheirOwnTextFarFromOurInsertionAreIgnored() {
        let inserted = "the rack ships Monday"
        let e = CorrectionLearner.evaluate(baseline: "Dear Nathon, some words of my own here. " + inserted,
                                           after: "Dear Nathan, some words of my own here. " + inserted,
                                           inserted: inserted)
        XCTAssertEqual(e, CorrectionLearner.Evaluation(corrections: [], rejections: []))
    }

    func testEachGuardNamesItself() {
        func reason(_ before: String, _ after: String, inserted: String? = nil) -> [String] {
            CorrectionLearner.evaluate(baseline: before, after: after, inserted: inserted ?? before).rejections
        }
        XCTAssertEqual(reason("the rack ships", "the rack ships Monday"), ["insert_or_delete"])
        XCTAssertEqual(reason("we were there today", "we were their today"), ["not_a_name"])
        XCTAssertEqual(reason("and the rack", "And Tho rack"), ["stop_words"])
        XCTAssertEqual(reason("the ab rack", "the Abs rack"), ["too_short"])
        XCTAssertEqual(reason("we shipped the treadmill", "we shipped the Kettlebell"), ["not_a_neighbour"])
        XCTAssertEqual(reason("we need one two three four five now", "we need Alpha Bravo Charlie Delta Echo now"), ["too_long"])
    }

    func testNotOursWhenTheEditedWordWasNeverInserted() {
        let r = CorrectionLearner.judge(fromWords: ["tory"], toWords: ["Tori"], insertedWords: ["rack"])
        guard case .failure(let reason) = r else { return XCTFail("expected a rejection") }
        XCTAssertEqual(reason, .notOurs)
    }

    func testThePasteHasToBeFoundInTheBaseline() {
        XCTAssertEqual(CorrectionLearner.evaluate(baseline: "something else", after: "Something Else entirely",
                                                  inserted: "the tory rack").rejections, ["paste_not_found"])
    }

    func testNoChangeIsNothing() {
        XCTAssertEqual(CorrectionLearner.evaluate(baseline: "the tory rack", after: "the tory rack",
                                                  inserted: "the tory rack"),
                       CorrectionLearner.Evaluation(corrections: [], rejections: []))
    }

    func testTheWordDiffFindsEveryChangedPlace() {
        let hunks = CorrectionLearner.diffHunks(["a", "b", "c", "d", "e"], ["a", "X", "c", "d", "Y", "Z"])
        XCTAssertEqual(hunks, [CorrectionLearner.Hunk(before: 1..<2, after: 1..<2),
                               CorrectionLearner.Hunk(before: 4..<5, after: 4..<6)])
        XCTAssertEqual(CorrectionLearner.diffHunks(["a", "b"], ["A", "B"]), [])
    }

    func testALongDocumentIsDiffedAroundTheInsertionOnly() {
        let filler = Array(repeating: "word", count: 4_000).joined(separator: " ")
        let inserted = "please call giusepe tomorrow"
        let e = CorrectionLearner.evaluate(baseline: filler + " " + inserted + " " + filler,
                                           after: filler + " please call Giuseppe tomorrow " + filler,
                                           inserted: inserted)
        XCTAssertEqual(e.corrections, [C(from: "giusepe", to: "Giuseppe")])
    }
}
