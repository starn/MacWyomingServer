import Foundation

enum ScheduleRule: Codable, Equatable {
    case timer(seconds: Int)
    case once(Date)
    case weekly(hour: Int, minute: Int, weekdays: Set<Int>)

    var isTimer: Bool {
        if case .timer = self { return true }
        return false
    }

    var isRepeating: Bool {
        if case .weekly = self { return true }
        return false
    }

    func next(after date: Date, in zone: TimeZone) -> Date? {
        switch self {
        case .timer(let seconds):
            guard (1...Schedule.maximumTimer).contains(seconds) else { return nil }
            return date.addingTimeInterval(Double(seconds))
        case .once(let deadline):
            return deadline > date ? deadline : nil
        case .weekly(let hour, let minute, let weekdays):
            guard (0...23).contains(hour), (0...59).contains(minute), !weekdays.isEmpty,
                  weekdays.allSatisfy({ (1...7).contains($0) }) else { return nil }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            return weekdays.compactMap { weekday in
                calendar.nextDate(after: date, matching: DateComponents(hour: hour, minute: minute, weekday: weekday),
                                  matchingPolicy: .nextTimePreservingSmallerComponents, repeatedTimePolicy: .first)
            }.min()
        }
    }
}

struct Schedule: Identifiable, Codable, Equatable {
    static let maximumTimer = 30 * 24 * 3600
    let id: UUID
    let name: String?
    let dotID: String
    let rule: ScheduleRule
    let timeZone: TimeZone
    let language: String?
    var enabled: Bool
    var next: Date?
}

struct ScheduleOccurrence: Identifiable, Codable, Equatable {
    let id: UUID
    let scheduleID: UUID
    var due: Date
    var started: Date?
}

struct ScheduleSnapshot: Codable, Equatable {
    var version = 1
    var schedules: [Schedule] = []
    var occurrences: [ScheduleOccurrence] = []
}

enum ScheduleError: LocalizedError {
    case invalid, unavailable, version, damaged

    var errorDescription: String? {
        switch self {
        case .invalid: String(localized: "Choose a future date, a valid duration, or at least one weekday.")
        case .unavailable: String(localized: "This schedule or occurrence is no longer available.")
        case .version: String(localized: "This version of Wyoming Server cannot open the timers and alarms file.")
        case .damaged: String(localized: "The timers and alarms file contains inconsistent records.")
        }
    }
}

struct ScheduleStore {
    let url: URL

    static var application: Self {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return Self(url: directory.appending(path: "WyomingServer/TimersAndAlarms.json"))
    }

    func load() throws -> ScheduleSnapshot {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return ScheduleSnapshot()
        }
        let decoder = JSONDecoder()
        struct Header: Decodable { let version: Int }
        guard try decoder.decode(Header.self, from: data).version == 1 else { throw ScheduleError.version }
        let snapshot = try decoder.decode(ScheduleSnapshot.self, from: data)
        let scheduleIDs = Set(snapshot.schedules.map(\.id))
        guard scheduleIDs.count == snapshot.schedules.count,
              Set(snapshot.occurrences.map(\.id)).count == snapshot.occurrences.count,
              snapshot.occurrences.allSatisfy({ scheduleIDs.contains($0.scheduleID) }) else {
            throw ScheduleError.damaged
        }
        return snapshot
    }

    func save(_ snapshot: ScheduleSnapshot) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
    }
}
