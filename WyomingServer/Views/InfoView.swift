import AppKit
import SwiftUI

/// Live diagram of the installation: Echo Dots, this app (EchoMuse Controller and
/// Wyoming server), Home Assistant, and the path of a voice command to a light.
/// Shown in the menu bar panel, below a control bar with the main actions.
struct InfoView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @State private var showsLegend = false
    /// IDs, ESPHome ports, wake word models and secondary addresses, for troubleshooting.
    @AppStorage("diagramShowsDetails") private var showsDetails = false

    private enum Node: Hashable {
        case user, dot(String), controller, server, homeAssistant, light
    }

    private struct NodeAnchors: PreferenceKey {
        static var defaultValue: [Node: Anchor<CGRect>] { [:] }
        static func reduce(value: inout [Node: Anchor<CGRect>], nextValue: () -> [Node: Anchor<CGRect>]) {
            value.merge(nextValue()) { $1 }
        }
    }

    private struct Edge: Identifiable {
        let from: Node
        let to: Node
        let number: Int?
        let bidirectional: Bool
        let state: EdgeState
        /// Activity flows from `to` back to `from` (a reply).
        var reversed = false
        var id: String { "\(from)>\(to)" }
    }

    private struct Status {
        let text: String
        let color: Color
    }

    private static let nodeWidth: CGFloat = 124
    private static let appNodeWidth: CGFloat = 176

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            controlBar
            if let nextStep {
                Label(nextStep, systemImage: "lightbulb")
                    .font(.callout)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.12)))
            }
            Divider()
            diagram
            Divider()
            Toggle("Show technical details", isOn: $showsDetails)
                .toggleStyle(.checkbox)
                .help("Echo Dot IDs, ESPHome ports, wake word models and every network address of this Mac.")
            legend
        }
    }

    // MARK: Control bar

    /// Main actions first, so a new user finds them without reading the diagram.
    private var controlBar: some View {
        HStack(spacing: 8) {
            startStopButton
                .frame(width: 150)
            Button("Logs") { show(.logs) }
                .keyboardShortcut("l")
            Button("Test") { show(.test) }
                .keyboardShortcut("t")
            Button { show(.timersAndAlarms) } label: {
                Label(timersSummary.map { "Timers & Alarms (\($0))" } ?? "Timers & Alarms…", systemImage: "alarm")
            }
            Button("Settings…") {
                WindowPresentation.open(.settings) { openSettings() }
            }
            .keyboardShortcut(",")
            Spacer()
            homeAssistantAddress
        }
    }

    /// The address to enter in Home Assistant: Wi-Fi or Ethernet first (virtual networks only in details).
    private var primaryAddress: LocalAddresses.Entry? {
        model.addresses.first { $0.interface.hasPrefix("en") } ?? model.addresses.first
    }

    @ViewBuilder private var homeAssistantAddress: some View {
        if case .running(let port) = model.serverState, let entry = primaryAddress {
            VStack(alignment: .trailing, spacing: 1) {
                Text("Address for Home Assistant")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(entry.address, forType: .string)
                } label: {
                    Label("\(entry.address) : \(String(port))", systemImage: "doc.on.doc")
                        .font(.callout.monospacedDigit())
                }
                .buttonStyle(.link)
                .help("Click to copy the \(entry.interface) address")
            }
        }
    }

    /// One "next step" line for a first setup; hidden once everything is in place.
    private var nextStep: String? {
        switch model.serverState {
        case .stopped:
            return "Next step: click Start Server."
        case .starting, .failed:
            return nil
        case .running(let port):
            if model.wyomingClientAddress == nil {
                let host = primaryAddress?.address ?? "this Mac's IP address"
                return "Waiting for Home Assistant. If it isn't set up yet, add the Wyoming Protocol integration in Home Assistant with host \(host) and port \(String(port))."
            }
        }
        if model.settings.echoMuseEnabled, model.echoMuseDevices.isEmpty {
            return "No Echo Dot yet: they appear here automatically when they connect to the EchoMuse Controller."
        }
        return nil
    }

    private func show(_ scene: WindowPresentation.Scene) {
        WindowPresentation.open(scene) { openWindow(id: scene.rawValue) }
    }

    // MARK: Diagram

    private var activeDot: String? { model.echoMuseActiveDot }
    private var phase: EchoMuseTurnPhase { activeDot == nil ? .idle : model.echoMuseTurnPhase }
    private var wyoming: AppModel.WyomingActivity { model.wyomingActivity }
    private var homeAssistantBusy: Bool { phase == .processing || wyoming != .idle }

    private var diagram: some View {
        HStack(alignment: .center, spacing: 36) {
            node(.user, title: "You", subtitle: phase == .replying ? "Hearing the reply" : "Wake word + command",
                 symbol: "person.wave.2.fill", highlighted: phase == .listening || phase == .replying)
            dotsColumn
            appGroup
            node(.homeAssistant, title: "Home Assistant",
                 subtitle: ["Assist pipeline", model.wyomingClientAddress].compactMap { $0 }.joined(separator: "\n"),
                 symbol: "house.fill", status: homeAssistantStatus, highlighted: homeAssistantBusy)
            node(.light, title: "Light", subtitle: "Example device",
                 symbol: lightOn ? "lightbulb.max.fill" : "lightbulb",
                 tint: lightOn ? .yellow : .secondary, highlighted: phase == .processing)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        // No animation: the diagram is redrawn only when a stage changes (light over Screen Sharing).
        .backgroundPreferenceValue(NodeAnchors.self) { anchors in
            GeometryReader { proxy in
                ForEach(edges) { edge in
                    if let from = anchors[edge.from], let to = anchors[edge.to] {
                        EdgeView(from: proxy[from], to: proxy[to], number: edge.number,
                                 bidirectional: edge.bidirectional, state: edge.state, reversed: edge.reversed)
                    }
                }
            }
        }
    }

    private var dotsColumn: some View {
        group("Echo Dots") {
            moreMenu("Echo Dots actions") {
                Button("All Echo Dots Parameters…") { show(.echoMuseParameters) }
                // Host (this Mac) and ESPHome port of each Dot, to add them in Home Assistant.
                Button("Home Assistant Setup…") {
                    for dot in model.echoMuseDevices where dot.port != nil { model.showEchoMuseSetup(for: dot.id) }
                }
                .disabled(!model.echoMuseDevices.contains { $0.port != nil })
            }
        } content: {
            VStack(spacing: 14) {
                if model.echoMuseDevices.isEmpty {
                    node(.dot(""), title: "Echo Dot", subtitle: "None registered", symbol: "homepod.mini",
                         status: Status(text: "Not connected", color: .secondary), tint: .secondary)
                }
                ForEach(model.echoMuseDevices) { dot in
                    node(.dot(dot.id), title: "Echo Dot", subtitle: dotSubtitle(dot),
                         symbol: "homepod.mini.fill", status: dotStatus(dot.id), highlighted: activeDot == dot.id) {
                        moreMenu("Echo Dot actions") { dotMenuItems(dot) }
                    }
                    .help(model.echoMuseWakeUploadErrors[dot.id] ?? dot.address.map { "\(dot.id) · \($0)" } ?? dot.id)
                    .contextMenu { dotMenuItems(dot) }
                }
            }
        }
    }

    private func dotSubtitle(_ dot: AppModel.EchoMuseDevice) -> String {
        guard showsDetails else { return dot.address ?? "Address unknown" }
        return [dot.address,
         dot.port.map { "ESPHome port \(String($0))" },
         dot.id,
         model.settings.echoMuseWakeModels[dot.id].map { "Model: \($0.fileName)" }]
            .compactMap { $0 }.joined(separator: "\n")
    }

    /// Per-Dot actions, in the node's "⋯" menu and its context menu.
    @ViewBuilder private func dotMenuItems(_ dot: AppModel.EchoMuseDevice) -> some View {
        Button("Home Assistant Setup…") { model.showEchoMuseSetup(for: dot.id) }
            .disabled(dot.port == nil)
        Button("Import Wake Word Model…") { model.chooseEchoMuseWakeModel(for: dot.id) }
            .disabled(model.isUploadingEchoMuseWakeModel || !model.echoMuseWakeUploadReady.contains(dot.id))
        Divider()
        Button("Remove", role: .destructive) { model.removeEchoMuseDot(dot.id) }
            .disabled(model.echoMuseWakeUploadTarget == dot.id)
            .help("A removed Echo Dot can be added again automatically when it reconnects.")
    }

    private var timersSummary: String? {
        let schedules = model.schedules.snapshot.schedules.filter(\.enabled)
        guard !schedules.isEmpty else { return nil }
        let count = "\(schedules.count) active"
        guard let next = schedules.compactMap({ model.schedules.nextDeadline(for: $0) }).min() else { return count }
        return count + " · " + next.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }

    private var appGroup: some View {
        group("Wyoming Server app (this Mac)") {
            VStack(spacing: 34) {
                node(.controller, title: "EchoMuse Controller", subtitle: "Dot audio · ESPHome satellite",
                     symbol: "dot.radiowaves.left.and.right", status: controllerStatus, highlighted: phase != .idle,
                     width: Self.appNodeWidth)
                node(.server, title: "Wyoming Server", subtitle: "Speech-to-text · Text-to-speech",
                     symbol: "waveform.and.mic", status: serverStatus, highlighted: wyoming != .idle,
                     width: Self.appNodeWidth) {
                    if showsDetails { serverDetails }
                }
            }
        }
    }

    /// Dashed frame around the components of one device or app.
    private func group<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        group(title, accessory: { EmptyView() }, content: content)
    }

    private func group<Accessory: View, Content: View>(_ title: String, @ViewBuilder accessory: () -> Accessory,
                                                       @ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(.horizontal, 14)
            .padding(.top, 32)
            .padding(.bottom, 14)
            .overlay(alignment: .top) {
                HStack(spacing: 4) {
                    Text(title)
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                    accessory()
                }
                .padding(.top, 7)
            }
            .background(RoundedRectangle(cornerRadius: 14).fill(Color.accentColor.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.accentColor.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
    }

    /// Compact "⋯" menu for a group or an Echo Dot.
    private func moreMenu<Items: View>(_ label: String, @ViewBuilder items: () -> Items) -> some View {
        Menu(content: items) {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(label)
        .accessibilityLabel(label)
    }

    /// Every address of this Mac (click to copy) and open sessions, in technical details.
    private var serverDetails: some View {
        VStack(spacing: 6) {
            if case .running(let port) = model.serverState {
                Divider()
                if model.addresses.isEmpty {
                    Text("No active network address").font(.caption2).foregroundStyle(.secondary)
                }
                ForEach(model.addresses) { entry in
                    Button("\(entry.address)  port \(String(port))") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(entry.address, forType: .string)
                    }
                    .buttonStyle(.link)
                    .font(.caption2.monospacedDigit())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help("Home Assistant address: click to copy")
                }
                Text(model.connectionCount == 0 ? "No open sessions" : "\(model.connectionCount) open session(s)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Main action: green to start, red to stop.
    @ViewBuilder private var startStopButton: some View {
        if model.serverState.isRunning {
            Button { Task { await model.stopServer() } } label: {
                Label("Stop Server", systemImage: "stop.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .keyboardShortcut("s")
        } else {
            Button { Task { await model.startServer() } } label: {
                Label(model.serverState == .starting ? "Starting…" : "Start Server", systemImage: "play.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.green)
            .keyboardShortcut("s")
            .disabled(model.serverState == .starting)
        }
    }

    private var edges: [Edge] {
        var edges: [Edge] = []
        let controllerOn = model.echoMuseState.isRunning
        let dots = model.echoMuseDevices
        if dots.isEmpty {
            edges.append(Edge(from: .user, to: .dot(""), number: 1, bidirectional: false, state: .off))
            edges.append(Edge(from: .dot(""), to: .controller, number: 2, bidirectional: true, state: .off))
        }
        for dot in dots {
            let current = activeDot == dot.id
            let connected = controllerOn && model.scheduleConnectedDots.contains(dot.id)
            let first = dot.id == dots.first?.id
            // The reply comes back over the same arrows, so they animate in reverse.
            edges.append(Edge(from: .user, to: .dot(dot.id), number: first ? 1 : nil, bidirectional: false,
                              state: current && phase == .listening ? .active : .idle))
            edges.append(Edge(from: .dot(dot.id), to: .controller, number: first ? 2 : nil, bidirectional: true,
                              state: current && phase != .processing ? .active : (connected ? .idle : .off),
                              reversed: phase == .replying))
        }
        edges.append(Edge(from: .controller, to: .homeAssistant, number: 3, bidirectional: true,
                          state: phase != .idle ? .active : (controllerOn ? .idle : .off),
                          reversed: phase == .replying))
        edges.append(Edge(from: .homeAssistant, to: .server, number: 4, bidirectional: true,
                          state: wyoming != .idle ? .active : (model.serverState.isRunning ? .idle : .off),
                          reversed: wyoming == .synthesizing))
        edges.append(Edge(from: .homeAssistant, to: .light, number: 5, bidirectional: false,
                          state: phase == .processing ? .active : .idle))
        return edges
    }

    // MARK: Status

    private func status(of state: AppModel.ServerState, stopped: String = "Stopped") -> Status {
        switch state {
        case .running(let port): return Status(text: "Running · port \(String(port))", color: .green)
        case .starting: return Status(text: "Starting…", color: .orange)
        case .failed: return Status(text: "Error (see Logs)", color: .red)
        case .stopped: return Status(text: stopped, color: .secondary)
        }
    }

    /// The light comes on once Home Assistant has handled the command, and stays on while it replies.
    private var lightOn: Bool { phase == .processing || phase == .replying }

    private var controllerStatus: Status {
        switch phase {
        case .listening: return Status(text: "Streaming microphone", color: .accentColor)
        case .processing: return Status(text: "Waiting for Assist", color: .accentColor)
        case .replying: return Status(text: "Playing the reply", color: .accentColor)
        case .idle:
            return model.settings.echoMuseEnabled ? status(of: model.echoMuseState) : Status(text: "Disabled", color: .secondary)
        }
    }

    private var serverStatus: Status {
        switch wyoming {
        case .receivingAudio: return Status(text: "Receiving audio", color: .accentColor)
        case .transcribing: return Status(text: "Transcribing…", color: .accentColor)
        case .synthesizing: return Status(text: "Synthesizing speech…", color: .accentColor)
        case .idle: return status(of: model.serverState)
        }
    }

    private func dotStatus(_ id: String) -> Status {
        if model.echoMuseWakeUploadTarget == id { return Status(text: "Installing model…", color: .orange) }
        if model.echoMuseWakeUploadErrors[id] != nil { return Status(text: "Model install failed", color: .red) }
        if activeDot == id {
            switch phase {
            case .listening, .idle: return Status(text: "Listening…", color: .accentColor)
            case .processing: return Status(text: "Thinking…", color: .accentColor)
            case .replying: return Status(text: "Speaking…", color: .accentColor)
            }
        }
        if model.echoMuseState.isRunning, model.scheduleConnectedDots.contains(id) {
            return Status(text: "Connected", color: .green)
        }
        return Status(text: "Not connected", color: .secondary)
    }

    private var homeAssistantStatus: Status {
        if homeAssistantBusy { return Status(text: "Processing request…", color: .accentColor) }
        if phase == .listening { return Status(text: "Receiving audio", color: .accentColor) }
        if phase == .replying { return Status(text: "Sending the reply", color: .accentColor) }
        if model.connectionCount > 0 { return Status(text: "Wyoming session open", color: .green) }
        return Status(text: "Waiting for a request", color: .secondary)
    }

    // MARK: Building blocks

    private func node(_ id: Node, title: String, subtitle: String?, symbol: String, status: Status? = nil,
                      tint: Color = .accentColor, highlighted: Bool = false,
                      width: CGFloat = InfoView.nodeWidth) -> some View {
        node(id, title: title, subtitle: subtitle, symbol: symbol, status: status, tint: tint,
             highlighted: highlighted, width: width) { EmptyView() }
            .accessibilityElement(children: .combine)
    }

    private func node<Details: View>(_ id: Node, title: String, subtitle: String?, symbol: String,
                                     status: Status? = nil, tint: Color = .accentColor, highlighted: Bool = false,
                                     width: CGFloat = InfoView.nodeWidth,
                                     @ViewBuilder details: () -> Details) -> some View {
        VStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 26))
                .foregroundStyle(tint)
                .frame(height: 32)
            Text(title)
                .font(.headline)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            if let subtitle {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                    .truncationMode(.middle)
                    .multilineTextAlignment(.center)
            }
            if let status {
                HStack(spacing: 4) {
                    Circle().fill(status.color).frame(width: 7, height: 7)
                    Text(status.text).font(.caption2)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            }
            details()
        }
        .padding(10)
        .frame(width: width)
        .background(RoundedRectangle(cornerRadius: 10).fill(.background))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(highlighted ? Color.accentColor : Color.secondary.opacity(0.3), lineWidth: highlighted ? 2 : 1))
        .anchorPreference(key: NodeAnchors.self, value: .bounds) { [id: $0] }
        .accessibilityElement(children: .contain)
    }

    private var legend: some View {
        DisclosureGroup("How a voice command travels", isExpanded: $showsLegend) {
            VStack(alignment: .leading, spacing: 5) {
                step(1, "You say the wake word, then the command. The Echo Dot detects the wake word itself.")
                step(2, "The Dot streams its microphone to the EchoMuse Controller, which also plays the spoken reply on the Dot.")
                step(3, "The controller acts as an ESPHome voice satellite: it sends the audio to Home Assistant and receives the reply.")
                step(4, "Home Assistant asks the Wyoming server to transcribe the audio (STT) and to speak the answer (TTS).")
                step(5, "Assist runs the command, for example turning on a light.")
                Text("Highlighted boxes are working right now. Coloured arrows show where data flows, pointing back for a reply. Grey dashed arrows: component stopped or not connected.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
            }
            .padding(.top, 6)
        }
        .font(.callout)
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            EdgeView.badge(number, color: .accentColor)
            Text(text).font(.callout)
        }
    }
}

/// Activity shown by an arrow of the diagram.
private enum EdgeState { case active, idle, off }

/// One arrow between two nodes, clipped to their borders.
private struct EdgeView: View {
    let from: CGRect
    let to: CGRect
    let number: Int?
    let bidirectional: Bool
    let state: EdgeState
    let reversed: Bool

    var body: some View {
        let start = Self.border(of: from, toward: CGPoint(x: to.midX, y: to.midY))
        let end = Self.border(of: to, toward: CGPoint(x: from.midX, y: from.midY))
        let color: Color = switch state {
        case .active: .accentColor
        case .idle: .secondary
        case .off: .secondary.opacity(0.35)
        }
        ZStack {
            Path { path in
                path.move(to: start)
                path.addLine(to: end)
            }
            .stroke(color, style: StrokeStyle(
                lineWidth: state == .active ? 2.5 : 1.5, lineCap: .round,
                dash: state == .off ? [6, 5] : []))
            Path { path in
                // An active arrow points only in the direction the data flows.
                if state != .active || !reversed { Self.addArrowHead(to: &path, tip: end, from: start) }
                if (state == .active ? reversed : bidirectional) { Self.addArrowHead(to: &path, tip: start, from: end) }
            }
            .fill(color)
            if let number {
                Self.badge(number, color: state == .off ? .secondary : .accentColor)
                    .position(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
            }
        }
    }

    static func badge(_ number: Int, color: Color) -> some View {
        Text("\(number)")
            .font(.caption2.bold())
            .foregroundStyle(.white)
            .frame(width: 18, height: 18)
            .background(Circle().fill(color))
    }

    /// Point where the line from the rectangle's center toward `point` leaves it (with a small gap).
    private static func border(of rect: CGRect, toward point: CGPoint) -> CGPoint {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let dx = point.x - center.x
        let dy = point.y - center.y
        guard dx != 0 || dy != 0 else { return center }
        let sx = dx == 0 ? CGFloat.infinity : (rect.width / 2 + 5) / abs(dx)
        let sy = dy == 0 ? CGFloat.infinity : (rect.height / 2 + 5) / abs(dy)
        let scale = min(sx, sy, 1)
        return CGPoint(x: center.x + dx * scale, y: center.y + dy * scale)
    }

    private static func addArrowHead(to path: inout Path, tip: CGPoint, from: CGPoint) {
        let angle = atan2(tip.y - from.y, tip.x - from.x)
        let length: CGFloat = 9
        let spread = CGFloat.pi / 7
        path.move(to: tip)
        path.addLine(to: CGPoint(x: tip.x - length * cos(angle - spread), y: tip.y - length * sin(angle - spread)))
        path.addLine(to: CGPoint(x: tip.x - length * cos(angle + spread), y: tip.y - length * sin(angle + spread)))
        path.closeSubpath()
    }
}
