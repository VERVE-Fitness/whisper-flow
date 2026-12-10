import Foundation

/// The one decode after the key is released (December 2026).
///
/// Before, the audio was decoded twice in sequence after release: the
/// streaming session was padded with 0.6 s of silence and finished, then the
/// whole clip went through the batch decoder as a re-check. Now the final text
/// is ONE batch pass over the whole clip. The streaming session only ever
/// drives the live words on the pill; its last partial is the fallback if the
/// batch pass fails or runs out of time.
///
/// The app and `--dictation-bench` both call `decode`, so the bench measures
/// exactly what a dictation does.
enum FinalPass {
    /// Silence put in front of the clip. The key goes down as the person
    /// starts talking, so the first syllable sits right at sample zero; a
    /// little lead-in gives the encoder context before it.
    static let leadSilenceSeconds: Double = 0.25
    /// Clips shorter than this are padded with silence at the end up to it.
    static let minimumSeconds: Double = 1.0
    /// Hard cap on the batch pass (the same 8 s the batch re-check had).
    static let timeoutSeconds: Double = 8
    /// Longer clips keep the old path (streaming final), because the batch
    /// pass has never been run on them.
    static var maximumSeconds: Double { TranscriptChoice.batchRecheckMaxSeconds }

    static var leadSampleCount: Int { Int((AudioCapture.targetSampleRate * leadSilenceSeconds).rounded()) }
    static var minimumSampleCount: Int { Int((AudioCapture.targetSampleRate * minimumSeconds).rounded()) }

    /// Pure: lead-in silence, then the clip, then silence up to the minimum.
    static func padded(_ samples: [Float]) -> [Float] {
        var out = [Float](repeating: 0, count: leadSampleCount)
        out.reserveCapacity(max(leadSampleCount + samples.count, minimumSampleCount))
        out.append(contentsOf: samples)
        if out.count < minimumSampleCount {
            out.append(contentsOf: [Float](repeating: 0, count: minimumSampleCount - out.count))
        }
        return out
    }

    /// True when a clip of this length gets the batch pass as its final text.
    static func usesBatch(audioSeconds: Double) -> Bool {
        audioSeconds <= maximumSeconds
    }

    /// The batch pass, bounded by a timeout the decoder cannot defeat
    /// (`withHardTimeout`, not the structured `withTimeout`: Core ML does not
    /// check for cancellation). Throws `CleanupError.timedOut` on timeout.
    static func decode(samples: [Float], backend: TranscriptionBackend,
                       timeout: Double = timeoutSeconds) async throws -> (text: String, confidence: Float) {
        let input = padded(samples)
        nonisolated(unsafe) let backend = backend
        return try await withHardTimeout(seconds: timeout) {
            try await backend.transcribeFileWithConfidence(samples: input)
        }
    }

    enum Source: String, Equatable {
        case batch
        case partial
    }

    /// Which text the dictation uses. `batch` is nil when the pass threw or
    /// timed out. When both exist, the old batch word floor still applies (it
    /// costs nothing: the partial is already in hand). Nil means nothing at
    /// all was heard.
    static func choose(batch: String?, partial: String) -> (text: String, source: Source)? {
        let trimmedPartial = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        if let batch, !batch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard !trimmedPartial.isEmpty else { return (batch, .batch) }
            let choice = TranscriptChoice.choose(streaming: partial, batch: batch)
            return (choice.text, choice.source == .batch ? .batch : .partial)
        }
        return trimmedPartial.isEmpty ? nil : (partial, .partial)
    }
}

/// How the mic closes after the key is released.
///
/// Default since December 2026: a short flush. Only the audio already in
/// flight is kept: the pipeline waits for the next buffer from the tap (it
/// holds what was said up to the release) or `maximumMs`, whichever is first.
/// The old wait-for-quiet tail (ReleaseTail, 120 to 400 ms) is still there
/// behind a hidden setting: `defaults write com.niallwogan.whisperflow
/// releaseTailMode quiet`.
enum ReleaseFlush {
    static let maximumMs = 100
    static let pollMs = 5
    static let defaultsKey = "releaseTailMode"

    enum Mode: String {
        case flush
        case quiet
    }

    static func mode(_ defaults: UserDefaults = .standard) -> Mode {
        defaults.string(forKey: defaultsKey) == Mode.quiet.rawValue ? .quiet : .flush
    }

    /// True when the flush is over: a buffer has arrived since the release,
    /// or the cap has been reached.
    static func shouldEnd(msSinceRelease: Int, bufferSinceRelease: Bool) -> Bool {
        bufferSinceRelease || msSinceRelease >= maximumMs
    }
}
