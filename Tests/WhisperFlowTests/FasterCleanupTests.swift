import XCTest
@testable import WhisperFlow

/// The release tail decides how long the mic stays open after the key is
/// let go. Too short loses the last word; too long is the wait everybody pays.
final class ReleaseTailTests: XCTestCase {
    func testNoLevelInformationWaitsTheOldFixedTail() {
        XCTAssertFalse(ReleaseTail.shouldEnd(msSinceRelease: 0, msSinceSpeech: nil))
        XCTAssertFalse(ReleaseTail.shouldEnd(msSinceRelease: 399, msSinceSpeech: nil))
        XCTAssertTrue(ReleaseTail.shouldEnd(msSinceRelease: 400, msSinceSpeech: nil))
    }

    func testAQuietMicEndsTheTailAtTheMinimumNotBefore() {
        XCTAssertFalse(ReleaseTail.shouldEnd(msSinceRelease: 0, msSinceSpeech: 5_000))
        XCTAssertFalse(ReleaseTail.shouldEnd(msSinceRelease: 119, msSinceSpeech: 5_000))
        XCTAssertTrue(ReleaseTail.shouldEnd(msSinceRelease: 120, msSinceSpeech: 5_000))
    }

    func testStillTalkingKeepsTheMicOpenUntilQuietForTwoHundredMs() {
        XCTAssertFalse(ReleaseTail.shouldEnd(msSinceRelease: 150, msSinceSpeech: 40))
        XCTAssertFalse(ReleaseTail.shouldEnd(msSinceRelease: 250, msSinceSpeech: 199))
        XCTAssertTrue(ReleaseTail.shouldEnd(msSinceRelease: 260, msSinceSpeech: 200))
    }

    func testTheTailNeverRunsPastTheOldMaximum() {
        XCTAssertTrue(ReleaseTail.shouldEnd(msSinceRelease: 400, msSinceSpeech: 0))
    }

    func testLevelInformationIsOnlyTrustedWhenFresh() {
        let now = Date()
        let start = now.addingTimeInterval(-3)
        // No buffer yet: no information.
        XCTAssertNil(ReleaseTail.msSinceSpeech(now: now, buffersDelivered: 0, lastBufferAt: nil,
                                               lastSpeechAt: nil, recordingStartedAt: start))
        // The tap went quiet half a second ago: not trusted.
        XCTAssertNil(ReleaseTail.msSinceSpeech(now: now, buffersDelivered: 10, lastBufferAt: now.addingTimeInterval(-0.5),
                                               lastSpeechAt: now.addingTimeInterval(-0.6), recordingStartedAt: start))
        // Fresh buffers, speech 250 ms ago.
        XCTAssertEqual(ReleaseTail.msSinceSpeech(now: now, buffersDelivered: 10, lastBufferAt: now.addingTimeInterval(-0.05),
                                                 lastSpeechAt: now.addingTimeInterval(-0.25), recordingStartedAt: start), 250)
        // Never any speech: counted from the start of the recording.
        XCTAssertEqual(ReleaseTail.msSinceSpeech(now: now, buffersDelivered: 10, lastBufferAt: now.addingTimeInterval(-0.05),
                                                 lastSpeechAt: nil, recordingStartedAt: start), 3_000)
    }

    func testTheSpeechThresholdIsAboveTheSilenceFloorAndBelowSpeech() {
        XCTAssertGreaterThan(ReleaseTail.speechRmsThreshold, 1e-3)
        XCTAssertLessThan(ReleaseTail.speechRmsThreshold, 0.02)
    }
}

final class CleanupPlanTests: XCTestCase {
    func testPlainSentencesTakeTheRulesPath() {
        XCTAssertEqual(CleanupPlan.decide("Can you send the quote to Nathan by Friday?"), .rules)
        XCTAssertEqual(CleanupPlan.decide("Um, I think we should ship it on Tuesday."), .rules)
        XCTAssertEqual(CleanupPlan.decide(""), .rules)
    }

    /// A correction on a sentence boundary is resolved by the rules, so it
    /// does not need the model.
    func testACorrectionTheRulesResolveStaysOnTheRulesPath() {
        XCTAssertEqual(CleanupPlan.decide("Talk for five minutes. No, scratch that. Ten minutes."), .rules)
    }

