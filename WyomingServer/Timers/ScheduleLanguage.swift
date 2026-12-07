import Foundation

enum ScheduleIntent: Equatable {
    case create(ScheduleRule, name: String?)
    case list(isTimer: Bool)
    case listAllAlarms
    case remaining(name: String?)
    case cancelTimer(name: String?)
    case removeAlarms
    case stop
    case snooze(Int)
}

enum ScheduleInterpretation: Equatable {
    case command(ScheduleIntent)
    case clarify(String, continuation: String? = nil)
    case unrelated
}

enum ScheduleLanguage: String {
    case fr, en

    init?(_ identifier: String) {
        let code = Locale.Language(identifier: identifier).languageCode?.identifier
        self.init(rawValue: code ?? "")
    }

    var locale: Locale { Locale(identifier: self == .fr ? "fr-FR" : "en-US") }
    var timerPrefix: String { self == .fr ? "mets un minuteur de" : "set a timer for" }
    var alarmPrefix: String { self == .fr ? "mets une alarme" : "set an alarm" }

    private var timerStart: String {
        self == .fr ? #"(?:(?:mets|met|mettre|lance|lancer|demarre|demarrer|regle|regler|cree|creer|programme|programmer) (?:moi )?(?:un |le )?)?minuteur(?: (?:de|pour|d'))?"#
            : #"(?:(?:set|start|create) (?:a |the )?)?timer(?: for)?"#
    }
    private var alarmStart: String {
        self == .fr ? #"(?:reveille[- ]moi|(?:(?:mets|met|mettre|regle|regler|cree|creer|programme|programmer) (?:moi )?(?:un |une |le |l')?)?(?:alarme|reveil))"#
            : #"(?:(?:set|create|schedule) (?:an |the )?)?alarm"#
    }
    private var units: [String: Int] {
        self == .fr ? ["seconde": 1, "sec": 1, "s": 1, "minute": 60, "min": 60, "heure": 3600, "h": 3600, "jour": 86400]
            : ["second": 1, "sec": 1, "s": 1, "minute": 60, "min": 60, "hour": 3600, "hr": 3600, "day": 86400]
    }
    private var days: [String] {
        self == .fr ? ["dimanche", "lundi", "mardi", "mercredi", "jeudi", "vendredi", "samedi"]
            : ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
    }

