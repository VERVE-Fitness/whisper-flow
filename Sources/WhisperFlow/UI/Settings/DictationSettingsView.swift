import SwiftUI
import ServiceManagement
import AppKit

/// Dictation: the microphone, what the keys do, whether the app learns from corrections,
/// whether it starts with the Mac, and what the cleanup model is doing. All of it local, so
/// this section is the same with or without a connection.
struct DictationSettingsView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var accessibility: AccessibilityPermission
    @ObservedObject var model: SettingsModel
    @State private var dictationKey = DictationKey.current()
    @State private var pressStyle = PressStyle.current()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsBlock(title: "Microphone",
                          caption: "The built-in microphone is the default even when AirPods are connected: it is the one that stays the same from room to room. Pick something else here if you record in a noisy room or with the lid shut.") {
                // A Menu rather than a Picker: InputDeviceSelection carries a device uid and
                // is only Equatable, and a Picker tag has to be Hashable.
                Menu(state.activeMicrophoneName) {
                    micChoice("Built-in Mac microphone (recommended)", .builtIn)
                    micChoice("System default, follows AirPods and headsets", .systemDefault)
                    if !state.inputDevices.isEmpty {
                        Divider()
                        ForEach(state.inputDevices) { device in
                            micChoice(device.name + (device.isBluetooth ? "  (Bluetooth)" : ""),
                                      .device(uid: device.uid))
                        }
                    }
                }
                .frame(maxWidth: 460, alignment: .leading)

                Button("Refresh the list") { state.refreshInputDevices() }
                    .buttonStyle(.link)
            }

            SettingsBlock(title: "Keys",
                          caption: "The keys need Accessibility, which is why the app asks for it on the first launch after an update. Escape throws a dictation away in every style.") {
                Picker("Dictation key", selection: $dictationKey) {
                    ForEach(DictationKey.allCases) { key in
                        Text(key.displayName).tag(key)
                    }
                }
                .frame(maxWidth: 320, alignment: .leading)
                .onChange(of: dictationKey) { _, value in
                    UserDefaults.standard.set(value.rawValue, forKey: DictationKey.defaultsKey)
                }
                Picker("Press style", selection: $pressStyle) {
                    ForEach(PressStyle.allCases) { style in
                        Text(style.displayName).tag(style)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 320, alignment: .leading)
                .onChange(of: pressStyle) { _, value in
                    UserDefaults.standard.set(value.rawValue, forKey: PressStyle.defaultsKey)
                }
                if dictationKey == .fn {
                    Text("If pressing Fn opens the emoji picker or starts Apple dictation, set \"Press fn key to\" to \"Do Nothing\" in System Settings, Keyboard.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(KeyHelp.lines(key: dictationKey, style: pressStyle).enumerated()), id: \.offset) { _, line in
                        keyRow(line.title, line.detail)
                    }
                }
                .padding(.top, 4)
                HStack(spacing: 8) {
                    Image(systemName: accessibility.isTrusted ? "checkmark.circle" : "exclamationmark.triangle")
                    if accessibility.isTrusted {
                        Text("Accessibility is granted.").font(.callout).foregroundStyle(.secondary)
                    } else {
                        Text("Accessibility is not granted, so the keys and typing at the cursor are off.")
                            .font(.callout)
                        Button("Grant Accessibility…") { accessibility.requestAccess() }
                    }
                }
                .padding(.top, 4)
            }

            SettingsBlock(title: "Dictionary",
                          caption: BoostSetting.caption) {
                Toggle("Boost my dictionary words", isOn: Binding(
                    get: { BoostSetting.isEnabled() },
                    set: { BoostSetting.setEnabled($0) }
                ))
            }

            SettingsBlock(title: "Sounds",
                          caption: "A quiet tick when the microphone is listening and a soft pop the moment you let go, so you know without looking.") {
                Toggle("Sounds", isOn: Binding(
                    get: { DictationSounds.isEnabled() },
                    set: { DictationSounds.setEnabled($0) }
                ))
            }

            SettingsBlock(title: "Learning and startup") {
                Toggle("Auto-learn corrections", isOn: Binding(
                    get: { CorrectionLearner.isEnabled },
                    set: { UserDefaults.standard.set($0, forKey: CorrectionLearner.enabledDefaultsKey) }
                ))
                Text("When you fix a word straight after dictating it, the app remembers the fix for this Mac and offers it to the team as a phrase. Nothing changes for anyone else until somebody accepts it under Dictionary and phrases.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Toggle("Start Whisper Flow when I log in", isOn: Binding(
                    get: { state.launchAtLogin },
                    set: { state.setLaunchAtLogin($0) }
                ))
                .padding(.top, 6)
                .onAppear { state.refreshLoginStatus() }
                if state.loginNeedsApproval {
                    Text("macOS is blocking this. In System Settings, General, Login Items & Extensions, turn on WhisperFlow under Allow in the Background, then tick this box again.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Open Login Items settings") { SMAppService.openSystemSettingsLoginItems() }
                        .buttonStyle(.link)
                }
            }

            SettingsBlock(title: "Tidy-up",
                          caption: "Fast tidies most dictations with simple rules the moment you let go of the key, and only asks the language model when you correct yourself mid-sentence or dictate a list. Always use the model is slower, about two seconds a dictation, and is how the app worked before.") {
                Picker("Tidy-up", selection: $model.cleanupMode) {
                    ForEach(CleanupMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }

            SettingsBlock(title: "Cleanup model",
                          caption: "Dictation is tidied up on this Mac before it is typed. Nothing is sent anywhere for it.") {
                Text("Now using \(state.cleanupBackendName)")
                    .font(.callout)
                if state.llmStatus != .ready && state.llmStatus != .notStarted {
                    Text("Language model: \(state.llmStatus.label)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Button("Copy diagnostics") { state.copyDiagnostics() }
                    .padding(.top, 4)
            }
        }
    }

    @ViewBuilder
    private func micChoice(_ label: String, _ selection: InputDeviceSelection) -> some View {
        Button {
            state.setInputSelection(selection)
        } label: {
            if state.inputSelection == selection {
                Label(label, systemImage: "checkmark")
            } else {
                Text(label)
            }
        }
    }

    @ViewBuilder
    private func keyRow(_ keys: String, _ what: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(keys)
                .font(.callout.monospaced())
                .frame(width: 210, alignment: .leading)
            Text(what)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