    func testAMidSentenceCorrectionNeedsTheModel() {
        XCTAssertEqual(CleanupPlan.decide("The meeting is on Tuesday no wait Wednesday at three."),
                       .model(reason: "correction_cue"))
        XCTAssertEqual(CleanupPlan.decide("Email it to Sarah scratch that email it to James instead."),
                       .model(reason: "correction_cue"))
    }

    func testSpokenListsNeedTheModel() {
        XCTAssertEqual(CleanupPlan.decide("First check the budget, second talk to finance."),
                       .model(reason: "spoken_list"))
        XCTAssertEqual(CleanupPlan.decide("Firstly the rack, secondly the bench."), .model(reason: "spoken_list"))
        XCTAssertEqual(CleanupPlan.decide("Number one, the rack. Number two, the bench."), .model(reason: "spoken_list"))
        XCTAssertEqual(CleanupPlan.decide("Bullet point the rack bullet point the bench"), .model(reason: "spoken_list"))
    }

    func testHalfAListIsNotAList() {
        XCTAssertEqual(CleanupPlan.decide("The first rack shipped today."), .rules)
        XCTAssertEqual(CleanupPlan.decide("We are number one in Queensland."), .rules)
        XCTAssertEqual(CleanupPlan.decide("A secondary issue came up first."), .rules)
    }
}

final class RuleCleanupTests: XCTestCase {
    func testALeadingFillerGoesAndTheSentenceKeepsItsCapital() {
        XCTAssertEqual(RuleCleanup.apply("Um, I think we should go."), "I think we should go.")
        XCTAssertEqual(RuleCleanup.apply("Uh, the rack is ready."), "The rack is ready.")
        XCTAssertEqual(RuleCleanup.apply("Done. Um, the rack is ready."), "Done. The rack is ready.")
        XCTAssertEqual(RuleCleanup.apply("um the rack is ready"), "the rack is ready")
    }

    func testAFillerMidSentenceTakesItsCommasWithIt() {
        XCTAssertEqual(RuleCleanup.apply("I think, um, we should go."), "I think we should go.")
        XCTAssertEqual(RuleCleanup.apply("I think um we should go."), "I think we should go.")
        XCTAssertEqual(RuleCleanup.apply("I think uh, we should go."), "I think we should go.")
    }

    func testAnInterjectionKeepsItsOwnComma() {
        XCTAssertEqual(RuleCleanup.apply("Yes, um, I agree."), "Yes, I agree.")
    }

    func testAFillerAtTheEndHandsItsFullStopBack() {
        XCTAssertEqual(RuleCleanup.apply("And then we left, um."), "And then we left.")
        XCTAssertEqual(RuleCleanup.apply("Is it ready, uh?"), "Is it ready?")
        XCTAssertEqual(RuleCleanup.apply("We left. Hmm. Then we came back."), "We left. Then we came back.")
    }

    func testEveryListedFillerGoesAndNothingElseDoes() {
        XCTAssertEqual(RuleCleanup.apply("um uh uhm umm erm er hmm mmm mm ok"), "ok")
        // Words that start like fillers are words.
        XCTAssertEqual(RuleCleanup.apply("The umbrella and the errand."), "The umbrella and the errand.")
        // "like" and "so" are often meant; rules leave them alone.
        XCTAssertEqual(RuleCleanup.apply("So I like it."), "So I like it.")
    }

    func testAStutteredFunctionWordIsSaidOnce() {
        XCTAssertEqual(RuleCleanup.apply("Send the the quote to to Nathan."), "Send the quote to Nathan.")
        XCTAssertEqual(RuleCleanup.apply("I I think we we should."), "I think we should.")
        XCTAssertEqual(RuleCleanup.apply("I, I think so."), "I think so.")
        XCTAssertEqual(RuleCleanup.apply("The the rack."), "The rack.")
    }

    func testRealDoubledWordsStay() {
        XCTAssertEqual(RuleCleanup.apply("I know that that is true."), "I know that that is true.")
        XCTAssertEqual(RuleCleanup.apply("She had had enough."), "She had had enough.")
        // A sentence boundary between them is not a stutter.
        XCTAssertEqual(RuleCleanup.apply("Give it to. To who?"), "Give it to. To who?")
    }

    func testNewlinesSurvive() {
        XCTAssertEqual(RuleCleanup.apply("1. Um, the rack\n2. The the bench"), "1. The rack\n2. The bench")
    }

