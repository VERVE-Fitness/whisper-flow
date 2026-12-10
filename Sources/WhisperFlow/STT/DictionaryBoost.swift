import Foundation
import FluidAudio

// Dictionary-word boosting on the final pass (December 2026).
//
// FluidAudio 0.15.6's own vocabulary boosting, used the way its CLI uses it
// (FluidAudioCLI TranscribeCommand.swift 492-560): a second, small CTC model
// (parakeet-ctc-110m) spots the terms in the audio, and VocabularyRescorer
// swaps a word in the batch transcript for a term only when the acoustic
// evidence and the spelling similarity both clear FluidAudio's thresholds.
// No rescoring logic of our own.
//
// This file must never see text read from the screen. It does not import
// or name ContextTerms, FocusContext or any snapshot type, and the only way
// to build a term list is from the user's dictionary storage plus the
// built-in lexicon (or, for the bench, an explicit command-line list).
// BoostIsolationTests checks both.

/// The words to boost: the user's dictionary terms first, then the built-in
/// lexicon, 3 characters or more, de-duplicated ignoring case, at most 256.
struct BoostTermList: Equatable, Sendable {
    static let maxTerms = 256
    static let minLength = 3

    let terms: [String]

    private init(terms: [String]) { self.terms = terms }

    static let empty = BoostTermList(terms: [])

    /// The app's list. Takes the dictionary's own storage type, not a list
    /// of strings, so screen terms ([String]) cannot be passed in.
    static func make(userDictionary: UserLexicon.Storage) -> BoostTermList {
        BoostTermList(terms: merge(userDictionary.dictionary, BuiltinLexicon.dictionary))
    }

    /// `--dictation-bench --boost "A,B,C"`: terms typed on the command line.
    static func fromCommandLine(_ list: CommandLineBoostTerms) -> BoostTermList {
        BoostTermList(terms: merge(list.raw.split(separator: ",").map(String.init), []))
    }

    private static func merge(_ first: [String], _ second: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in first + second {
            let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard term.count >= minLength else { continue }
            let key = term.lowercased()
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            out.append(term)
            if out.count == maxTerms { break }
        }
        return out
    }
}

/// A comma-separated term list from the command line.
struct CommandLineBoostTerms {
    let raw: String
}

/// The setting: Settings > Dictation > "Boost my dictionary words".
enum BoostSetting {
    static let defaultsKey = "boostDictionaryWords"
    static let changed = Notification.Name("WhisperFlowBoostSettingChanged")

    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: defaultsKey) as? Bool ?? true
    }

    static func setEnabled(_ on: Bool, _ defaults: UserDefaults = .standard) {
        defaults.set(on, forKey: defaultsKey)
        NotificationCenter.default.post(name: changed, object: nil)
    }

    static let caption = "Helps names and terms in your dictionary come out spelled right."

    /// The extra line beside the model status while the booster gets
    /// ready. Nil when there is nothing to say.
    static func statusLine(_ status: DictionaryBooster.Status) -> String? {
        switch status {
        case .downloading: return "Downloading the word booster…"
        case .loading: return "Loading the word booster…"
        case .failed: return "Word booster not available"
        case .off, .notDownloaded, .ready: return nil
        }
    }
}

/// Dictionary boosting in two steps, so the slow one can overlap the batch
/// decode. `spot` runs the CTC model over the audio (it does not need the
/// transcript); `rescore` then checks the transcript against that evidence.
/// Implemented by the real booster and by test stubs.
protocol BoostRescorer: Sendable {
    /// CTC log-probabilities for the clip; nil if the CTC pass failed.
    func spot(samples: [Float]) async -> BoostEvidence?
    /// The rescored text, or nil when FluidAudio made no replacement.
    func rescore(text: String, tokenTimings: [TokenTiming], evidence: BoostEvidence) -> BoostChange?
}

struct BoostEvidence: @unchecked Sendable {
    let logProbs: [[Float]]
    let frameDuration: Double
}

struct BoostChange: Sendable, Equatable {
    let text: String
    let replacements: Int
}

