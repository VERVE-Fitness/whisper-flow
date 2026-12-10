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
    /// `boost`: terms to boost (`--boost "A,B,C"`), which loads (and the
    /// first time downloads) FluidAudio's CTC model. `expect`: terms the
    /// clip contains (`--expect "A,B"`); the bench prints how many came out
    /// spelled exactly, unboosted and boosted, and how many words boosting
    /// changed. Counts only, never the text.
    static func run(path: String, runs: Int, old: Bool,
                    boost: CommandLineBoostTerms? = nil, expect: [String] = [],
                    showText: Bool = false, tuning: BoostTuning = .standard) -> Int32 {
        var finished = false
        var exitCode: Int32 = 0
        Task {
            do {
                let samples = try loadAudioFileAs16kMonoFloats(path: path)
                let seconds = Double(samples.count) / AudioCapture.targetSampleRate
                print("clip: \(String(format: "%.2f", seconds)) s, \(runs) runs, path: \(old ? "old (stream + pad + finish + batch)" : "new (one batch pass)")\(boost != nil ? " + boost" : "")")
                let backend = ParakeetBackend()
                try await backend.prepare()
                var booster: BoostRescorer?
                if let boost {
                    let terms = BoostTermList.fromCommandLine(boost)
                    let before = residentMB()
                    let t0 = Date()
                    let dictionaryBooster = DictionaryBooster(tuning: tuning)
                    await dictionaryBooster.refresh(terms: terms, allowDownload: true)
                    guard let ready = dictionaryBooster.ready else {
                        throw TranscriptionError.fileLoadFailed("boost model not ready (\(dictionaryBooster.status))")
                    }
                    booster = ready
                    print("boost: \(terms.terms.count) terms, model + session ready in \(Int(Date().timeIntervalSince(t0) * 1000)) ms, resident memory \(before) MB -> \(residentMB()) MB")
                }
                // One untimed warm-up, as the app has always decoded before
                // the dictation being measured.
                _ = try? await FinalPass.decode(samples: samples, backend: backend, booster: booster)
                if booster != nil || !expect.isEmpty {
                    let plain = try await FinalPass.decode(samples: samples, backend: backend)
                    let boosted = try await FinalPass.decode(samples: samples, backend: backend, booster: booster)
                    if !expect.isEmpty {
                        print("expected terms spelled right: unboosted \(BenchScore.found(expect, in: plain.text))/\(expect.count), boosted \(BenchScore.found(expect, in: boosted.text))/\(expect.count)")
                    }
                    if showText {
                        // Only for made-up test clips; the app never prints dictation text.
                        print("unboosted: \(plain.text)")
                        print("boosted:   \(boosted.text)")
                    }
                    print("words changed by boosting: \(BenchScore.changedWords(plain.text, boosted.text)), replacements reported: \(boosted.boostReplacements)")
                }
                var times: [Int] = []
                var boostTimes: [Int] = []
                for run in 1...max(1, runs) {
                    if old {
                        let (ms, words) = try await oldSequence(samples: samples, backend: backend)
                        times.append(ms)
                        print("run \(run): decode \(ms) ms, \(words) words")
                    } else {
                        let t0 = Date()
                        let out = try await FinalPass.decode(samples: samples, backend: backend, booster: booster)
                        let ms = Int(Date().timeIntervalSince(t0) * 1000)
                        times.append(ms)
                        if let b = out.boostMs { boostTimes.append(b) }
                        let words = TranscriptChoice.wordCount(FinalPass.choose(batch: out.text, partial: "")?.text ?? "")
                        print("run \(run): decode \(ms) ms\(out.boostMs.map { " (boost \($0) ms\(out.boosted ? "" : ", timed out"))" } ?? ""), \(words) words")
                    }
                }
                print("median: \(median(times)) ms\(boostTimes.isEmpty ? "" : ", boost median \(median(boostTimes)) ms")")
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

    /// Resident memory of this process, in MB.
    static func residentMB() -> Int {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Int(info.resident_size / 1_048_576) : -1
    }
}

/// Bench scoring, counts only.
enum BenchScore {
    /// How many of `terms` appear in `text` spelled exactly (whole words,
    /// case-sensitive, punctuation around them ignored).
    static func found(_ terms: [String], in text: String) -> Int {
        let words = tokens(text)
        return terms.filter { term in
            let t = term.split(separator: " ").map(String.init)
            guard !t.isEmpty, words.count >= t.count else { return false }
            return (0...(words.count - t.count)).contains { Array(words[$0..<($0 + t.count)]) == t }
        }.count
    }

    /// Words that differ between two transcripts (by position after a simple
    /// alignment on equal lengths, else the size of the symmetric difference).
    static func changedWords(_ a: String, _ b: String) -> Int {
        let x = tokens(a), y = tokens(b)
        if x.count == y.count { return zip(x, y).filter { $0 != $1 }.count }
        var counts: [String: Int] = [:]
        for w in x { counts[w, default: 0] += 1 }
        for w in y { counts[w, default: 0] -= 1 }
        return counts.values.map(abs).reduce(0, +)
    }

    static func tokens(_ text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace }).map {
            $0.trimmingCharacters(in: .punctuationCharacters)
        }.filter { !$0.isEmpty }
    }
}
