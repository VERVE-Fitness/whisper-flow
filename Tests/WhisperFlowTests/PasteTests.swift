import XCTest
import AppKit
@testable import WhisperFlow

final class FocusRestoreTests: XCTestCase {
    func testSameAppFrontmostPastesWithoutTouchingFocus() async {
        var attempts = 0
        let result = await FocusRestore.run(isOnTarget: { true }, attempt: { attempts += 1 }, sleepMs: { _ in })
        XCTAssertEqual(result, .alreadyThere)
        XCTAssertEqual(attempts, 0, "no Accessibility reads or writes when the target app is in front")
    }

    func testSecondTryBringsTheAppBack() async {
        var checks = 0, attempts = 0, slept: [Int] = []
        let result = await FocusRestore.run(isOnTarget: { checks += 1; return checks >= 3 },
                                            attempt: { attempts += 1 }, sleepMs: { slept.append($0) })
        XCTAssertEqual(result, .restored)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(slept, [25, 25])
    }

    func testGivesUpAfterThreeTriesRatherThanPastingElsewhere() async {
        var attempts = 0
        let result = await FocusRestore.run(isOnTarget: { false }, attempt: { attempts += 1 }, sleepMs: { _ in })
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(result, .failed)
        XCTAssertFalse(result.isOnTarget)
    }
}

final class PasteCheckTests: XCTestCase {
    func testChangedFieldIsLanded() {
        XCTAssertEqual(PasteCheck.outcome(before: "Hi", reads: ["Hi there"], clipboardRead: true), .landed)
        XCTAssertEqual(PasteCheck.outcome(before: "Hi", reads: ["Hi", "Hi there"], clipboardRead: false), .landed)
        XCTAssertEqual(PasteCheck.outcome(before: "", reads: [nil, "x"], clipboardRead: false), .landed)
    }

    func testUnchangedFieldWithNoClipboardReadIsNotLanded() {
        XCTAssertEqual(PasteCheck.outcome(before: "Hi", reads: ["Hi", "Hi"], clipboardRead: false), .notLanded)
    }

    func testUnchangedFieldThatReadTheClipboardIsOnlyUnknown() {
        // A web view that took the paste but has not updated its value yet
        // must not be told to paste again.
        XCTAssertEqual(PasteCheck.outcome(before: "Hi", reads: ["Hi", "Hi"], clipboardRead: true), .unknown)
    }

    func testCharacterCountsWorkTheSameWay() {
        XCTAssertEqual(PasteCheck.outcome(before: 120, reads: [154], clipboardRead: true), .landed)
        XCTAssertEqual(PasteCheck.outcome(before: 120, reads: [120, 120], clipboardRead: false), .notLanded)
        XCTAssertEqual(PasteCheck.outcome(before: 120, reads: [120, 120], clipboardRead: true), .unknown)
        XCTAssertEqual(PasteCheck.outcome(before: 120, reads: [nil, nil], clipboardRead: false), .unknown)
        XCTAssertTrue(PasteCheck.needsSecondRead(before: 120, first: 120))
        XCTAssertFalse(PasteCheck.needsSecondRead(before: 120, first: 130))
    }

    func testNothingToMeasureLeansOnTheClipboardRead() {
        // Terminals, and fields with neither a count nor a value.
        XCTAssertEqual(PasteCheck.outcome(before: Optional<Int>.none, reads: [], clipboardRead: true), .landed)
        XCTAssertEqual(PasteCheck.outcome(before: Optional<Int>.none, reads: [], clipboardRead: false), .unknown)
    }

