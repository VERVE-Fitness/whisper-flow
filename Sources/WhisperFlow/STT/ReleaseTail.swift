import Foundation

/// How long the mic stays open after the key is released.
///
/// Until December 2026 the answer was always 400 ms: people let go of the key
/// on the last syllable, and the tail made sure that syllable was recorded.
/// But 400 ms is the worst case paid on every dictation, and most of the time
/// the person had already stopped talking when they let go. The usage log put
/// the whole wait from key release to text at 2.74 s median; this is the first
/// fixed slice of it.
///
/// So the tail now listens. It ends once the mic has been quiet for
/// `quietMs`, but never sooner than `minimumMs` after release (the decoder
/// still wants a little trailing audio, and a buffer of speech can still be
/// in flight from the audio thread) and never later than `maximumMs`, which is
/// exactly the old fixed tail. When there is no level information at all (the
/// tap has delivered nothing, or has gone quiet itself) it waits the full
/// `maximumMs`, which is precisely the old behaviour.
enum ReleaseTail {
    /// Never end the tail sooner than this after release.
    static let minimumMs = 120
    /// Never keep the mic open longer than this after release: the old fixed
    /// tail, so the new behaviour is never slower than the old one.
    static let maximumMs = 400
    /// The mic has to have been quiet this long for the tail to end early.
    static let quietMs = 200
    /// How often the stop pipeline re-checks. Twenty milliseconds is well
    /// under the ~85 ms between audio buffers, so the check is never the
    /// slow part.
    static let pollMs = 20
    /// A buffer with an RMS at or above this counts as speech.
    ///
    /// Five times `AppState.silenceRmsThreshold` (1e-3). That threshold is a
    /// whole-clip floor: anything under it on average is a room with nobody
    /// talking. A single ~85 ms buffer is noisier than a whole clip, so the
    /// per-buffer bar sits higher to keep room tone, a fan or a keyboard from
    /// reading as speech, while staying well under real speech (typically
    /// 0.02 to 0.2) so the soft end of a trailing word ("...tomorrow") still
    /// counts.
    static let speechRmsThreshold: Float = 5e-3
    /// A tap that has delivered nothing for this long is not telling us
    /// anything about the room, so the tail stops trusting it.
    static let staleLevelMs = 300

    /// True when the tail should end now.
    /// - Parameters:
    ///   - msSinceRelease: time since the key was released (or since the stop
    ///     pipeline reached the tail, if the engine was still starting).
    ///   - msSinceSpeech: time since the last buffer that held speech; nil
    ///     when there is no level information, which means "wait the old
    ///     fixed tail".
    static func shouldEnd(msSinceRelease: Int, msSinceSpeech: Int?) -> Bool {
        if msSinceRelease >= maximumMs { return true }
        guard let msSinceSpeech else { return false }
        guard msSinceRelease >= minimumMs else { return false }
        return msSinceSpeech >= quietMs
    }

    /// Turns what the capture knows into `msSinceSpeech` for `shouldEnd`.
    /// Nil (no level information) when no buffer has arrived yet, or the last
    /// one is older than `staleLevelMs`. A recording that never contained a
    /// speech buffer counts from the start of the recording, so a silent
    /// clip ends its tail at the minimum.
    static func msSinceSpeech(now: Date, buffersDelivered: Int, lastBufferAt: Date?,
                              lastSpeechAt: Date?, recordingStartedAt: Date?) -> Int? {
        guard buffersDelivered > 0, let lastBufferAt else { return nil }
        guard ms(now.timeIntervalSince(lastBufferAt)) < staleLevelMs else { return nil }
        guard let since = lastSpeechAt ?? recordingStartedAt else { return nil }
        return max(0, ms(now.timeIntervalSince(since)))
    }

    private static func ms(_ seconds: TimeInterval) -> Int { Int((seconds * 1000).rounded()) }
}
