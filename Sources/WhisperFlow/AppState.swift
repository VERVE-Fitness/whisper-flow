import Foundation
import SwiftUI
import AppKit
import Combine
import ServiceManagement
import os

@MainActor
final class AppState: ObservableObject {
    enum Phase: Equatable {
        /// Speech model download / compile / load in progress. The payload is
        /// a human-readable status ("Downloading speech model 37%") so a
        /// first launch on a slow M1 doesn't sit on an opaque "Loading…" for
        /// two minutes.
        case loadingModels(String)
        case idle
        case recording
        case cleaning
        case done
        case error(String)

        var label: String {
            switch self {
            case .loadingModels(let status): return status
            case .idle: return "Ready"
            case .recording: return "Recording…"
            case .cleaning: return "Cleaning up…"
            case .done: return "Done"
            case .error(let msg): return "Error: \(msg)"
            }
        }
    }

    /// How the current/last dictation was triggered. Window dictations show
    /// text in the transcript window (M1 behaviour); hotkey dictations insert
    /// at the cursor and show the floating pill instead.
    enum DictationMode: String {
        case hotkey = "hotkey"
        case window = "window"
    }

    @Published var phase: Phase = .loadingModels("Loading speech model…")
    @Published var rawTranscript: String = ""
    @Published var cleanedTranscript: String = ""
    @Published var cleanupBackendName: String = "…"
    @Published var llmStatus: EmbeddedOllama.Status = .notStarted
    @Published var lastSttMs: Int?
    @Published var lastCleanupMs: Int?
    /// Word booster progress, shown beside the model status. Nil when ready or off.
    @Published var boostStatus: String?
    /// Dictionary-word boosting on the final pass (FluidAudio CTC model).
    let booster = DictionaryBooster()
    @Published var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled
    /// macOS is holding the login item back (System Settings, Login Items, Allow in the
    /// Background is off for Whisper Flow). Until 20 Oct 2026 the box just unticked itself.
    @Published var loginNeedsApproval: Bool = SMAppService.mainApp.status == .requiresApproval
    /// Which microphone to record from (see InputDeviceSelection for why the
    /// default is the built-in mic, not the system default).
    @Published var inputSelection: InputDeviceSelection = InputDeviceSelection.saved
    @Published var inputDevices: [AudioInputDevice] = []
    /// Non-nil when GitHub has a newer build than this one (see UpdateCheck).
    @Published var updateAvailable: UpdateCheck.Result?
    /// True from the moment the person clicks "Update available" until the
    /// app is replaced (it never comes back false on success: the process is
    /// gone). Stops a second click starting a second download.
    @Published private(set) var isInstallingUpdate = false

    let accessibility = AccessibilityPermission()

    // MARK: - Meetings

    /// The meeting recorder owns its OWN AudioCapture, so a meeting running in
    /// the background does not touch the dictation capture and Right Option
    /// keeps working mid-meeting.
    let meetings = MeetingRecorder()
    /// Plain-English line for the menu ("Recording", "Separating speakers… 40%",
    /// "Saved", "Failed: …"). Nil when no meeting has run this launch.
    @Published var meetingStatus: String?
    /// The meeting the review window and "Open last meeting folder" act on.
    @Published var lastMeetingID: String?
    private var meetingTicker: AnyCancellable?

    // MARK: - Flow connection

    /// Who this Mac is connected to Flow as, once `me()` has answered. Nil
    /// means either no token or a token Flow has not confirmed this launch.
    @Published var flowMe: FlowMe?
    /// Last thing the connection did, for the menu ("Connecting…", an error).
    @Published var flowStatus: String?
    let flow = FlowClient.shared

    // MARK: - Calendar prompts

    /// Asks about a meeting a minute before it starts. Menu toggle, on by
    /// default, kept in UserDefaults so it survives a relaunch.
    @Published var meetingPromptsEnabled: Bool = CalendarPrompter.promptsEnabled()
    let meetingPrompts = MeetingPromptNotifier()
    private var promptPoller: Task<Void, Never>?
    /// The poll stops while the Mac is asleep: a machine that wakes at 4pm
    /// must not fire a stack of prompts for meetings that already happened.
    private var isSystemAsleep = false
    private var sleepObservers: [NSObjectProtocol] = []

    /// Remembered across launches so the menu can say "connected" before the
    /// first `me()` of the session comes back.
    static let recogniseMeDefaultsKey = "flowRecogniseMe"
    var flowRecogniseMe: Bool { UserDefaults.standard.bool(forKey: Self.recogniseMeDefaultsKey) }

    /// One line for the menu. Never shows the token.
    var flowMenuLine: String {
        if let flowMe {
            let who = flowMe.name.isEmpty ? flowMe.email : flowMe.name
            return "Flow: connected as \(who)"
        }
        return flow.isConnected ? "Flow: connected" : "Flow: not connected"
    }

    var flowSettingsURL: URL {
        URL(string: flow.serverBase + "/whisper-settings") ?? URL(string: "https://flow.vervefitness.ai/whisper-settings")!
    }

    /// Concrete, not the `TranscriptionBackend` protocol: MeetingTranscriber
    /// needs `transcribeLong(url:)`, which only Parakeet has (it is the
    /// disk-backed long-form path, and there is no second backend shipping).
    private let backend = ParakeetBackend()
    private let router = CleanupRouter()
    private let capture = AudioCapture()
    private let hotkeys = HotkeyManager()
    private let pill = StatusPillController()

    /// Engine bring-up for the current dictation. Awaited by stopRecording
    /// before it tears the capture down, so a stop that lands while a
    /// Bluetooth mic is still negotiating (1-3 s) waits for the engine to
    /// exist instead of leaving it to start AFTER we've "stopped" it --
    /// which is one way to get a pill stuck on "Listening…" forever.
    private var captureStartTask: Task<AsyncStream<[Float]>, Error>?
    /// Streaming-session bring-up (SlidingWindowAsrManager load + start).
    /// Also awaited by stopRecording: on a slow machine, releasing the key
    /// before this finished used to make finishStream() throw "backend not
    /// prepared" and lose the dictation, while the late-arriving session
    /// leaked with its model references.
    private var streamStartTask: Task<Void, Error>?
    /// Drains the capture stream, feeding each chunk to the streaming backend
    /// while also accumulating the raw samples so stopRecording can run the
    /// silence/short-clip guards and the batch re-check against the
    /// untouched, unclipped audio.
    private var feedTask: Task<[Float], Never>?
    private var recordStart: Date?
    /// Identifies the dictation the mic is recording for, so a late "first
    /// audio" signal from an abandoned one is ignored.
    private var dictationToken: UUID?
    /// False from key-down until the press has lasted 150 ms (hold), so an
    /// accidental tap can be thrown away with no pill, no sound, no log row.
    private var isConfirmed = false
    /// When the first buffer of this dictation reached us.
    private var firstAudioAt: Date?
    /// The listening pill is up for this dictation.
    private var listeningShown = false
    private var currentMode: DictationMode = .window
    private var accessibilityCancellable: AnyCancellable?
    /// Text before the caret in the target document, captured once at
    /// recording start (feature: context-aware spelling) -- by stop time our
    /// own pill/window may have shifted focus, so capturing later would read
    /// the wrong element.
    /// The read runs off the main actor (an unresponsive target app used to
    /// freeze the start of the recording), so what is held here is the task,
    /// not the text; the cleanup stage awaits it long after it has finished.
    /// Since December 2026 the read also takes the text after the caret, the
    /// frontmost app and names from the focused window (FocusContext.Snapshot).
    private var focusContextTask: Task<FocusContext.Snapshot, Never>?
    /// The frontmost app at key-down, read on the main actor so it is right
    /// even when the accessibility read fails.
    private var keyDownApp: String?
    /// Set the first time the planner says this recording will need the
    /// model, so the model is warmed once per dictation, not per partial.
    private var preparedThisRecording = false
    /// A model clean-up started at key release on the text the pill was
    /// showing, before the final pass was in (see stopRecording). Held here
    /// so the watchdog can cancel it. It only ever returns a result: it has
    /// no way to insert text on its own.
    private var speculativeCleanup: Task<CleanupResult, Never>?
    /// Defense-in-depth against stopRecording() being entered twice for one
    /// dictation: the actual observed cause was duplicate flagsChanged
    /// delivery (see HotkeyManager.lastHandledFlagsTimestamp), now deduped at
    /// the source, but this guard doesn't depend on that diagnosis being
    /// complete -- it makes the stop path itself non-reentrant regardless of
    /// what triggers a second call (a second monitor, a race between the
    /// pill's tap-to-stop and the hotkey release, a future regression).
    /// `phase = .cleaning` alone isn't sufficient: it's read-then-written
    /// synchronously, but if two calls somehow interleave before either
    /// write lands, both can pass. This flag is set unconditionally as the
    /// very first statement, before any other work, closing that window.
    private var isStopping = false
    /// The stop pipeline in flight, so the watchdog can cancel it. Every
    /// await inside it is followed by a generation check, so an abandoned
    /// stop can never insert text into whatever app is frontmost later.
    private var stopTask: Task<Void, Never>?
    /// Identifies the stop in flight so the watchdog below only fires for
    /// the dictation it was armed for.
    private var stopGeneration: UUID?
    /// The watchdog in flight for the current stop, so a stop that finishes
    /// normally cancels it instead of leaving it to fire later.
    private var watchdogTask: Task<Void, Never>?
    /// Hard cap on how long the app may sit in "Cleaning…". Every stage of
    /// the stop pipeline is bounded on its own now (see the three timeouts
    /// below), so this is the backstop for a stage nobody predicted, not the
    /// first line of defence it used to be -- which is why it is 15 seconds
    /// and not 45. After this long the UI is reset so the next dictation
    /// works; the wedged task, if it ever completes, is ignored.
    private static let cleaningWatchdogSeconds: UInt64 = 15
    /// The trailing silence pad plus finishStream. Measured: a normal final
    /// pass is well under a second on an M4 Pro. Eight seconds is generous
    /// enough that a busy Neural Engine never trips it and short enough that
    /// a stall is over before the person reaches for the mouse.
    private static let finishStreamTimeout: Double = 8
    /// Draining the capture stream into the retained sample buffer. Those
    /// samples only feed the silence guard and the batch re-check, so the
    /// dictation survives losing them; the streaming transcript does not
    /// depend on this at all.
    private static let feedDrainTimeout: Double = 3
    /// How long to give the CoreAudio engine teardown before carrying on
    /// without it (see AudioCapture.stopAndWait).
    private static let captureTeardownTimeout: TimeInterval = 2
    /// Budget for the background list refresh at every Stop. Short on
    /// purpose: it runs alongside cleanup and must never be the reason a
    /// dictation feels slow.
    static let backgroundRefreshTimeout: TimeInterval = 2
    /// The mic stays open after the key is released: people let go of the
    /// key on the last syllable. 400 ms flat from week 3; since December 2026
    /// it ends as soon as the mic has been quiet for 200 ms (see ReleaseTail),
    /// and falls back to the 400 ms when there is no level to go on.

