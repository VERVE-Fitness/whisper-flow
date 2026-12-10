import SwiftUI
import AppKit

/// State the floating status pill renders. Only shown for hotkey/toggle
/// dictations (window-button dictations use the M1 in-window flow instead).
enum PillState: Equatable {
    /// `handsFree` decides the hint under an empty partial: only a hands-free
    /// dictation is finished by any key and cancelled by escape in the
    /// way the hint describes.
    case listening(partial: String, handsFree: Bool = false)
    /// The key is up and the text is not in yet. Only shown when the paste
    /// has not happened within 250 ms of the release (see AppState).
    case cleaning
    case inserted
    case copiedOnly
    /// The paste was posted but the field did not change: the text is still
    /// on the clipboard, so ⌘V puts it in.
    case pasteNotLanded
    /// Nothing was typed: the clip was near-silent, too short, or the
    /// decoder's own confidence on the re-checked batch pass was too low to
    /// trust (see AppState.stopRecording's silence/confidence gates).
    case discarded
    /// Something went wrong and nothing was typed. Previously the pill just
    /// vanished on error, which read as "it stalled" -- the reason was only
    /// in the menu bar dropdown nobody opens.
    case failed(String)
    /// A meeting is being recorded; the pill shows elapsed time and is the
    /// Stop button. Orange, not the dictation red, so nobody confuses a
    /// meeting that runs for an hour with a dictation that runs for ten
    /// seconds -- and so nobody assumes Right Option will stop it.
    case meeting(elapsed: Double)
    /// Post-meeting work: transcribing, separating speakers, uploading,
    /// waiting on the summary. The payload is whatever the transcriber or the
    /// uploader last reported, including the diariser's percentage, because
    /// the first run of that model downloads 22 MB and an unlabelled spinner
    /// reads as a hang.
    case meetingProcessing(String)
    /// This Mac just connected to Flow. Terminal, so it auto-hides.
    case flowConnected(name: String)
    /// An update landed and macOS dropped the Accessibility grant with it, so
    /// nothing can be typed until the person grants it again. Stays up longer
    /// than the rest: it is the one pill that asks for something.
    case accessibilityAfterUpdate
    /// A one-click update is downloading. nil percent means the server did
    /// not say how big the file is.
    case updateDownloading(percent: Int?)
    /// The update stopped before anything was replaced, so the app running
    /// right now is the one that was running before. The reason names the
    /// step that failed.
    case updateFailed(String)
    /// First launch of the copy a one-click update just installed.
    case updated(version: String)
    /// Auto-learn just picked up a correction the person made by hand. Only
    /// shown when the pill is otherwise free (see AppState).
    case learned(term: String)

    var isTerminal: Bool {
        switch self {
        case .inserted, .copiedOnly, .pasteNotLanded, .discarded, .failed, .flowConnected, .accessibilityAfterUpdate,
             .updateFailed, .updated, .learned: return true
        default: return false
        }
    }

    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }

    /// How long a terminal pill stays up before it hides itself.
    var autoHideSeconds: Double {
        switch self {
        case .accessibilityAfterUpdate: return 8.0
        // Both name a state of the app rather than the last dictation, so
        // they sit long enough to be read from across the desk.
        case .updateFailed: return 8.0
        case .updated: return 4.0
        case .learned: return 2.5
        case .failed: return 3.5
        // The text is in; the pill only has to get out of the way.
        case .inserted: return 0.3
        case .pasteNotLanded: return 4.0
        default: return 1.0
        }
    }

    /// The hint shown while listening, before any words have come in.
    static func listeningHint(handsFree: Bool) -> String {
        handsFree ? "Listening… any key finishes, esc cancels" : "Listening…"
    }
}

/// The bars on the listening pill, fed about 20 times a second from the RMS
/// the capture already computes for every buffer. No extra audio tap.
@MainActor
final class PillLevelModel: ObservableObject {
    static let barCount = 5
    @Published private(set) var bars: [CGFloat] = Array(repeating: 0, count: PillLevelModel.barCount)

