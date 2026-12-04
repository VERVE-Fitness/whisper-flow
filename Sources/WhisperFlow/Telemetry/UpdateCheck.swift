import Foundation

/// Once-a-launch (and every 6 h thereafter) check of the GitHub release feed
/// so the menu bar can say "Update available" -- without this, a colleague
/// who installed once never finds out a fix shipped. Sends nothing but the
/// request itself (no identifiers, no usage data); the only network traffic
/// this app otherwise makes is the one-time model downloads.
///
/// Release tags are `v<date>-<short sha>`; the running build carries its
/// short sha in Info.plist (`WFGitCommit`, stamped by make-app.sh). "Newer"
/// means "the latest release's tag does not end in our sha, and its date is
/// not earlier than our own version's date". The sha test stays correct even
/// if the version string were ever left un-bumped. The date test exists
/// because on 4 Dec 2026 a v2026.12.4 build ran 51 seconds before its own
/// release was published, GitHub's latest was still v2026.10.20, and the menu
/// offered that older release as an update.
enum UpdateCheck {
    struct Result: Equatable {
        let tag: String
        let downloadPage: URL
    }

    static let latestReleaseAPI = URL(string: "https://api.github.com/repos/VERVE-Fitness/whisper-flow/releases/latest")!
    static let downloadPage = URL(string: "https://flow.vervefitness.ai/whisper")!
    /// The asset the one-click update downloads. `releases/latest/download`
    /// always points at the newest release, so this never needs editing for a
    /// new build, and it is the same file the download page links to.
    static let latestZip = URL(string: "https://github.com/VERVE-Fitness/whisper-flow/releases/latest/download/WhisperFlow.zip")!
    static let interval: TimeInterval = 6 * 60 * 60

    /// Returns a Result when a different build is published, nil when this
    /// build is current or the check couldn't be made (offline, rate limit).
    static func check(currentCommit: String?, currentVersion: String? = nil) async -> Result? {
        var request = URLRequest(url: latestReleaseAPI)
        request.timeoutInterval = 8
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = obj["tag_name"] as? String else { return nil }
        guard isUpdate(tag: tag, currentCommit: currentCommit, currentVersion: currentVersion) else { return nil }
        return Result(tag: tag, downloadPage: downloadPage)
    }

    /// Pure decision behind `check`, kept apart from the network so it can be
    /// tested. True when `tag` should be offered as an update to this build.
    static func isUpdate(tag: String, currentCommit: String?, currentVersion: String?) -> Bool {
        guard let currentCommit, !currentCommit.isEmpty, currentCommit != "unknown" else {
            // Dev build with no stamped commit: never nag.
            return false
        }
        if tag.hasSuffix("-" + currentCommit) { return false }
        // Never offer a release dated before the build we are running. Same
        // date with a different sha stays an update: there have been several
        // releases in one day (three on 2026.09.05).
        if let tagDate = releaseDate(tag), let ownDate = releaseDate(currentVersion),
           (tagDate.year, tagDate.month, tagDate.day) < (ownDate.year, ownDate.month, ownDate.day) {
            return false
        }
        // Anything we could not parse keeps the old sha-only behaviour, so a
        // malformed tag never hides a real fix.
        return true
    }

    /// Reads "YYYY.M.D" from the front of a tag or version, with or without a
    /// leading "v" and with or without zero padding, ignoring anything after
    /// the day ("-69e617d"). Numbers, not text, because "2026.9.5" sorts after
    /// "2026.10.20" as a string.
    static func releaseDate(_ s: String?) -> (year: Int, month: Int, day: Int)? {
        guard var s else { return nil }
        if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
        let parts = s.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let dayDigits = parts[2].prefix(while: { $0.isASCII && $0.isNumber })
        guard parts[0].count == 4, parts[0].allSatisfy({ $0.isASCII && $0.isNumber }),
              (1...2).contains(parts[1].count), parts[1].allSatisfy({ $0.isASCII && $0.isNumber }),
              (1...2).contains(dayDigits.count),
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(dayDigits),
              (1...12).contains(month), (1...31).contains(day) else { return nil }
        // Whatever follows the day must be a separator, so "2026.12.4x" is not
        // read as a date.
        let rest = parts[2].dropFirst(dayDigits.count)
        guard rest.isEmpty || rest.first == "-" else { return nil }
        return (year, month, day)
    }
}