    func testMeasureChoosesCountThenValueAndNeverReadsATerminal() {
        XCTAssertEqual(PasteMeasure.kind(countSupported: true, isTerminal: false), .count)
        XCTAssertEqual(PasteMeasure.kind(countSupported: true, isTerminal: true), .count)
        XCTAssertEqual(PasteMeasure.kind(countSupported: false, isTerminal: false), .value)
        XCTAssertEqual(PasteMeasure.kind(countSupported: false, isTerminal: true), .none)
        XCTAssertEqual(PasteMeasure.readTimeout, 0.3)
        XCTAssertEqual(PasteMeasure.count(4).countValue, 4)
        XCTAssertNil(PasteMeasure.count(4).textValue)
        XCTAssertEqual(PasteMeasure.value("a").textValue, "a")
        XCTAssertEqual(AppKind.from(bundleID: "com.apple.Terminal"), .terminal)
    }

    func testUnreadableFieldIsUnknown() {
        XCTAssertEqual(PasteCheck.outcome(before: nil, reads: ["x"], clipboardRead: false), .unknown)
        XCTAssertEqual(PasteCheck.outcome(before: "Hi", reads: ["Hi", nil], clipboardRead: false), .unknown)
        XCTAssertEqual(PasteCheck.outcome(before: "Hi", reads: [], clipboardRead: false), .unknown)
    }

    func testSecondReadOnlyWhenTheFirstShowedNothing() {
        XCTAssertFalse(PasteCheck.needsSecondRead(before: "a", first: "ab"))
        XCTAssertTrue(PasteCheck.needsSecondRead(before: "a", first: "a"))
        XCTAssertTrue(PasteCheck.needsSecondRead(before: "a", first: nil))
        XCTAssertFalse(PasteCheck.needsSecondRead(before: Optional<String>.none, first: nil))
        XCTAssertEqual(PasteCheck.firstReadMs, 150)
        XCTAssertEqual(PasteCheck.secondReadMs, 500)
        XCTAssertEqual(PasteCheck.Outcome.notLanded.rawValue, "not_landed")
    }
}

final class ClipboardRestoreTests: XCTestCase {
    func testRestoreHalfASecondAfterTheReadOrOneSecondWithout() {
        let posted = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(ClipboardRestore.deadline(postedAt: posted, readAt: nil), posted.addingTimeInterval(1.0))
        XCTAssertEqual(ClipboardRestore.deadline(postedAt: posted, readAt: posted.addingTimeInterval(0.04)),
                       posted.addingTimeInterval(0.54))
    }

    func testNeverRestoreOverSomethingCopiedSince() {
        XCTAssertTrue(ClipboardRestore.shouldRestore(currentChangeCount: 7, ourChangeCount: 7, keepOurs: false))
        XCTAssertFalse(ClipboardRestore.shouldRestore(currentChangeCount: 8, ourChangeCount: 7, keepOurs: false))
        XCTAssertFalse(ClipboardRestore.shouldRestore(currentChangeCount: 7, ourChangeCount: 7, keepOurs: true))
    }