    /// Push the latest level: the bars scroll left, newest on the right.
    func push(rms: Float) {
        var next = Array(bars.dropFirst())
        next.append(CGFloat(LevelMeter.height(rms: rms)))
        bars = next
    }

    func reset() {
        bars = Array(repeating: 0, count: Self.barCount)
    }
}

enum LevelMeter {
    /// Updates per second while listening.
    static let rate: Double = 20
    /// Quietest and loudest levels the bars show, in dBFS.
    static let floorDb: Float = -55
    static let ceilingDb: Float = -12

    /// 0 (room tone or less) to 1 (loud speech), on a dB scale so ordinary
    /// speech sits in the middle instead of at the bottom.
    static func height(rms: Float) -> Float {
        guard rms > 0 else { return 0 }
        let db = 20 * log10(rms)
        let clamped = min(max(db, floorDb), ceilingDb)
        return (clamped - floorDb) / (ceilingDb - floorDb)
    }
}

private struct LevelBars: View {
    @ObservedObject var model: PillLevelModel

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(Array(model.bars.enumerated()), id: \.offset) { _, level in
                Capsule()
                    .fill(Color.white.opacity(0.85))
                    .frame(width: 3, height: 3 + 11 * level)
            }
        }
        .frame(height: 14)
        .animation(.linear(duration: 1 / LevelMeter.rate), value: model.bars)
    }
}

private struct PillContentView: View {
    let state: PillState
    let levels: PillLevelModel
    var onTapStop: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            switch state {
            case .listening(let partial, let handsFree):
                Circle()
                    .fill(Color.red)
                    .frame(width: 8, height: 8)
                LevelBars(model: levels)
                Text(partial.isEmpty
                     ? PillState.listeningHint(handsFree: handsFree)
                     : "Listening… \(trailing(partial, 60))")
                    .lineLimit(1)
            case .cleaning:
                ProgressView()
                    .controlSize(.small)
                Text("Working…")
                    .foregroundStyle(.white.opacity(0.75))
            case .inserted:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("Inserted ✓")
            case .copiedOnly:
                Image(systemName: "doc.on.clipboard")
                    .foregroundStyle(.secondary)
                Text("Copied. Paste with ⌘V")
            case .pasteNotLanded:
                Image(systemName: "doc.on.clipboard")
                    .foregroundStyle(.yellow)
                Text("Didn't paste. Press ⌘V")
            case .discarded:
                Image(systemName: "questionmark.circle")
                    .foregroundStyle(.secondary)
                Text("Didn't catch that")
            case .failed(let why):
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
                Text("Didn't work: \(trailing(why, 70))")
                    .lineLimit(1)
            case .meeting(let elapsed):
                Circle()
                    .fill(Color.orange)
                    .frame(width: 8, height: 8)
                Text("Recording meeting · \(TranscriptBuilder.stamp(elapsed)) · click to stop")
                    .lineLimit(1)
            case .meetingProcessing(let status):
                ProgressView()
                    .controlSize(.small)
                Text(status)
                    .lineLimit(1)
            case .flowConnected(let name):
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("Connected to Flow as \(name)")
                    .lineLimit(1)
            case .accessibilityAfterUpdate:
                Image(systemName: "lock.open")
                    .foregroundStyle(.yellow)
                Text(AccessibilityPermission.updatePillText)
                    .lineLimit(1)
            case .updateDownloading(let percent):
                ProgressView()
                    .controlSize(.small)
                Text(SelfUpdater.downloadingText(percent: percent))
                    .lineLimit(1)
            case .updateFailed(let reason):
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
                Text(SelfUpdater.failedText(reason: reason))
                    .lineLimit(1)
            case .learned(let term):
                Image(systemName: "text.badge.checkmark")
                    .foregroundStyle(.green)
                Text("Learned: \(trailing(term, 40))")
                    .lineLimit(1)
            case .updated(let version):
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text(SelfUpdater.updatedText(version: version))
                    .lineLimit(1)
            }
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(
            Capsule().fill(Color.black.opacity(0.78))
        )
        .contentShape(Capsule())
        .onTapGesture {
            if case .listening = state { onTapStop() }
            else if case .meeting = state { onTapStop() }
        }
        .fixedSize()
    }

    private func trailing(_ text: String, _ n: Int) -> String {
        guard text.count > n else { return text }
        return String(text.suffix(n))
    }
}

