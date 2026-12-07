import Foundation
import Observation

@MainActor @Observable
final class ScheduleEngine {
    nonisolated static let grace: TimeInterval = 10 * 60
    nonisolated static let ringDuration: TimeInterval = 120
    nonisolated static let defaultSnooze = 5 * 60

    private(set) var snapshot = ScheduleSnapshot()
    private(set) var storageError: String?
    private let store: ScheduleStore
    private let clock: () -> Date
    private(set) var canEdit = false
    @ObservationIgnored var onChange: (() -> Void)?

    init(store: ScheduleStore, clock: @escaping () -> Date = Date.init) {
        self.store = store
        self.clock = clock
        do {
            let saved = try store.load()
            var restored = saved
            // A ring persisted as started must not replay after a crash.
            let started = restored.occurrences.filter { $0.started != nil }.map(\.id)
            for id in started { Self.finish(id, in: &restored) }
            // Older versions kept finished one-time schedules as disabled rows.
            let completed = restored.schedules.filter { !$0.enabled && !$0.rule.isRepeating && $0.next == nil }
            Self.removeSchedules(Set(completed.map(\.id)), in: &restored)
            if restored != saved { try store.save(restored) }
            snapshot = restored
            canEdit = true
        } catch {
            storageError = error.localizedDescription
        }
    }

    var now: Date { clock() }

    func add(rule: ScheduleRule, dotID: String, name: String? = nil, zone: TimeZone = .current,
             language: String? = nil) throws -> Schedule {
        guard !dotID.isEmpty, let next = rule.next(after: now, in: zone) else { throw ScheduleError.invalid }
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let item = Schedule(id: UUID(), name: trimmed.isEmpty ? nil : trimmed, dotID: dotID, rule: rule,
                            timeZone: zone, language: language, enabled: true, next: next)
        try update { $0.schedules.append(item) }
        return item
    }

    func remove(_ ids: Set<UUID>) throws {
        try update { Self.removeSchedules(ids, in: &$0) }
    }

    func setEnabled(_ enabled: Bool, id: UUID) throws {
        try update { state in
            guard let index = state.schedules.firstIndex(where: { $0.id == id }),
                  !state.schedules[index].rule.isTimer else { throw ScheduleError.unavailable }
            let item = state.schedules[index]
            guard item.enabled != enabled else { return }
            if !enabled && !item.rule.isRepeating && item.next == nil {
                Self.removeSchedules([item.id], in: &state)
                return
            }
            let next = enabled ? item.rule.next(after: now, in: item.timeZone) : item.next
            guard !enabled || next != nil else { throw ScheduleError.invalid }
            state.schedules[index].enabled = enabled
            state.schedules[index].next = next
            if !enabled { state.occurrences.removeAll { $0.scheduleID == id } }
        }
    }

    func dismiss(_ id: UUID, snooze seconds: Int? = nil) throws {
        if let seconds, !(1...Schedule.maximumTimer).contains(seconds) { throw ScheduleError.invalid }
        try update { state in
            guard let index = state.occurrences.firstIndex(where: { $0.id == id && $0.started != nil })
            else { throw ScheduleError.unavailable }
            if let seconds {
                state.occurrences[index].due = now.addingTimeInterval(Double(seconds))
                state.occurrences[index].started = nil
            } else {
                Self.finish(id, in: &state)
            }
        }
    }

    func active(on dotID: String) -> ScheduleOccurrence? {
        snapshot.occurrences.first { occurrence in
            occurrence.started != nil && snapshot.schedules.contains {
                $0.id == occurrence.scheduleID && $0.dotID == dotID
            }
        }
    }

    func nextDeadline(for schedule: Schedule) -> Date? {
        guard schedule.enabled else { return nil }
        return (snapshot.occurrences.filter { $0.scheduleID == schedule.id }.map(\.due)
                + [schedule.next].compactMap { $0 }).min()
    }

    func advance(availableDots: Set<String>) throws {
        let now = now
        let cutoff = now.addingTimeInterval(-Self.grace)
        try update { state in
            var missed = Set<UUID>()
            for index in state.schedules.indices {
                let item = state.schedules[index]
                guard item.enabled, let due = item.next, due <= now else { continue }
                state.schedules[index].next = item.rule.isRepeating ? item.rule.next(after: now, in: item.timeZone) : nil
                let recent = due >= cutoff ? due : item.rule.isRepeating
                    ? item.rule.next(after: cutoff.addingTimeInterval(-1), in: item.timeZone) : nil
                if let recent, recent <= now {
                    state.occurrences.append(ScheduleOccurrence(id: UUID(), scheduleID: item.id, due: recent))
                } else if !item.rule.isRepeating {
                    missed.insert(item.id)
                }
            }
            Self.removeSchedules(missed, in: &state)

            let expired = state.occurrences.filter {
                if let started = $0.started {
                    return started > now || now.timeIntervalSince(started) >= Self.ringDuration
                }
                return $0.due < cutoff
            }
            for occurrence in expired { Self.finish(occurrence.id, in: &state) }
            let dots = Dictionary(uniqueKeysWithValues: state.schedules.map { ($0.id, $0.dotID) })
            var ready = availableDots.subtracting(state.occurrences.compactMap {
                $0.started == nil ? nil : dots[$0.scheduleID]
            })
            let ordered = state.occurrences.indices.sorted { lhs, rhs in
                let a = state.occurrences[lhs], b = state.occurrences[rhs]
                if a.due == b.due { return a.id.uuidString < b.id.uuidString }
                return a.due < b.due
            }
            for index in ordered {
                let occurrence = state.occurrences[index]
                if occurrence.started == nil, occurrence.due <= now,
                   let dot = dots[occurrence.scheduleID], ready.remove(dot) != nil {
                    state.occurrences[index].started = now
                }
            }
        }
    }

    private static func finish(_ id: UUID, in state: inout ScheduleSnapshot) {
        guard let occurrence = state.occurrences.first(where: { $0.id == id }) else { return }
        if let item = state.schedules.first(where: { $0.id == occurrence.scheduleID }), !item.rule.isRepeating {
            removeSchedules([item.id], in: &state)
        } else {
            state.occurrences.removeAll { $0.id == id }
        }
    }

    private static func removeSchedules(_ ids: Set<UUID>, in state: inout ScheduleSnapshot) {
        guard !ids.isEmpty else { return }
        state.schedules.removeAll { ids.contains($0.id) }
        state.occurrences.removeAll { ids.contains($0.scheduleID) }
    }

    private func update(_ change: (inout ScheduleSnapshot) throws -> Void) throws {
        guard canEdit else { throw ScheduleError.unavailable }
        var copy = snapshot
        try change(&copy)
        guard copy != snapshot else { return }
        do {
            try store.save(copy)
            snapshot = copy
            storageError = nil
            onChange?()
        } catch {
            storageError = error.localizedDescription
            throw error
        }
    }
}