    /// The rules path ends in the same finalize as the model path.
    func testFinalizeAppliesCorrectionsNamesSelfCorrectionAndNumbers() {
        let vocab = CleanupVocabulary(dictionary: ["NetSuite"], corrections: ["tory": "Tori"], phrases: [])
        let out = CleanupRouter.finalize(
            RuleCleanup.apply("Um, put the tory rack in Netsuit for two hundred and forty dollars."),
            vocabulary: vocab, screenTerms: [], isKnownWord: { ["put", "the", "rack", "in", "for"].contains($0) })
        XCTAssertEqual(out.text, "Put the Tori rack in NetSuite for 240 dollars.")
        XCTAssertEqual(out.namesFixed, 1)
    }
}

final class ContextTermsTests: XCTestCase {
    func testNamesMidSentenceAreFoundAndSentenceStartsAreNot() {
        let terms = ContextTerms.candidates(in: "Thanks for the update. I spoke to Nathan Hall about the Clayton order.")
        XCTAssertEqual(terms, ["Nathan Hall", "Clayton"])
    }

    func testCamelCaseAndAcronymsCountAnywhere() {
        let terms = ContextTerms.candidates(in: "NetSuite is down. Ask the CRM team about iPhone sync.")
        XCTAssertTrue(terms.contains("NetSuite"))
        XCTAssertTrue(terms.contains("CRM"))
        XCTAssertTrue(terms.contains("iPhone"))
    }

    func testStoplistShortWordsAndShoutingAreDropped() {
        let terms = ContextTerms.candidates(in: "see you Monday at the Reply button, IMPORTANT, AI and Send")
        XCTAssertEqual(terms, [])
    }

    func testRunsStopAtThreeWordsAndAtCommas() {
        XCTAssertEqual(ContextTerms.candidates(in: "met Anna Maria Lopez Garcia today"), ["Anna Maria Lopez", "Garcia"])
        XCTAssertEqual(ContextTerms.candidates(in: "met Anna, Maria and Lopez"), ["Anna", "Maria", "Lopez"])
    }

    func testPossessivesAreTheName() {
        XCTAssertEqual(ContextTerms.candidates(in: "it is Nathan's rack"), ["Nathan"])
    }

    func testTextAroundTheCursorRanksFirstThenFrequency() {
        let terms = ContextTerms.extract(before: "please ask Giuseppe", after: "and Kasey too",
                                         window: ["Inbox", "from Jacinta", "to Suzy", "cc Jacinta", "Giuseppe"])
        XCTAssertEqual(Array(terms.prefix(4)), ["Giuseppe", "Kasey", "Jacinta", "Suzy"])
    }

    func testTheListIsCapped() {
        let window = (0..<200).map { "met Person\(String(UnicodeScalar(65 + $0 % 26)!))x\($0)" }
        XCTAssertLessThanOrEqual(ContextTerms.extract(before: nil, after: nil, window: window).count, ContextTerms.maximumTerms)
    }
}

final class NameFixerTests: XCTestCase {
    private let english: Set<String> = ["the", "hole", "net", "sweet", "suite", "send", "to", "please", "rack",
                                        "with", "met", "spoke", "is", "ready", "tori", "hall", "call", "pulse",
                                        "verve", "and", "about", "order", "today", "said", "ok"]
    private func known(_ w: String) -> Bool { english.contains(w) }
    private func fix(_ text: String, _ terms: [String]) -> (text: String, fixes: Int) {
        NameFixer.apply(text, dictionaryTerms: terms, screenTerms: [], isKnownWord: known)
    }

    // MARK: where a name came from

    private let names: Set<String> = ["dan", "mark", "jon", "the", "to", "met", "with", "send", "quote", "today", "and"]
    private func knowsNames(_ w: String) -> Bool { names.contains(w) }

    func testAScreenNameNeverReplacesARealWord() {
        let r = NameFixer.apply("I met with Dan today.", dictionaryTerms: [], screenTerms: ["Dana"], isKnownWord: knowsNames)
        XCTAssertEqual(r.text, "I met with Dan today.")
        XCTAssertEqual(r.fixes, 0)
    }

    func testAScreenNameFixesAWordTheSpellCheckerDoesNotKnow() {
        let r = NameFixer.apply("Send the quote to Giusepe today.", dictionaryTerms: [], screenTerms: ["Giuseppe"],
                                isKnownWord: knowsNames)
        XCTAssertEqual(r.text, "Send the quote to Giuseppe today.")
    }

