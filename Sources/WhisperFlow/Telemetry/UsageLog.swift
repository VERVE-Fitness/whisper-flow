import Foundation

/// Append-only JSONL usage log at
/// ~/Library/Application Support/WhisperFlow/usage.jsonl
enum UsageLog {
    struct Entry: Codable {
        let ts: String
        let mode: String            // "ptt" | "toggle" | "window" | "file"
        let audio_seconds: Double
        let raw_chars: Int
        let cleaned_chars: Int
        let stt_ms: Int
        let cleanup_ms: Int
        let cleanup_backend: String
        /// Truncated to 200 chars each — kept local-only, same as everything
        /// else in this file, purely so a bad cleanup can actually be
        /// diagnosed after the fact instead of guessed at from char counts.
        let raw_text: String
        let cleaned_text: String
        /// Microphone the dictation was captured from (nil for file mode).
        let input_device: String?
        /// Optional fields for the silence/short-clip/low-confidence guards.
        /// Swift's synthesized `Encodable` conformance calls
        /// `encodeIfPresent` for `Optional` stored properties, so these are
        /// simply omitted from the JSON line (not written as `null`) when nil
        /// — kept out of every existing log line until a guard fires.
        let stt_confidence: Double?
        let rms: Double?
        let outcome: String
        /// Stage timings for the stop pipeline, so a slow or stalled stop can
        /// be read off the log instead of guessed at from one `stt_ms` total.
        /// `stt_finish_ms` is the trailing silence pad plus finishStream,
        /// `batch_ms` the batch re-check, `insert_ms` the paste itself.
        /// Optional for the same reason as the fields above: every line
        /// written before these existed stays readable, and the CLI/file
        /// paths that have no stop pipeline simply omit them.
        let stt_finish_ms: Int?
        let batch_ms: Int?
        let insert_ms: Int?
        /// December 2026, for the "faster" work. Optional and omitted when
        /// nil, like the stage timings above.
        /// `total_ms`: stop press to the text being in place (or to the
        /// dictation being thrown away): the wait the person feels.
        let total_ms: Int?
        /// How long the mic actually stayed open after release.
        let tail_ms: Int?
        /// "rules", "model" or "model_speculative".
        let cleanup_path: String?
        /// Frontmost app bundle id at key-down, and its kind (see AppKind).
        let app: String?
        let app_kind: String?
        /// How many names were read from around the cursor. A count only:
        /// the names themselves are never written down.
        let context_terms: Int?
        /// Words the name fixer changed.
        let names_fixed: Int?
        /// What CaretFit did: "none", "lower", "nostop" or "lower+nostop".
        let caret_fit: String?
        /// Key-down to the first buffer of audio, in ms.
        let start_ms: Int?
        /// The final pass alone (one batch decode of the whole clip), in ms.
        let decode_ms: Int?
        /// Did the paste land: landed, not_landed or unknown.
        let paste_check: String?
        /// The dictation key (right_option, left_option, right_command,
        /// right_control, fn) and press style (hold, toggle, both).
        let key: String?
        let press_style: String?
        /// Was the final pass rescored against the dictionary words, and
        /// how long that added (ms). Numbers only, never the words.
        let boosted: Bool?
        let boost_ms: Int?
    }

    /// The December 2026 additions, grouped so call sites can fill in what
    /// they know and leave the rest nil.
    struct Extras {
        var totalMs: Int?
        var tailMs: Int?
        var cleanupPath: String?
        var app: String?
        var appKind: String?
        var contextTerms: Int?
        var namesFixed: Int?
        var caretFit: String?
        var startMs: Int?
        var decodeMs: Int?
        var pasteCheck: String?
        var key: String?
        var pressStyle: String?
        var boosted: Bool?
        var boostMs: Int?
    }

