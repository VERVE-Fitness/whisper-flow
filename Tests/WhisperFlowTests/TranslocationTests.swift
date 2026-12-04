import XCTest
import Darwin
@testable import WhisperFlow

/// 4 Dec 2026, Niall: "I get these pop ups when I open whisper flow, not just
/// on this laptop, but on every laptop I load it on." The installed copy
/// carried the download flag, macOS ran it from a random read-only mount,
/// and the app judged that mount instead of where it really lives. These
/// hold every judgement to the real location.
final class TranslocationTests: XCTestCase {

    /// The path app.log showed on Niall's Mac.
    private let translocated =
        "/private/var/folders/9q/abc/T/AppTranslocation/423FF7EC-319E-4DFE-91AA-E3B360DD0AD4/d/WhisperFlow.app"
    /// The same app, on a later launch: a new UUID every time.
    private let translocatedAgain =
        "/private/var/folders/9q/abc/T/AppTranslocation/0B1C2D3E-4F50-6172-8394-A5B6C7D8E9F0/d/WhisperFlow.app"
    private let home = "/Users/niall"
    private let applications = "/Applications/WhisperFlow.app"
    private let downloads = "/Users/niall/Downloads/WhisperFlow.app"

    // MARK: - Spotting a translocated path

    func testTheTranslocatedPathIsSpottedAndRealPlacesAreNot() {
        XCTAssertTrue(Translocation.isTranslocated(path: translocated))
        XCTAssertFalse(Translocation.isTranslocated(path: applications))
        XCTAssertFalse(Translocation.isTranslocated(path: downloads))
        XCTAssertFalse(Translocation.isTranslocated(path: "~/Downloads/WhisperFlow.app"))
        // The word inside a folder name is not a translocation mount.
        XCTAssertFalse(Translocation.isTranslocated(path: "/Users/x/AppTranslocationNotes/WhisperFlow.app"))
    }

    func testANonTranslocatedPathNeverAsksTheSystem() {
        XCTAssertNil(Translocation.originalPath(forBundlePath: applications))
    }

    // MARK: - Resolving it

    func testATranslocatedPathResolvesToItsOriginalWhenKnown() {
        XCTAssertEqual(Translocation.resolvedBundlePath(translocated, original: { _ in self.applications }),
                       applications)
        XCTAssertEqual(Translocation.resolvedBundlePath(translocated, original: { _ in nil }), translocated)
        var asked = false
        XCTAssertEqual(Translocation.resolvedBundlePath(applications, original: { _ in asked = true; return "/x" }),
                       applications)
        XCTAssertFalse(asked, "a path that is not translocated must never be looked up")
    }

    // MARK: - What a launch does

    private func placement(_ running: String, original: String?,
                           declined: [String] = [], arguments: [String] = ["WhisperFlow"]) -> SelfUpdater.LaunchPlacement {
        SelfUpdater.launchPlacement(runningPath: running, originalPath: original, home: home,
                                    declinedPaths: declined, arguments: arguments)
    }

    /// The fault itself: installed in /Applications, run from a mount. No
    /// alert; take the flag off and restart from the real copy.
    func testAnInstalledCopyRunFromAMountIsFixedSilently() {
        XCTAssertEqual(placement(translocated, original: applications),
                       .clearQuarantineAndRelaunch(installed: applications))
        XCTAssertEqual(placement(translocated, original: "/Users/niall/Applications/WhisperFlow.app"),
                       .clearQuarantineAndRelaunch(installed: "/Users/niall/Applications/WhisperFlow.app"))
    }

    /// One try per launch chain: the copy the fix restarted never restarts
    /// again, so a flag that will not come off cannot become a loop.
    func testTheRestartedCopyNeverRestartsAgain() {
        XCTAssertEqual(placement(translocated, original: applications,
                                 arguments: ["WhisperFlow", SelfUpdater.relaunchedAfterUnquarantineArgument]),
                       .fine)
    }

    /// A downloaded copy run from a mount is named by its real folder
    /// ("Downloads"), never "d", and moved from the real place.
    func testADownloadedCopyRunFromAMountIsOfferedTheMoveByItsRealFolder() {
        XCTAssertEqual(placement(translocated, original: downloads),
                       .offerMove(from: downloads, folder: "Downloads"))
    }

    /// "Not now never sticks": it was stored against the mount path, which
    /// is new every launch. Stored against the original, it holds.
    func testNotNowHoldsAcrossLaunchesWithANewMountEachTime() {
        XCTAssertEqual(placement(translocated, original: downloads, declined: [downloads]), .leaveAlone)
        XCTAssertEqual(placement(translocatedAgain, original: downloads, declined: [downloads]), .leaveAlone)
    }

    /// With no original to go on, nothing is offered: never a move of a
    /// temporary copy, and never "running from d".
    func testAMountWithNoKnownOriginalIsLeftAlone() {
        XCTAssertEqual(placement(translocated, original: nil), .leaveAlone)
    }

