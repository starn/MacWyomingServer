import Foundation
import SwiftUI

struct TimersAndAlarmsView: View {
    private enum Kind: String, CaseIterable, Identifiable {
        case timer, once, weekly
        var id: Self { self }

        var title: LocalizedStringKey {
            switch self {
            case .timer: "Timer"
            case .once: "One-time Alarm"
            case .weekly: "Weekly Alarm"
            }
        }
    }

    @Environment(AppModel.self) private var model
    @State private var creating = false
    @State private var error: String?
    @State private var kind = Kind.timer
    @State private var dot = ""
    @State private var name = ""
    @State private var hours = 0
    @State private var minutes = 5
    @State private var seconds = 0
    @State private var date = Date.now.addingTimeInterval(3600)
    @State private var weekdays: Set<Int> = [2, 3, 4, 5, 6]

    private var engine: ScheduleEngine { model.schedules }
    private var dots: [String] { model.echoMuseDevices.map(\.id) }
    private var timers: [Schedule] { engine.snapshot.schedules.filter(\.rule.isTimer) }
    private var alarms: [Schedule] { engine.snapshot.schedules.filter { !$0.rule.isTimer } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let storageError = engine.storageError {
                Label(storageError, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .padding()
            }
            if engine.snapshot.schedules.isEmpty {
                ContentUnavailableView("No Timers or Alarms", systemImage: "alarm",
                                       description: Text("Add a timer or alarm for an Echo Dot."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    List {
                        if !timers.isEmpty {
                            Section("Timers") { ForEach(timers) { row($0, now: context.date) } }
                        }
                        if !alarms.isEmpty {
                            Section("Alarms") { ForEach(alarms) { row($0, now: context.date) } }
                        }
                    }
                }
            }
        }
        .frame(minWidth: 570, minHeight: 350)
        .toolbar {
            Button("Add Timer or Alarm", systemImage: "plus") {
                kind = .timer
                name = ""
                dot = dots.first ?? ""
                date = .now.addingTimeInterval(3600)
                creating = true
            }
            .disabled(dots.isEmpty || !engine.canEdit)
        }
        .safeAreaInset(edge: .bottom, alignment: .leading) {
            if dots.isEmpty {
                Label("Add an Echo Dot in Settings to create a schedule.", systemImage: "info.circle")
                    .foregroundStyle(.secondary)
                    .padding()
            }
        }
        .sheet(isPresented: $creating) { editor }
        .alert("Timers & Alarms", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: {
            Text(error ?? "")
        }
    }

    private func row(_ item: Schedule, now: Date) -> some View {
        let occurrence = engine.active(on: item.dotID)
        let ringing = occurrence?.scheduleID == item.id
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                if let name = item.name { Text(name).font(.headline) }
                else { Text(kind(of: item).title).font(.headline) }
                if case .weekly(let hour, let minute, let days) = item.rule {
                    Text("\(weekdayList(days)) · \(civilTime(hour, minute)) · \(item.timeZone.identifier)")
                        .foregroundStyle(.secondary)
                } else if case .once(let date) = item.rule {
                    Text(format(date, in: item.timeZone)).foregroundStyle(.secondary)
                }
                if model.scheduleConnectedDots.contains(item.dotID) {
                    Text("Echo Dot \(item.dotID)").foregroundStyle(.secondary)
                } else {
                    Text("Echo Dot \(item.dotID) · Offline").foregroundStyle(.secondary)
                }
                status(item, ringing: ringing, now: now)
                    .monospacedDigit()
            }
            Spacer()
            if ringing, let occurrence {
                Button("Stop") { run { try engine.dismiss(occurrence.id) } }
                Button("Snooze 5 min") { run { try engine.dismiss(occurrence.id, snooze: ScheduleEngine.defaultSnooze) } }
            }
            Menu {
                if !item.rule.isTimer {
                    if item.enabled {
                        Button("Disable") { run { try engine.setEnabled(false, id: item.id) } }
                    } else {
                        Button("Enable") { run { try engine.setEnabled(true, id: item.id) } }
                            .disabled(item.rule.next(after: now, in: item.timeZone) == nil)
                    }
                }
                Button(item.rule.isTimer && item.enabled ? "Cancel Timer" : "Delete", role: .destructive) {
                    run { try engine.remove([item.id]) }
                }
            } label: {
                Label("Actions", systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly)
            }
            .fixedSize()
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func status(_ item: Schedule, ringing: Bool, now: Date) -> some View {
        if ringing {
            Label("Ringing", systemImage: "bell.badge")
            if let next = item.next {
                Text("Next · \(format(next, in: item.timeZone))").foregroundStyle(.secondary)
            }
        } else if !item.enabled {
            Text("Disabled")
        } else if let next = engine.nextDeadline(for: item) {
            if next <= now {
                Text("Waiting for Echo Dot")
            } else if item.rule.isTimer {
                let remainder = Int(ceil(next.timeIntervalSince(now)))
                Text("\(remaining(remainder)) remaining")
            } else {
                Text("Next · \(format(next, in: item.timeZone))")
            }
        }
    }

    private var editor: some View {
        VStack(alignment: .trailing, spacing: 16) {
            Form {
                Picker("Type", selection: $kind) {
                    ForEach(Kind.allCases) { Text($0.title).tag($0) }
                }
                Picker("Echo Dot", selection: $dot) {
                    ForEach(dots, id: \.self) { Text($0).tag($0) }
                }
                TextField("Name (optional)", text: $name)
                switch kind {
                case .timer:
                    Stepper("Hours: \(hours)", value: $hours, in: 0...720)
                    Stepper("Minutes: \(minutes)", value: $minutes, in: 0...59)
                    Stepper("Seconds: \(seconds)", value: $seconds, in: 0...59)
                case .once:
                    DatePicker("Date and time", selection: $date, in: Date.now...)
                case .weekly:
                    DatePicker("Local time", selection: $date, displayedComponents: .hourAndMinute)
                    HStack {
                        ForEach(orderedWeekdays, id: \.self) { day in
                            Toggle(Calendar.current.veryShortStandaloneWeekdaySymbols[day - 1], isOn: Binding(
                                get: { weekdays.contains(day) },
                                set: { if $0 { weekdays.insert(day) } else { weekdays.remove(day) } }
                            ))
                            .toggleStyle(.button)
                            .accessibilityLabel(Calendar.current.standaloneWeekdaySymbols[day - 1])
                        }
                    }
                }
                if kind != .timer {
                    LabeledContent("Time zone", value: TimeZone.current.identifier)
                }
            }
            HStack {
                Button("Cancel") { creating = false }.keyboardShortcut(.cancelAction)
                Button("Add") { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canCreate)
            }
        }
        .padding(22)
        .frame(width: 440)
    }

    private var canCreate: Bool {
        guard dots.contains(dot), engine.canEdit else { return false }
        switch kind {
        case .timer: return (1...Schedule.maximumTimer).contains(hours * 3600 + minutes * 60 + seconds)
        case .once: return date > .now
        case .weekly: return !weekdays.isEmpty
        }
    }

    private func create() {
        let rule: ScheduleRule
        switch kind {
        case .timer: rule = .timer(seconds: hours * 3600 + minutes * 60 + seconds)
        case .once: rule = .once(date)
        case .weekly:
            let time = Calendar.current.dateComponents([.hour, .minute], from: date)
            rule = .weekly(hour: time.hour ?? 0, minute: time.minute ?? 0, weekdays: weekdays)
        }
        run {
            _ = try engine.add(rule: rule, dotID: dot, name: name, language: model.settings.languageID)
            creating = false
        }
    }

    private func kind(of item: Schedule) -> Kind {
        if item.rule.isTimer { return .timer }
        return item.rule.isRepeating ? .weekly : .once
    }

    private var orderedWeekdays: [Int] {
        let first = Calendar.current.firstWeekday
        return (0..<7).map { (first - 1 + $0) % 7 + 1 }
    }

    private func weekdayList(_ days: Set<Int>) -> String {
        orderedWeekdays.filter(days.contains).map { Calendar.current.shortStandaloneWeekdaySymbols[$0 - 1] }
            .joined(separator: ", ")
    }

    private func civilTime(_ hour: Int, _ minute: Int) -> String {
        let zone = TimeZone(secondsFromGMT: 0)!
        let formatter = DateFormatter()
        formatter.timeZone = zone
        formatter.timeStyle = .short
        return formatter.string(from: Date(timeIntervalSince1970: Double(hour * 3600 + minute * 60)))
    }

    private func format(_ date: Date, in zone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.timeZone = zone
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    private func remaining(_ seconds: Int) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day, .hour, .minute, .second]
        formatter.unitsStyle = .abbreviated
        return formatter.string(from: Double(seconds)) ?? "0"
    }

    private func run(_ action: () throws -> Void) {
        do { try action() }
        catch { self.error = error.localizedDescription }
    }
}
