import Foundation
import Darwin

/// Where the app really lives, when macOS is running it from somewhere else.
///
/// On 4 Dec 2026 (macOS 27.2, v2026.10.20) every launch on Niall's Mac asked
/// "Move Whisper Flow to Applications? It is running from d." although the
/// app was already in /Applications. The installed copy carried the
/// `com.apple.quarantine` download flag, and a quarantined app that was not
/// put in place by a Finder drag is run by macOS through App Translocation:
/// from a read-only mount at a random path such as
/// `/private/var/folders/.../AppTranslocation/<UUID>/d/WhisperFlow.app`, with
/// a new UUID on every launch. The app saw that path, decided it was "in d",
/// and pressing Move threw the real install in the Trash and failed to start
/// the copy it put back ("-47"). The flag got there in the first place
/// because this app's own Move copied a downloaded copy into /Applications:
/// a copy made by code keeps the attribute, only a Finder drag drops it.
///
/// Everything here is about seeing through that: finding the original path
/// behind a translocated one, and taking the download flag off a copy that is
/// already installed so macOS stops running it from a temporary mount.
enum Translocation {

    static let quarantineAttribute = "com.apple.quarantine"

    /// Pure. True when the path runs through an App Translocation mount. It
    /// matches the whole path component, so a folder that merely has the word
    /// in its name (`AppTranslocationNotes`) is not mistaken for one.
    static func isTranslocated(path: String) -> Bool {
        let standard = (path as NSString).standardizingPath
        return (standard + "/").contains("/AppTranslocation/")
    }

    /// `CFURLRef SecTranslocateCreateOriginalPathForURL(CFURLRef, CFErrorRef *)`.
    /// It returns a +1 retained URL, hence `Unmanaged`.
    private typealias OriginalPathFunction = @convention(c) (
        CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?
    ) -> Unmanaged<CFURL>?

    /// The folder the person actually put the app in, asked of the system.
    /// The call is in the Security framework but not in its public Swift
    /// headers, so it is looked up at run time, the same way Sparkle and
    /// LetsMove do it. Nil when the path is not translocated, the symbol is
    /// missing, the call fails, or the answer is empty or itself translocated.
    static func originalPath(forBundlePath bundlePath: String) -> String? {
        guard isTranslocated(path: bundlePath) else { return nil }
        guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY),
              let symbol = dlsym(handle, "SecTranslocateCreateOriginalPathForURL") else {
            SelfUpdater.log("SecTranslocateCreateOriginalPathForURL is not available on this macOS")
            return nil
        }
        let function = unsafeBitCast(symbol, to: OriginalPathFunction.self)
        var error: Unmanaged<CFError>?
        let translocated = URL(fileURLWithPath: bundlePath) as CFURL
        guard let result = function(translocated, &error) else {
            let reason = error.map { String(describing: $0.takeRetainedValue()) } ?? "no reason given"
            SelfUpdater.log("could not find where the translocated copy really lives: \(reason)")
            return nil
        }
        error?.release()
        let url = result.takeRetainedValue() as URL
        let path = url.path
        guard !path.isEmpty, !isTranslocated(path: path) else { return nil }
        return path
    }

    /// The original path when `bundlePath` is translocated and the system
    /// knows where it came from; otherwise `bundlePath` unchanged. `original`
    /// is only replaced in tests.
    static func resolvedBundlePath(_ bundlePath: String,
                                   original: (String) -> String? = Translocation.originalPath(forBundlePath:)) -> String {
        guard isTranslocated(path: bundlePath) else { return bundlePath }
        return original(bundlePath) ?? bundlePath
    }

    /// True when the bundle root carries the download flag.
    static func hasQuarantine(at path: String) -> Bool {
        getxattr(path, quarantineAttribute, nil, 0, 0, XATTR_NOFOLLOW) >= 0
    }

    /// Take the download flag off a bundle and everything in it. True when
    /// the flag is gone afterwards, including when it was never there.
    ///
    /// This does not skip any check. The app is notarised, and Gatekeeper
    /// has already assessed and passed it for it to be running at all; the
    /// flag only makes macOS keep running it from a temporary read-only copy
    /// (see the type comment), which is what broke Move and updates.
    @discardableResult
    static func stripQuarantine(at path: String) -> Bool {
        // xattr exits non-zero when there was nothing to remove, so the
        // answer is read off the bundle afterwards, not off the exit code.
        let (code, output) = SelfUpdater.run("/usr/bin/xattr", ["-dr", quarantineAttribute, path])
        let gone = !hasQuarantine(at: path)
        if gone {
            SelfUpdater.log("download flag cleared on \(path)")
        } else {
            SelfUpdater.log("could not clear the download flag on \(path) (xattr \(code)): "
                + output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return gone
    }
}