    /// Paths that were never translocated behave as before.
    func testOrdinaryPathsAreJudgedAsBefore() {
        XCTAssertEqual(placement(applications, original: nil), .fine)
        XCTAssertEqual(placement("/Users/niall/Applications/WhisperFlow.app", original: nil), .fine)
        XCTAssertEqual(placement(downloads, original: nil), .offerMove(from: downloads, folder: "Downloads"))
        XCTAssertEqual(placement(downloads, original: nil, declined: [downloads]), .leaveAlone)
        // The original lookup only matters for a translocated path.
        XCTAssertEqual(placement(downloads, original: applications), .offerMove(from: downloads, folder: "Downloads"))
    }

    func testTheUnquarantineRestartCountsAsTheReplacement() {
        XCTAssertTrue(SelfUpdater.isReplacementLaunch(
            arguments: ["WhisperFlow", SelfUpdater.relaunchedAfterUnquarantineArgument]))
        XCTAssertEqual(SelfUpdater.relaunchedAfterUnquarantineArgument, "--relaunched-after-unquarantine")
        XCTAssertFalse(SelfUpdater.didSelfUpdate(
            arguments: ["WhisperFlow", SelfUpdater.relaunchedAfterUnquarantineArgument]))
    }

    // MARK: - "Not now" is stored against the original

    @MainActor
    func testNotNowStoresTheOriginalPathNotTheMount() async {
        let suite = "TranslocationTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var askedFolder: String?
        await SelfUpdater.offerMoveToApplications(bundlePath: translocated,
                                                  home: home,
                                                  defaults: defaults,
                                                  arguments: ["WhisperFlow"],
                                                  packaged: true,
                                                  original: { _ in self.downloads },
                                                  ask: { folder in askedFolder = folder; return false })
        XCTAssertEqual(askedFolder, "Downloads")
        XCTAssertEqual(defaults.stringArray(forKey: SelfUpdater.declinedMoveDefaultsKey), [downloads])

        // The next launch, a new mount, the same original: not asked again.
        askedFolder = nil
        await SelfUpdater.offerMoveToApplications(bundlePath: translocatedAgain,
                                                  home: home,
                                                  defaults: defaults,
                                                  arguments: ["WhisperFlow"],
                                                  packaged: true,
                                                  original: { _ in self.downloads },
                                                  ask: { folder in askedFolder = folder; return false })
        XCTAssertNil(askedFolder)
    }

    // MARK: - The download flag

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wf-translocation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func setQuarantine(_ url: URL) {
        let value = "00c1;00000000;;59E12384-0000-0000-0000-000000000000"
        let result = value.withCString { ptr in
            setxattr(url.path, Translocation.quarantineAttribute, ptr, strlen(ptr), 0, XATTR_NOFOLLOW)
        }
        XCTAssertEqual(result, 0, "could not set the quarantine attribute for the test")
    }