    func interpret(_ speech: String, now: Date, zone: TimeZone) -> ScheduleInterpretation {
        var text = Self.normalize(speech)
        text = text.replacingOccurrences(of: self == .fr ? #"^(?:s'il te plait |peux-tu )| s'il te plait$"#
                                          : #"^(?:please |can you |could you )| please$"#,
                                          with: "", options: .regularExpression)
        let remove = self == .fr ? #"(?:supprime|efface|annule) toutes (?:mes |les )?alarmes"# : #"(?:delete|remove|cancel) all (?:my |the )?alarms"#
        if text.whole(remove) { return .command(.removeAlarms) }

        let listAllAlarms = self == .fr ? #"(?:liste|affiche|donne-moi) toutes (?:mes |les )?alarmes"#
            : #"(?:list|show) all (?:my |the )?alarms"#
        if text.whole(listAllAlarms) { return .command(.listAllAlarms) }

        let list = self == .fr ? #"(?:liste|affiche|donne-moi) (?:(?:mes|les) )?(alarmes|minuteurs)"#
            : #"(?:list|show) (?:(?:my|the) )?(alarms|timers)"#
        if let match = text.groups("^" + list + "$") { return .command(.list(isTimer: match[1].hasPrefix(self == .fr ? "minuteur" : "timer"))) }

        let cancel = self == .fr ? #"(?:annule|supprime) (?:(?:le|mon|un) )?minuteur(?: (.+))?"#
            : #"(?:cancel|delete|remove) (?:(?:the|my|a) )?timer(?: (.+))?"#
        if let match = text.groups("^" + cancel + "$") { return .command(.cancelTimer(name: match[1].nilIfEmpty)) }

        let remaining = self == .fr ? #"combien de temps (?:reste(?:-t-il)?|il reste)(?: (?:sur|au|dans le) minuteur)?(?: (.+))?"#
            : #"how much time (?:is )?(?:left|remaining) (?:on|for) (?:the |my )?timer(?: (.+))?"#
        if let match = text.groups("^" + remaining + "$"), self == .en || text.contains("minuteur") {
            return .command(.remaining(name: match[1].nilIfEmpty))
        }

        if text.whole(self == .fr ? #"arrete(?: la sonnerie)?"# : #"stop(?: ringing| the alarm| the ringing)?"#) {
            return .command(.stop)
        }

        let snooze = self == .fr ? #"(?:reporte|repousse)(?: (?:l'alarme|la sonnerie))?(?: (?:de|pour))?(?: (.*))?"#
            : #"snooze(?: the alarm)?(?: for)?(?: (.*))?"#
        if let match = text.groups("^" + snooze + "$") {
            if match[1].isEmpty { return .command(.snooze(ScheduleEngine.defaultSnooze)) }
            if let seconds = duration(match[1]) { return .command(.snooze(seconds)) }
            return .clarify(self == .fr ? "Pour combien de minutes veux-tu reporter la sonnerie ?" : "How long should I snooze the ringing for?")
        }

        if let match = text.groups("^" + timerStart + #"(?:\s*([^ ].*))?$"#),
           match[1].isEmpty || text.whole(timerStart + #"(?: .+|'.+)?"#) {
            let (body, name) = splitName(match[1])
            if let seconds = duration(body) { return .command(.create(.timer(seconds: seconds), name: name.map { spokenName(in: speech, fallback: $0) })) }
            return .clarify(self == .fr ? "Quelle durée pour le minuteur ?" : "How long should the timer run?")
        }
        if let match = text.groups("^" + alarmStart + "(?: (.*))?$") {
            let (body, name) = splitName(match[1])
            if let rule = alarm(body, now: now, zone: zone) { return .command(.create(rule, name: name.map { spokenName(in: speech, fallback: $0) })) }
            return .clarify(alarmQuestion(for: body, now: now, zone: zone) ??
                            (self == .fr ? "Pour quel jour et à quelle heure ? Par exemple, demain à sept heures, ou chaque lundi à sept heures pour le répéter toutes les semaines." :
                                "What day and time? For example, tomorrow at seven AM, or every Monday at seven AM for a weekly alarm."))
        }
        return .unrelated
    }

    func continuation(for original: String, answer: String, now: Date, zone: TimeZone) -> ScheduleInterpretation {
        let speech = original
        let original = Self.normalize(original)
        let answer = Self.normalize(answer)
        if let timer = original.groups("^" + timerStart + #"(?:\s*(.*))?$"#), !original.contains("alarme") {
            let (_, name) = splitName(timer[1])
            if let seconds = duration(answer) { return .command(.create(.timer(seconds: seconds), name: name.map { spokenName(in: speech, fallback: $0) })) }
        }
        if let start = original.groups("^" + alarmStart + "(?: (.*))?$") {
            let (body, name) = splitName(start[1])
            let at = self == .fr ? " a " : " at "
            let candidates = [answer, body + " " + answer, answer + " " + body,
                              body + at + answer, answer + at + body]
            for candidate in candidates {
                if let rule = alarm(candidate.trimmingCharacters(in: .whitespaces), now: now, zone: zone) {
                    return .command(.create(rule, name: name.map { spokenName(in: speech, fallback: $0) }))
                }
            }
            if let prompt = alarmQuestion(for: answer, now: now, zone: zone) {
                let nameSuffix = name.map {
                    (self == .fr ? " nommé " : " named ") + spokenName(in: speech, fallback: $0)
                } ?? ""
                return .clarify(prompt, continuation: alarmPrefix + " " + answer + nameSuffix)
            }
        }
        if original.whole(self == .fr ? #"(?:reporte|repousse)\b.*"# : #"snooze\b.*"#),
           let seconds = duration(answer) { return .command(.snooze(seconds)) }
        return .unrelated
    }

    func number(_ text: String) -> Int? {
        let text = Self.normalize(text).replacingOccurrences(of: "-", with: " ")
        if text.whole(#"[0-9]{1,7}"#) { return Int(text) }
        if self == .en && text == "a" || self == .fr && text == "une" { return 1 }
        return (self == .fr ? Self.frenchNumbers : Self.englishNumbers)[text]
    }

    private static let englishNumbers = numbers(locale: Locale(identifier: "en-US"))
    private static let frenchNumbers = numbers(locale: Locale(identifier: "fr-FR"))

    private static func numbers(locale: Locale) -> [String: Int] {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .spellOut
        var result: [String: Int] = [:]
        for value in 0...999 {
            guard let spelled = formatter.string(from: NSNumber(value: value)) else { continue }
            let key = normalize(spelled).replacingOccurrences(of: "-", with: " ")
            result[key] = value
            if locale.identifier == "en-US", let end = key.range(of: "hundred "), value % 100 != 0 {
                var alternative = key
                alternative.insert(contentsOf: "and ", at: end.upperBound)
                result[alternative] = value
            }
        }
        return result
    }

    private func duration(_ text: String) -> Int? {
        var rest = text
        if let first = rest.groups(#"^([0-9]+):([0-5][0-9])$"#), let minutes = Int(first[1]),
           let seconds = Int(first[2]), minutes <= Schedule.maximumTimer / 60 {
            let total = minutes * 60 + seconds
            return (1...Schedule.maximumTimer).contains(total) ? total : nil
        }
        let unitPattern = units.keys.sorted { $0.count > $1.count }.joined(separator: "|")
        var total = 0
        var previousUnit = Int.max
        while !rest.isEmpty {
            guard let part = rest.groups("^(.+?) ?(" + unitPattern + #")s?\b(?: (.*))?$"#),
                  let count = number(part[1]), let unit = units[part[2]], previousUnit > unit,
                  count <= Schedule.maximumTimer / unit else { return nil }
            total += count * unit
            previousUnit = unit
            rest = part[3]
            if rest == (self == .fr ? "et demie" : "and a half") {
                total += unit / 2
                rest = ""
            } else if rest.hasPrefix(self == .fr ? "et " : "and ") {
                rest = String(rest.dropFirst(self == .fr ? 3 : 4))
            }
        }
        return (1...Schedule.maximumTimer).contains(total) ? total : nil
    }

    private enum AlarmDay {
        case date(Date)
        case weekday(Int)
        case weekly(Set<Int>)
    }

    private func alarmQuestion(for text: String, now: Date, zone: TimeZone) -> String? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        if alarmDay(text, now: now, calendar: calendar) != nil {
            return self == .fr ? "À quelle heure ?" : "What time? Please specify AM or PM."
        }
        let prefix = self == .fr ? "a " : "at "
        let time = text.hasPrefix(prefix) ? String(text.dropFirst(prefix.count)) : text
        if civilTime(time) != nil {
            return self == .fr ? "Pour quel jour ? Par exemple, demain, ou chaque lundi pour le répéter toutes les semaines."
                : "What day? For example, tomorrow, or every Monday for a weekly alarm."
        }
        return nil
    }

    private func alarm(_ text: String, now: Date, zone: TimeZone) -> ScheduleRule? {
        let at = self == .fr ? " a " : " at "
        var parts = text.components(separatedBy: at)
        let weekdays = days.joined(separator: "|")
        if self == .fr, let timeFirst = text.groups(#"^a (.+?) (demain|aujourd'hui|\#(weekdays)|(?:le )?\d{4}-\d{2}-\d{2}|tous les .+|toutes les .+|chaque .+)$"#) {
            parts = [timeFirst[2], timeFirst[1]]
        }
        guard parts.count == 2, let (hour, minute) = civilTime(parts[1]) else { return nil }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        guard let day = alarmDay(parts[0], now: now, calendar: calendar) else { return nil }
        switch day {
        case .weekly(let weekdays):
            return .weekly(hour: hour, minute: minute, weekdays: weekdays)
        case .date(let date):
            guard let deadline = alarmTime(on: date, hour: hour, minute: minute, calendar: calendar),
                  deadline > now else { return nil }
            return .once(deadline)
        case .weekday(let weekday):
            let daysUntil = (weekday - calendar.component(.weekday, from: now) + 7) % 7
            guard let date = calendar.date(byAdding: .day, value: daysUntil, to: calendar.startOfDay(for: now)),
                  let deadline = alarmTime(on: date, hour: hour, minute: minute, calendar: calendar) else { return nil }
            if deadline > now { return .once(deadline) }
            guard let nextWeek = calendar.date(byAdding: .day, value: 7, to: date) else { return nil }
            return alarmTime(on: nextWeek, hour: hour, minute: minute, calendar: calendar).map(ScheduleRule.once)
        }
    }

    private func alarmTime(on date: Date, hour: Int, minute: Int, calendar: Calendar) -> Date? {
        let start = calendar.startOfDay(for: date)
        guard let deadline = calendar.nextDate(after: start.addingTimeInterval(-1), matching: DateComponents(hour: hour, minute: minute),
                                               matchingPolicy: .strict, repeatedTimePolicy: .first),
              calendar.isDate(deadline, inSameDayAs: date) else { return nil }
        return deadline
    }

    private func alarmDay(_ text: String, now: Date, calendar: Calendar) -> AlarmDay? {
        var dateText = text
        if self == .en {
            for prefix in ["for ", "on "] where dateText.hasPrefix(prefix) { dateText.removeFirst(prefix.count) }
        }
        if dateText == (self == .fr ? "demain" : "tomorrow") {
            return calendar.date(byAdding: .day, value: 1, to: now).map(AlarmDay.date)
        }
        if dateText == (self == .fr ? "aujourd'hui" : "today") { return .date(now) }
        if let index = days.firstIndex(of: dateText) { return .weekday(index + 1) }
        if let iso = dateText.groups(self == .fr ? #"^(?:le )?(\d{4})-(\d{2})-(\d{2})$"# : #"^(\d{4})-(\d{2})-(\d{2})$"#),
           let year = Int(iso[1]), let month = Int(iso[2]), let day = Int(iso[3]), year > 0,
           let parsed = calendar.date(from: DateComponents(year: year, month: month, day: day)),
           calendar.component(.day, from: parsed) == day, calendar.component(.month, from: parsed) == month {
            return .date(parsed)
        }

        let recurrence = self == .fr ? #"^(?:tous les |toutes les |chaque )(.+)$"# : #"^every (.+)$"#
        let recurring = dateText.groups(recurrence)?[1]
        if recurring == (self == .fr ? "jours" : "day") { return .weekly(Set(1...7)) }
        if self == .en && recurring == "weekday" { return .weekly(Set(2...6)) }

        // Speech recognition may drop commas between days. Every remaining word must be a day.
        let conjunction: Substring = self == .fr ? "et" : "and"
        let list = (recurring ?? dateText).split(separator: " ")
        guard !list.isEmpty, list.first != conjunction, list.last != conjunction else { return nil }
        let selected = list.filter { $0 != conjunction }
        let weekdays = selected.compactMap { name in
            days.firstIndex { name == $0 || name == $0 + "s" }.map { $0 + 1 }
        }
        let distinct = Set(weekdays)
        guard weekdays.count == selected.count, distinct.count >= (recurring == nil ? 2 : 1) else { return nil }
        return .weekly(distinct)
    }

    private func civilTime(_ text: String) -> (Int, Int)? {
        let meridiem = text.groups(#"^(.+?)\s*(am|pm)$"#)
        let clock = meridiem?[1] ?? text
        let separator = self == .fr ? #"(?::|\s*h(?:eures?)?\s*)"# : #":"#
        let match = clock.groups("^(.+?)" + separator + "(.*)$")
        guard let hour = number(match?[1] ?? clock),
              let minute = number((match?[2]).flatMap { $0.nilIfEmpty } ?? "0"), minute < 60 else { return nil }
        if let meridiem {
            guard self == .en, (1...12).contains(hour) else { return nil }
            return (hour % 12 + (meridiem[2] == "pm" ? 12 : 0), minute)
        }
        guard hour < 24, self == .fr || hour > 12 || clock.whole(#"(?:0\d|00):\d{2}"#) else { return nil }
        return (hour, minute)
    }

    private func splitName(_ text: String) -> (String, String?) {
        let pattern = self == .fr ? #"^(.+) (?:nomme|nommee|appele|appelee) (.+)$"# : #"^(.+) (?:named|called) (.+)$"#
        guard let parts = text.groups(pattern) else { return (text, nil) }
        return (parts[1], parts[2])
    }

    private func spokenName(in text: String, fallback: String) -> String {
        let pattern = self == .fr ? #"(?i)^.+?\s+(?:nomm[ée]e?|appel[ée]e?)\s+(.+)$"#
            : #"(?i)^.+?\s+(?:named|called)\s+(.+)$"#
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".?!")))
        return clean.groups(pattern)?[1] ?? fallback
    }

    static func normalize(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: #"\b([ap])\s*\.\s*m\.?\b\.?"#, with: "$1m", options: .regularExpression)
            .replacingOccurrences(of: #"[^\p{L}\p{N}:\-']+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }

    func whole(_ expression: String) -> Bool { groups("^(?:" + expression + ")$") != nil }

    func groups(_ expression: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: expression),
              let match = regex.firstMatch(in: self, range: NSRange(startIndex..., in: self)) else { return nil }
        return (0..<match.numberOfRanges).map { index in
            Range(match.range(at: index), in: self).map { String(self[$0]) } ?? ""
        }
    }
}
