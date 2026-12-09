import Foundation

/// `--cleanup-bench <file> [--terms "Nathan Hall,NetSuite"] [--raw]`: one raw
/// transcript per line in, one line out per transcript with the planner's
/// decision, the rules path's time and text, and (when Apple's on-device model
/// is available) the model's time from a fresh session and from a prepared
/// one, called the way Fast mode calls it (no dictionary). Then medians.
///
/// The "model" line is what would be typed: the model's answer after the
/// guard rails and finalize. `--raw` adds the model's answer as it came back.
///
/// Uses only the vocabulary compiled into the app, never this Mac's own
/// lexicon or phrase list, so the output depends on the file and the build
/// and nothing else. `--terms` stands in for names read off the screen.
/// No app UI, no single-instance check, no usage log.
enum CleanupBench {
    static func run(path: String, screenTerms: [String], showRaw: Bool = false) -> Int32 {
        guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else {
            FileHandle.standardError.write(Data("error: could not read \(path)\n".utf8))
            return 1
        }
        let lines = contents.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        guard !lines.isEmpty else {
            FileHandle.standardError.write(Data("error: \(path) has no transcripts\n".utf8))
            return 1
        }

        var finished = false
        Task.detached {
            await bench(lines: lines, screenTerms: screenTerms, showRaw: showRaw)
            finished = true
        }
        // The main run loop has to keep turning: the name fixer's spelling
        // check hops to the main thread.
        while !finished {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return 0
    }

    private static func bench(lines: [String], screenTerms: [String], showRaw: Bool) async {
        let vocabulary = CleanupVocabulary.builtinOnly
        let modelDictionary = CleanupRouter.modelDictionary(mode: .fast, vocabulary: vocabulary)
        let model = FoundationModelsCleanup(holder: PreparedSessionHolder())
        let modelAvailable = await model.isAvailable()
        print("cleanup bench: \(lines.count) transcripts, model \(modelAvailable ? "available" : "not available on this Mac")")
        // The spelling dictionary loads on first use; do that outside the timings.
        _ = SpellCheck.isKnownWord("warmup")

        var rulesTimes: [Double] = []
        var coldTimes: [Double] = []
        var warmTimes: [Double] = []
        var modelCount = 0

        for (index, raw) in lines.enumerated() {
            let decision = CleanupPlan.decide(raw)
            let decisionText: String
            switch decision {
            case .rules: decisionText = "rules"
            case .model(let reason):
                decisionText = "model(\(reason))"
                modelCount += 1
            }

            let t0 = Date()
            let phrased = PhraseMatcher.apply(raw, phrases: vocabulary.phrases).text
            let rules = CleanupRouter.finalize(RuleCleanup.apply(phrased), vocabulary: vocabulary,
                                               screenTerms: screenTerms, isKnownWord: SpellCheck.isKnownWord)
            let rulesMs = Date().timeIntervalSince(t0) * 1000
            rulesTimes.append(rulesMs)

            var line = "[\(index + 1)] plan=\(decisionText) rules_ms=\(format(rulesMs)) names_fixed=\(rules.namesFixed)"
            if modelAvailable {
                let c0 = Date()
                let cold = try? await model.clean(phrased, dictionary: modelDictionary, context: nil)
                let coldMs = Date().timeIntervalSince(c0) * 1000
                coldTimes.append(coldMs)

                await model.prepare(dictionary: modelDictionary)
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                let w0 = Date()
                _ = try? await model.clean(phrased, dictionary: modelDictionary, context: nil)
                let warmMs = Date().timeIntervalSince(w0) * 1000
                warmTimes.append(warmMs)
                line += " model_cold_ms=\(format(coldMs)) model_prewarmed_ms=\(format(warmMs))"
                print(line)
                print("    in:    \(raw)")
                print("    rules: \(rules.text)")
                // The router's model path, minus the backend choice: guard
                // rails (with the same empty dictionary), then finalize.
                var typed = phrased
                var note = ""
                if let cold {
                    let trimmed = cold.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let failure = CleanupRouter.guardRailFailure(raw: phrased, cleaned: cold, dictionary: modelDictionary,
                                                                    phrases: vocabulary.phrases, backendName: model.name) {
                        note = " [guard rail: \(failure)]"
                    } else {
                        typed = trimmed
                    }
                } else {
                    note = " [model failed]"
                }
                let final = CleanupRouter.finalize(typed, vocabulary: vocabulary, screenTerms: screenTerms,
                                                   isKnownWord: SpellCheck.isKnownWord)
                print("    model: \(oneLine(final.text))\(note)")
                if showRaw { print("    raw:   \(cold.map(oneLine) ?? "(failed)")") }
            } else {
                print(line)
                print("    in:    \(raw)")
                print("    rules: \(rules.text)")
            }
        }

        var summary = "summary: \(lines.count) transcripts, \(lines.count - modelCount) rules, \(modelCount) model; median rules_ms=\(format(median(rulesTimes)))"
        if !coldTimes.isEmpty {
            summary += " model_cold_ms=\(format(median(coldTimes))) model_prewarmed_ms=\(format(median(warmTimes)))"
        }
        print(summary)
    }

    private static func oneLine(_ s: String) -> String {
        s.replacingOccurrences(of: "\n", with: " / ")
    }

    static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 0 ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }

    private static func format(_ ms: Double) -> String {
        ms < 10 ? String(format: "%.2f", ms) : String(format: "%.0f", ms)
    }
}
