import Foundation
import Testing
@testable import WyomingServer

private let paris = TimeZone(identifier: "Europe/Paris")!
private let utc = TimeZone(secondsFromGMT: 0)!

private func instant(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }

struct ScheduleLanguageTests {
    private let now = instant("2026-03-20T12:00:00Z")

    private func parse(_ text: String, _ language: ScheduleLanguage) -> ScheduleInterpretation {
        language.interpret(text, now: now, zone: paris)
    }

    @Test(arguments: [
        ("mets un minuteur de cinq minutes", ScheduleLanguage.fr, 300),
        ("mets un minuteur de 30 secondes", .fr, 30),
        ("mets un minuteur d’une heure et demie", .fr, 5400),
        ("mets un minuteur de quatre-vingt-dix secondes", .fr, 90),
        ("Mets un minuteur de 5 min et 20 s.", .fr, 320),
        ("set a timer for five minutes", .en, 300),
        ("set a timer for 30 seconds", .en, 30),
        ("set a timer for one hour and thirty minutes", .en, 5400),
        ("start a timer for twenty-five minutes", .en, 1500),
    ])
    func durations(text: String, language: ScheduleLanguage, seconds: Int) {
        #expect(parse(text, language) == .command(.create(.timer(seconds: seconds), name: nil)))
    }

    @Test func civilAlarmCommands() {
        let tomorrow = ScheduleInterpretation.command(.create(.once(instant("2026-03-21T06:00:00Z")), name: nil))
        #expect(parse("mets une alarme demain à 7 heures", .fr) == tomorrow)
        #expect(parse("set an alarm for tomorrow at 7 a.m.", .en) == tomorrow)
        #expect(parse("set an alarm on 2026-03-21 at seven am", .en) == tomorrow)
        let recurring = ScheduleInterpretation.command(.create(.weekly(hour: 7, minute: 0, weekdays: [2, 4]), name: nil))
        #expect(parse("mets une alarme tous les lundis et mercredis à 7 heures", .fr) == recurring)
        #expect(parse("set an alarm every Monday and Wednesday at 7 am", .en) == recurring)
    }

    @Test func frenchWakeUpPhrasesUseTheAlarmRulesAndClarification() {
        let tomorrow = ScheduleInterpretation.command(.create(.once(instant("2026-03-21T06:00:00Z")), name: nil))
        #expect(parse("mets un réveil demain à 7 h", .fr) == tomorrow)
        #expect(parse("reveille moi demain a 7 heures", .fr) == tomorrow)
        #expect(parse("Réveille-moi à sept heures demain", .fr) == tomorrow)
        #expect(parse("Réveille-moi tous les lundis et mercredis à 7 heures", .fr)
                == .command(.create(.weekly(hour: 7, minute: 0, weekdays: [2, 4]), name: nil)))
        let incomplete = "Réveille-moi à sept heures"
        if case .clarify = parse(incomplete, .fr) {} else { Issue.record("Expected a question about the day") }
        #expect(ScheduleLanguage.fr.continuation(for: incomplete, answer: "demain", now: now, zone: paris) == tomorrow)
        #expect(parse("réveille mon ordinateur", .fr) == .unrelated)
    }

    @Test func aSingleWeekdayIsOneTimeAndUsesTodayOnlyIfTheTimeIsStillAhead() {
        let friday = instant("2026-03-20T13:00:00Z")
        let nextFriday = instant("2026-03-27T07:00:00Z")
        #expect(parse("réveille-moi vendredi à 14h", .fr) == .command(.create(.once(friday), name: nil)))
        #expect(parse("réveille-moi à 8h vendredi", .fr) == .command(.create(.once(nextFriday), name: nil)))
        #expect(parse("set an alarm for Friday at 8 am", .en) == .command(.create(.once(nextFriday), name: nil)))
        #expect(parse("réveille-moi chaque vendredi à 8h", .fr)
                == .command(.create(.weekly(hour: 8, minute: 0, weekdays: [6]), name: nil)))
    }

    @Test func operationsAreRecognizedInBothLanguages() {
        let commands: [(String, String, ScheduleIntent)] = [
            ("liste mes alarmes", "list my alarms", .list(isTimer: false)),
            ("liste toutes mes alarmes", "list all my alarms", .listAllAlarms),
            ("combien de temps reste-t-il au minuteur ?", "how much time is left on the timer?", .remaining(name: nil)),
            ("annule le minuteur", "cancel the timer", .cancelTimer(name: nil)),
            ("supprime toutes mes alarmes", "delete all my alarms", .removeAlarms),
            ("arrête", "stop", .stop),
            ("reporte de dix minutes", "snooze for ten minutes", .snooze(600)),
        ]
        for (french, english, intent) in commands {
            #expect(parse(french, .fr) == .command(intent))
            #expect(parse(english, .en) == .command(intent))
        }
        #expect(parse("mets un minuteur de deux minutes nommé Thé vert", .fr)
                == .command(.create(.timer(seconds: 120), name: "Thé vert")))
    }

    @Test func ambiguousAndUnrelatedRequestsDiffer() {
        for (text, language) in [("set an alarm for tomorrow at 7", ScheduleLanguage.en),
                                 ("mets une alarme à 7 heures", .fr), ("set a timer", .en),
                                 ("set an alarm on 2026-02-31 at 7 am", .en),
                                 ("mets un minuteur de zéro seconde", .fr)] {
            if case .clarify = parse(text, language) {} else { Issue.record("Expected clarification for \(text)") }
        }
        #expect(parse("turn the kitchen lights on", .en) == .unrelated)
        #expect(parse("allume la lumière du salon", .fr) == .unrelated)
        #expect(parse("combien de temps reste-t-il avant le coucher du soleil", .fr) == .unrelated)
        #expect(parse("set a timer for five minutes", .fr) == .unrelated)
    }
}

