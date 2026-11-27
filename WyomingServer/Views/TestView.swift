import SwiftUI

/// End-to-end test without Home Assistant: microphone → Wyoming `transcribe` → transcript →
/// Wyoming `synthesize` → playback, through the app's own server on 127.0.0.1,
/// exactly like a request from Home Assistant.
struct TestView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            endToEndSection(model: model)
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .onDisappear { model.cancelRecording() }
    }

    // MARK: End to end

    private func endToEndSection(model: AppModel) -> some View {
        @Bindable var model = model
        return Section {
            if !model.serverState.isRunning {
                HStack {
                    Label("The Wyoming server is stopped.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Start Server") { Task { await model.startServer() } }
                        .disabled(model.serverState == .starting)
                }
            } else if model.modelStatus != .installed {
                Label("The speech model is not installed: speech-to-text will return an error. See Settings.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .font(.callout)
            }

            VStack(spacing: 8) {
                RecordButton(isRecording: model.e2ePhase == .recording, level: model.recordingLevel) {
                    Task {
                        if model.e2ePhase == .recording {
                            await model.stopRecordingAndSend()
                        } else {
                            await model.startRecording()
                        }
                    }
                }
                .disabled(!canRecord)
                .opacity(canRecord ? 1 : 0.4)

                HStack(spacing: 6) {
                    if model.e2ePhase == .sending || model.e2ePhase == .speaking {
                        ProgressView().controlSize(.small)
                    }
                    Text(phaseCaption)
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)

            VStack(alignment: .leading, spacing: 4) {
                Text("Text returned by Wyoming")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $model.e2eText)
                    .font(.body)
                    .frame(minHeight: 90)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                    .disabled(model.e2ePhase != .idle)
            }

            if let status = model.e2eSTTStatus {
                Label(status, systemImage: "waveform")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let status = model.e2eTTSStatus {
                Label(status, systemImage: "speaker.wave.2")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Toggle("Speak the transcript back", isOn: $model.e2eAutoSpeak)
                Spacer()
                Button("Speak via Wyoming") {
                    Task { await model.speakViaWyoming() }
                }
                .disabled(
                    model.e2ePhase != .idle || !model.serverState.isRunning
                        || model.e2eText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        } header: {
            Text("End-to-end test: microphone → Wyoming → STT → TTS")
        } footer: {
            Text("The recording (16 kHz, 16-bit, mono, like Home Assistant) is sent to the built-in Wyoming server on 127.0.0.1, and the reply is spoken back through Wyoming too. Each step appears in Logs. Recordings stay in memory and are discarded after the test.")
        }
    }

    private var canRecord: Bool {
        guard model.serverState.isRunning else { return false }
        return model.e2ePhase == .idle || model.e2ePhase == .recording
    }

    private var phaseCaption: String {
        switch model.e2ePhase {
        case .idle:
            return model.serverState.isRunning ? "Click to record" : "Start the server to record"
        case .recording:
            let seconds = Int(model.recordingDuration)
            return String(format: "%ld:%02ld — click to stop and send", seconds / 60, seconds % 60)
        case .sending:
            return "Transcribing over Wyoming…"
        case .speaking:
            return "Speaking over Wyoming…"
        }
    }
}

/// Red record button; while recording it becomes a red square stop button
/// surrounded by a ring that follows the microphone level.
private struct RecordButton: View {
    let isRecording: Bool
    let level: Float
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                if isRecording {
                    Circle()
                        .stroke(Color.red.opacity(0.35), lineWidth: 6)
                        .frame(width: 66 + CGFloat(level) * 22, height: 66 + CGFloat(level) * 22)
                }
                Circle()
                    .stroke(Color.secondary.opacity(0.5), lineWidth: 3)
                    .frame(width: 66, height: 66)
                if isRecording {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color.red)
                        .frame(width: 26, height: 26)
                } else {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 52, height: 52)
                }
            }
            .frame(width: 92, height: 92)
            .contentShape(Circle())
            .animation(.easeOut(duration: 0.1), value: level)
            .animation(.spring(duration: 0.25), value: isRecording)
        }
        .buttonStyle(.plain)
        .help(isRecording ? "Stop and send over Wyoming" : "Record from the microphone")
        .accessibilityLabel(isRecording ? "Stop recording and send" : "Start recording")
    }
}