    func testADictionaryNameStillFixesACapitalisedWordMidSentence() {
        let r = NameFixer.apply("I met with Mark today.", dictionaryTerms: ["Marc"], screenTerms: [], isKnownWord: knowsNames)
        XCTAssertEqual(r.text, "I met with Marc today.")
    }

    func testANameInBothListsCountsAsDictionary() {
        let r = NameFixer.apply("I met with Mark today.", dictionaryTerms: ["Marc"], screenTerms: ["Marc"],
                                isKnownWord: knowsNames)
        XCTAssertEqual(r.text, "I met with Marc today.")
        let r2 = NameFixer.apply("I met with Mark today.", dictionaryTerms: [], screenTerms: ["Marc"], isKnownWord: knowsNames)
        XCTAssertEqual(r2.text, "I met with Mark today.")
    }

    func testPairsFollowTheSameRulePerSource() {
        // Screen: "Hole" is a real word, so "Nathan Hole" stays.
        let known: (String) -> Bool = { ["hole", "met", "with", "today", "nathan"].contains($0) }
        XCTAssertEqual(NameFixer.apply("I met with Nathan Hole today.", dictionaryTerms: [], screenTerms: ["Nathan Hall"],
                                       isKnownWord: known).text, "I met with Nathan Hole today.")
        // Dictionary: both words capitalised mid-sentence, so it is fixed.
        XCTAssertEqual(NameFixer.apply("I met with Nathan Hole today.", dictionaryTerms: ["Nathan Hall"], screenTerms: [],
                                       isKnownWord: known).text, "I met with Nathan Hall today.")
        // Screen: the changed word is not English, so it is fixed.
        XCTAssertEqual(NameFixer.apply("I met with Nathan Hawl today.", dictionaryTerms: [], screenTerms: ["Nathan Hall"],
                                       isKnownWord: known).text, "I met with Nathan Hall today.")
    }

    func testNoNearMissMeansNoSpellChecks() {
        var calls = 0
        let counting: (String) -> Bool = { _ in calls += 1; return true }
        let sentence = "we need to confirm the install date with the customer before we book the freight "
            + "send the invoice so the team can plan the week ahead and make sure every piece of equipment arrives "
            + "on time for the opening day"
        XCTAssertEqual(sentence.split(separator: " ").count, 40)
        let r = NameFixer.apply(sentence, dictionaryTerms: ["Giuseppe", "NetSuite", "Kasey"],
                                screenTerms: ["Jacinta", "Clayton", "HubSpot"], isKnownWord: counting)
        XCTAssertEqual(r.fixes, 0)
        XCTAssertEqual(calls, 0)
    }

    func testANonWordNearMissBecomesTheName() {
        XCTAssertEqual(fix("I spoke to Giusepe today.", ["Giuseppe"]).text, "I spoke to Giuseppe today.")
        XCTAssertEqual(fix("Put it in netsuit today.", ["NetSuite"]).text, "Put it in NetSuite today.")
    }

    func testACapitalisedEnglishWordMidSentenceIsFairGame() {
        XCTAssertEqual(fix("I met with Call about the order.", ["Carl"]).text, "I met with Carl about the order.")
        XCTAssertEqual(fix("I met with Nathan Hole about the order.", ["Nathan Hall"]).text,
                       "I met with Nathan Hall about the order.")
    }

    func testALowercaseEnglishWordIsNeverReplaced() {
        XCTAssertEqual(fix("I met with nathan hole about the order.", ["Nathan Hall"]).text,
                       "I met with nathan hole about the order.")
        XCTAssertEqual(fix("Put the net sweet away.", ["NetSuite"]).text, "Put the net sweet away.")
    }

    func testASentenceInitialEnglishWordIsNotTreatedAsAName() {
        XCTAssertEqual(fix("Hole is ready.", ["Holt"]).fixes, 0)
    }

    func testShortTermsAreNeverTargets() {
        XCTAssertEqual(fix("Ask Ana today.", ["Ann"]).fixes, 0)
    }

    func testDistanceLimitsScaleWithLength() {
        XCTAssertEqual(NameFixer.maxDistance(forLength: 5), 1)
        XCTAssertEqual(NameFixer.maxDistance(forLength: 9), 2)
        XCTAssertEqual(NameFixer.maxDistance(forLength: 10), 3)
        // Two edits away from a five-letter name is too far.
        XCTAssertEqual(fix("Ask Kasye today.", ["Kasey"]).fixes, 0)
        XCTAssertEqual(fix("Ask Kasy today.", ["Kasey"]).text, "Ask Kasey today.")
    }