/// FluidAudio's knobs, all FluidAudio's own parameters (no rescoring of
/// ours). `standard` is what the app ships; the bench can try others with
/// `--boost-tune "minsim=0.6,taper=5,rescue=0"`.
struct BoostTuning: Equatable, Sendable {
    /// CustomVocabularyContext.minSimilarity: how close the heard word's
    /// spelling must be to a term before FluidAudio may swap it. FluidAudio
    /// uses the larger of this and its vocabulary-size default (0.50 up to
    /// 10 terms, 0.55 above). Raised to 0.80 (10 Dec 2026 bench): at
    /// FluidAudio's defaults all 6 ordinary sentences were hurt ("story" to
    /// Tori, "nurse" to Pulse, "Tory" to Tori); at 0.75, 2 of 6; at 0.80,
    /// 1 of 6 ("nerve" to VERVE). Its own over-fire switches (short-term
    /// taper, spotter rescue off) did not help on these clips.
    var minSimilarity: Float = 0.80
    /// VocabularyRescorer.Config.shortTermCbwTaperPivot (FluidAudio #702):
    /// terms with fewer tokens than this get less boost. 0 or 1 = off.
    var shortTermTaperPivot: Int = ContextBiasingConstants.defaultShortTermCbwTaperPivot
    /// VocabularyRescorer.Config.spotterRescueEnabled (FluidAudio #724).
    var spotterRescue: Bool = true
    /// VocabularyRescorer.Config.spotterRescueMinSimilarity.
    var spotterRescueMinSimilarity: Float = ContextBiasingConstants.defaultSpotterRescueMinSimilarity
    /// Context-biasing weight; nil = FluidAudio's vocabulary-size default (4.5).
    var cbw: Float?

    /// The time margin VocabularyBoostingSession.rescore passes.
    static let marginSeconds: Double = 0.5
    /// How long the final pass waits for boosting once the batch text is in.
    static let rescoreTimeout: Double = 0.4
    /// Clips longer than this run unboosted. Measured 10 Dec 2026 on the
    /// M5 Max: boosting adds about 70 to 90 ms up to 14 s of audio, about
    /// 200 ms at 20 s and 370 ms at 30 s, where it starts to hit the bound
    /// above and the wait is thrown away.
    static let maxAudioSeconds: Double = 15

    static let standard = BoostTuning()

    var rescorerConfig: VocabularyRescorer.Config {
        VocabularyRescorer.Config(shortTermCbwTaperPivot: shortTermTaperPivot,
                                  spotterRescueMinSimilarity: spotterRescueMinSimilarity,
                                  spotterRescueEnabled: spotterRescue)
    }

    /// Parses "minsim=0.6,taper=5,rescue=0,rescuesim=0.3,cbw=3". Unknown
    /// keys are ignored.
    static func parse(_ text: String, base: BoostTuning = .standard) -> BoostTuning {
        var t = base
        for pair in text.split(separator: ",") {
            let kv = pair.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard kv.count == 2 else { continue }
            switch kv[0] {
            case "minsim": if let v = Float(kv[1]) { t.minSimilarity = v }
            case "taper": if let v = Int(kv[1]) { t.shortTermTaperPivot = v }
            case "rescue": t.spotterRescue = kv[1] != "0" && kv[1] != "false"
            case "rescuesim": if let v = Float(kv[1]) { t.spotterRescueMinSimilarity = v }
            case "cbw": if let v = Float(kv[1]) { t.cbw = v }
            default: break
            }
        }
        return t
    }
}

/// Exactly VocabularyBoostingSession.rescore (VocabularyBoostingSession.swift
/// 74-125), split at its one await so the CTC pass can start with the batch
/// decode instead of after it. The session keeps its spotter and rescorer
/// internal, so they are built here the same way its init builds them
/// (lines 42-64).
private struct SplitSession: BoostRescorer {
    let vocabulary: CustomVocabularyContext
    let spotter: CtcKeywordSpotter
    let rescorer: VocabularyRescorer
    let vocabSizeConfig: ContextBiasingConstants.VocabSizeConfig
    let tuning: BoostTuning

    static func build(vocabulary: CustomVocabularyContext, models: CtcModels,
                      tuning: BoostTuning) async throws -> SplitSession {
        let spotter = CtcKeywordSpotter(models: models, blankId: models.vocabulary.count)
        let rescorer = try await VocabularyRescorer.create(
            spotter: spotter, vocabulary: vocabulary, config: tuning.rescorerConfig,
            ctcModelDirectory: CtcModels.defaultCacheDirectory(for: models.variant))
        return SplitSession(vocabulary: vocabulary, spotter: spotter, rescorer: rescorer,
                            vocabSizeConfig: ContextBiasingConstants.rescorerConfig(forVocabSize: vocabulary.terms.count),
                            tuning: tuning)
    }

    func spot(samples: [Float]) async -> BoostEvidence? {
        guard !samples.isEmpty else { return nil }
        guard let result = try? await spotter.spotKeywordsWithLogProbs(
            audioSamples: samples, customVocabulary: vocabulary, minScore: nil),
              !result.logProbs.isEmpty else { return nil }
        return BoostEvidence(logProbs: result.logProbs, frameDuration: result.frameDuration)
    }

