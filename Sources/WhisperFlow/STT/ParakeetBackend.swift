import Foundation
import AVFoundation
import FluidAudio

/// Parakeet TDT 0.6B v3 (multilingual) via FluidAudio, running as Core ML models
/// on the Neural Engine. Batch transcription uses `AsrManager` directly; streaming
/// uses `SlidingWindowAsrManager`, which wraps the same v3 model with an
/// overlapping-window pseudo-streaming scheme and exposes confirmed/volatile
/// transcript updates.
final class ParakeetBackend: TranscriptionBackend, @unchecked Sendable {
    let name = "parakeet-v3"
    private(set) var isPrepared = false

    private var asrModels: AsrModels?
    private var batchManager: AsrManager?

    private var streamingManager: SlidingWindowAsrManager?
    private var streamUpdatesTask: Task<Void, Never>?
    private var onPartial: (@Sendable (TranscriptionPartial) -> Void)?

    /// The next dictation's streaming session, built in the background once
    /// the previous one ends, so a key press does not pay for building it.
    ///
    /// Why a new session per dictation rather than one kept alive and reset:
    /// FluidAudio 0.15.6's `SlidingWindowAsrManager` creates its audio input
    /// stream once, in `init`, as a `let` (SlidingWindowAsrManager.swift
    /// lines 16-17 and 73-75). `finish()` and `cancel()` call
    /// `inputBuilder.finish()` (lines 231 and 319), which ends that stream for
    /// good, and `reset()` (line 283) clears the transcript and window state
    /// but neither recreates the stream nor drains buffers still queued in
    /// it, so a reset session would either hear nothing or replay the tail
    /// of the last dictation into the next one. Building ahead is the safe
    /// version of the same saving.
    private let warmLock = NSLock()
    private var warmTask: Task<SlidingWindowAsrManager?, Never>?

    func prepare() async throws {
        try await prepare(onProgress: nil)
    }

    /// `onProgress` receives a short human-readable status ("Downloading
    /// speech model 37%", "Compiling speech model…") so the menu bar can
    /// show what a first launch is actually doing during the ~600MB download
    /// and the Core ML compile that follows it -- on an M1 that's a couple of
    /// minutes of otherwise-silent "Loading…".
    func prepare(onProgress: (@Sendable (String) -> Void)?) async throws {
        guard !isPrepared else { return }
        // Downloads (~600MB, one-time, cached under ~/.cache/fluidaudio thereafter)
        // then loads the v3 multilingual Parakeet TDT models.
        let models = try await AsrModels.downloadAndLoad(version: .v3) { progress in
            guard let onProgress else { return }
            switch progress.phase {
            case .listing:
                onProgress("Preparing speech model download…")
            case .downloading(let done, let total):
                let pct = Int((progress.fractionCompleted * 100).rounded())
                onProgress("Downloading speech model \(pct)% (\(done)/\(total) files)")
            case .compiling(let name):
                onProgress("Compiling speech model (\(name))…")
            }
        }
        onProgress?("Loading speech model…")
        self.asrModels = models

        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        self.batchManager = manager

        isPrepared = true
    }

    // MARK: - Streaming

    /// Build the next streaming session in the background, if one is not
    /// already built or being built. Fire and forget; safe to call often.
    func prewarmStream() {
        guard let models = asrModels else { return }
        warmLock.lock(); defer { warmLock.unlock() }
        guard warmTask == nil else { return }
        warmTask = Task.detached(priority: .utility) {
            try? await Self.buildStreamingSession(models: models)
        }
    }

    /// True once a prepared session is waiting (or being built).
    var hasWarmStream: Bool {
        warmLock.lock(); defer { warmLock.unlock() }
        return warmTask != nil
    }

    private func takeWarmTask() -> Task<SlidingWindowAsrManager?, Never>? {
        warmLock.lock(); defer { warmLock.unlock() }
        let task = warmTask
        warmTask = nil
        return task
    }

    private static func buildStreamingSession(models: AsrModels) async throws -> SlidingWindowAsrManager {
        let manager = SlidingWindowAsrManager(config: .default)
        try await manager.loadModels(models)
        try await manager.startStreaming(source: .microphone)
        return manager
    }

    func startStream(onPartial: @escaping @Sendable (TranscriptionPartial) -> Void) async throws {
        guard let models = asrModels else { throw TranscriptionError.notPrepared }
        self.onPartial = onPartial

        // The prepared session if there is one (waiting for it if it is still
        // being built, which is never slower than building one here), else
        // the old way.
        var prepared: SlidingWindowAsrManager?
        if let warm = takeWarmTask() { prepared = await warm.value }
        let manager: SlidingWindowAsrManager
        if let prepared {
            manager = prepared
        } else {
            manager = try await Self.buildStreamingSession(models: models)
        }
        self.streamingManager = manager

        streamUpdatesTask = Task { [weak self] in
            guard let self else { return }
            // Each `update` marks whether the emitted text is confirmed or still
            // volatile; the manager's own confirmed/volatileTranscript properties
            // already accumulate that split, so we just re-read them per event.
            for await _ in await manager.transcriptionUpdates {
                let confirmed = await manager.confirmedTranscript
                let volatile = await manager.volatileTranscript
                self.onPartial?(TranscriptionPartial(confirmedText: confirmed, volatileText: volatile))
            }
        }
    }

