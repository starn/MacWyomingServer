import AppKit
import Foundation

@MainActor
final class ScheduleDelivery {
    private struct Pulse {
        let occurrenceID: UUID
        var announced = false
        var task: Task<Void, Never>?
    }

    private let engine: ScheduleEngine
    private var pulses: [String: Pulse] = [:]
    private var ticker: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    private var clockObserver: NSObjectProtocol?

    var availableDots: () -> Set<String> = { [] }
    var setRinging: (String, Bool) -> Void = { _, _ in }
    var play: (Schedule, Bool) async -> Bool = { _, _ in false }
    var report: (String) -> Void = { _ in }

    init(engine: ScheduleEngine) { self.engine = engine }

    func start() {
        guard ticker == nil else { return }
        engine.onChange = { [weak self] in self?.cancelInactivePulses() }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in Task { @MainActor in self?.refresh() } }
        clockObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemClockDidChange, object: nil, queue: .main
        ) { [weak self] _ in Task { @MainActor in self?.refresh() } }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                self?.refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func refresh() {
        let ready = availableDots()
        let previousError = engine.storageError
        do {
            try engine.advance(availableDots: ready)
        } catch {
            if let message = engine.storageError, message != previousError { report(message) }
        }
        cancelInactivePulses()
        for dot in ready {
            guard let occurrence = engine.active(on: dot),
                  let item = engine.snapshot.schedules.first(where: { $0.id == occurrence.scheduleID }) else { continue }
            setRinging(dot, true)
            var pulse = pulses[dot] ?? Pulse(occurrenceID: occurrence.id)
            guard pulse.task == nil else { continue }
            let announce = !pulse.announced
            pulse.task = Task { [weak self] in
                guard let self, !Task.isCancelled else { return }
                let played = await self.play(item, announce)
                guard !Task.isCancelled, self.pulses[dot]?.occurrenceID == occurrence.id else { return }
                self.pulses[dot]?.announced = pulse.announced || played
                // Give the user four seconds to wake the Dot after playback has drained.
                try? await Task.sleep(for: .seconds(played ? 4 : 3))
                guard !Task.isCancelled, self.pulses[dot]?.occurrenceID == occurrence.id else { return }
                self.pulses[dot]?.task = nil
                self.refresh()
            }
            pulses[dot] = pulse
        }
    }

    private func cancelInactivePulses() {
        for dot in Array(pulses.keys) where pulses[dot]?.occurrenceID != engine.active(on: dot)?.id {
            pulses.removeValue(forKey: dot)?.task?.cancel()
            setRinging(dot, false)
        }
    }
}
