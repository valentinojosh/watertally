// Standalone tests for Shared/SharedModels.swift. Run: tools/run-tests.sh
import Foundation

var failures = 0
func check(_ cond: Bool, _ msg: String, line: Int = #line) {
    if !cond { failures += 1; print("FAIL line \(line): \(msg)") }
}

// --- Volume formatting
check(Volume.string(8, metric: false) == "8 oz", "8 oz")
check(Volume.string(8.25, metric: false) == "8.3 oz" || Volume.string(8.25, metric: false) == "8.2 oz", "8.25 oz -> \(Volume.string(8.25, metric: false))")
check(Volume.string(8, metric: true) == "237 ml", "8oz in ml -> \(Volume.string(8, metric: true))")
check(Volume.number(Volume.fromDisplay(250, metric: true), metric: true) == "250", "250ml roundtrip")
check(Volume.number(displayValue: 64.0, metric: false) == "64", "64")

// --- Goal tolerance: 8 x 250 ml must meet 2000 ml
let goal = Volume.fromDisplay(2000, metric: true)
let total = (0..<8).reduce(0.0) { acc, _ in acc + Volume.fromDisplay(250, metric: true) }
check(Limits.isGoalMet(total: total, goal: goal), "8x250ml meets 2000ml goal")
check(!Limits.isGoalMet(total: 63, goal: 64), "63 < 64")

// --- Widget-written log (no syncedToHealthKit key) must decode
let widgetJSON = """
{"2026-09-21":[{"id":"6C2B1F0E-8E9A-4B54-9D4C-0F0E1A2B3C4D","fluidOunces":8,"timestamp":790000000,"buttonName":"Widget"}]}
""".data(using: .utf8)!
let decoded = try? JSONDecoder().decode([String: [WaterLog]].self, from: widgetJSON)
check(decoded?["2026-09-21"]?.first?.syncedToHealthKit == false, "widget log decodes without syncedToHealthKit")

// Legacy app-written log with all keys
let legacyJSON = """
{"2026-09-20":[{"id":"6C2B1F0E-8E9A-4B54-9D4C-0F0E1A2B3C4E","fluidOunces":16,"timestamp":790000000,"buttonName":"Bottle","syncedToHealthKit":true}]}
""".data(using: .utf8)!
check((try? JSONDecoder().decode([String: [WaterLog]].self, from: legacyJSON))?["2026-09-20"]?.first?.syncedToHealthKit == true, "legacy decodes")

// Legacy button (with old `size` key, missing keys) decodes
let buttonJSON = """
[{"id":"6C2B1F0E-8E9A-4B54-9D4C-0F0E1A2B3C4F","name":"Glass","fluidOunces":8,"order":0,"color":"#00A8CC","showAmount":true,"isCustom":false,"size":"half"}]
""".data(using: .utf8)!
check((try? JSONDecoder().decode([HydrationButton].self, from: buttonJSON))?.count == 1, "legacy button decodes")

// --- Lossy loading: one corrupt log doesn't drop the rest
let d = UserDefaults(suiteName: AppInfo.appGroup)!
d.removePersistentDomain(forName: AppInfo.appGroup)
let mixed = """
{"2026-09-20":[{"id":"6C2B1F0E-8E9A-4B54-9D4C-0F0E1A2B3C4E","fluidOunces":16,"timestamp":790000000,"buttonName":"Bottle"},{"broken":true}]}
""".data(using: .utf8)!
d.set(mixed, forKey: SharedStore.Key.logs)
check(SharedStore.loadLogs()?["2026-09-20"]?.count == 1, "lossy load keeps good entry")
d.set(Data("not json".utf8), forKey: SharedStore.Key.logs)
check(SharedStore.loadLogs() == nil, "unreadable -> nil")
check(d.data(forKey: SharedStore.Key.logsBackup) != nil, "unreadable data was backed up")
d.removePersistentDomain(forName: AppInfo.appGroup)

