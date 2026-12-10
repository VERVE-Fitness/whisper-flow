import SwiftUI
import AppKit

/// Content of the MenuBarExtra dropdown: status line, current mode,
/// microphone picker, "Show Transcript Window", Accessibility permission
/// status (+ Grant… action), and Quit.
struct MenuBarContent: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var accessibility: AccessibilityPermission
    @ObservedObject var meetings: MeetingRecorder
    @AppStorage(DictationKey.defaultsKey) private var dictationKeyRaw = DictationKey.rightOption.rawValue
    @AppStorage(PressStyle.defaultsKey) private var pressStyleRaw = PressStyle.hold.rawValue
    private var dictationKey: DictationKey { DictationKey(rawValue: dictationKeyRaw) ?? .rightOption }
    private var pressStyle: PressStyle { PressStyle(rawValue: pressStyleRaw) ?? .hold }
    var openTranscriptWindow: () -> Void
    var openMeetingWindow: () -> Void
    var openSettingsWindow: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(statusLine)
            Text("cleanup: \(state.cleanupBackendName)")
                .foregroundStyle(.secondary)
            if state.llmStatus != .ready && state.llmStatus != .notStarted {
                Text("language model: \(state.llmStatus.label)")
                    .foregroundStyle(.secondary)
            }
            Text("Whisper Flow \(AppState.versionLabel)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .onAppear { state.refreshInputDevices() }

        if let update = state.updateAvailable {
            // One click: download, check the copy is really ours, replace the
            // running app, restart. No Finder, no dragging, no uninstall.
            Button(state.isInstallingUpdate ? "Updating…" : "Update available (\(update.tag))") {
                state.installUpdate()
            }
            .disabled(state.isInstallingUpdate)
            // The old route, kept for a Mac where the one-click install
            // cannot finish (no write access to /Applications, say).
            Button("Download update from Flow…") {
                NSWorkspace.shared.open(update.downloadPage)
            }
        }

        Divider()

        // Microphone picker. Default is the built-in mic even when AirPods
        // are connected -- see InputDeviceSelection for the reasoning; the
        // "System default" entry is the opt-out for people who genuinely
        // want the headset mic (clamshell Macs, noisy rooms).
        Menu("Microphone: \(state.activeMicrophoneName)") {
            micChoice(label: "Built-in Mac microphone (recommended)",
                      selection: .builtIn,
                      isSelected: state.inputSelection == .builtIn)
            micChoice(label: "System default (follows AirPods / headsets)",
                      selection: .systemDefault,
                      isSelected: state.inputSelection == .systemDefault)
            if !state.inputDevices.isEmpty {
                Divider()
                ForEach(state.inputDevices) { device in
                    micChoice(label: device.name + (device.isBluetooth ? "  (Bluetooth)" : ""),
                              selection: .device(uid: device.uid),
                              isSelected: state.inputSelection == .device(uid: device.uid))
                }
            }
        }

        Divider()

        // Meetings. `meetings` is observed so this flips to "Stop" while a
        // recording is running, even if the menu was already open.
        if meetings.isRecording {
            Button("Stop meeting recording") { state.stopMeeting() }
        } else {
            Button("Record meeting…") { state.startMeeting() }
        }
        if let status = state.meetingStatus {
            Text("meeting: \(status)")
                .foregroundStyle(.secondary)
        }
        Toggle("Meeting prompts", isOn: Binding(
            get: { state.meetingPromptsEnabled },
            set: { state.setMeetingPrompts($0) }
        ))
        Button("Show last meeting…") {
            openMeetingWindow()
        }
        if let id = state.lastMeetingID {
            Button("Open last meeting folder") { state.openMeetingFolder(id) }
        }

        Divider()

        // Flow connection. A meeting cannot be recorded until this says
        // connected, because the consent wording promises the audio reaches
        // VERVE's system and it only does once a token is on this Mac.
        Text(state.flowMenuLine)
            .foregroundStyle(.secondary)
        if let status = state.flowStatus {
            Text(status)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        Button("Whisper Flow settings…") { openSettingsWindow() }
            .keyboardShortcut(",", modifiers: [.command])
        Button("Open Flow settings page") { state.openFlowSettings() }

        Divider()

        Button("Paste last dictation again") {
            state.pasteLastDictationAgain()
        }
        .disabled(state.lastDictationText == nil)

        Button("Show Transcript Window") {
            openTranscriptWindow()
        }

        Button("Copy diagnostics") {
            state.copyDiagnostics()
        }

        Toggle("Start at Login", isOn: Binding(
            get: { state.launchAtLogin },
            set: { state.setLaunchAtLogin($0) }
        ))

        Toggle("Auto-learn corrections", isOn: Binding(
            get: { CorrectionLearner.isEnabled },
            set: { UserDefaults.standard.set($0, forKey: CorrectionLearner.enabledDefaultsKey) }
        ))

        Divider()

        if accessibility.isTrusted {
            Text("Accessibility: granted")
                .foregroundStyle(.secondary)
        } else {
            Text("Accessibility: not granted")
                .foregroundStyle(.secondary)
            Button("Grant Accessibility…") {
                accessibility.requestAccess()
            }
            Text("Hotkeys and cursor insertion are disabled until granted.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Divider()

        ForEach(Array(KeyHelp.lines(key: dictationKey, style: pressStyle).prefix(2).enumerated()), id: \.offset) { _, line in
            Text("\(line.title): \(line.detail)")
                .foregroundStyle(.secondary)
        }

        Divider()

        Button("Quit Whisper Flow") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q", modifiers: [.command])
    }

    @ViewBuilder
    private func micChoice(label: String, selection: InputDeviceSelection, isSelected: Bool) -> some View {
        Button {
            state.setInputSelection(selection)
        } label: {
            if isSelected {
                Label(label, systemImage: "checkmark")
            } else {
                Text(label)
            }
        }
    }

    private var statusLine: String {
        guard case .idle = state.phase, let boost = state.boostStatus else { return state.phase.label }
        return "\(state.phase.label). \(boost)"
    }
}
