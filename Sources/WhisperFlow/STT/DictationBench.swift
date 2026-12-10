import Foundation

/// `--dictation-bench <wav> [--runs N] [--old]`: times the work after the key
/// is released on a recorded clip, with no microphone and no paste.
///
/// Default: the path the app runs now, `FinalPass.decode` (one batch pass over
/// the padded clip, behind the same hard timeout).
///
/// `--old`: the sequence the app ran before December 2026. The clip is first
/// fed through a streaming session in 100 ms chunks at real-time pace (that
/// part happened while the person was talking, so it is not timed), then the
/// timed part: 0.6 s of silence, finishStream, and the batch re-check of the
/// whole clip. It does NOT include the old release tail (120 to 400 ms) or
/// the engine teardown wait that sat in front of it in the app.
///
/// Prints the decode time and the word count of the text, never the text.
enum DictationBench {
    static func run(path: String, runs: Int, old: Bool) -> Int32 {
        var finished = false
        var exitCode: Int32 = 0
        Task {
            do {
                let samples = try loadAudioFileAs16kMonoFloats(path: path)
                let seconds = Double(samples.count) / AudioCapture.targetSampleRate
                print("clip: \(String(format: "%.2f", seconds)) s, \(runs) runs, path: \(old ? "old (stream + pad + finish + batch)" : "new (one batch pass)")")
                let backend = ParakeetBackend()
                try await backend.prepare()
                // One untimed warm-up, as the app has always decoded before
                // the dictation being measured.
                _ = try? await FinalPass.decode(samples: samples, backend: backend)
                var times: [Int] = []
                for run in 1...max(1, runs) {
                    let (ms, words) = old
                        ? try await oldSequence(samples: samples, backend: backend)
                        : try await newPass(samples: samples, backend: backend)
                    times.append(ms)
                    print("run \(run): decode \(ms) ms, \(words) words")
                }
                print("median: \(median(times)) ms")
            } catch {
                FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
                exitCode = 1
            }
            finished = true
        }
        while !finished {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        return exitCode
    }

    private static func newPass(samples: [Float], backend: ParakeetBackend) async throws -> (Int, Int) {
        let t0 = Date()
        let result = try await FinalPass.decode(samples: samples, backend: backend)
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        let text = FinalPass.choose(batch: result.text, partial: "")?.text ?? ""
        return (ms, TranscriptChoice.wordCount(text))
    }

    private static func oldSequence(samples: [Float], backend: ParakeetBackend) async throws -> (Int, Int) {
        try await backend.startStream { _ in }
        let chunk = Int(AudioCapture.targetSampleRate / 10)
        var i = 0
        while i < samples.count {
            let end = min(i + chunk, samples.count)
            try await backend.feed(samples: Array(samples[i..<end]))
            i = end
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let t0 = Date()
        try await backend.feed(samples: TranscriptChoice.silencePad())
        let finished = try await backend.finishStream()
        let batch = try await backend.transcribeFileWithConfidence(samples: samples)
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        let choice = TranscriptChoice.choose(streaming: finished, batch: batch.text)
        return (ms, TranscriptChoice.wordCount(choice.text))
    }

    static func median(_ values: [Int]) -> Int {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
    }
}
