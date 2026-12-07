import Foundation

@MainActor
final class ScheduleVoice {
    private enum Question {
        case incomplete(String)
        case choose(ScheduleIntent, [Schedule])
    }

    private struct Context {
        let question: Question
        let language: ScheduleLanguage
        let expires: Date
    }

    private let engine: ScheduleEngine
    private var contexts: [String: Context] = [:]

    init(engine: ScheduleEngine) { self.engine = engine }

    func awaitingAnswer(on dot: String, language: ScheduleLanguage) -> Bool {
        guard let context = contexts[dot] else { return false }
        return context.language == language && context.expires > engine.now
    }

    func reply(to text: String, on dot: String, language: ScheduleLanguage, languageID: String,
               zone: TimeZone = .current, isFollowUp: Bool = false) -> String? {
        let now = engine.now
        contexts = contexts.filter { $0.value.expires > now }
        if isFollowUp, contexts[dot]?.language != language { return nil }
        let previous = contexts.removeValue(forKey: dot)
        let words = ScheduleWords(language)
        var interpretation = language.interpret(text, now: now, zone: zone)
        if interpretation == .unrelated,
           let previous, previous.language == language {
            switch previous.question {
            case .incomplete(let original):
                interpretation = language.continuation(for: original, answer: text, now: now, zone: zone)
            case .choose(let intent, let items):
                let answer = ScheduleLanguage.normalize(text)
                let numberedAnswer = answer.replacingOccurrences(
                    of: #"^(?:number|numero) "#, with: "", options: .regularExpression)
                let index = language.number(numberedAnswer).flatMap { (1...items.count).contains($0) ? $0 - 1 : nil }
                let named = items.filter { $0.name.map(ScheduleLanguage.normalize) == answer }
                if let item = index.map({ items[$0] }) ?? (named.count == 1 ? named.first : nil) {
                    return run(intent, on: dot, languageID: languageID, words: words, zone: zone, selection: item.id)
                }
                if named.count > 1 {
                    remember(.choose(intent, items), dot: dot, language: language)
                    return words.choices(items)
                }
            }
        }
        switch interpretation {
        case .unrelated:
            if isFollowUp { contexts[dot] = previous }
            return nil
        case .clarify(let prompt, let continuation):
            remember(.incomplete(continuation ?? text), dot: dot, language: language)
            return prompt
        case .command(let intent):
            return run(intent, on: dot, languageID: languageID, words: words, zone: zone)
        }
    }

    private func remember(_ question: Question, dot: String, language: ScheduleLanguage) {
        contexts[dot] = Context(question: question, language: language, expires: engine.now.addingTimeInterval(35))
    }

    private func run(_ intent: ScheduleIntent, on dot: String, languageID: String, words: ScheduleWords,
                     zone: TimeZone, selection: UUID? = nil) -> String? {
        let allSchedules = engine.snapshot.schedules
        let schedules = allSchedules.filter { $0.dotID == dot }
        if case .stop = intent, engine.active(on: dot) == nil { return nil }
        guard engine.canEdit else { return words.storageError }

        do {
            switch intent {
            case .create(let rule, let name):
                let item = try engine.add(rule: rule, dotID: dot, name: name, zone: zone, language: languageID)
                return words.created(item)
            case .list(let isTimer):
                let items = schedules.filter { $0.rule.isTimer == isTimer && (!isTimer || $0.enabled) }
                return words.list(items)
            case .listAllAlarms:
                return words.listAllAlarms(allSchedules.filter { !$0.rule.isTimer })
            case .removeAlarms:
                let ids = Set(schedules.filter { !$0.rule.isTimer }.map(\.id))
                try engine.remove(ids)
                return ids.isEmpty ? words.empty : words.deleted
            case .stop, .snooze:
                guard let ring = engine.active(on: dot) else { return words.noRing }
                if case .snooze(let seconds) = intent {
                    try engine.dismiss(ring.id, snooze: seconds)
                    return words.snoozed(seconds)
                }
                try engine.dismiss(ring.id)
                return words.stopped
            case .remaining(let name), .cancelTimer(let name):
                let items = schedules.filter { item in
                    guard item.rule.isTimer, item.enabled else { return false }
                    if let selection { return item.id == selection }
                    guard let name else { return true }
                    return item.name.map(ScheduleLanguage.normalize) == name
                }
                guard let item = items.first else { return words.empty }
                guard items.count == 1 else {
                    remember(.choose(intent, items), dot: dot, language: words.language)
                    return words.choices(items)
                }
                if case .cancelTimer = intent {
                    try engine.remove([item.id])
                    return words.cancelled
                }
                let seconds = max(0, Int(ceil((engine.nextDeadline(for: item) ?? engine.now).timeIntervalSince(engine.now))))
                return words.remaining(seconds)
            }
        } catch {
            return engine.storageError == nil ? words.unavailable : words.storageError
        }
    }
}

struct ScheduleWords {
    let language: ScheduleLanguage
    init(_ language: ScheduleLanguage) { self.language = language }
    private var french: Bool { language == .fr }
    var empty: String { french ? "Aucune programmation correspondante sur cet Echo Dot." : "No matching schedules on this Echo Dot." }
    var deleted: String { french ? "Les alarmes de cet Echo Dot ont été supprimées." : "I deleted the alarms on this Echo Dot." }
    var storageError: String { french ? "Le stockage des minuteurs et des alarmes est indisponible." : "Timer and alarm storage is unavailable." }
    var unavailable: String { french ? "Cette programmation n’est plus disponible." : "That schedule is no longer available." }
    var noRing: String { french ? "Aucune sonnerie en cours sur cet Echo Dot." : "Nothing is ringing on this Echo Dot." }
    var stopped: String { french ? "Sonnerie arrêtée." : "Ringing stopped." }
    var cancelled: String { french ? "Minuteur annulé." : "Timer cancelled." }
    var assistUnavailable: String { french ? "Home Assistant est indisponible." : "Home Assistant is unavailable." }
    var unclearFollowUp: String {
        french ? "Je n’ai pas compris la réponse. Redis le mot d’activation, puis ta réponse."
            : "I didn't catch your answer. Say the wake word, then try your answer again."
    }
    var noTranscription: String { french ? "Je n’ai pas compris la commande." : "I couldn't understand the command." }

