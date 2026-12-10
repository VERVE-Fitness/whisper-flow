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

    struct Output: Equatable {
        let text: String
        let confidence: Float
        /// The boosting step ran to the end inside its own bound (whether or
        /// not it changed a word).
        let boosted: Bool
        /// What boosting added after the batch text was ready: the wait for
        /// the CTC pass (started with the decode) plus the rescoring. Nil
        /// when boosting did not run.
        let boostMs: Int?
        /// Words FluidAudio replaced with a dictionary term.
        let boostReplacements: Int
    }

    /// The batch pass, bounded by a timeout the decoder cannot defeat
    /// (`withHardTimeout`, not the structured `withTimeout`: Core ML does not
    /// check for cancellation). Throws `CleanupError.timedOut` on timeout.
    ///
    /// With a `booster`, the transcript is then rescored against the user's
    /// dictionary words, inside the same overall timeout, with its own
    /// 400 ms bound, for clips up to 15 s. If boosting is slow, fails or changes nothing, the
    /// plain batch text stands: boosting can never lose a dictation.
    static func decode(samples: [Float], backend: TranscriptionBackend,
                       booster: BoostRescorer? = nil,
                       timeout: Double = timeoutSeconds,
                       boostTimeout: Double = BoostTuning.rescoreTimeout) async throws -> Output {
        let input = padded(samples)
        nonisolated(unsafe) let backend = backend
        // Long clips run plain: past this length boosting costs more than it gives.
        let tooLong = Double(samples.count) / AudioCapture.targetSampleRate > BoostTuning.maxAudioSeconds
        let booster = tooLong ? nil : booster
        return try await withHardTimeout(seconds: timeout) {
            guard let booster else {
                let r = try await backend.transcribeFileWithConfidence(samples: input)
                return Output(text: r.text, confidence: r.confidence, boosted: false, boostMs: nil, boostReplacements: 0)
            }
            // The CTC pass needs only the audio, so it starts now, alongside
            // the batch decode.
            let spotTask = Task.detached(priority: .userInitiated) { await booster.spot(samples: input) }
            let r = try await backend.transcribeWithTimings(samples: input)
            let t0 = Date()
            guard !r.timings.isEmpty else {
                return Output(text: r.text, confidence: r.confidence, boosted: false, boostMs: nil, boostReplacements: 0)
            }
            let evidence = try? await withHardTimeout(seconds: boostTimeout) { await spotTask.value }
            guard let evidence else {
                return Output(text: r.text, confidence: r.confidence, boosted: false,
                              boostMs: Int(Date().timeIntervalSince(t0) * 1000), boostReplacements: 0)
            }
            let change = booster.rescore(text: r.text, tokenTimings: r.timings, evidence: evidence)
            return Output(text: change?.text ?? r.text, confidence: r.confidence, boosted: true,
                          boostMs: Int(Date().timeIntervalSince(t0) * 1000),
                          boostReplacements: change?.replacements ?? 0)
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