@MainActor
struct ScheduleEngineTests {
    private func makeStore() -> ScheduleStore {
        ScheduleStore(url: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            .appending(path: "schedules.json"))
    }

    @Test func simultaneousSchedulesAreSerializedPerDotAndIndependentAcrossDots() throws {
        let store = makeStore()
        defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        var now = instant("2026-03-20T12:00:00Z")
        let engine = ScheduleEngine(store: store, clock: { now })
        let first = try engine.add(rule: .timer(seconds: 30), dotID: "kitchen")
        let second = try engine.add(rule: .timer(seconds: 35), dotID: "kitchen")
        let bedroom = try engine.add(rule: .timer(seconds: 30), dotID: "bedroom")
        now += 40
        try engine.advance(availableDots: ["kitchen", "bedroom"])
        let active = try #require(engine.active(on: "kitchen"))
        #expect(active.scheduleID == first.id)
        #expect(engine.active(on: "bedroom")?.scheduleID == bedroom.id)
        try engine.dismiss(active.id)
        try engine.advance(availableDots: ["kitchen", "bedroom"])
        #expect(engine.active(on: "kitchen")?.scheduleID == second.id)
        #expect(engine.snapshot.occurrences.count == 2)
        try engine.remove([second.id])
        #expect(engine.active(on: "kitchen") == nil)
        #expect(engine.active(on: "bedroom") != nil)
    }

    @Test func restoresDeadlineAndNeverReplaysClaimedOccurrence() throws {
        let store = makeStore()
        defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        var now = instant("2026-03-20T12:00:00Z")
        let engine = ScheduleEngine(store: store, clock: { now })
        let timer = try engine.add(rule: .timer(seconds: 30), dotID: "a")
        let once = try engine.add(rule: .once(now + 90), dotID: "b")
        now += 20
        let restored = ScheduleEngine(store: store, clock: { now })
        #expect(restored.snapshot.schedules == [timer, once])
        now += 11
        try restored.advance(availableDots: [])
        #expect(restored.snapshot.occurrences.first?.due == timer.next)
        let reconnected = ScheduleEngine(store: store, clock: { now })
        try reconnected.advance(availableDots: ["a"])
        #expect(reconnected.active(on: "a")?.scheduleID == timer.id)
        let restarted = ScheduleEngine(store: store, clock: { now })
        try restarted.advance(availableDots: ["a"])
        #expect(restarted.active(on: "a") == nil)
        #expect(restarted.snapshot.schedules == [once])
    }

    @Test func oneTimeAlarmSurvivesSnoozeAndIsDeletedWhenTheLastRingEnds() throws {
        let store = makeStore()
        defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        var now = instant("2026-03-20T12:00:00Z")
        let engine = ScheduleEngine(store: store, clock: { now })
        let once = try engine.add(rule: .once(now + 1), dotID: "a")
        now += 1
        try engine.advance(availableDots: ["a"])
        let ring = try #require(engine.active(on: "a"))
        try engine.dismiss(ring.id, snooze: 60)

        let restored = ScheduleEngine(store: store, clock: { now })
        #expect(restored.snapshot.schedules.map(\.id) == [once.id])
        #expect(restored.snapshot.occurrences.first?.due == now + 60)
        now += 60
        try restored.advance(availableDots: ["a"])
        #expect(restored.active(on: "a")?.id == ring.id)

        now += ScheduleEngine.ringDuration
        try restored.advance(availableDots: ["a"])
        #expect(restored.snapshot.schedules.isEmpty)
        #expect(restored.snapshot.occurrences.isEmpty)
        #expect(try store.load().schedules.isEmpty)
    }