    var isRecording: Bool { phase == .recording }
    /// `.error` is deliberately recordable: an error is a message about the
    /// LAST dictation, not a reason to refuse the next one. (It used to be
    /// terminal -- one failed capture wedged the hotkeys until relaunch.)
    /// `isStopping` blocks a new start while the previous stop/cancel is
    /// still tearing down, so its teardown can't hit the new session.
    var canRecord: Bool {
        guard !isStopping else { return false }
        switch phase {
        case .idle, .done, .error: return true
        case .loadingModels, .recording, .cleaning: return false
        }
    }

    private var didLaunch = false

    /// "v2026.9.4 (a1b2c3d)" -- what the menu bar shows so a colleague can
    /// tell you which build they're running.
    static var currentCommit: String? {
        Bundle.main.infoDictionary?["WFGitCommit"] as? String
    }

    /// The running version ("2026.12.4", unpadded). The update check uses it
    /// so an older release is never offered to a newer build.
    static var currentVersion: String? {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    }

    static var versionLabel: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "dev"
        let sha = info["WFGitCommit"] as? String
        let built = (info["WFBuildDate"] as? String).flatMap { Self.buildDateLabel($0) }
        let detail = [sha, built].compactMap { $0 }.joined(separator: ", ")
        return "v\(version)" + (detail.isEmpty ? "" : " (\(detail))")
    }

    /// "built 5 Sep 2026, 3:19 pm" from the UTC stamp make-app.sh writes,
    /// shown in the Mac's local time zone so the time matches the clock the
    /// person is looking at. A stamp that does not parse is left out.
    nonisolated static func buildDateLabel(_ iso: String, timeZone: TimeZone = .current) -> String? {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime]
        guard let date = parser.date(from: iso) else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_AU")
        f.timeZone = timeZone
        f.dateFormat = "d MMM yyyy, h:mm a"
        return "built " + f.string(from: date).replacingOccurrences(of: "AM", with: "am").replacingOccurrences(of: "PM", with: "pm")
    }

    /// Name of the microphone the current selection resolves to right now.
    var activeMicrophoneName: String {
        let (device, follows) = AudioDevices.resolve(inputSelection)
        guard let device else { return "no microphone found" }
        if follows, inputSelection == .builtIn, AudioDevices.isLidClosed() {
            return "\(device.name) (lid closed, using system default)"
        }
        return follows ? "\(device.name) (system default)" : device.name
    }

    // MARK: - Silence / short-clip / confidence gates
    //
    // A 1.68s clip once produced a fluent, entirely wrong sentence: with too
    // little acoustic signal, the ASR decoder's language prior dominates and
    // invents plausible-sounding text instead of transcribing nothing. These
    // guards stop that text from ever reaching cleanup or insertion.

    /// RMS below this is treated as near-silence (room tone / mic noise
    /// floor). Chosen well below any real speech energy at 16-bit-equivalent
    /// Float32 samples (typical speech RMS is in the 0.02-0.2+ range).
    private static let silenceRmsThreshold: Float = 1e-3
    /// 0.3s at 16 kHz mono — below this there isn't enough audio to contain a
    /// word, regardless of energy.
    private static let minimumSamplesForTranscription = 4_800
    /// Below this, the sliding-window streaming pass has too little context
    /// to be trusted on its own, and the batch pass's confidence score is
    /// used to discard the clip outright. Longer clips still run through the
    /// batch decoder (see TranscriptChoice.batchRecheckMaxSeconds), but only
    /// to recover a lost tail, never to discard.
    private static let shortClipSecondsThreshold: Double = 3.0
    /// FluidAudio's batch confidence ranges ~0.1 (empty/near-silent) to 1.0
    /// (fully confident); below this the re-check is treated the same as a
    /// silence discard.
    private static let minimumBatchConfidence: Float = 0.5

    private static func rms(of samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        let sumSquares = samples.reduce(Float(0)) { $0 + $1 * $1 }
        return (sumSquares / Float(samples.count)).squareRoot()
    }

    /// Idempotent: the menu bar content and the (optional) transcript window
    /// both call this on appear, but only the first call should do anything.
    func onLaunch() {
        guard !didLaunch else { return }
        didLaunch = true

        UsageLog.migrateLegacyLogIfNeeded()

        // Default to starting at login on first run; the menu toggle can turn
        // it off, and we never re-force it after that.
        let loginDefaultKey = "didApplyLoginItemDefault"
        if !UserDefaults.standard.bool(forKey: loginDefaultKey) {
            UserDefaults.standard.set(true, forKey: loginDefaultKey)
            setLaunchAtLogin(true)
        }

        // Install hotkeys as soon as Accessibility is trusted, whether that's
        // true already at launch or the user grants it later from the menu
        // (no relaunch required).
        accessibilityCancellable = accessibility.$isTrusted
            .sink { [weak self] trusted in
                os_log("accessibility trusted: %{public}@", String(trusted))
                if trusted { self?.installHotkeys() }
            }

        // An update replaces the signed binary and macOS drops the
        // Accessibility grant with it, which reads as "the app stopped
        // typing". Ask again, once per new version, and say why.
        let accessibilityReask = accessibility.handleVersionChange()
        if !accessibilityReask { accessibility.checkAndPromptIfNeeded() }
        // A one-click update restarts the app, and the copy that comes back
        // says so. If the same update also cost the Accessibility grant, that
        // ask wins the pill: it is the one message that needs something done
        // about it.
        if let launchPill = SelfUpdater.launchPill(
            didSelfUpdate: SelfUpdater.didSelfUpdate(arguments: CommandLine.arguments),
            accessibilityReask: accessibilityReask,
            version: AccessibilityPermission.currentVersion) {
            pill.show(launchPill)
        }
        refreshInputDevices()
        // A copy left in Downloads or run off a disk image loses its macOS
        // permissions on every rebuild and cannot be updated in place. Offer
        // to install it properly, once per place it is being run from. This
        // is the path the process sees, which may be a temporary mount macOS
        // made (4 Dec 2026); the updater works out where it really lives.
        if Bundle.main.bundleIdentifier != nil {
            let bundlePath = Bundle.main.bundleURL.path
            Task { await SelfUpdater.offerMoveToApplications(bundlePath: bundlePath) }
        }
        startUpdateChecks()
        refreshFlowIdentity()
        resumePendingUploads()
        startCalendarPrompts()

        CorrectionLearner.onLearned = { [weak self] term in
            self?.showLearnedIfFree(term)
        }

        pill.onTapStop = { [weak self] in
            guard let self else { return }
            // A meeting owns the pill while it records, so a tap means "stop
            // the meeting" and must not fall through to the dictation stop.
            if self.meetings.isRecording {
                self.stopMeeting()
                return
            }
            guard self.currentMode != .window else { return }
            // The hands-free key tap is still armed; without this it would
            // swallow the user's next keypress as the "finish" key.
            self.hotkeys.reset()
            self.stopRecording()
        }

        // Redraw the elapsed time on the pill twice a second while a meeting
        // records. Guarded on isRecording so a late tick cannot put the pill
        // back up after the meeting stopped.
        meetingTicker = meetings.$elapsedSeconds
            .receive(on: RunLoop.main)
            .sink { [weak self] elapsed in
                guard let self, self.meetings.isRecording else { return }
                self.pill.update(.meeting(elapsed: elapsed))
            }

        hotkeys.onPress = { [weak self] in
            guard let self else { return }
            guard self.accessibility.isTrusted, self.canRecord else {
                // Not starting: put the key machine back to idle so the next
                // press (Toggle, Both) is a fresh start, not a "finish" of
                // nothing.
                self.hotkeys.reset()
                return
            }
            self.beginDictation(mode: .hotkey, confirmed: false)
        }
        hotkeys.onStart = { [weak self] in
            guard let self, self.isRecording, self.currentMode == .hotkey else { return }
            self.confirmDictation()
        }
        hotkeys.onDiscard = { [weak self] in
            guard let self, self.isRecording, self.currentMode == .hotkey, !self.isConfirmed else { return }
            self.cancelDictation()
        }
        hotkeys.onFinish = { [weak self] in
            guard let self else { return }
            guard self.isRecording, self.currentMode == .hotkey else { return }
            self.stopRecording()
        }
        hotkeys.onHandsFree = { [weak self] in
            guard let self, self.isRecording, self.listeningShown, self.currentMode == .hotkey else { return }
            self.pill.update(.listening(partial: self.rawTranscript, ending: self.listeningEnd))
        }
        hotkeys.onCancel = { [weak self] in
            guard let self else { return }
            guard self.isRecording, self.currentMode == .hotkey else { return }
            self.cancelDictation()
        }

        Task {
            // Resolve cleanup backend for the status line.
            let cleanup = await router.resolveBackend()
            self.cleanupBackendName = cleanup.name
            do {
                try await backend.prepare { [weak self] status in
                    Task { @MainActor in
                        guard let self, case .loadingModels = self.phase else { return }
                        self.phase = .loadingModels(status)
                    }
                }
                self.phase = .idle
                // Ready the next dictation: a streaming session and a
                // microphone engine, both built and waiting, neither running.
                self.prepareNextDictation()
                // Then, in the background, the word booster (downloaded the
                // first time). Dictations run unboosted until it is ready.
                self.startBoostUpdates()
            } catch {
                self.phase = .error("model load failed: \(error.localizedDescription)")
            }
        }
    }

    /// Wires the word booster to its setting and to the dictionary, and
    /// does the first refresh. Called once, after the speech model loads.
    private func startBoostUpdates() {
        booster.onStatus = { [weak self] status in
            Task { @MainActor in self?.boostStatus = BoostSetting.statusLine(status) }
        }
        for name in [BoostSetting.changed, UserLexicon.dictionaryChanged] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshBoost() }
            }
        }
        refreshBoost()
    }

    /// Never at key-down and never awaited by a dictation: the booster
    /// loads its model once and rebuilds only when the word list changed.
    private func refreshBoost() {
        guard BoostSetting.isEnabled() else {
            booster.turnOff()
            return
        }
        let terms = BoostTermList.make(userDictionary: UserLexicon.shared.userStorage)
        Task.detached(priority: .utility) { [booster] in
            await booster.refresh(terms: terms, allowDownload: true)
        }
    }

    /// Builds what the next key press needs, in the background: the next
    /// streaming session and an idle, prepared microphone engine. Called at
    /// launch and after every dictation, however it ended. The engine part
    /// queues behind any teardown still running, so it never overlaps one.
    private func prepareNextDictation() {
        backend.prewarmStream()
        let selection = inputSelection
        Task { [capture] in await capture.prepare(selection: selection) }
    }

    /// The menu's "Update available" item. Nothing here happens on its own:
    /// this runs because somebody clicked it. Any failure leaves the running
    /// app untouched, says why on the pill, and opens the download page so
    /// there is still a way through.
    func installUpdate() {
        guard let update = updateAvailable, !isInstallingUpdate else { return }
        isInstallingUpdate = true
        pill.show(.updateDownloading(percent: nil))
        // installUpdate resolves a translocated path to the real install
        // before choosing the target, and returns that target to relaunch.
        let bundlePath = Bundle.main.bundleURL.path
        Task { [weak self] in
            do {
                let installed = try await SelfUpdater.installUpdate(
                    tag: update.tag,
                    from: UpdateCheck.latestZip,
                    runningBundlePath: bundlePath,
                    progress: { percent in
                        Task { @MainActor in self?.pill.show(.updateDownloading(percent: percent)) }
                    })
                try await SelfUpdater.relaunch(at: installed,
                                               argument: SelfUpdater.relaunchedAfterUpdateArgument)
            } catch {
                let reason = (error as? SelfUpdater.Failure)?.reason ?? error.localizedDescription
                guard let self else { return }
                self.isInstallingUpdate = false
                self.pill.show(.updateFailed(reason))
                NSWorkspace.shared.open(UpdateCheck.downloadPage)
            }
        }
    }

    private func startUpdateChecks() {
        Task { [weak self] in
            while !Task.isCancelled {
                let result = await UpdateCheck.check(currentCommit: Self.currentCommit, currentVersion: Self.currentVersion)
                await MainActor.run { self?.updateAvailable = result }
                try? await Task.sleep(nanoseconds: UInt64(UpdateCheck.interval) * 1_000_000_000)
            }
        }
    }

    /// The About section's button. The background check runs every few hours anyway; this is
    /// for the moment somebody wants to know right now.
    func checkForUpdateNow() {
        Task { [weak self] in
            let result = await UpdateCheck.check(currentCommit: Self.currentCommit, currentVersion: Self.currentVersion)
            await MainActor.run { self?.updateAvailable = result }
        }
    }

    func copyDiagnostics() {
        Diagnostics.copyToClipboard(state: self)
    }

    /// Called by EmbeddedOllama as the local LLM comes up / pulls its model.
    func llmStatusChanged(_ status: EmbeddedOllama.Status) {
        llmStatus = status
        if status == .ready {
            Task {
                let cleanup = await router.resolveBackend()
                self.cleanupBackendName = cleanup.name
            }
        }
    }

    private func installHotkeys() {
        hotkeys.install()
    }

    // MARK: - Microphone selection

    func refreshInputDevices() {
        inputDevices = AudioDevices.allInputDevices().sorted { a, b in
            if a.isBuiltIn != b.isBuiltIn { return a.isBuiltIn }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    func setInputSelection(_ selection: InputDeviceSelection) {
        inputSelection = selection
        InputDeviceSelection.saved = selection
        os_log("input device selection changed: %{public}@", String(describing: selection))
        // Rebuild the waiting engine for the new microphone (a no-op while a
        // dictation is running; the one after it rebuilds it then).
        Task { [capture] in await capture.prepare(selection: selection) }
    }

    // MARK: - Window button entry point (M1 behaviour: unchanged)

    func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            beginDictation(mode: .window)
        }
    }

    // MARK: - Shared start/stop path

    /// `confirmed: false` is a hotkey press still inside its 150 ms
    /// debounce: the microphone starts now, so the first word is never
    /// clipped, but nothing is shown or heard until `confirmDictation()`.
    private func beginDictation(mode: DictationMode, confirmed: Bool = true) {
        guard canRecord else { return }
        currentMode = mode
        rawTranscript = ""
        cleanedTranscript = ""
        lastSttMs = nil
        lastCleanupMs = nil
        recordStart = Date()
        isConfirmed = confirmed
        firstAudioAt = nil
        listeningShown = false
        let token = UUID()
        dictationToken = token
        preparedThisRecording = false
        speculativeCleanup?.cancel()
        speculativeCleanup = nil
        focusContextTask?.cancel()
        let frontApp = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        keyDownApp = frontApp
        focusContextTask = accessibility.isTrusted
            ? Task.detached { await FocusContext.captureSnapshot(bundleID: frontApp) }
            : nil

        // Recording from this instant, BEFORE the engine is up: a key release
        // that lands during Bluetooth negotiation must be honoured as a stop
        // (stopRecording awaits the bring-up chain), not ignored because
        // `isRecording` was still false.
        phase = .recording
        let selection = inputSelection
        let startTask = Task { [capture] in
            try await capture.start(selection: selection)
        }
        captureStartTask = startTask

        // The streaming session comes up alongside the engine rather than
        // after it (it is normally already built: see prewarmStream). Audio
        // that arrives before it is ready waits in a backlog, so nothing the
        // person said is lost to the live preview either.
        let gate = StreamGate()
        let streamTask = Task { [backend] in
            try await backend.startStream { [weak self] partial in
                Task { @MainActor in
                    guard let self, self.dictationToken == token else { return }
                    self.rawTranscript = partial.displayText
                    if self.currentMode != .window, self.listeningShown {
                        self.pill.update(.listening(partial: partial.displayText,
                                                    ending: self.listeningEnd))
                    }
                    self.prepareModelIfNeeded(for: partial.displayText)
                }
            }
            gate.open()
        }
        streamStartTask = streamTask

        // Drains the capture stream from the first buffer: keeps every
        // sample for the final pass and the guards, and forwards them to the
        // streaming session for the live words.
        feedTask = Task { [backend, weak self] in
            guard let stream = try? await startTask.value else { return [] }
            var captured: [Float] = []
            var backlog: [[Float]] = []
            var first = true
            for await chunk in stream {
                if first {
                    first = false
                    await MainActor.run { self?.audioArrived(token: token) }
                }
                captured.append(contentsOf: chunk)
                if gate.isOpen {
                    for pending in backlog { try? await backend.feed(samples: pending) }
                    backlog.removeAll()
                    try? await backend.feed(samples: chunk)
                } else {
                    backlog.append(chunk)
                }
            }
            return captured
        }

        Task {
            do {
                _ = try await startTask.value
                try await streamTask.value
            } catch {
                // Only report if nobody has already moved us on (a stop that
                // raced the failure surfaces its own outcome).
                guard phase == .recording, streamStartTask == streamTask else { return }
                phase = .error(error.localizedDescription)
                capture.stop()
                captureStartTask = nil
                streamStartTask = nil
                backend.resetStream()
                prepareNextDictation()
                if mode != .window {
                    pill.show(.failed(error.localizedDescription))
                    hotkeys.reset()
                }
            }
        }
    }

    /// The press has lasted the 150 ms debounce (or was the hands-free chord):
    /// it is a real dictation. The pill appears as soon as audio is flowing.
    private func confirmDictation() {
        guard isRecording else { return }
        isConfirmed = true
        showListeningIfReady()
    }

    /// The first buffer of this dictation has arrived.
    private func audioArrived(token: UUID) {
        guard dictationToken == token, isRecording else { return }
        firstAudioAt = Date()
        showListeningIfReady()
    }

    /// Pill (and, later, the start sound) only once the press is confirmed
    /// AND the microphone is delivering: never for an accidental tap, and
    /// never a "Listening…" that is not actually listening yet.
    private func showListeningIfReady() {
        guard isRecording, isConfirmed, firstAudioAt != nil, !listeningShown else { return }
        listeningShown = true
        if currentMode != .window {
            DictationSounds.playStart()
            pill.show(.listening(partial: rawTranscript, ending: listeningEnd))
            pill.startLevelMeter { [capture] in capture.currentLevel }
        }
    }

    /// Escape pressed during a hands-free hotkey dictation: throw the audio
    /// away, insert nothing.
    private func cancelDictation() {
        guard isRecording, !isStopping else { return }
        isStopping = true
        phase = .idle
        dictationToken = nil
        pill.hide()
        // Snapshot and clear the handles synchronously: a re-chord that lands
        // during teardown starts a fresh session with fresh handles, and this
        // teardown must only ever touch the old ones.
        let streamTask = streamStartTask
        let startTask = captureStartTask
        captureStartTask = nil
        streamStartTask = nil
        focusContextTask?.cancel()
        focusContextTask = nil
        Task {
            defer { isStopping = false }
            _ = try? await startTask?.value
            _ = try? await streamTask?.value
            capture.stop()
            let feed = feedTask
            feedTask = nil
            if let feed {
                // Bounded for the same reason as the stop pipeline: this is
                // the escape hatch, and an escape hatch that can hang leaves
                // isStopping true forever, which refuses every later
                // dictation until the app is relaunched.
                _ = try? await withHardTimeout(seconds: Self.feedDrainTimeout) { await feed.value }
            }
            // Cancelling throws the audio away, so there is nothing to
            // finish -- and finishStream is exactly the unbounded call that
            // wedges. resetStream drops the session and cleans it up on its
            // own time.
            backend.resetStream()
            rawTranscript = ""
            cleanedTranscript = ""
            prepareNextDictation()
        }
    }

    /// Runs the planner on a streaming partial (pure and cheap). The first
    /// time it says this dictation will need the model, the model is warmed
    /// in the background, so by the time the key is released the expensive
    /// part of the model path is already done.
    private func prepareModelIfNeeded(for partial: String) {
        guard isRecording, !preparedThisRecording, CleanupMode.current == .fast else { return }
        let normalized = TextNormalizer.normalizeSentenceSpacing(partial)
        guard CleanupPlan.decide(normalized).needsModel else { return }
        preparedThisRecording = true
        let router = self.router
        // Same mode as the clean-up that follows, so the prepared session's
        // dictionary key matches (Fast gives the model no dictionary).
        Task.detached(priority: .userInitiated) { await router.prepare(mode: .fast) }
    }

    /// Waits out the release tail (see ReleaseTail) and returns how long it
    /// actually waited, in ms.
    private func waitReleaseTail() async -> Int {
        let tailStart = Date()
        let recordingStartedAt = recordStart
        while true {
            let now = Date()
            let sinceRelease = Int(now.timeIntervalSince(tailStart) * 1000)
            let level = capture.speechLevel
            let sinceSpeech = ReleaseTail.msSinceSpeech(now: now, buffersDelivered: level.buffersDelivered,
                                                        lastBufferAt: level.lastBufferAt,
                                                        lastSpeechAt: level.lastSpeechAt,
                                                        recordingStartedAt: recordingStartedAt)
            if ReleaseTail.shouldEnd(msSinceRelease: sinceRelease, msSinceSpeech: sinceSpeech) || Task.isCancelled {
                return sinceRelease
            }
            try? await Task.sleep(nanoseconds: UInt64(ReleaseTail.pollMs) * 1_000_000)
        }
    }

    /// What the listening pill tells the person about finishing.
    private var listeningEnd: ListeningEnd {
        currentMode == .hotkey ? hotkeys.listeningEnd : .release
    }

    /// The text of the last dictation, for "Paste last dictation again".
    /// In memory only: never written anywhere, gone when the app quits.
    @Published private(set) var lastDictationText: String?

    /// The usage row waits for the landed check (it finishes within about
    /// 0.8 s of the paste) so it can record `paste_check`; the dictation
    /// itself does not. On not_landed the pill says so, unless a new
    /// dictation has started.
    private func logAfterPasteCheck(_ check: Task<PasteCheck.Outcome, Never>?,
                                    _ write: @escaping @MainActor (String?) -> Void) {
        guard let check else { write(nil); return }
        Task { @MainActor [weak self] in
            let outcome = await check.value
            write(outcome.rawValue)
            guard let self, outcome == .notLanded, !self.isRecording, self.currentMode != .window else { return }
            self.pill.show(.pasteNotLanded)
        }
    }

    /// Menu bar: put the last dictation in again, where the cursor is now.
    func pasteLastDictationAgain() {
        guard let text = lastDictationText, !isRecording else { return }
        let trusted = accessibility.isTrusted
        // Saved now so the full snapshot has the menu-closing pause to finish.
        let saved = trusted ? ClipboardSave.begin() : nil
        Task { @MainActor in
            // Let the menu close and focus settle back on the app first.
            try? await Task.sleep(nanoseconds: 200_000_000)
            let insertion = await TextInserter.insert(text, accessibilityTrusted: trusted, clipboard: saved)
            switch insertion.outcome {
            case .inserted: pill.show(.inserted)
            case .copiedOnly, .focusLost: pill.show(.copiedOnly)
            }
            if let check = insertion.pasteCheck, await check.value == .notLanded {
                pill.show(.pasteNotLanded)
            }
        }
    }

    /// Ends the recording after the key is released, and returns how long it
    /// waited in ms. Default: the short flush (see ReleaseFlush): keep only
    /// the audio already in flight, at most 100 ms. The hidden setting
    /// `releaseTailMode = quiet` brings back the wait-for-quiet tail.
    private func waitAfterRelease() async -> Int {
        if ReleaseFlush.mode() == .quiet { return await waitReleaseTail() }
        let releasedAt = Date()
        while true {
            let sinceRelease = Int(Date().timeIntervalSince(releasedAt) * 1000)
            let arrived = capture.speechLevel.lastBufferAt.map { $0 > releasedAt } ?? false
            if ReleaseFlush.shouldEnd(msSinceRelease: sinceRelease, bufferSinceRelease: arrived) || Task.isCancelled {
                return sinceRelease
            }
            try? await Task.sleep(nanoseconds: UInt64(ReleaseFlush.pollMs) * 1_000_000)
        }
    }

    /// Shows "Learned: <term>" only when the pill has nothing else to say:
    /// no dictation, clean-up, meeting or update in progress.
    private func showLearnedIfFree(_ term: String) {
        guard !isRecording, !isStopping, phase != .cleaning, !meetings.isRecording, !isInstallingUpdate else { return }
        pill.show(.learned(term: term))
    }

    private func stopRecording() {
        // isStopping is set here, unconditionally, before isRecording is even
        // read -- if two calls somehow land back to back (see isStopping's
        // doc comment), the second sees isStopping already true and bails,
        // regardless of what phase happens to read as at that instant.
        guard !isStopping else {
            FileHandle.standardError.write(Data("[stop] stopRecording re-entered while already stopping; ignoring\n".utf8))
            return
        }
        guard isRecording else { return }
        isStopping = true
        phase = .cleaning
        // The pop goes the instant the key is let go, before any decoding,
        // and the bars stop: the mic is about to close.
        if currentMode != .window {
            if listeningShown { DictationSounds.playStop() }
            pill.stopLevelMeter()
        }
        // Fire and forget, alongside the cleanup: the phrase list and the
        // voice profiles are refreshed at every Stop so an edit made on the
        // settings page this morning is live this afternoon, with no relaunch
        // and no waiting.
        refreshFromFlow(reason: "stop")
        let mode = currentMode
        let stopPressedAt = Date()
        let cleanupMode = CleanupMode.current
        let snapshotTask = focusContextTask
        let appBundleID = keyDownApp
        let router = self.router
        // Start the model now if it is going to be needed, on the text the
        // pill is showing, in parallel with the release tail, the engine
        // stop, the final pass and the batch re-check (about 600 ms that the
        // model used to wait behind). If the final text comes out the same,
        // its answer is used as is; if not, it is cancelled and the normal
        // path runs on the final text. It returns a result and nothing else:
        // only this pipeline, behind its generation guards, inserts text.
        speculativeCleanup?.cancel()
        speculativeCleanup = nil
        var speculativeInput: String?
        if cleanupMode == .fast {
            let partial = TextNormalizer.normalizeSentenceSpacing(rawTranscript)
            if !partial.isEmpty, CleanupPlan.decide(partial).needsModel {
                speculativeInput = partial
                speculativeCleanup = Task.detached(priority: .userInitiated) {
                    let snapshot = await snapshotTask?.value
                    guard !Task.isCancelled else {
                        return CleanupResult(text: partial, backendName: "-", fellBackToRaw: true, durationMs: 0)
                    }
                    return await router.clean(partial, context: snapshot?.before, mode: cleanupMode,
                                              screenTerms: snapshot?.screenTerms ?? [])
                }
            }
        }
        let speculative = speculativeCleanup
        // Snapshot the handles now; the watchdog or a later dictation may
        // replace the fields while this pipeline is still awaiting.
        let streamTask = streamStartTask
        let startTask = captureStartTask
        captureStartTask = nil
        streamStartTask = nil
        let keyDownAt = recordStart
        let token = dictationToken

        let generation = UUID()
        stopGeneration = generation
        // Most dictations are typed well inside 250 ms of the release, so the
        // pill keeps the last words up and only says "Working…" if the text
        // is not in by then.
        if mode != .window {
            DispatchQueue.main.asyncAfter(deadline: .now() + PillTiming.workingAfter) { [weak self] in
                guard let self, self.stopGeneration == generation, self.phase == .cleaning else { return }
                self.pill.show(.cleaning)
            }
        }
        // Short, stable handle for this dictation so the six stage lines in
        // app.log can be read as one run.
        let dictationID = String(generation.uuidString.prefix(8))
        func trace(_ stage: String) {
            Diagnostics.dictation(dictationID, stage: stage,
                                  ms: Int(Date().timeIntervalSince(stopPressedAt) * 1000))
        }
        trace("start")

        // The watchdog sleeps on a DETACHED task, not the main actor. The
        // previous version slept with `Task { try? await Task.sleep(...) }`
        // inside this @MainActor method, so the sleep was scheduled on the
        // main actor -- and a blocked main actor, which is the exact failure
        // it exists to catch, meant it never fired at all. It only hops to
        // the main actor to perform the reset, which by definition needs it.
        watchdogTask?.cancel()
        let watchdogSeconds = Self.cleaningWatchdogSeconds
        watchdogTask = Task.detached { [weak self] in
            try? await Task.sleep(nanoseconds: watchdogSeconds * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            FileHandle.standardError.write(Data("[stop] watchdog: still cleaning after \(watchdogSeconds)s; abandoning this dictation so the next one works\n".utf8))
            await MainActor.run {
                guard self.stopGeneration == generation, self.phase == .cleaning else { return }
                // Abandon the work, not just the UI: cancel the pipeline,
                // close the mic, throw the stuck streaming session away, and
                // let the generation guards below drop anything the wedged
                // task still produces. Without the resetStream, one stalled
                // dictation left a wedged manager installed and every
                // dictation after it stalled in the same place.
                self.stopTask?.cancel()
                self.stopTask = nil
                self.speculativeCleanup?.cancel()
                self.speculativeCleanup = nil
                self.capture.stop()
                self.backend.resetStream()
                self.feedTask = nil
                self.dictationToken = nil
                self.prepareNextDictation()
                self.phase = .error("Cleanup took too long; please try again")
                self.isStopping = false
                if mode != .window {
                    self.pill.show(.failed("took too long, try again"))
                    self.hotkeys.reset()
                }
            }
        }

        stopTask = Task {
            defer {
                // An unused or abandoned speculative clean-up must not keep
                // the model busy for the next dictation.
                speculative?.cancel()
                if speculativeCleanup == speculative { speculativeCleanup = nil }
                if stopGeneration == generation {
                    isStopping = false
                    stopTask = nil
                    watchdogTask?.cancel()
                    watchdogTask = nil
                    if dictationToken == token { dictationToken = nil }
                    prepareNextDictation()
                }
            }
            /// False once the watchdog has abandoned this stop or a newer
            /// stop has superseded it: nothing after that point may touch
            /// state or, above all, insert text.
            @MainActor func current() -> Bool { stopGeneration == generation && !Task.isCancelled }

            // Let the engine come up (or fail) before closing it. The
            // streaming session is only the live preview now, so a session
            // that failed to start costs the preview, never the dictation.
            do {
                if let startTask { _ = try await startTask.value }
            } catch {
                guard current() else { return }
                capture.stop()
                backend.resetStream()
                phase = .error(error.localizedDescription)
                if mode != .window {
                    pill.show(.failed(error.localizedDescription))
                    hotkeys.reset()
                }
                return
            }
            guard current() else { return }
            // Freeze where the text must go: the frontmost app and focused
            // field at key-up, with the caret character for the leading
            // space and the field text for the landed check (Accessibility,
            // capped at 0.5 s, alongside the flush and the decode). The
            // person's clipboard is saved now too, so the paste does not
            // wait on it.
            let targetTask: Task<PasteTarget, Never>? = (mode != .window && accessibility.isTrusted)
                ? PasteTarget.freeze()
                : nil
            let savedClipboard: ClipboardSave? = targetTask != nil ? ClipboardSave.begin() : nil
            let tailMs = await waitAfterRelease()
            guard current() else { return }
            func totalMs() -> Int { Int(Date().timeIntervalSince(stopPressedAt) * 1000) }
            let appKind = AppKind.from(bundleID: appBundleID).rawValue
            let startMs = DictationTiming.startMs(keyDownAt: keyDownAt, firstBufferAt: capture.firstBufferAt)
            var decodeMs: Int?
            var boosted: Bool?
            var boostMs: Int?
            let usedKey = mode == .hotkey ? hotkeys.currentKey.rawValue : nil
            let usedStyle = mode == .hotkey ? hotkeys.currentStyle.rawValue : nil
            /// What every usage row from here on knows, whatever its outcome.
            func extras(path: String? = nil, contextTerms: Int? = nil, namesFixed: Int? = nil,
                        caretFit: String? = nil) -> UsageLog.Extras {
                UsageLog.Extras(totalMs: totalMs(), tailMs: tailMs, cleanupPath: path,
                                app: appBundleID, appKind: appKind, contextTerms: contextTerms,
                                namesFixed: namesFixed, caretFit: caretFit,
                                startMs: startMs, decodeMs: decodeMs,
                                key: usedKey, pressStyle: usedStyle,
                                boosted: boosted, boostMs: boostMs)
            }
            let audioSeconds = capture.capturedSeconds
            let deviceName = capture.activeDevice?.name ?? "?"
            // A capture that gave up on a silent device logs both names, so
            // "why did this dictation come from the wrong mic" is answerable
            // from the usage log alone.
            let silentSwitch = capture.silentDeviceSwitch
            let deviceLabel = silentSwitch.map { "\($0.from) → \($0.to)" } ?? deviceName

            // Close the mic now. stop() is synchronous about the part that
            // matters here (the stream continuation finishes, which ends the
            // drain below); the CoreAudio teardown runs on its own, alongside
            // the decode, never in front of it. The next engine is prepared
            // once it has finished (prepareNextDictation queues behind it).
            capture.stop()
            Task.detached { [capture] in
                await capture.stopAndWait(timeout: Self.captureTeardownTimeout)
            }
            trace("mic_closed")

            let feed = feedTask
            feedTask = nil
            // Every sample the person said, for the final pass and the
            // guards. A drain that will not finish is skipped rather than
            // waited on; the dictation then falls back to the streaming final.
            var captured: [Float]?
            if let feed {
                do {
                    captured = try await withHardTimeout(seconds: Self.feedDrainTimeout) { await feed.value }
                } catch {
                    captured = nil
                    FileHandle.standardError.write(Data("[stop] capture drain did not finish within \(Int(Self.feedDrainTimeout))s; using the streaming final\n".utf8))
                }
            }
            guard current() else { return }
            // The words the pill was showing: the fallback if the final pass
            // fails, and the other half of the word-floor check.
            let partial = rawTranscript
            let sttT0 = Date()

            // Clips of two minutes or less: one batch pass over the whole clip
            // is the final text. The streaming session is not finished (that
            // was the first of the two decodes this used to run); it is thrown
            // away in the background. Longer clips, or a drain that timed out,
            // keep the old path: 600 ms of silence and finishStream.
            let useBatch = captured != nil && FinalPass.usesBatch(audioSeconds: audioSeconds)
            var finished: String?
            var finishStalled = false
            var sttFinishMs: Int?
            if useBatch {
                backend.resetStream()
            } else {
                do {
                    finished = try await withHardTimeout(seconds: Self.finishStreamTimeout) { [backend] in
                        try? await backend.feed(samples: TranscriptChoice.silencePad())
                        return try await backend.finishStream()
                    }
                } catch {
                    finishStalled = true
                    if case CleanupError.timedOut = error {
                        FileHandle.standardError.write(Data("[stt] finishStream timed out; using partial\n".utf8))
                    } else {
                        FileHandle.standardError.write(Data("[stt] finishStream failed (\(error.localizedDescription)); using partial\n".utf8))
                    }
                    // The stuck manager must not survive into the next
                    // dictation, or that one hangs in the same place.
                    backend.resetStream()
                }
                sttFinishMs = Int(Date().timeIntervalSince(sttT0) * 1000)
                trace("stt_finished")
                guard current() else { return }
            }

            let rms = captured.map { Self.rms(of: $0) }
            if let rms, let captured,
               rms < Self.silenceRmsThreshold || captured.count < Self.minimumSamplesForTranscription {
                FileHandle.standardError.write(Data("[stt] discarding near-silent/too-short capture (rms=\(rms), samples=\(captured.count), device=\(deviceLabel))\n".utf8))
                let heard = TextNormalizer.normalizeSentenceSpacing(finished ?? partial)
                rawTranscript = ""
                cleanedTranscript = ""
                phase = .done
                if mode != .window {
                    // An RMS of exactly zero is not a quiet room, it is a
                    // microphone that recorded nothing at all -- four
                    // dictations from AirPods in September read like this.
                    // "Didn't catch that" sends the person back to try again
                    // with the same dead device; name it instead.
                    pill.show(rms == 0 ? .failed("\(deviceName) gave no audio") : .discarded)
                    hotkeys.reset()
                }
                UsageLog.append(mode: mode.rawValue, audioSeconds: audioSeconds,
                                rawChars: heard.count, cleanedChars: 0,
                                sttMs: Int(Date().timeIntervalSince(stopPressedAt) * 1000), cleanupMs: 0, cleanupBackend: "-",
                                rawText: heard, cleanedText: "",
                                rms: Double(rms), inputDevice: deviceLabel, outcome: "discard_silence",
                                sttFinishMs: sttFinishMs, extras: extras())
                return
            }

            var sttConfidence: Double?
            var batchText: String?
            var decodeStalled = false
            if useBatch, let captured {
                let decodeT0 = Date()
                do {
                    // Boosting is checked here, not at key-down: until the
                    // booster is ready (or with the setting off) the pass
                    // runs plain.
                    let wordBooster = BoostSetting.isEnabled() ? booster.ready : nil
                    let batch = try await FinalPass.decode(samples: captured, backend: backend,
                                                           booster: wordBooster)
                    decodeMs = Int(Date().timeIntervalSince(decodeT0) * 1000)
                    boosted = batch.boosted
                    boostMs = batch.boostMs
                    guard current() else { return }
                    sttConfidence = Double(batch.confidence)
                    // One or two words at low confidence is the accidental tap ("Thank you.")
                    // this guard exists for. Three or more is a sentence someone said:
                    // "Some of the things that" (5 words, 0.43) was thrown away on 20 Oct 2026.
                    if audioSeconds < Self.shortClipSecondsThreshold,
                       batch.confidence < Self.minimumBatchConfidence,
                       batch.text.split(whereSeparator: \.isWhitespace).count <= 2 {
                        FileHandle.standardError.write(Data("[stt] discarding low-confidence short clip (confidence=\(batch.confidence), words=\(TranscriptChoice.wordCount(batch.text)))\n".utf8))
                        rawTranscript = ""
                        cleanedTranscript = ""
                        phase = .done
                        if mode != .window {
                            pill.show(.discarded)
                            hotkeys.reset()
                        }
                        UsageLog.append(mode: mode.rawValue, audioSeconds: audioSeconds,
                                        rawChars: batch.text.count, cleanedChars: 0,
                                        sttMs: Int(Date().timeIntervalSince(stopPressedAt) * 1000), cleanupMs: 0,
                                        cleanupBackend: "-",
                                        rawText: batch.text, cleanedText: "",
                                        sttConfidence: sttConfidence, rms: rms.map(Double.init),
                                        inputDevice: deviceLabel, outcome: "discard_low_confidence",
                                        batchMs: decodeMs, extras: extras())
                        return
                    }
                    batchText = TextNormalizer.normalizeSentenceSpacing(batch.text)
                } catch {
                    decodeMs = Int(Date().timeIntervalSince(decodeT0) * 1000)
                    if case CleanupError.timedOut = error { decodeStalled = true }
                    // A failed or timed-out final pass must never lose a
                    // dictation: the last streaming partial stands in.
                    FileHandle.standardError.write(Data("[stt] final pass failed, using the last partial: \(error.localizedDescription)\n".utf8))
                }
                trace("decode")
                guard current() else { return }
            }
            let batchMs = decodeMs
            // stt_ms: key release to final text, the number the person feels.
            let sttMs = Int(Date().timeIntervalSince(stopPressedAt) * 1000)

            let chosen: (text: String, source: String)?
            if useBatch {
                chosen = FinalPass.choose(batch: batchText, partial: partial).map { ($0.text, $0.source.rawValue) }
            } else {
                chosen = StopPipeline.rawText(finished: finished, partial: partial).map { ($0, "streaming") }
            }
            guard let chosen else {
                rawTranscript = ""
                cleanedTranscript = ""
                phase = .done
                let stalled = finishStalled || decodeStalled
                if mode != .window {
                    pill.show(stalled ? .failed("speech engine stalled, try again") : .discarded)
                    hotkeys.reset()
                }
                UsageLog.append(mode: mode.rawValue, audioSeconds: audioSeconds,
                                rawChars: 0, cleanedChars: 0,
                                sttMs: sttMs, cleanupMs: 0, cleanupBackend: "-",
                                rawText: "", cleanedText: "",
                                sttConfidence: sttConfidence, rms: rms.map(Double.init),
                                inputDevice: deviceLabel,
                                outcome: stalled ? "stt_stalled" : "discard_empty",
                                sttFinishMs: sttFinishMs, batchMs: batchMs, extras: extras())
                return
            }
            FileHandle.standardError.write(Data("[stt] final text from \(chosen.source): \(TranscriptChoice.wordCount(chosen.text)) words (partial had \(TranscriptChoice.wordCount(partial)))\n".utf8))
            var raw = TextNormalizer.normalizeSentenceSpacing(chosen.text)
            rawTranscript = raw

            // Snippets: a deterministic, pre-cleanup shortcut. If the raw
            // transcript IS a snippet cue (optionally prefixed "insert"/
            // "paste"), skip the LLM entirely and insert the stored text
            // verbatim -- snippets are exact strings the user chose
            // (URLs, signatures, etc.), and running them through cleanup
            // risks the LLM "helpfully" rewording them.
            if let snippetText = Self.matchSnippet(raw) {
                cleanedTranscript = snippetText
                cleanupBackendName = "snippet"
                lastSttMs = sttMs
                lastCleanupMs = 0
                phase = .done

                var insertMs: Int?
                var check: Task<PasteCheck.Outcome, Never>?
                if mode != .window {
                    let insertT0 = Date()
                    let insertion = await TextInserter.insert(snippetText, accessibilityTrusted: accessibility.isTrusted,
                                                              target: targetTask, clipboard: savedClipboard)
                    insertMs = Int(Date().timeIntervalSince(insertT0) * 1000)
                    check = insertion.pasteCheck
                    lastDictationText = snippetText
                    switch insertion.outcome {
                    case .inserted:
                        pill.show(.inserted)
                        CorrectionLearner.observe(insertedText: snippetText)
                    case .copiedOnly, .focusLost:
                        pill.show(.copiedOnly)
                    }
                }

                let snippetExtras = extras(path: "snippet")
                logAfterPasteCheck(check) { pasteCheck in
                    var ex = snippetExtras
                    ex.pasteCheck = pasteCheck
                    UsageLog.append(mode: mode.rawValue, audioSeconds: audioSeconds,
                                    rawChars: raw.count, cleanedChars: snippetText.count,
                                    sttMs: sttMs, cleanupMs: 0, cleanupBackend: "snippet",
                                    rawText: raw, cleanedText: snippetText,
                                    sttConfidence: sttConfidence, rms: rms.map(Double.init),
                                    inputDevice: deviceLabel, outcome: "snippet",
                                    sttFinishMs: sttFinishMs, batchMs: batchMs, insertMs: insertMs,
                                    extras: ex)
                }
                return
            }

            // The key-down snapshot finished long ago (it is capped at 0.6 s
            // and started when the key went down).
            let snapshot = await snapshotTask?.value
            guard current() else { return }
            let screenTerms = snapshot?.screenTerms ?? []
            let cleanResult: CleanupResult
            if let speculative, let speculativeInput, speculativeInput == raw {
                // The final text is exactly what the early start was given,
                // so its answer is this dictation's answer.
                var result = await speculative.value
                result.path = "model_speculative"
                cleanResult = result
            } else {
                speculative?.cancel()
                cleanResult = await router.clean(raw, context: snapshot?.before, mode: cleanupMode,
                                                 screenTerms: screenTerms)
            }
            trace("cleanup")
            guard current() else { return }
            var cleanedText = TextNormalizer.normalizeSentenceSpacing(cleanResult.text)
            // Fit the text to where it lands (hotkey dictations only: window
            // mode shows it in our own window, where there is no sentence to
            // fit into).
            var caretFit: String?
            if mode != .window {
                let fit = CaretFit.adjust(cleanedText, before: snapshot?.before, after: snapshot?.after,
                                          terms: UserLexicon.shared.dictionary + screenTerms,
                                          isKnownWord: SpellCheck.isKnownWord)
                cleanedText = fit.text
                caretFit = fit.code
            }
            cleanedTranscript = cleanedText
            cleanupBackendName = cleanResult.backendName
            lastSttMs = sttMs
            lastCleanupMs = cleanResult.durationMs
            phase = .done

            let backendLogName = cleanResult.backendName + (cleanResult.fellBackToRaw ? " (fallback-to-raw)" : "")

            // Tracked explicitly rather than left at UsageLog's "inserted"
            // default -- window-mode dictations never attempt insertion at
            // all, and copiedOnly (accessibility not trusted) is a
            // meaningfully different outcome from a real insert; both used
            // to be silently mislabeled "inserted" in the log.
            var loggedOutcome = "window"
            var insertMs: Int?
            var check: Task<PasteCheck.Outcome, Never>?
            if mode != .window {
                let insertT0 = Date()
                let insertion = await TextInserter.insert(cleanedText, accessibilityTrusted: accessibility.isTrusted,
                                                          target: targetTask, clipboard: savedClipboard)
                insertMs = Int(Date().timeIntervalSince(insertT0) * 1000)
                check = insertion.pasteCheck
                lastDictationText = cleanedText
                switch insertion.outcome {
                case .inserted:
                    pill.show(.inserted)
                    CorrectionLearner.observe(insertedText: cleanedText)
                    loggedOutcome = "inserted"
                case .copiedOnly:
                    pill.show(.copiedOnly)
                    loggedOutcome = "copied_only"
                case .focusLost:
                    pill.show(.copiedOnly)
                    loggedOutcome = "copied_focus_moved"
                }
            }

            var finalExtras = extras(path: cleanResult.path,
                                     contextTerms: snapshot.map { $0.screenTerms.count },
                                     namesFixed: cleanResult.namesFixed,
                                     caretFit: caretFit)
            let finalOutcome = loggedOutcome
            logAfterPasteCheck(check) { pasteCheck in
            finalExtras.pasteCheck = pasteCheck
            UsageLog.append(mode: mode.rawValue,
                            audioSeconds: audioSeconds,
                            rawChars: raw.count,
                            cleanedChars: cleanedText.count,
                            sttMs: sttMs,
                            cleanupMs: cleanResult.durationMs,
                            cleanupBackend: backendLogName,
                            rawText: raw,
                            cleanedText: cleanedText,
                            sttConfidence: sttConfidence,
                            rms: rms.map(Double.init),
                            inputDevice: deviceLabel,
                            outcome: finalOutcome,
                            sttFinishMs: sttFinishMs, batchMs: batchMs, insertMs: insertMs,
                            extras: finalExtras)
            }
            trace("inserted")
            // One stat per dictation, so a log that has outgrown its 5 MB
            // budget is rotated during a long-running session and not only at
            // the next launch.
            Diagnostics.rotateAppLogIfNeeded()
        }
    }

    // MARK: - Meetings

    /// Consent gate first, always. `ConsentGate.present` returning nil is a
    /// cancel and nothing is recorded -- there is no path to a recording that
    /// skips this, and the CLI harnesses stamp their own wording version so a
    /// test run can never be mistaken for a real consent.
    func startMeeting(title: String = "", attendees: [String] = [], calendarEventId: String? = nil) {
        guard !meetings.isRecording else { return }
        Task {
            // The consent wording promises the recording reaches VERVE's
            // system. On a Mac with no token it would not, so there is no
            // path from here to a recording that cannot be uploaded.
            guard flow.isConnected else {
                meetingStatus = "Not recorded: connect this Mac to Flow first"
                ConsentGate.presentNotConnected(settingsURL: flowSettingsURL)
                return
            }
            // Ask Flow whether one of its bots already has this meeting. Any
            // failure here is silent and the recording goes ahead: the bot
            // check is a courtesy, never a gate.
            if case .botHasIt(let botTitle) = await activeBotDecision() {
                guard await ConsentGate.presentBotAlreadyRecording(title: botTitle) else {
                    meetingStatus = "Left to VERVE Notes, nothing recorded here"
                    return
                }
            }
            guard let consent = await ConsentGate.present() else {
                meetingStatus = "Cancelled, nothing recorded"
                return
            }
            do {
                _ = try await meetings.start(title: title, attendees: attendees, consent: consent,
                                             calendarEventId: calendarEventId)
                pill.show(.meeting(elapsed: 0))
                meetingStatus = "Recording"
            } catch {
                meetingStatus = "Could not start: \(error.localizedDescription)"
                pill.show(.failed(error.localizedDescription))
            }
        }
    }

    /// What Flow's bots are doing, on a two second budget. A slow or broken
    /// answer reads as `.clear`, so the person still gets the consent gate.
    private func activeBotDecision() async -> BotAwareness.Decision {
        do {
            let bots = try await flow.activeBots()
            let decision = BotAwareness.decide(bots: bots, now: Date())
            BotAwareness.logDecision(decision, bots: bots)
            return decision
        } catch {
            BotAwareness.logUnavailable(error)
            return .clear
        }
    }

    /// Stop, then the whole offline pass: both tracks through Parakeet, the far
    /// side through the diariser, names proposed from the attendee list, and a
    /// summary when a key is on the machine. Every stage reports into the pill
    /// because the first run downloads the diariser model and silence would
    /// read as a hang.
    func stopMeeting() {
        guard meetings.isRecording else { return }
        Task {
            guard let rec = await meetings.stop() else { return }
            lastMeetingID = rec.id
            pill.update(.meetingProcessing("Transcribing…"))
            meetingStatus = "Transcribing…"
            do {
                let transcriber = MeetingTranscriber(backend: backend) { [weak self] status in
                    Task { @MainActor in
                        guard let self else { return }
                        self.meetingStatus = status
                        self.pill.update(.meetingProcessing(status))
                    }
                }
                var transcript = try await transcriber.transcribe(meetingID: rec.id)
                transcript.speakerNames = SpeakerNaming.proposeNames(for: transcript,
                                                                    ownerName: NSFullUserName(),
                                                                    attendees: rec.attendees)
                var updated = try MeetingStore.load(id: rec.id)
                updated.speakerNames = transcript.speakerNames
                try MeetingStore.save(updated)
                try transcriber.write(transcript, record: updated)

                // Week 2: the summary is written by Flow, not on this Mac.
                // Everything from here is match, encode, upload, wait.
                try await uploadMeeting(id: rec.id, transcript: transcript, chunks: transcriber.lastChunks)
            } catch {
                meetingStatus = "Failed: \(error.localizedDescription)"
                pill.show(.failed(error.localizedDescription))
            }
        }
    }

    /// The Flow half of Stop: refresh the voice profiles, match, encode,
    /// upload, wait for the summary. A failure here leaves the meeting on
    /// disk with a pending `upload-state.json`, which the next launch or the
    /// next connect picks up.
    private func uploadMeeting(id: String, transcript: Transcript, chunks: [SpeakerChunk]) async throws {
        guard flow.isConnected else {
            meetingStatus = "Saved on this Mac. Connect to Flow to upload it."
            pill.show(.failed("not connected to Flow"))
            return
        }
        // Fresh profiles at every Stop, so a colleague confirmed this morning
        // is recognised this afternoon without a relaunch.
        var profiles = VoiceProfileCache.load()
        var owner = flowMe
        if let me = try? await flow.me() {
            applyFlowIdentity(me)
            owner = me
            profiles = me.profiles
            VoiceProfileCache.save(me.profiles)
        }
        // The transcript has already been written by the time the upload
        // starts, so a phrase list that arrives here lands on the NEXT
        // recording, not this one. That is the same deal the voice profiles
        // get, and it is why the list is also refreshed at every dictation.

        let uploader = MeetingUploader(flow: flow) { [weak self] progress in
            Task { @MainActor in
                guard let self else { return }
                self.meetingStatus = progress.text
                if progress == .done {
                    self.pill.show(.inserted)
                } else {
                    self.pill.update(.meetingProcessing(progress.text))
                }
            }
        }
        pill.update(.meetingProcessing("Preparing the audio…"))
        meetingStatus = "Preparing the audio…"
        try uploader.prepare(meetingID: id, transcript: transcript, chunks: chunks,
                             profiles: profiles, owner: owner)
        _ = try await uploader.ship(meetingID: id)
    }

    /// Anything that did not finish uploading: run at launch and every time
    /// this Mac connects. Quiet, because a Mac that was offline all weekend
    /// should catch up without a stack of alerts.
    func resumePendingUploads() {
        guard flow.isConnected else { return }
        Task {
            let uploader = MeetingUploader(flow: flow) { [weak self] progress in
                Task { @MainActor in self?.meetingStatus = progress.text }
            }
            await uploader.resumePending()
        }
    }

    /// The recording's page in Flow.
    func flowRecordingURL(_ id: String) -> URL {
        URL(string: flow.serverBase + "/meetings/recording/" + id) ?? flowSettingsURL
    }

    func openInFlow(_ id: String) {
        NSWorkspace.shared.open(flowRecordingURL(id))
    }

    // MARK: - Flow connection

    /// Handles `whisperflow://connect?token=…&server=…`: stores the token in
    /// the keychain, asks Flow who it belongs to, and says so on the pill.
    func handleFlowURL(_ url: URL) {
        switch FlowConnectURL.action(url) {
        case .refresh:
            // The settings page opens this after a phrase edit. Quiet on
            // purpose: nobody clicked anything on this Mac.
            refreshFromFlow(reason: "refresh link")
            return
        case .connect(let connect):
            connectToFlow(connect)
        case nil:
            flowStatus = "That link was not a Whisper Flow connection link"
            pill.show(.failed("that link did not carry a connection"))
        }
    }

    private func connectToFlow(_ connect: FlowConnectURL.Connect) {
        flowStatus = "Connecting to Flow…"
        Task {
            do {
                let me = try await flow.connect(token: connect.token, server: connect.server)
                applyFlowIdentity(me)
                let who = me.name.isEmpty ? me.email : me.name
                flowStatus = "Connected as \(who)"
                pill.show(.flowConnected(name: who))
                VoiceProfileCache.save(me.profiles)
                PhraseStore.shared.replace(me.phrases)
                SnippetStore.shared.replace(me.snippets)
                resumePendingUploads()
                FileHandle.standardError.write(Data("[flow] connected as \(me.email) to \(flow.serverBase), recognise_me=\(me.recogniseMe), \(me.profiles.count) voice profiles, \(me.phrases.count) phrases, \(me.snippets.count) snippets\n".utf8))
            } catch {
                flowMe = nil
                flowStatus = "Could not connect: \(error.localizedDescription)"
                pill.show(.failed(error.localizedDescription))
                FileHandle.standardError.write(Data("[flow] connect failed: \(error.localizedDescription)\n".utf8))
            }
        }
    }

    /// Confirms the stored token at launch, quietly. A failure here is not
    /// worth a pill: the menu line says "not connected" and that is enough.
    func refreshFlowIdentity() {
        guard flow.isConnected else { return }
        Task {
            do {
                applyFlowIdentity(try await flow.me())
            } catch {
                FileHandle.standardError.write(Data("[flow] could not confirm the stored token: \(error.localizedDescription)\n".utf8))
                if let flowError = error as? FlowError, flowError == .unauthorised {
                    flowMe = nil
                    flowStatus = "This Mac was disconnected in Flow; connect it again"
                }
            }
        }
    }

    /// Re-reads the lists from Flow in the background. Two seconds and one
    /// attempt: this runs after every dictation, and a slow or unreachable
    /// server must cost nothing. Yesterday's cached list is still the right
    /// list.
    func refreshFromFlow(reason: String) {
        guard flow.isConnected else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let me = try await self.flow.me(timeout: Self.backgroundRefreshTimeout, attempts: 1)
                self.applyFlowIdentity(me)
                FileHandle.standardError.write(Data("[phrase] refreshed from Flow (\(reason)): \(me.phrases.count) phrases\n".utf8))
            } catch {
                FileHandle.standardError.write(Data("[phrase] could not refresh from Flow (\(reason)): \(error.localizedDescription)\n".utf8))
            }
        }
    }

    private func applyFlowIdentity(_ me: FlowMe) {
        flowMe = me
        UserDefaults.standard.set(me.recogniseMe, forKey: Self.recogniseMeDefaultsKey)
        VoiceProfileCache.save(me.profiles)
        PhraseStore.shared.replace(me.phrases)
        // Team and person snippets land in the same place local ones do, so the next
        // dictation says them without waiting for a relaunch.
        SnippetStore.shared.replace(me.snippets)
        // First connect of this launch is where the notification permission
        // is asked for. Nothing is asked on a Mac that never connects.
        Task { await meetingPrompts.requestAuthorisationOnce() }
    }

    // MARK: - Calendar prompts

    /// Reads the calendar every minute while this Mac is connected, is not
    /// recording, and is awake. Started once at launch; the guards inside the
    /// tick are what turn it on and off, so there is one timer for the life
    /// of the app rather than one per connect.
    func startCalendarPrompts() {
        guard promptPoller == nil else { return }
        observeSleep()
        promptPoller = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(CalendarPrompter.pollSeconds * 1_000_000_000))
                guard let self else { return }
                await self.pollCalendarOnce()
            }
        }
    }

    private func observeSleep() {
        let centre = NSWorkspace.shared.notificationCenter
        sleepObservers.append(centre.addObserver(forName: NSWorkspace.willSleepNotification,
                                                object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.isSystemAsleep = true
                CalendarPrompter.log("the Mac is going to sleep, pausing the calendar poll")
            }
        })
        sleepObservers.append(centre.addObserver(forName: NSWorkspace.didWakeNotification,
                                                object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.isSystemAsleep = false
                CalendarPrompter.log("the Mac is awake, resuming the calendar poll")
            }
        })
    }

    /// One tick. Every reason to do nothing is checked here rather than in
    /// the timer, so turning prompts off or starting a recording takes effect
    /// at the next tick without restarting anything.
    private func pollCalendarOnce() async {
        guard !isSystemAsleep, flow.isConnected, !meetings.isRecording,
              CalendarPrompter.promptsEnabled() else { return }
        let upcoming: FlowUpcoming
        do {
            upcoming = try await flow.upcoming()
        } catch {
            CalendarPrompter.logPollFailed(error)
            return
        }
        let now = Date()
        let alreadyPrompted = PromptedEventStore.prompted(on: now)
        let due = CalendarPrompter.eventsToPrompt(events: upcoming.events, now: now,
                                                  alreadyPrompted: alreadyPrompted,
                                                  promptsEnabled: true)
        CalendarPrompter.logPoll(events: upcoming.events, due: due, now: now,
                                 alreadyPrompted: alreadyPrompted)
        for event in due {
            // Remembered before it is shown, so a notification that fails to
            // post is still not asked again a minute later.
            PromptedEventStore.remember(event.id, on: now)
            let outcome = await meetingPrompts.prompt(event: event)
            if outcome == .record {
                startMeetingFromPrompt(eventId: event.id,
                                       subject: CalendarPrompter.subject(of: event),
                                       attendees: event.attendees)
            }
            // Only one meeting can be recorded at a time, so stop after the
            // first one the person said yes to.
            if outcome == .record || meetings.isRecording { break }
        }
    }

    /// The normal consent gate, with the meeting's own title and attendees
    /// already filled in and the calendar event id attached so Flow can link
    /// the recording to the event.
    func startMeetingFromPrompt(eventId: String, subject: String, attendees: [String]) {
        CalendarPrompter.log("recording \(subject) from the prompt")
        startMeeting(title: subject, attendees: attendees, calendarEventId: eventId)
    }

    /// What the person tapped on the notification. Called by the app
    /// delegate, which is where UNUserNotificationCenter delivers it.
    func handleMeetingPromptResponse(actionIdentifier: String, userInfo: [AnyHashable: Any]) {
        let subject = userInfo[MeetingPromptNotifier.subjectKey] as? String ?? "this meeting"
        guard actionIdentifier == MeetingPromptNotifier.recordAction else {
            CalendarPrompter.log("left \(subject) unrecorded (\(actionIdentifier))")
            return
        }
        guard let eventId = userInfo[MeetingPromptNotifier.eventIdKey] as? String else {
            CalendarPrompter.log("a prompt answer arrived without an event id, ignoring it")
            return
        }
        let attendees = userInfo[MeetingPromptNotifier.attendeesKey] as? [String] ?? []
        startMeetingFromPrompt(eventId: eventId, subject: subject, attendees: attendees)
    }

    func setMeetingPrompts(_ on: Bool) {
        CalendarPrompter.setPromptsEnabled(on)
        meetingPromptsEnabled = on
        CalendarPrompter.log(on ? "meeting prompts on" : "meeting prompts off")
    }

    func openFlowSettings() {
        NSWorkspace.shared.open(flowSettingsURL)
    }

    /// The meetings page on Flow: every recording, the summaries and the draft actions.
    var flowMeetingsURL: URL {
        URL(string: flow.serverBase + "/meetings") ?? flowSettingsURL
    }

    func openFlowMeetings() {
        NSWorkspace.shared.open(flowMeetingsURL)
    }

    func openMeetingFolder(_ id: String) {
        NSWorkspace.shared.open(MeetingStore.directory(for: id))
    }

    /// Rename one speaker on a saved meeting: rewrites transcript.json,
    /// transcript.md and the name map in meeting.json so the folder on disk and
    /// the review window never disagree.
    func applySpeakerName(meetingID: String, speakerId: String, name: String) {
        do {
            var record = try MeetingStore.load(id: meetingID)
            let data = try Data(contentsOf: MeetingStore.transcriptJSONURL(meetingID))
            let transcript = SpeakerNaming.renamed(try JSONDecoder().decode(Transcript.self, from: data),
                                                   speakerId: speakerId, to: name)
            record.speakerNames = transcript.speakerNames
            try MeetingStore.save(record)
            try MeetingTranscriber(backend: backend).write(transcript, record: record)
        } catch {
            meetingStatus = "Could not rename: \(error.localizedDescription)"
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // Logged, then the real status below decides what the box shows.
            FileHandle.standardError.write(Data("[login] \(on ? "register" : "unregister") failed: \(error.localizedDescription)\n".utf8))
        }
        refreshLoginStatus()
        // The one case the person can fix and the app cannot: macOS wants it allowed in
        // System Settings. Take them straight to the switch rather than leave the box blank.
        if on && loginNeedsApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    func refreshLoginStatus() {
        let status = SMAppService.mainApp.status
        launchAtLogin = status == .enabled
        loginNeedsApproval = status == .requiresApproval
        FileHandle.standardError.write(Data("[login] status \(status.rawValue)\n".utf8))
    }

    /// Normalizes the raw transcript (lowercase, strip punctuation/common
    /// fillers, trim, optionally strip a leading "insert"/"paste") and looks
    /// it up against the stored snippet cues. Exact match only -- a fuzzy
    /// match risks firing on an unrelated sentence that happens to contain
    /// the cue words.
    static func matchSnippet(_ raw: String) -> String? {
        // Team and person snippets from Flow, with this Mac's own on top: see
        // SnippetRules.merged. An offline Mac simply matches its local list.
        let snippets = SnippetStore.shared.runtimeMap(local: UserLexicon.shared.snippets)
        guard !snippets.isEmpty else { return nil }
        // Normalize the stored cues the same way as the transcript: cues are
        // saved as the user typed them ("calendar link!"), but the transcript
        // side has punctuation stripped — without normalizing both sides a
        // cue containing any punctuation could never match.
        var normalizedSnippets: [String: String] = [:]
        for (cue, text) in snippets {
            normalizedSnippets[normalizeForSnippetMatch(cue)] = text
        }
        let normalized = normalizeForSnippetMatch(raw)
        if let hit = normalizedSnippets[normalized] { return hit }
        for prefix in ["insert ", "paste "] {
            if normalized.hasPrefix(prefix) {
                let cue = String(normalized.dropFirst(prefix.count))
                if let hit = normalizedSnippets[cue] { return hit }
            }
        }
        return nil
    }

    private static let snippetFillerWords: Set<String> = ["um", "uh", "uhm", "erm", "er"]

    private static func normalizeForSnippetMatch(_ raw: String) -> String {
        let stripped = raw.lowercased().replacingOccurrences(
            of: "[^a-z0-9 ]", with: "", options: .regularExpression
        )
        let words = stripped.split(separator: " ")
            .map(String.init)
            .filter { !$0.isEmpty && !snippetFillerWords.contains($0) }
        return words.joined(separator: " ")
    }

    func copyCleaned() {
        let text = cleanedTranscript.isEmpty ? rawTranscript : cleanedTranscript
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