    func created(_ item: Schedule) -> String {
        if case .timer(let seconds) = item.rule {
            return french ? "Minuteur lancé pour \(duration(seconds))." : "Timer set for \(duration(seconds))."
        }
        let confirmation = french ? "Alarme programmée." : "Alarm set."
        let frequency = item.rule.isRepeating
            ? (french ? " Elle se répétera chaque semaine." : " It will repeat every week.")
            : ""
        return confirmation + frequency + " " + describe(item) + "."
    }

    func list(_ items: [Schedule]) -> String {
        items.isEmpty ? empty : items.map(describe).joined(separator: ". ") + "."
    }

    func listAllAlarms(_ alarms: [Schedule]) -> String {
        guard !alarms.isEmpty else {
            return french ? "Aucune alarme programmée sur tes Echo Dot." : "No alarms set on your Echo Dots."
        }
        let alarmsByDot = Dictionary(grouping: alarms, by: \.dotID)
        return alarmsByDot.sorted { $0.key < $1.key }.map { dot, items in
            let spokenID = dot.suffix(2).map(String.init).joined(separator: " ")
            return "Echo Dot \(spokenID). " + list(items)
        }.joined(separator: " ")
    }

    func choices(_ items: [Schedule]) -> String {
        let intro = french ? "Quel minuteur ? Dis son numéro." : "Which timer? Say its number."
        return intro + " " + items.enumerated().map { "\($0.offset + 1). \(describe($0.element))." }.joined(separator: " ")
    }

    func remaining(_ seconds: Int) -> String {
        french ? "Il reste \(duration(seconds))." : "\(duration(seconds)) remaining."
    }

    func snoozed(_ seconds: Int) -> String {
        french ? "Sonnerie reportée de \(duration(seconds))." : "Snoozed for \(duration(seconds))."
    }

    func ring(_ item: Schedule) -> String {
        let label = item.name.map { " \($0)" } ?? ""
        if item.rule.isTimer { return french ? "Minuteur\(label) terminé." : "Timer\(label) is done." }
        return french ? "Alarme\(label)." : "Alarm\(label)."
    }

    private func describe(_ item: Schedule) -> String {
        let title = item.name.map { "\($0), " } ?? ""
        switch item.rule {
        case .timer(let seconds):
            return title + duration(seconds)
        case .once(let date):
            let formatter = DateFormatter()
            formatter.locale = language.locale
            formatter.timeZone = item.timeZone
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            let status = item.enabled ? "" : (french ? ", désactivée" : ", disabled")
            return title + formatter.string(from: date) + status
        case .weekly(let hour, let minute, let weekdays):
            let formatter = DateFormatter()
            formatter.locale = language.locale
            let days = weekdays.sorted().map { formatter.weekdaySymbols[$0 - 1] }.joined(separator: ", ")
            let status = item.enabled ? "" : (french ? ", désactivée" : ", disabled")
            return title + days + ", " + String(format: "%02d:%02d", hour, minute) + status
        }
    }

    private func duration(_ seconds: Int) -> String {
        let formatter = DateComponentsFormatter()
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = language.locale
        formatter.calendar = calendar
        formatter.allowedUnits = [.day, .hour, .minute, .second]
        formatter.unitsStyle = .full
        formatter.zeroFormattingBehavior = .dropAll
        return formatter.string(from: Double(seconds)) ?? (french ? "0 seconde" : "0 seconds")
    }
}