// --- History editing: the picker date is irrelevant, even across a DST boundary.
do {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    func date(_ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2024, month: 3, day: day,
                                           hour: hour, minute: minute, second: second))!
    }
    let entry = WaterLog(fluidOunces: 8, timestamp: date(10, 9, 15, 32), buttonName: "Glass",
                         syncedToHealthKit: true)
    func edit(_ hour: Int, _ minute: Int, ounces: Double = 8) -> WaterLog? {
        entry.edited(ounces: ounces, time: date(11, hour, minute), calendar: calendar)
    }
    check(edit(9, 15) == entry, "no-op preserves seconds and sync status")
    check(edit(9, 15, ounces: 12)?.timestamp == entry.timestamp, "amount edit preserves timestamp")
    check(edit(2, 30) == nil, "reject missing local time on spring-forward day")
    check(edit(0, 0)?.timestamp == date(10, 0, 0), "midnight stays on original day")
    let later = edit(23, 59)!
    check(later.timestamp == date(10, 23, 59) && !later.syncedToHealthKit, "new time needs sync")
    check(later.id == entry.id && later.buttonName == entry.buttonName && later.fluidOunces == 8,
          "time edit preserves identity, type and amount")
    let earlier = edit(1, 45, ounces: 12)!
    check(earlier.timestamp == date(10, 1, 45) && earlier.fluidOunces == 12, "combined edit")
    let key = DayKey.string(for: later.timestamp)
    SharedStore.saveLogs([key: [later]])
    check(SharedStore.loadLogs()?[key] == [later], "edited entry survives storage round trip")
    d.removePersistentDomain(forName: AppInfo.appGroup)

    let secondOneThirty = ISO8601DateFormatter().date(from: "2024-11-03T01:30:45-08:00")!
    let repeated = WaterLog(fluidOunces: 8, timestamp: secondOneThirty, buttonName: "Glass")
    check(repeated.edited(ounces: 8, time: date(11, 1, 30), calendar: calendar) == repeated,
          "unchanged repeated hour preserves the exact occurrence")
}

// --- Streaks
let cal = Calendar.current
let today = cal.startOfDay(for: Date())
func day(_ off: Int) -> String { DayKey.string(for: cal.date(byAdding: .day, value: -off, to: today)!) }
func log(_ oz: Double) -> [WaterLog] { [WaterLog(fluidOunces: oz, buttonName: "t")] }

var logs: [String: [WaterLog]] = [:]
// today incomplete (30), yesterday..3 days ago met, 4 days ago missed, 5..7 met
logs[day(0)] = log(30)
for o in 1...3 { logs[day(o)] = log(64) }
for o in 5...7 { logs[day(o)] = log(64) }
var r = StreakCalculator.compute(logs: logs, goal: 64)
check(r.current == 3, "current streak ignores incomplete today: got \(r.current)")
check(r.longest == 3, "longest = 3: got \(r.longest)")

logs[day(0)] = log(64)   // today complete
r = StreakCalculator.compute(logs: logs, goal: 64)
check(r.current == 4, "today complete extends streak: got \(r.current)")

logs[day(1)] = nil       // yesterday missed
r = StreakCalculator.compute(logs: logs, goal: 64)
check(r.current == 1, "yesterday missed: streak 1, got \(r.current)")

r = StreakCalculator.compute(logs: [:], goal: 64)
check(r.current == 0 && r.longest == 0, "empty")

// Longest run further back than current
var back: [String: [WaterLog]] = [:]
for o in 10...16 { back[day(o)] = log(64) }
r = StreakCalculator.compute(logs: back, goal: 64)
check(r.current == 0 && r.longest == 7, "longest 7 in the past: \(r)")

// --- Day key
check(DayKey.string(for: today).count == 10, "day key format")

// --- Review prompt timing
let rd = SharedStore.defaults
for k in ["review.firstLaunchDate", "review.lastPromptDate", "review.lastPromptVersion"] { rd.removeObject(forKey: k) }
var busy: [String: [WaterLog]] = [:]
for o in 0..<6 { busy[day(o)] = (0..<4).map { _ in WaterLog(fluidOunces: 8, buttonName: "t") } }   // 6 days, 24 entries
check(!ReviewPrompter.shouldAsk(logs: busy, version: "1.1 (4)"), "no prompt before first launch is recorded")
ReviewPrompter.recordLaunch(now: cal.date(byAdding: .day, value: -3, to: Date())!)
check(!ReviewPrompter.shouldAsk(logs: busy, version: "1.1 (4)"), "no prompt in the first week")
rd.set(cal.date(byAdding: .day, value: -10, to: Date())!.timeIntervalSince1970, forKey: "review.firstLaunchDate")
check(ReviewPrompter.shouldAsk(logs: busy, version: "1.1 (4)"), "prompt after a week of regular use")
check(!ReviewPrompter.shouldAsk(logs: [day(0): log(8)], version: "1.1 (4)"), "no prompt for light use")
ReviewPrompter.recordPrompt(version: "1.1 (4)")
check(!ReviewPrompter.shouldAsk(logs: busy, version: "1.1 (4)"), "only once per version")
check(!ReviewPrompter.shouldAsk(logs: busy, version: "1.2 (5)"), "not again within 120 days")
rd.set(cal.date(byAdding: .day, value: -130, to: Date())!.timeIntervalSince1970, forKey: "review.lastPromptDate")
check(ReviewPrompter.shouldAsk(logs: busy, version: "1.2 (5)"), "new version after 120 days may ask again")
for k in ["review.firstLaunchDate", "review.lastPromptDate", "review.lastPromptVersion"] { rd.removeObject(forKey: k) }

print(failures == 0 ? "ALL TESTS PASSED" : "\(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
