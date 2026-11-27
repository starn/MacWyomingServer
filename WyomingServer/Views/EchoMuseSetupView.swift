import AppKit
import SwiftUI

struct EchoMuseSetupView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add your Echo Dot in Home Assistant").font(.headline)
            Text("Go to Settings → Devices & services → ESPHome and choose Add device. Use this Mac’s IP address as Host and the ESPHome port shown for that Echo Dot.")
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if model.addresses.isEmpty {
                        Text("No local IPv4 address found for this Mac.").foregroundStyle(.secondary)
                    }
                    ForEach(model.addresses) { entry in
                        copyRow(model.addresses.count == 1 ? "Host" : "Host (\(entry.interface))",
                                value: entry.address)
                    }
                    Divider()
                    ForEach(model.echoMuseSetupDevices) { device in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(device.id).font(.headline)
                            if let address = device.address {
                                Text("Echo Dot IP: \(address)").foregroundStyle(.secondary)
                            }
                            if let port = device.port {
                                copyRow("ESPHome Port", value: String(port))
                            }
                        }
                    }
                }
                .padding(.trailing, 10)
            }
            HStack {
                Spacer()
                Button("Done") { model.closeEchoMuseSetup() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 510, height: 340)
        .onExitCommand { model.closeEchoMuseSetup() }
    }

    private func copyRow(_ label: String, value: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value).monospacedDigit().textSelection(.enabled)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
            } label: {
                Image(systemName: "document.on.document")
            }
            .help("Copy \(label)")
            .accessibilityLabel("Copy \(label)")
        }
    }
}
