import XCTest
@testable import WhisperFlow

final class UpdateCheckTests: XCTestCase {
    func testDevBuildNeverReportsUpdate() async {
        // No stamped commit (swift build / swift run) must never nag, even
        // when GitHub is reachable.
        let r = await UpdateCheck.check(currentCommit: nil)
        XCTAssertNil(r)
        let r2 = await UpdateCheck.check(currentCommit: "unknown")
        XCTAssertNil(r2)
    }

    private func isUpdate(_ tag: String, _ commit: String?, _ version: String?) -> Bool {
        UpdateCheck.isUpdate(tag: tag, currentCommit: commit, currentVersion: version)
    }

    func testOlderReleaseNeverOfferedToNewerBuild() {
        // 4 Dec 2026: v2026.12.4 started before its own release was published,
        // so GitHub's latest was still the October build.
        XCTAssertFalse(isUpdate("v2026.10.20-be81a5c", "69e617d", "2026.12.4"))
    }

    func testNewerReleaseIsOffered() {
        XCTAssertTrue(isUpdate("v2026.12.04-69e617d", "be81a5c", "2026.10.20"))
    }

    func testOwnBuildIsNeverAnUpdate() {
        XCTAssertFalse(isUpdate("v2026.12.04-69e617d", "69e617d", "2026.12.4"))
        XCTAssertFalse(isUpdate("v2026.12.04-69e617d", "69e617d", "2026.10.20"))
        XCTAssertFalse(isUpdate("v2026.12.04-69e617d", "69e617d", "2027.1.1"))
        XCTAssertFalse(isUpdate("v2026.12.04-69e617d", "69e617d", nil))
    }

    func testSameDayDifferentShaIsAnUpdate() {
        // Same-day re-releases happen (three on 2026.09.05).
        XCTAssertTrue(isUpdate("v2026.09.05-bbbbbbb", "aaaaaaa", "2026.9.5"))
    }

    func testPaddedAndUnpaddedDatesCompareEqual() {
        XCTAssertEqual(UpdateCheck.releaseDate("v2026.12.04-69e617d")?.day, 4)
        let padded = UpdateCheck.releaseDate("2026.12.04")
        let unpadded = UpdateCheck.releaseDate("2026.12.4")
        XCTAssertNotNil(padded)
        XCTAssertTrue(padded! == unpadded!)
        // Equal dates are not "older", so a different sha is still offered.
        XCTAssertTrue(isUpdate("v2026.12.04-bbbbbbb", "aaaaaaa", "2026.12.4"))
        XCTAssertTrue(isUpdate("v2026.12.4-bbbbbbb", "aaaaaaa", "v2026.12.04"))
    }

    func testDatesCompareAsNumbersNotText() {
        // As text "2026.9.5" > "2026.10.20"; as dates it is earlier.
        XCTAssertFalse(isUpdate("v2026.9.5-bbbbbbb", "aaaaaaa", "2026.10.20"))
        XCTAssertTrue(isUpdate("v2026.10.20-bbbbbbb", "aaaaaaa", "2026.9.5"))
    }

    func testYearBoundary() {
        XCTAssertTrue(isUpdate("v2027.01.02-aaaaaaa", "bbbbbbb", "2026.12.31"))
        XCTAssertFalse(isUpdate("v2026.12.31-aaaaaaa", "bbbbbbb", "2027.1.2"))
    }

    func testUnparseableSideKeepsShaOnlyBehaviour() {
        XCTAssertTrue(isUpdate("nightly-bbbbbbb", "aaaaaaa", "2026.12.4"))
        XCTAssertTrue(isUpdate("v2026.10.20-bbbbbbb", "aaaaaaa", nil))
        XCTAssertTrue(isUpdate("v2026.10.20-bbbbbbb", "aaaaaaa", "dev"))
        XCTAssertTrue(isUpdate("v2026.10.20-bbbbbbb", "aaaaaaa", "2026.12"))
        XCTAssertNil(UpdateCheck.releaseDate("2026.13.1"))
        XCTAssertNil(UpdateCheck.releaseDate("2026.12.4x"))
    }

    func testNoUsableCommitNeverAnUpdate() {
        XCTAssertFalse(isUpdate("v2027.01.02-aaaaaaa", nil, "2026.12.4"))
        XCTAssertFalse(isUpdate("v2027.01.02-aaaaaaa", "", "2026.12.4"))
        XCTAssertFalse(isUpdate("v2027.01.02-aaaaaaa", "unknown", "2026.12.4"))
    }
}