    @Test func removesPreviouslyFinishedRowsAndKeepsManuallyDisabledAlarms() throws {
        let store = makeStore()
        defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        let now = instant("2026-03-20T12:00:00Z")
        let engine = ScheduleEngine(store: store, clock: { now })
        var finished = try engine.add(rule: .timer(seconds: 1), dotID: "a")
        finished.enabled = false
        finished.next = nil
        let disabled = try engine.add(rule: .once(now + 120), dotID: "a")
        try engine.setEnabled(false, id: disabled.id)
        var legacy = engine.snapshot
        legacy.schedules[0] = finished
        try store.save(legacy)

        let restored = ScheduleEngine(store: store, clock: { now })
        #expect(restored.snapshot.schedules.map(\.id) == [disabled.id])
        #expect(restored.snapshot.schedules.first?.enabled == false)
        #expect(try store.load() == restored.snapshot)
    }

    @Test func weeklyRuleTracksParisCivilTimeAndSnoozeDoesNotMoveIt() throws {
        let store = makeStore()
        defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        var now = instant("2026-03-23T04:00:00Z")
        let engine = ScheduleEngine(store: store, clock: { now })
        let alarm = try engine.add(rule: .weekly(hour: 7, minute: 0, weekdays: [2]), dotID: "a", zone: paris)
        #expect(alarm.next == instant("2026-03-23T06:00:00Z"))
        now = try #require(alarm.next)
        try engine.advance(availableDots: ["a"])
        let ring = try #require(engine.active(on: "a"))
        try engine.dismiss(ring.id, snooze: 300)
        let next = instant("2026-03-30T05:00:00Z")
        #expect(engine.snapshot.schedules.first?.next == next)
        let restored = ScheduleEngine(store: store, clock: { now })
        now += 299
        try restored.advance(availableDots: ["a"])
        #expect(restored.active(on: "a") == nil)
        now += 1
        try restored.advance(availableDots: ["a"])
        #expect(restored.active(on: "a")?.id == ring.id)
        try restored.dismiss(ring.id)
        try restored.setEnabled(false, id: alarm.id)
        #expect(restored.snapshot.schedules.first?.enabled == false)
        now = next + 1
        try restored.advance(availableDots: ["a"])
        #expect(restored.active(on: "a") == nil)
        try restored.setEnabled(true, id: alarm.id)
        #expect(restored.snapshot.schedules.first?.next == instant("2026-04-06T05:00:00Z"))
    }

    @Test func daylightSavingGapShiftsForwardAndOverlapOnlyRingsOnce() {
        let sunday = ScheduleRule.weekly(hour: 2, minute: 30, weekdays: [1])
        #expect(sunday.next(after: instant("2026-03-28T12:00:00Z"), in: paris) == instant("2026-03-29T01:30:00Z"))
        let first = instant("2026-10-25T00:30:00Z")
        #expect(sunday.next(after: instant("2026-10-24T12:00:00Z"), in: paris) == first)
        #expect(sunday.next(after: first, in: paris) == instant("2026-11-01T01:30:00Z"))
    }

    @Test func missedEventsExpireAndRecentWeeklyEventSurvivesLongDowntime() throws {
        let store = makeStore()
        defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        var now = instant("2026-03-01T12:00:00Z")
        let engine = ScheduleEngine(store: store, clock: { now })
        let expired = try engine.add(rule: .timer(seconds: 30), dotID: "a")
        let weekly = try engine.add(rule: .weekly(hour: 7, minute: 0, weekdays: [2]), dotID: "a", zone: utc)
        now = instant("2026-03-23T07:05:00Z")
        try engine.advance(availableDots: ["a"])
        #expect(!engine.snapshot.schedules.contains { $0.id == expired.id })
        #expect(engine.active(on: "a")?.scheduleID == weekly.id)
        #expect(engine.active(on: "a")?.due == instant("2026-03-23T07:00:00Z"))
        now += ScheduleEngine.ringDuration
        try engine.advance(availableDots: ["a"])
        #expect(engine.active(on: "a") == nil)
        now -= 6 * 60 // a backward clock adjustment must not replay it
        try engine.advance(availableDots: ["a"])
        #expect(engine.active(on: "a") == nil)
    }