    func testDifferentFirstLetterNeedsTheSameSound() {
        // Same sound (c/k), different first letter: allowed.
        XCTAssertEqual(fix("Ask Casey today.", ["Kasey"]).text, "Ask Kasey today.")
        // Different first letter and a different sound: left alone.
        XCTAssertEqual(fix("Ask Lasey today.", ["Kasey"]).fixes, 0)
    }

    func testATieBetweenTwoNamesIsLeftAlone() {
        XCTAssertEqual(fix("Ask Jonn today.", ["Jonny", "Jonna"]).fixes, 0)
    }

    func testAWordThatIsAlreadyATermIsLeftAlone() {
        XCTAssertEqual(fix("Ask Kasey and Casey today.", ["Kasey", "Casey"]).fixes, 0)
    }

    func testCasingIsFixedOnlyForMixedOrAllCapsNamesThatAreNotEnglish() {
        XCTAssertEqual(fix("open netsuite now", ["NetSuite"]).text, "open NetSuite now")
        XCTAssertEqual(fix("we use hubspot", ["HubSpot"]).text, "we use HubSpot")
        // "verve" is English: leave it (the corrections map handles VERVE).
        XCTAssertEqual(fix("full of verve", ["VERVE"]).fixes, 0)
        // A plain capitalised name: no casing rule.
        XCTAssertEqual(fix("ask giuseppe", ["Giuseppe"]).fixes, 0)
    }

    func testPunctuationAndPossessivesAroundTheWordSurvive() {
        XCTAssertEqual(fix("Was it Giusepe's call, or Kasy's?", ["Giuseppe", "Kasey"]).text,
                       "Was it Giuseppe's call, or Kasey's?")
        XCTAssertEqual(fix("Was it Giusepe, or Kasy?", ["Giuseppe", "Kasey"]).text, "Was it Giuseppe, or Kasey?")
    }

    func testPhoneticKey() {
        XCTAssertEqual(NameFixer.phoneticKey("Phillip"), "flp")
        XCTAssertEqual(NameFixer.phoneticKey("Casey"), NameFixer.phoneticKey("Kasey"))
        XCTAssertEqual(NameFixer.phoneticKey("Zoe"), "s")
    }

    func testNoTermsNoChange() {
        XCTAssertEqual(fix("anything at all", []).text, "anything at all")
    }
}

final class CaretFitTests: XCTestCase {
    private func known(_ w: String) -> Bool { ["the", "new", "rack", "we", "can", "ship"].contains(w) }

    func testMidSentenceLowersTheFirstLetter() {
        let r = CaretFit.adjust("The new rack.", before: "Can you send ", after: nil, isKnownWord: known)
        XCTAssertEqual(r.text, "the new rack.")
        XCTAssertEqual(r.code, "lower")
        XCTAssertEqual(CaretFit.adjust("The new rack.", before: "first,", after: nil, isKnownWord: known).code, "lower")
    }

    func testAfterASentenceEndOrNewLineNothingChanges() {
        XCTAssertEqual(CaretFit.adjust("The new rack.", before: "Done. ", after: nil, isKnownWord: known).code, "none")
        XCTAssertEqual(CaretFit.adjust("The new rack.", before: "Hello,\n", after: nil, isKnownWord: known).code, "none")
        XCTAssertEqual(CaretFit.adjust("The new rack.", before: "", after: nil, isKnownWord: known).code, "none")
        XCTAssertEqual(CaretFit.adjust("The new rack.", before: nil, after: nil, isKnownWord: known).code, "none")
    }

    func testIAcronymsNamesAndTermsKeepTheirCapital() {
        XCTAssertEqual(CaretFit.adjust("I think so.", before: "and ", after: nil, isKnownWord: known).text, "I think so.")
        XCTAssertEqual(CaretFit.adjust("I'm in.", before: "and ", after: nil, isKnownWord: known).text, "I'm in.")
        XCTAssertEqual(CaretFit.adjust("CRM is down.", before: "and ", after: nil, isKnownWord: known).text, "CRM is down.")
        XCTAssertEqual(CaretFit.adjust("NetSuite is down.", before: "and ", after: nil, isKnownWord: known).text, "NetSuite is down.")
        XCTAssertEqual(CaretFit.adjust("Nathan said yes.", before: "and ", after: nil, isKnownWord: known).text, "Nathan said yes.")
        XCTAssertEqual(CaretFit.adjust("Ship it.", before: "and ", after: nil, terms: ["Ship"], isKnownWord: known).text, "Ship it.")
    }