    func testTheDownloadFlagComesOffAndClearingACleanCopyIsFine() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bundle = dir.appendingPathComponent("WhisperFlow.app", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents"),
                                                withIntermediateDirectories: true)
        setQuarantine(bundle)
        XCTAssertTrue(Translocation.hasQuarantine(at: bundle.path))
        XCTAssertTrue(Translocation.stripQuarantine(at: bundle.path))
        XCTAssertFalse(Translocation.hasQuarantine(at: bundle.path))
        // Nothing left to remove still counts as done.
        XCTAssertTrue(Translocation.stripQuarantine(at: bundle.path))
    }

    // MARK: - Installing without ever being left with nothing

    private func makeBundle(at url: URL, marker: String) throws {
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try Data(marker.utf8).write(to: contents.appendingPathComponent("marker"))
    }

    private func marker(in bundle: URL) -> String? {
        (try? Data(contentsOf: bundle.appendingPathComponent("Contents/marker"))).flatMap { String(data: $0, encoding: .utf8) }
    }

    private func incomingSiblings(of target: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: target.deletingLastPathComponent().path)) ?? []
        return names.filter { $0.contains(".incoming-") }
    }

    /// Stands in for the Trash: the tests must not fill the person's Trash.
    private final class Discards {
        var urls: [URL] = []
        func discard(_ url: URL) throws -> URL? {
            urls.append(url)
            try FileManager.default.removeItem(at: url)
            return nil
        }
    }

    func testASuccessfulMoveLeavesOneCleanCopyAtTheTarget() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("Downloads/WhisperFlow.app", isDirectory: true)
        let target = dir.appendingPathComponent("Applications/WhisperFlow.app", isDirectory: true)
        try makeBundle(at: source, marker: "new")
        try makeBundle(at: target, marker: "old")
        setQuarantine(source)

        let discards = Discards()
        try SelfUpdater.install(from: source, to: target, source: .copyThenDiscard, discard: discards.discard)

        XCTAssertEqual(marker(in: target), "new")
        XCTAssertEqual(incomingSiblings(of: target), [])
        XCTAssertFalse(Translocation.hasQuarantine(at: target.path), "the installed copy must not carry the download flag")
        XCTAssertEqual(discards.urls.map(\.path), [target.path, source.path],
                       "the old install and the copy in Downloads both go, so two copies never run at once")
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func testAnUpdateMovesTheNewCopyIntoPlace() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("unpacked/WhisperFlow.app", isDirectory: true)
        let target = dir.appendingPathComponent("Applications/WhisperFlow.app", isDirectory: true)
        try makeBundle(at: source, marker: "new")
        try makeBundle(at: target, marker: "old")

        let discards = Discards()
        try SelfUpdater.install(from: source, to: target, source: .move, discard: discards.discard)

        XCTAssertEqual(marker(in: target), "new")
        XCTAssertEqual(incomingSiblings(of: target), [])
        XCTAssertEqual(discards.urls.map(\.path), [target.path], "only the old install is thrown away")
    }

    /// The 4 Dec failure: the old order trashed the working install before
    /// the new copy existed. A source that is not there must leave the
    /// install exactly as it was.
    func testAFailedInstallLeavesTheExistingCopyUntouched() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("Downloads/WhisperFlow.app", isDirectory: true)
        let target = dir.appendingPathComponent("Applications/WhisperFlow.app", isDirectory: true)
        try makeBundle(at: target, marker: "old")
        let before = try Data(contentsOf: target.appendingPathComponent("Contents/marker"))

        let discards = Discards()
        XCTAssertThrowsError(try SelfUpdater.install(from: source, to: target, source: .copyThenDiscard,
                                                     discard: discards.discard))

        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("Contents/marker")), before)
        XCTAssertEqual(discards.urls, [])
        XCTAssertEqual(incomingSiblings(of: target), [])
    }

    /// The old copy cannot be moved out of the way: the staged copy is
    /// cleaned up and the install stays.
    func testWhenTheOldCopyCannotGoTheStagedCopyIsRemoved() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("Downloads/WhisperFlow.app", isDirectory: true)
        let target = dir.appendingPathComponent("Applications/WhisperFlow.app", isDirectory: true)
        try makeBundle(at: source, marker: "new")
        try makeBundle(at: target, marker: "old")

        XCTAssertThrowsError(try SelfUpdater.install(from: source, to: target, source: .copyThenDiscard,
                                                     discard: { _ in throw CocoaError(.fileWriteNoPermission) }))
        XCTAssertEqual(marker(in: target), "old")
        XCTAssertEqual(marker(in: source), "new", "the source is only thrown away after a successful install")
        XCTAssertEqual(incomingSiblings(of: target), [])
    }

    func testTheStagedCopyIsAHiddenSiblingOfTheTarget() {
        let id = UUID(uuidString: "423FF7EC-319E-4DFE-91AA-E3B360DD0AD4")!
        XCTAssertEqual(SelfUpdater.incomingURL(for: URL(fileURLWithPath: applications), id: id).path,
                       "/Applications/.WhisperFlow.app.incoming-423FF7EC-319E-4DFE-91AA-E3B360DD0AD4")
    }

    // MARK: - The relaunch helper

    func testTheHelperCarriesThePathAndArgumentAsParameters() {
        let target = "/Volumes/Niall's Disk/Whisper \"Flow\"/WhisperFlow.app"
        let helper = SelfUpdater.relaunchHelper(pid: 4242, target: target,
                                                argument: SelfUpdater.relaunchedAfterMoveArgument)
        XCTAssertEqual(helper.launchPath, "/bin/sh")
        XCTAssertEqual(helper.arguments.count, 5)
        XCTAssertEqual(helper.arguments[0], "-c")
        XCTAssertEqual(Array(helper.arguments[2...]), ["sh", target, SelfUpdater.relaunchedAfterMoveArgument])
        let script = helper.arguments[1]
        XCTAssertFalse(script.contains(target), "the path must never be part of the script text")
        XCTAssertTrue(script.contains("kill -0 4242"))
        XCTAssertTrue(script.contains("/usr/bin/open -n \"$1\" --args \"$2\""))
        XCTAssertTrue(script.contains("75"), "gives up after 15 s (75 waits of 0.2 s)")
    }

    /// Runs the real script with `printf` in place of `open`, against a
    /// process that has already gone, to prove a path with spaces and quotes
    /// arrives as one piece. Nothing is opened.
    func testThePathSurvivesTheShellIntact() throws {
        let done = Process()
        done.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try done.run()
        done.waitUntilExit()

        let target = "/Volumes/Niall's Disk/Whisper \"Flow\"/WhisperFlow.app"
        let helper = SelfUpdater.relaunchHelper(pid: done.processIdentifier, target: target,
                                                argument: "--relaunched-after-move", opener: "/usr/bin/printf '%s|'")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: helper.launchPath)
        process.arguments = helper.arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(out, "-n|\(target)|--args|--relaunched-after-move|")
    }
}
