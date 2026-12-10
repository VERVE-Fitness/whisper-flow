import AppKit

/// A short tick when the microphone is live and a soft pop the instant the
/// key is let go. Built-in macOS sounds, quiet, never blocking.
/// Setting: Settings, Dictation, Sounds (on by default).
@MainActor
enum DictationSounds {
    static let defaultsKey = "dictationSounds"
    static let startName = "Tink"
    static let stopName = "Pop"
    static let volume: Float = 0.25

    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: defaultsKey) as? Bool ?? true
    }

    static func setEnabled(_ on: Bool, _ defaults: UserDefaults = .standard) {
        defaults.set(on, forKey: defaultsKey)
    }

    private static var cache: [String: NSSound] = [:]

    static func playStart() { play(startName) }
    static func playStop() { play(stopName) }

    private static func play(_ name: String) {
        guard isEnabled() else { return }
        let sound: NSSound
        if let cached = cache[name] {
            sound = cached
        } else {
            guard let loaded = NSSound(named: NSSound.Name(name)) else { return }
            loaded.volume = volume
            cache[name] = loaded
            sound = loaded
        }
        // NSSound.play() returns at once; stop() first so a quick second
        // dictation restarts the sound instead of being skipped.
        sound.stop()
        sound.play()
    }
}

/// How long the pill waits after release before it says "Working…".
enum PillTiming {
    static let workingAfter: TimeInterval = 0.25
}