    @Test func voiceSnoozesAndStopsOnlyTheOriginDotsActiveOccurrence() throws {
        let store = makeStore()
        defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        var now = instant("2026-03-20T12:00:00Z")
        let engine = ScheduleEngine(store: store, clock: { now })
        let voice = ScheduleVoice(engine: engine)
        let a = try engine.add(rule: .timer(seconds: 1), dotID: "a")
        let b = try engine.add(rule: .timer(seconds: 1), dotID: "b")
        now += 1
        try engine.advance(availableDots: ["a", "b"])
        let ring = try #require(engine.active(on: "a"))
        #expect(voice.reply(to: "reporte de dix minutes", on: "a", language: .fr, languageID: "fr-FR") != nil)
        #expect(engine.active(on: "a") == nil)
        #expect(engine.active(on: "b")?.scheduleID == b.id)
        #expect(engine.snapshot.occurrences.first { $0.id == ring.id }?.due == now + 600)
        #expect(voice.reply(to: "stop", on: "b", language: .en, languageID: "en-US") != nil)
        #expect(engine.active(on: "b") == nil)
        #expect(engine.snapshot.schedules.map(\.id) == [a.id])
        now += 600
        try engine.advance(availableDots: ["a", "b"])
        #expect(engine.active(on: "a")?.scheduleID == a.id)
    }

    @Test func invalidStorageIsNeverOverwritten() throws {
        let store = makeStore()
        defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = Data(#"{"version":99}"#.utf8)
        try original.write(to: store.url)
        let engine = ScheduleEngine(store: store)
        #expect(!engine.canEdit)
        #expect(engine.storageError != nil)
        #expect(throws: ScheduleError.self) {
            _ = try engine.add(rule: .timer(seconds: 5), dotID: "a")
        }
        #expect(try Data(contentsOf: store.url) == original)
    }

    @Test func frenchAlarmFollowUpAcceptsJustTheAnswerFromTheSameDot() throws {
        let store = makeStore()
        defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        let now = instant("2026-03-20T12:00:00Z")
        let engine = ScheduleEngine(store: store, clock: { now })
        let voice = ScheduleVoice(engine: engine)
        func say(_ text: String, on dot: String = "salon", followUp: Bool = false) -> String? {
            voice.reply(to: text, on: dot, language: .fr, languageID: "fr-FR", zone: paris, isFollowUp: followUp)
        }

        let prompt = say("met une alarme")
        #expect(prompt?.contains("demain à sept heures") == true)
        #expect(prompt?.contains("chaque lundi à sept heures pour le répéter toutes les semaines") == true)
        #expect(voice.awaitingAnswer(on: "salon", language: .fr))
        #expect(!voice.awaitingAnswer(on: "cuisine", language: .fr))
        #expect(say("demain à sept heures", on: "cuisine", followUp: true) == nil)
        #expect(say("je ne sais pas", followUp: true) == nil)
        #expect(voice.awaitingAnswer(on: "salon", language: .fr))
        #expect(engine.snapshot.schedules.isEmpty)
        #expect(say("demain à sept heures", followUp: true)?.contains("Alarme programmée") == true)
        let alarm = try #require(engine.snapshot.schedules.first)
        #expect(alarm.next == instant("2026-03-21T06:00:00Z"))
        #expect(alarm.dotID == "salon")
        #expect(!voice.awaitingAnswer(on: "salon", language: .fr))
    }

    @Test(arguments: ["vendredi à 8h", "8h"])
    func frenchWakeUpFollowUpAcceptsFridayWithOrWithoutRepeatingIt(answer: String) throws {
        let store = makeStore()
        defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        let now = instant("2026-12-01T10:00:00Z")
        let engine = ScheduleEngine(store: store, clock: { now })
        let voice = ScheduleVoice(engine: engine)
        func say(_ text: String, followUp: Bool = false) -> String? {
            voice.reply(to: text, on: "salon", language: .fr, languageID: "fr-FR", zone: paris, isFollowUp: followUp)
        }

        #expect(say("réveille moi vendredi") == "À quelle heure ?")
        #expect(engine.snapshot.schedules.isEmpty)
        #expect(say(answer, followUp: true)?.contains("Alarme programmée") == true)
        let alarm = try #require(engine.snapshot.schedules.first)
        #expect(alarm.rule == .once(instant("2026-12-04T07:00:00Z")))
        #expect(!voice.awaitingAnswer(on: "salon", language: .fr))
    }