    func testALowercaseContinuationDropsOneFullStop() {
        let r = CaretFit.adjust("The new rack.", before: "Done. ", after: " and the bench", isKnownWord: known)
        XCTAssertEqual(r.text, "The new rack")
        XCTAssertEqual(r.code, "nostop")
        XCTAssertEqual(CaretFit.adjust("Ready?", before: nil, after: "and", isKnownWord: known).text, "Ready?")
        XCTAssertEqual(CaretFit.adjust("Wait...", before: nil, after: "and", isKnownWord: known).text, "Wait...")
        XCTAssertEqual(CaretFit.adjust("The rack.", before: nil, after: "The bench", isKnownWord: known).code, "none")
    }

    func testBothTogether() {
        let r = CaretFit.adjust("The new rack.", before: "send ", after: " today", isKnownWord: known)
        XCTAssertEqual(r.text, "the new rack")
        XCTAssertEqual(r.code, "lower+nostop")
    }

    /// The leading space is TextInserter's job and is decided from the first
    /// character; CaretFit never changes whether that is a letter.
    func testFirstCharacterKindNeverChanges() {
        let r = CaretFit.adjust("The new rack.", before: "send", after: nil, isKnownWord: known)
        XCTAssertEqual(r.text.first?.isLetter, true)
    }
}

final class AppKindTests: XCTestCase {
    func testKnownAppsAndFallbacks() {
        XCTAssertEqual(AppKind.from(bundleID: "com.apple.mail"), .email)
        XCTAssertEqual(AppKind.from(bundleID: "com.tinyspeck.slackmacgap"), .chat)
        XCTAssertEqual(AppKind.from(bundleID: "com.jetbrains.intellij"), .code)
        XCTAssertEqual(AppKind.from(bundleID: "com.mitchellh.ghostty"), .terminal)
        XCTAssertEqual(AppKind.from(bundleID: "com.google.Chrome"), .browser)
        XCTAssertEqual(AppKind.from(bundleID: "com.apple.Notes"), .document)
        XCTAssertEqual(AppKind.from(bundleID: "com.example.unknown"), .other)
        XCTAssertEqual(AppKind.from(bundleID: nil), .other)
    }
}

final class FastModeModelTests: XCTestCase {
    func testFastModeGivesTheModelNoDictionaryAndAlwaysKeepsIt() {
        let vocab = CleanupVocabulary(dictionary: ["Tori", "Giuseppe"], corrections: [:], phrases: [])
        XCTAssertEqual(CleanupRouter.modelDictionary(mode: .fast, vocabulary: vocab), [])
        XCTAssertEqual(CleanupRouter.modelDictionary(mode: .alwaysModel, vocabulary: vocab), ["Tori", "Giuseppe"])
        // prepare and clean use the same function, so in Fast mode the
        // prepared session's key is the key clean looks for.
        XCTAssertEqual(FoundationModelsCleanup.dictionaryKey(CleanupRouter.modelDictionary(mode: .fast, vocabulary: vocab)),
                       FoundationModelsCleanup.dictionaryKey([]))
    }

    func testWithoutTheDictionaryAnInventedNameEarnsNoAllowance() {
        // The same answer passes when the dictionary is given (the old
        // allowance for a dictionary correction) and fails without it.
        let raw = "please send the quote to giusepe before lunch"
        let cleaned = "Please send the quote to VERVE Tori Functional Trainer before lunch."
        let dictionary = ["VERVE", "Tori", "Functional", "Trainer"]
        XCTAssertNil(CleanupRouter.guardRailFailure(raw: raw, cleaned: cleaned, dictionary: dictionary,
                                                     phrases: [], backendName: "t"))
        XCTAssertNotNil(CleanupRouter.guardRailFailure(raw: raw, cleaned: cleaned, dictionary: [],
                                                        phrases: [], backendName: "t"))
    }
}