    @MainActor
    func testSnapshotRoundTripsEveryItemAndType() {
        let pb = NSPasteboard(name: NSPasteboard.Name("wf-test-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        let a = NSPasteboardItem()
        a.setString("plain", forType: .string)
        a.setData(Data("{\\rtf1 x}".utf8), forType: .rtf)
        let b = NSPasteboardItem()
        b.setData(Data([0x89, 0x50, 0x4E, 0x47]), forType: .png)
        pb.clearContents()
        pb.writeObjects([a, b])
        let snap = ClipboardSnapshot.capture(pb)!
        XCTAssertEqual(snap.items.count, 2)

        pb.clearContents()
        pb.setString("dictated", forType: .string)
        snap.restore(to: pb)
        XCTAssertEqual(ClipboardSnapshot.capture(pb)?.items, snap.items)
        XCTAssertEqual(pb.pasteboardItems?.first?.string(forType: .string), "plain")
        XCTAssertEqual(pb.pasteboardItems?.last?.data(forType: .png), Data([0x89, 0x50, 0x4E, 0x47]))
    }

    @MainActor
    func testEmptyClipboardRestoresEmpty() {
        let pb = NSPasteboard(name: NSPasteboard.Name("wf-test-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        pb.clearContents()
        let snap = ClipboardSnapshot.capture(pb)!
        pb.setString("dictated", forType: .string)
        snap.restore(to: pb)
        XCTAssertNil(pb.string(forType: .string))
    }

    func testWhichSnapshotIsRestored() {
        // Full snapshot ready and nothing copied since: every item and type.
        XCTAssertEqual(ClipboardRestoreSource.choose(keyUpChangeCount: 5, fullSnapshotChangeCount: 5,
                                                     changeCountAtPaste: 5), .full)
        // Snapshot not finished (or timed out): the string saved at key-up.
        XCTAssertEqual(ClipboardRestoreSource.choose(keyUpChangeCount: 5, fullSnapshotChangeCount: nil,
                                                     changeCountAtPaste: 5), .keyUpString)
        // Something copied after key-up: the string on the clipboard now.
        XCTAssertEqual(ClipboardRestoreSource.choose(keyUpChangeCount: 5, fullSnapshotChangeCount: 5,
                                                     changeCountAtPaste: 6), .currentString)
        XCTAssertEqual(ClipboardRestoreSource.choose(keyUpChangeCount: -1, fullSnapshotChangeCount: nil,
                                                     changeCountAtPaste: 3), .currentString)
        XCTAssertEqual(ClipboardSave.fullCaptureLimit, 0.25)
    }

    @MainActor
    func testSaveReadsTheStringAtOnceAndTheFullSnapshotInTheBackground() async throws {
        let pb = NSPasteboard(name: NSPasteboard.Name("wf-test-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        pb.clearContents()
        pb.setString("before", forType: .string)
        let save = ClipboardSave.begin(pb)
        XCTAssertEqual(save.string, "before")
        XCTAssertEqual(save.changeCount, pb.changeCount)
        for _ in 0..<50 where save.full == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(save.full?.changeCount, pb.changeCount)
        XCTAssertEqual(save.full?.items.first?.entries.first?.type, .string)
    }

    func testProviderRecordsTheFirstRead() {
        let provider = PasteDataProvider(text: "Hello")
        XCTAssertNil(provider.readAt)
        let item = NSPasteboardItem()
        provider.pasteboard(nil, item: item, provideDataForType: .string)
        XCTAssertNotNil(provider.readAt)
        XCTAssertEqual(item.string(forType: .string), "Hello")
        XCTAssertEqual(PasteboardMarkers.transient.rawValue, "org.nspasteboard.TransientType")
        XCTAssertEqual(PasteboardMarkers.concealed.rawValue, "org.nspasteboard.ConcealedType")
    }
}

final class PasteKeyTests: XCTestCase {
    func testQwertyUsesNine() {
        XCTAssertEqual(PasteKey.keyCode { $0 == 9 ? "v" : "x" }, 9)
    }

    func testOtherLayoutsFindTheirV() {
        // Dvorak puts V on key code 47.
        XCTAssertEqual(PasteKey.keyCode { $0 == 47 ? "V" : ($0 == 9 ? "." : "q") }, 47)
    }

    func testFallsBackToNine() {
        XCTAssertEqual(PasteKey.keyCode { _ in nil }, 9)
    }

    @MainActor
    func testCurrentLayoutGivesAKeyCode() {
        XCTAssertLessThan(PasteKey.current(), 128)
    }
}

final class PasteUsageTests: XCTestCase {
    func testUsageEntryWritesPasteCheck() throws {
        var extras = UsageLog.Extras()
        extras.pasteCheck = PasteCheck.Outcome.notLanded.rawValue
        let entry = UsageLog.makeEntry(mode: "hotkey", audioSeconds: 1, rawChars: 0, cleanedChars: 0,
                                       sttMs: 0, cleanupMs: 0, cleanupBackend: "-", extras: extras)
        XCTAssertTrue(String(data: try JSONEncoder().encode(entry), encoding: .utf8)!.contains("\"paste_check\":\"not_landed\""))
    }
}