    static var logURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WhisperFlow", isDirectory: true)
            .appendingPathComponent("usage.jsonl")
    }

    /// Old Murmur-era log location. If it exists and the new one doesn't yet,
    /// its contents are migrated on first launch.
    private static var legacyLogURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Murmur", isDirectory: true)
            .appendingPathComponent("usage.jsonl")
    }

    /// One-time migration: move the old Murmur usage.jsonl contents into the
    /// new WhisperFlow location. Safe to call every launch (no-ops after the
    /// first successful migration since the legacy file is removed).
    static func migrateLegacyLogIfNeeded() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: legacyLogURL.path) else { return }
        guard !fm.fileExists(atPath: logURL.path) else {
            // New log already exists; just drop the legacy file so we don't
            // keep re-checking every launch.
            try? fm.removeItem(at: legacyLogURL)
            return
        }
        do {
            let dir = logURL.deletingLastPathComponent()
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try fm.moveItem(at: legacyLogURL, to: logURL)
        } catch {
            FileHandle.standardError.write(Data("[usage-log] legacy migration failed: \(error)\n".utf8))
        }
    }

    static func append(mode: String, audioSeconds: Double, rawChars: Int, cleanedChars: Int,
                       sttMs: Int, cleanupMs: Int, cleanupBackend: String,
                       rawText: String = "", cleanedText: String = "",
                       sttConfidence: Double? = nil, rms: Double? = nil,
                       inputDevice: String? = nil, outcome: String = "inserted",
                       sttFinishMs: Int? = nil, batchMs: Int? = nil, insertMs: Int? = nil,
                       extras: Extras = Extras()) {
        let entry = makeEntry(mode: mode, audioSeconds: audioSeconds, rawChars: rawChars,
                              cleanedChars: cleanedChars, sttMs: sttMs, cleanupMs: cleanupMs,
                              cleanupBackend: cleanupBackend, rawText: rawText, cleanedText: cleanedText,
                              sttConfidence: sttConfidence, rms: rms, inputDevice: inputDevice,
                              outcome: outcome, sttFinishMs: sttFinishMs, batchMs: batchMs,
                              insertMs: insertMs, extras: extras)
        write(entry)
    }

    /// The row `append` writes, built without touching the disk (tests).
    static func makeEntry(mode: String, audioSeconds: Double, rawChars: Int, cleanedChars: Int,
                          sttMs: Int, cleanupMs: Int, cleanupBackend: String,
                          rawText: String = "", cleanedText: String = "",
                          sttConfidence: Double? = nil, rms: Double? = nil,
                          inputDevice: String? = nil, outcome: String = "inserted",
                          sttFinishMs: Int? = nil, batchMs: Int? = nil, insertMs: Int? = nil,
                          extras: Extras = Extras()) -> Entry {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let entry = Entry(ts: iso.string(from: Date()), mode: mode, audio_seconds: audioSeconds,
                          raw_chars: rawChars, cleaned_chars: cleanedChars,
                          stt_ms: sttMs, cleanup_ms: cleanupMs, cleanup_backend: cleanupBackend,
                          raw_text: String(rawText.prefix(200)), cleaned_text: String(cleanedText.prefix(200)),
                          input_device: inputDevice,
                          stt_confidence: sttConfidence, rms: rms, outcome: outcome,
                          stt_finish_ms: sttFinishMs, batch_ms: batchMs, insert_ms: insertMs,
                          total_ms: extras.totalMs, tail_ms: extras.tailMs, cleanup_path: extras.cleanupPath,
                          app: extras.app, app_kind: extras.appKind, context_terms: extras.contextTerms,
                          names_fixed: extras.namesFixed, caret_fit: extras.caretFit,
                          start_ms: extras.startMs, decode_ms: extras.decodeMs,
                          paste_check: extras.pasteCheck,
                          key: extras.key, press_style: extras.pressStyle,
                          boosted: extras.boosted, boost_ms: extras.boostMs)
        return entry
    }

    private static func write(_ entry: Entry) {
        do {
            let dir = logURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            var line = try encoder.encode(entry)
            line.append(Data("\n".utf8))
            if FileManager.default.fileExists(atPath: logURL.path) {
                let handle = try FileHandle(forWritingTo: logURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
            } else {
                try line.write(to: logURL)
            }
        } catch {
            FileHandle.standardError.write(Data("[usage-log] write failed: \(error)\n".utf8))
        }
    }
}