    @Test func frenchWakeUpKeepsSpokenWeekdaysUntilItReceivesAnHour() throws {
        let store = makeStore()
        defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        let now = instant("2026-03-20T12:00:00Z")
        let engine = ScheduleEngine(store: store, clock: { now })
        let voice = ScheduleVoice(engine: engine)
        func say(_ text: String, on dot: String = "salon", followUp: Bool = false) -> String? {
            voice.reply(to: text, on: dot, language: .fr, languageID: "fr-FR", zone: paris, isFollowUp: followUp)
        }

        #expect(say("réveille-moi") != nil)
        #expect(say("Lundi mardi et jeudi.", followUp: true) == "À quelle heure ?")
        #expect(voice.awaitingAnswer(on: "salon", language: .fr))
        #expect(say("sept heures", on: "cuisine", followUp: true) == nil)
        #expect(engine.snapshot.schedules.isEmpty)
        #expect(say("sept heures", followUp: true)?.contains("Alarme programmée") == true)
        let alarm = try #require(engine.snapshot.schedules.first)
        #expect(alarm.rule == .weekly(hour: 7, minute: 0, weekdays: [2, 3, 5]))
        #expect(alarm.dotID == "salon")
        #expect(!voice.awaitingAnswer(on: "salon", language: .fr))

        #expect(say("réveille-moi à huit heures")?.contains("pour le répéter toutes les semaines") == true)
        #expect(say("lundi, mardi et jeudi", followUp: true)?.contains("Elle se répétera chaque semaine.") == true)
        #expect(engine.snapshot.schedules.last?.rule == .weekly(hour: 8, minute: 0, weekdays: [2, 3, 5]))
    }

    @Test func voiceListsStoredAlarmsAcrossDotsAndKeepsTheShortCommandLocal() throws {
        let store = makeStore()
        defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        let now = instant("2026-03-20T12:00:00Z")
        let engine = ScheduleEngine(store: store, clock: { now })
        let voice = ScheduleVoice(engine: engine)
        func say(_ text: String) throws -> String {
            try #require(voice.reply(to: text, on: "TESTDOT002U4", language: .fr, languageID: "fr-FR", zone: paris))
        }

        #expect(try say("Liste toutes mes alarmes.") == "Aucune alarme programmée sur tes Echo Dot.")
        let rule = ScheduleRule.weekly(hour: 7, minute: 0, weekdays: [2])
        let otherAlarm = try engine.add(rule: rule, dotID: "TESTDOT00M3V", name: "Réveil", zone: paris)
        try engine.setEnabled(false, id: otherAlarm.id)
        _ = try engine.add(rule: rule, dotID: "TESTDOT002U4", name: "Radio", zone: paris)
        _ = try engine.add(rule: .timer(seconds: 60), dotID: "Cuisine", name: "Thé", zone: paris)

        let all = try say("Liste toutes mes alarmes.")
        #expect(all.contains("Echo Dot 3 V. Réveil"))
        #expect(all.contains("désactivée"))
        #expect(all.contains("Echo Dot U 4. Radio"))
        #expect(!all.contains("TESTDOT"))
        #expect(!all.contains("Thé"))
        let local = try say("Liste mes alarmes.")
        #expect(local.contains("Radio"))
        #expect(!local.contains("Réveil"))
    }

    @Test func voiceClarifiesPerDotAndBulkDeleteIsLimitedToAlarms() throws {
        let store = makeStore()
        defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        var now = instant("2026-03-20T12:00:00Z")
        let engine = ScheduleEngine(store: store, clock: { now })
        let voice = ScheduleVoice(engine: engine)
        func say(_ text: String, dot: String = "a") -> String? {
            voice.reply(to: text, on: dot, language: .en, languageID: "en-US", zone: utc)
        }
        #expect(say("set a timer") != nil)
        #expect(say("five minutes", dot: "b") == nil)
        #expect(say("five minutes") != nil)
        #expect(say("set a timer for one minute named Tea") != nil)
        #expect(say("cancel the timer")?.contains("Which timer") == true)
        #expect(engine.snapshot.schedules.count == 2)
        #expect(say("two", dot: "b") == nil)
        #expect(say("two") != nil)
        #expect(engine.snapshot.schedules.count == 1)
        #expect(say("set an alarm for tomorrow") != nil)
        #expect(say("7 am") != nil)
        _ = try engine.add(rule: .once(now + 3600), dotID: "b")
        #expect(say("delete all my alarms") != nil)
        #expect(engine.snapshot.schedules.map(\.dotID) == ["a", "b"])
        #expect(engine.snapshot.schedules.first?.rule.isTimer == true)
        #expect(say("stop") == nil)
        #expect(say("set a timer") != nil)
        now += 36
        #expect(say("five minutes") == nil)
        #expect(engine.snapshot.schedules.count == 2)
    }
}