    func feed(samples: [Float]) async throws {
        guard let manager = streamingManager else { throw TranscriptionError.notPrepared }
        guard let buffer = Self.makeBuffer(from: samples) else { return }
        await manager.streamAudio(buffer)
    }

    func finishStream() async throws -> String {
        guard let manager = streamingManager else { throw TranscriptionError.notPrepared }
        let updates = streamUpdatesTask
        let text = try await manager.finish()
        updates?.cancel()
        await manager.cleanup()
        // Only clear the session fields if they still refer to THIS session.
        // A finish that was abandoned by the caller (watchdog, cancel) can
        // complete after a newer startStream has installed its own manager;
        // nil-ing that one would silently break the live dictation.
        if streamingManager === manager {
            streamingManager = nil
            streamUpdatesTask = nil
            onPartial = nil
        }
        return text
    }

    /// Throw the current streaming session away without waiting for it.
    ///
    /// Called after a `finishStream()` that timed out: that session is stuck
    /// somewhere inside the sliding-window manager and there is no way to
    /// know when, or whether, it will come back. Leaving it installed meant
    /// the NEXT dictation started against a wedged manager and hung in the
    /// same place -- one stall turned into every dictation stalling until the
    /// app was restarted. Clearing the fields synchronously means the next
    /// startStream builds a fresh manager; the old one is cleaned up on a
    /// detached task so this call never blocks its caller.
    func resetStream() {
        let stuck = streamingManager
        streamUpdatesTask?.cancel()
        streamingManager = nil
        streamUpdatesTask = nil
        onPartial = nil
        guard let stuck else { return }
        Task.detached { await stuck.cleanup() }
    }

    // MARK: - Batch (CLI)

    func transcribeFile(samples: [Float]) async throws -> String {
        try await transcribeFileWithConfidence(samples: samples).text
    }

    /// FluidAudio's `ASRResult.confidence` is the average of token-level TDT
    /// softmax probabilities for the whole utterance: ~0.1 for an empty/
    /// near-silent transcription up to 1.0 for full confidence (see
    /// `AsrManager+TokenProcessing.swift: calculateConfidence` in the
    /// FluidAudio package). Decoding the complete retained buffer here (vs.
    /// the sliding-window streaming path) gives a real per-clip score to gate
    /// short/clipped dictations on.
    func transcribeFileWithConfidence(samples: [Float]) async throws -> (text: String, confidence: Float) {
        guard let manager = batchManager else { throw TranscriptionError.notPrepared }
        var decoderState = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(samples, decoderState: &decoderState)
        return (result.text, result.confidence)
    }

    /// The same batch pass, keeping FluidAudio's token timings (same clock
    /// as `samples`: time zero is the first sample), for dictionary boosting.
    func transcribeWithTimings(samples: [Float]) async throws -> (text: String, confidence: Float, timings: [TokenTiming]) {
        guard let manager = batchManager else { throw TranscriptionError.notPrepared }
        var decoderState = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(samples, decoderState: &decoderState)
        return (result.text, result.confidence, result.tokenTimings ?? [])
    }

    /// Long-form batch transcription straight from a WAV on disk (memory-
    /// mapped and chunked inside FluidAudio, so an hour-long track is fine).
    /// Returns the text plus per-token timings when the library provides
    /// them; the meeting transcriber needs the timings to place words against
    /// the diariser's speaker spans.
    func transcribeLong(url: URL) async throws -> (text: String, tokens: [(token: String, start: Double, end: Double)]) {
        guard let manager = batchManager else { throw TranscriptionError.notPrepared }
        var decoderState = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribeDiskBacked(url, decoderState: &decoderState)
        let tokens = (result.tokenTimings ?? []).compactMap { t -> (token: String, start: Double, end: Double)? in
            guard !t.token.isEmpty, t.token != "<blank>", t.token != "<pad>" else { return nil }
            // FluidAudio 0.15.6 marks a word boundary with a LEADING SPACE
            // (" Hi", " N", "at", "han", ","), not the SentencePiece "▁"
            // that TranscriptBuilder groups on. Normalise here, at the
            // library boundary, so the transcript grouper keeps one
            // convention and stays independent of the ASR package.
            let token = t.token.hasPrefix(" ") ? "\u{2581}" + t.token.dropFirst() : t.token
            return (token: token, start: t.startTime, end: t.endTime)
        }
        return (result.text, tokens)
    }

    // MARK: - Helpers

    private static func makeBuffer(from samples: [Float]) -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: AudioCapture.targetSampleRate,
                                         channels: 1,
                                         interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                             frameCapacity: AVAudioFrameCount(samples.count))
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        guard let channel = buffer.floatChannelData?[0] else { return nil }
        samples.withUnsafeBufferPointer { src in
            channel.update(from: src.baseAddress!, count: samples.count)
        }
        return buffer
    }
}