    func rescore(text: String, tokenTimings: [TokenTiming], evidence: BoostEvidence) -> BoostChange? {
        guard !tokenTimings.isEmpty else { return nil }
        let minSimilarity = max(vocabSizeConfig.minSimilarity, vocabulary.minSimilarity)
        let out = rescorer.ctcTokenRescore(
            transcript: text, tokenTimings: tokenTimings, logProbs: evidence.logProbs,
            frameDuration: evidence.frameDuration, cbw: tuning.cbw ?? vocabSizeConfig.cbw,
            marginSeconds: BoostTuning.marginSeconds, minSimilarity: minSimilarity)
        guard out.wasModified else { return nil }
        return BoostChange(text: out.text, replacements: out.replacements.filter(\.shouldReplace).count)
    }
}

/// Owns the CTC model (loaded once and kept) and the boosting session
/// (rebuilt only when the term list changes). Never blocks a dictation:
/// `ready` is a lock read, and everything slow happens in `refresh`, which
/// the app calls in the background.
final class DictionaryBooster: @unchecked Sendable {
    enum Status: Equatable {
        case off
        case notDownloaded
        case downloading
        case loading
        case ready(terms: Int)
        case failed
    }

    let tuning: BoostTuning

    init(tuning: BoostTuning = .standard) {
        self.tuning = tuning
    }

    private let lock = NSLock()
    private var _status: Status = .off
    private var _ready: (rescorer: BoostRescorer, terms: BoostTermList)?
    private var models: CtcModels?
    private var tokenizer: CtcTokenizer?
    private var refreshing = false
    private var pending: (terms: BoostTermList, allowDownload: Bool)?

    var onStatus: (@Sendable (Status) -> Void)?

    var status: Status { lock.lock(); defer { lock.unlock() }; return _status }

    /// The rescorer for the current term list, if one is built. Never waits.
    var ready: BoostRescorer? {
        lock.lock(); defer { lock.unlock() }
        return _ready?.rescorer
    }

    static var modelDirectory: URL { CtcModels.defaultCacheDirectory(for: .ctc110m) }
    static var modelIsOnDisk: Bool { CtcModels.modelsExist(at: modelDirectory) }

    private func set(_ status: Status) {
        lock.lock(); _status = status; lock.unlock()
        onStatus?(status)
    }

    /// Switch boosting off and drop the session (the model stays loaded).
    func turnOff() {
        lock.lock(); _ready = nil; lock.unlock()
        set(.off)
    }

    /// Make sure the model is loaded and the session matches `terms`.
    /// Downloads the model first if it is missing and `allowDownload`.
    /// Calls that arrive while one is running are folded into one more run.
    func refresh(terms: BoostTermList, allowDownload: Bool) async {
        lock.lock()
        if refreshing {
            pending = (terms, allowDownload)
            lock.unlock()
            return
        }
        refreshing = true
        lock.unlock()

        var job: (terms: BoostTermList, allowDownload: Bool)? = (terms, allowDownload)
        while let current = job {
            await runRefresh(terms: current.terms, allowDownload: current.allowDownload)
            lock.lock()
            job = pending
            pending = nil
            if job == nil { refreshing = false }
            lock.unlock()
        }
    }

    private func runRefresh(terms: BoostTermList, allowDownload: Bool) async {
        lock.lock()
        let current = _ready?.terms
        lock.unlock()
        if current == terms, models != nil { return }

        if models == nil {
            if !Self.modelIsOnDisk {
                guard allowDownload else { set(.notDownloaded); return }
                set(.downloading)
            } else {
                set(.loading)
            }
            do {
                // FluidAudio's own downloader; a no-op when it is on disk.
                let loaded = try await CtcModels.downloadAndLoad(variant: .ctc110m)
                models = loaded
                tokenizer = try await CtcTokenizer.load(from: Self.modelDirectory)
            } catch {
                FileHandle.standardError.write(Data("[boost] model not ready: \(error.localizedDescription)\n".utf8))
                set(.failed)
                return
            }
        }
        guard let models, let tokenizer else { set(.failed); return }

        let vocabTerms = terms.terms.compactMap { text -> CustomVocabularyTerm? in
            let ids = tokenizer.encode(text)
            return ids.isEmpty ? nil : CustomVocabularyTerm(text: text, ctcTokenIds: ids)
        }
        guard !vocabTerms.isEmpty else {
            lock.lock(); _ready = nil; lock.unlock()
            set(.ready(terms: 0))
            return
        }
        do {
            let vocabulary = CustomVocabularyContext(terms: vocabTerms, minSimilarity: tuning.minSimilarity)
            let session = try await SplitSession.build(vocabulary: vocabulary, models: models, tuning: tuning)
            lock.lock(); _ready = (session, terms); lock.unlock()
            set(.ready(terms: vocabTerms.count))
        } catch {
            FileHandle.standardError.write(Data("[boost] session not built: \(error.localizedDescription)\n".utf8))
            set(.failed)
        }
    }
}
