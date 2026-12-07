import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct EchoMuseParametersView: View {
    @Environment(AppModel.self) private var model
    @State private var parameters = EchoMuseDotParameters()
    @State private var colors = EchoMuseRingColors()
    @State private var importing = false
    @State private var uploadSummary: String?
    @State private var uploadFailures: [String: String] = [:]

    var body: some View {
        Form {
            Section("Wake Word") {
                Toggle("Detect wake word", isOn: $parameters.wakeWordEnabled)
                slider("Sensitivity", value: $parameters.wakeSensitivity, range: 1...99, initial: 50, unit: "%")
                    .help("Increase sensitivity if the Dots miss the wake word. Decrease it if they wake by mistake.")
                Picker("Confirmation beep", selection: $parameters.wakeSound) {
                    Text("Use Dot setting").tag(nil as Bool?)
                    Text("On").tag(true as Bool?)
                    Text("Off").tag(false as Bool?)
                }
                Button("Install Wake Word Model on All Dots…") { importing = true }
                    .disabled(model.isUploadingEchoMuseWakeModel || model.echoMuseWakeUploadReady.isEmpty)
                if model.isUploadingEchoMuseWakeModel {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Installing wake word model…")
                    }
                }
                if let uploadSummary {
                    Text(uploadSummary).foregroundStyle(.secondary)
                }
                ForEach(uploadFailures.keys.sorted(), id: \.self) { id in
                    if let error = uploadFailures[id] {
                        LabeledContent(id, value: error).foregroundStyle(.red)
                    }
                }
            }
            Section("Audio") {
                slider("Speaker volume", value: $parameters.volume, range: 0...100, initial: 40, unit: "%")
                slider("Microphone gain", value: $parameters.micGainDB, range: 0...42, initial: 24, unit: " dB")
                Toggle("Noise suppression", isOn: Binding(
                    get: { parameters.noiseSuppression == true },
                    set: { parameters.noiseSuppression = $0 ? true : nil }
                ))
                .help("Reduce steady background noise on this Mac before transcription and silence detection.")
                Picker("Echo cancellation", selection: $parameters.echoCancellation) {
                    Text("Use Dot setting").tag(nil as Bool?)
                    Text("On").tag(true as Bool?)
                    Text("Off").tag(false as Bool?)
                }
            }
            Section("End of Speech") {
                Stepper(value: Binding(
                    get: { parameters.speechDurationLimit },
                    set: { parameters.maximumSpeechSeconds = $0 == EchoMuseDotParameters.maximumSpeechRange.upperBound ? nil : $0 }
                ), in: EchoMuseDotParameters.maximumSpeechRange) {
                    LabeledContent("Maximum speech duration", value: "\(parameters.speechDurationLimit) s")
                }
                .help("Limit how long the microphone stays open after a command starts.")
                Stepper(value: Binding(
                    get: { parameters.silenceDurationLimit },
                    set: { parameters.maximumSilenceMilliseconds = $0 == EchoMuseDotParameters.defaultSilenceMilliseconds ? nil : $0 }
                ), in: EchoMuseDotParameters.maximumSilenceRange, step: 100) {
                    let seconds = Double(parameters.silenceDurationLimit) / 1000
                    LabeledContent("Maximum silence after speech", value: "\(seconds.formatted(.number.precision(.fractionLength(1)))) s")
                }
                .help("Shorten the pause after a command spoken with the wake word. Use a longer pause if commands get cut off.")
                LabeledContent("Silence threshold") {
                    Slider(value: Binding(
                        get: { Double(parameters.displayedEndOfSpeechThresholdDBFS) },
                        set: { parameters.endOfSpeechThresholdDBFS = Int($0.rounded()) }
                    ), in: Double(EchoMuseDotParameters.endOfSpeechThresholdRange.lowerBound)
                        ... Double(EchoMuseDotParameters.endOfSpeechThresholdRange.upperBound), step: 1)
                    .accessibilityLabel("Silence threshold")
                    .accessibilityValue(Text("\(parameters.displayedEndOfSpeechThresholdDBFS) dBFS"))
                    .frame(idealWidth: 175)
                    Text("\(parameters.displayedEndOfSpeechThresholdDBFS) dBFS")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 74, alignment: .trailing)
                }
                Text("Raise the threshold toward 0 if background noise keeps the microphone open. Lower it if quiet speech is cut off.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Reset Silence Threshold") { parameters.endOfSpeechThresholdDBFS = nil }
                    .disabled(parameters.endOfSpeechThresholdDBFS == nil)
            }
            Section("LED Ring") {
                ColorPicker("Listening", selection: ringColor(\.listening), supportsOpacity: false)
                ColorPicker("Processing", selection: ringColor(\.thinking), supportsOpacity: false)
                ColorPicker("Replying", selection: ringColor(\.replying), supportsOpacity: false)
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Text("Saved settings are reapplied when a Dot connects.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Reset") {
                    parameters = EchoMuseDotParameters()
                    colors = EchoMuseRingColors()
                }
                .disabled(model.isUploadingEchoMuseWakeModel ||
                          (parameters == EchoMuseDotParameters() && colors == EchoMuseRingColors()))
                .help("Restore the default settings in this form. Click \"Apply to All Dots\" to send them to the Dots.")
                Button("Apply to All Dots") {
                    model.setEchoMuseDotParameters(parameters, colors: colors)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.isUploadingEchoMuseWakeModel ||
                          (parameters == model.settings.echoMuseDotParameters && colors == model.settings.echoMuseRingColors))
            }
            .padding()
            .background(.bar)
        }
        .frame(minWidth: 460, minHeight: 460)
        .onAppear {
            parameters = model.settings.echoMuseDotParameters
            colors = model.settings.echoMuseRingColors
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "onnx") ?? .data]) { result in
            if case .success(let url) = result { upload(url) }
        }
    }

    private func slider(_ title: String, value: Binding<Int?>, range: ClosedRange<Int>,
                        initial: Int, unit: String) -> some View {
        LabeledContent(title) {
            Slider(value: Binding(
                get: { Double(value.wrappedValue ?? initial) },
                set: { value.wrappedValue = Int($0.rounded()) }
            ), in: Double(range.lowerBound)...Double(range.upperBound), step: 1)
            .accessibilityLabel(title)
            .frame(idealWidth: 175)
            Text(value.wrappedValue.map { "\($0)\(unit)" } ?? "Dot setting")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 74, alignment: .trailing)
        }
    }

    private func ringColor(_ keyPath: WritableKeyPath<EchoMuseRingColors, Int>) -> Binding<Color> {
        Binding {
            let rgb = EchoMuseRingColors.rgb(colors[keyPath: keyPath])
            return Color(red: Double(rgb[0]) / 255, green: Double(rgb[1]) / 255, blue: Double(rgb[2]) / 255)
        } set: { color in
            guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return }
            func byte(_ value: CGFloat) -> Int { Int((min(max(value, 0), 1) * 255).rounded()) }
            colors[keyPath: keyPath] = byte(rgb.redComponent) << 16 | byte(rgb.greenComponent) << 8 | byte(rgb.blueComponent)
        }
    }

    private func upload(_ url: URL) {
        let ids = model.echoMuseDevices.map(\.id)
        uploadSummary = nil
        uploadFailures = [:]
        Task {
            do {
                let failures = try await model.uploadEchoMuseWakeModel(from: url, to: ids)
                uploadFailures = failures
                uploadSummary = "\(url.lastPathComponent) installed on \(ids.count - failures.count) of \(ids.count) Dots."
            } catch {
                uploadSummary = error.localizedDescription
            }
        }
    }
}