final class FocusWalkBudgetTests: XCTestCase {
    func testTheWalkGetsOnlyWhatIsLeft() {
        XCTAssertEqual(FocusContext.walkAllowance(elapsed: 0), 0.25)
        XCTAssertEqual(FocusContext.walkAllowance(elapsed: 0.3)!, 0.2, accuracy: 1e-9)
        XCTAssertEqual(FocusContext.walkAllowance(elapsed: 0.44)!, 0.06, accuracy: 1e-9)
        XCTAssertNil(FocusContext.walkAllowance(elapsed: 0.46))
        XCTAssertNil(FocusContext.walkAllowance(elapsed: 0.7))
        // Worst case stays inside the hard cap: budget plus one slow element.
        XCTAssertLessThan(FocusContext.walkBudgetSeconds + 0.08, FocusContext.snapshotTimeout)
    }
}

final class PreparedModelTests: XCTestCase {
    func testAPreparedSessionIsTakenOnceAndOnlyForTheSameDictionary() async {
        let holder = PreparedSessionHolder()
        let session = NSObject()
        await holder.put(session, dictionaryKey: "a")
        let wrongKey = await holder.take(dictionaryKey: "b")
        XCTAssertNil(wrongKey)
        // A miss still empties the holder: a session is never reused.
        let afterMiss = await holder.take(dictionaryKey: "a")
        XCTAssertNil(afterMiss)

        await holder.put(session, dictionaryKey: "a")
        let hit = await holder.take(dictionaryKey: "a")
        XCTAssertTrue(hit === session)
        let second = await holder.take(dictionaryKey: "a")
        XCTAssertNil(second)
    }

    func testAStaleSessionIsNotUsed() async {
        let holder = PreparedSessionHolder()
        await holder.put(NSObject(), dictionaryKey: "a")
        let later = Date().addingTimeInterval(PreparedSessionHolder.maximumAgeSeconds + 1)
        let stale = await holder.take(dictionaryKey: "a", now: later)
        XCTAssertNil(stale)
    }

    func testTheResponseCapIsGenerous() {
        let raw = String(repeating: "word ", count: 40) // 200 characters
        let cap = FoundationModelsCleanup.maximumResponseTokens(for: raw)
        // 200 characters is about 50 tokens of English; the cap is far above it.
        XCTAssertGreaterThanOrEqual(cap, 150)
        XCTAssertGreaterThan(FoundationModelsCleanup.maximumResponseTokens(for: ""), 0)
    }

    func testTheInstructionBlockIsUnchanged() {
        let text = FoundationModelsCleanup.instructions(dictionary: ["Tori"])
        XCTAssertTrue(text.hasPrefix(cleanupSystemPrompt + dictionaryPromptAddendum(["Tori"]) + "\n\nExamples:\n"))
    }
}

final class UsageLogExtrasTests: XCTestCase {
    func testNewFieldsAreOmittedWhenNilAndWrittenWhenSet() throws {
        let encoder = JSONEncoder()
        func entry(_ extras: UsageLog.Extras) -> UsageLog.Entry {
            UsageLog.Entry(ts: "t", mode: "hotkey", audio_seconds: 1, raw_chars: 1, cleaned_chars: 1,
                           stt_ms: 1, cleanup_ms: 1, cleanup_backend: "rules", raw_text: "", cleaned_text: "",
                           input_device: nil, stt_confidence: nil, rms: nil, outcome: "inserted",
                           stt_finish_ms: nil, batch_ms: nil, insert_ms: nil,
                           total_ms: extras.totalMs, tail_ms: extras.tailMs, cleanup_path: extras.cleanupPath,
                           app: extras.app, app_kind: extras.appKind, context_terms: extras.contextTerms,
                           names_fixed: extras.namesFixed, caret_fit: extras.caretFit)
        }
        let empty = String(data: try encoder.encode(entry(UsageLog.Extras())), encoding: .utf8)!
        XCTAssertFalse(empty.contains("total_ms"))
        XCTAssertFalse(empty.contains("caret_fit"))
        let full = String(data: try encoder.encode(entry(UsageLog.Extras(totalMs: 640, tailMs: 180, cleanupPath: "rules",
                                                                            app: "com.apple.mail", appKind: "email",
                                                                            contextTerms: 12, namesFixed: 1, caretFit: "lower"))),
                          encoding: .utf8)!
        for key in ["\"total_ms\":640", "\"tail_ms\":180", "\"cleanup_path\":\"rules\"", "\"app_kind\":\"email\"",
                    "\"context_terms\":12", "\"names_fixed\":1", "\"caret_fit\":\"lower\""] {
            XCTAssertTrue(full.contains(key), key)
        }
    }
}