/// Small, borderless, non-activating floating panel shown bottom-center of
/// the active screen during hotkey/toggle dictations. Never steals focus —
/// the app is an accessory app, and this panel never becomes key.
@MainActor
final class StatusPillController {
    private var panel: NSPanel?
    private var hostingView: NSHostingView<AnyView>?
    private var autoHideWorkItem: DispatchWorkItem?
    private let levels = PillLevelModel()
    private var levelTimer: Timer?

    var onTapStop: (() -> Void)?

    /// Start feeding the bars from `read` about 20 times a second. Cheap: a
    /// lock read of the last buffer's RMS and a five-element array.
    func startLevelMeter(read: @escaping () -> Float) {
        stopLevelMeter()
        let timer = Timer(timeInterval: 1 / LevelMeter.rate, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.levels.push(rms: read()) }
        }
        levelTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func stopLevelMeter() {
        levelTimer?.invalidate()
        levelTimer = nil
        levels.reset()
    }

    func show(_ state: PillState) {
        autoHideWorkItem?.cancel()
        autoHideWorkItem = nil
        if case .listening = state {} else { stopLevelMeter() }

        let panel = panelOrMake()
        update(state)
        positionBottomCenter(panel)
        panel.orderFrontRegardless()

        if state.isTerminal {
            let work = DispatchWorkItem { [weak self] in
                self?.hide()
            }
            autoHideWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + state.autoHideSeconds, execute: work)
        }
    }

    func update(_ state: PillState) {
        let content = PillContentView(state: state, levels: levels, onTapStop: { [weak self] in
            self?.onTapStop?()
        })
        if let hostingView {
            hostingView.rootView = AnyView(content)
            hostingView.setFrameSize(hostingView.fittingSize)
            panel?.setContentSize(hostingView.fittingSize)
        }
        if let panel {
            positionBottomCenter(panel)
        }
    }

    func hide() {
        stopLevelMeter()
        autoHideWorkItem?.cancel()
        autoHideWorkItem = nil
        panel?.orderOut(nil)
    }

    private func panelOrMake() -> NSPanel {
        if let panel { return panel }

        let content = PillContentView(state: .listening(partial: ""), levels: levels, onTapStop: { [weak self] in
            self?.onTapStop?()
        })
        let hosting = NSHostingView(rootView: AnyView(content))
        self.hostingView = hosting

        let newPanel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 220, height: 40),
                                styleMask: [.nonactivatingPanel, .borderless],
                                backing: .buffered,
                                defer: false)
        newPanel.isFloatingPanel = true
        newPanel.level = .statusBar
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = true
        newPanel.hidesOnDeactivate = false
        newPanel.contentView = hosting
        newPanel.ignoresMouseEvents = false

        self.panel = newPanel
        return newPanel
    }

    private func positionBottomCenter(_ panel: NSPanel) {
        let screen = screenWithKeyboardFocus() ?? NSScreen.main
        guard let screen else { return }
        let size = hostingView?.fittingSize ?? panel.frame.size
        let frame = screen.visibleFrame
        let x = frame.midX - size.width / 2
        let y = frame.minY + 64
        panel.setFrame(NSRect(x: x, y: y, width: max(size.width, 40), height: max(size.height, 20)), display: true)
    }

    /// Best-effort "screen with the keyboard focus": macOS has no direct API
    /// for this, so we approximate with the screen containing the mouse
    /// cursor (closest proxy to where the user is actively working), falling
    /// back to the main screen.
    private func screenWithKeyboardFocus() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouseLocation) }
    }
}
