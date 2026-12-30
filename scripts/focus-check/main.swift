import Foundation

// Toolchain-free checks for the pure focus model. Run with:
//   swiftc ios/BnoteMobile/Core/Focus/FocusCore.swift scripts/focus-check/main.swift -o /tmp/focus-check
//   /tmp/focus-check

var failures = 0

func expect(_ condition: Bool, _ message: String) {
    if !condition {
        failures += 1
        print("FAIL: \(message)")
    }
}

var calendar = Calendar(identifier: .gregorian)
calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600) ?? .current

// Exit reason: 20 non-whitespace characters, no run of the same character.
expect(FocusExitReason.validate("太短了") != nil, "short reason must fail")
expect(FocusExitReason.validate(String(repeating: "啊", count: 30)) != nil, "repeated run must fail")
expect(FocusExitReason.validate("这是一个足够长的退出理由用来测试规则没有问题") == nil, "valid reason must pass")
expect(FocusExitReason.validate("  一二三四五六七八九十一二三四五六七八九十  ") == nil, "whitespace must not count")
expect(FocusExitReason.validate("一二三四五六七八九十一二三四五六七八九") != nil, "19 characters must fail")

// Plan: focus by default, rest by exception, 50 + 10 minutes.
let day = calendar.date(from: DateComponents(year: 2026, month: 3, day: 2)) ?? Date()
let key = FocusPlanMath.dayKey(day, calendar: calendar)
let plan = FocusPlan(enabled: true, rest: [key: [9]])
expect(FocusPlanMath.block(dayKey: key, hour: 9, plan: plan, calendar: calendar) == nil, "rest hour has no block")
let block = FocusPlanMath.block(dayKey: key, hour: 10, plan: plan, calendar: calendar)
expect(block?.end.timeIntervalSince(block?.start ?? .distantPast) == 50 * 60, "a block is 50 minutes")

let at831 = calendar.date(bySettingHour: 8, minute: 31, second: 0, of: day) ?? Date()
let at855 = calendar.date(bySettingHour: 8, minute: 55, second: 0, of: day) ?? Date()
expect(FocusPlanMath.activeBlock(plan: plan, now: at831, calendar: calendar)?.hour == 8, "8:31 is inside block 8")
expect(FocusPlanMath.activeBlock(plan: plan, now: at855, calendar: calendar) == nil, "8:55 is the break")

let next = FocusPlanMath.nextBlocks(plan: plan, from: at831, days: 1, limit: 3, calendar: calendar)
expect(next.map(\.hour) == [8, 10, 11], "next blocks skip rest, got \(next.map(\.hour))")

// Stats: completed and exited stretches both count minutes; only completed
// stretches extend the streak.
let now = calendar.date(from: DateComponents(year: 2026, month: 3, day: 2, hour: 18)) ?? Date()
let yesterday = calendar.date(byAdding: .day, value: -1, to: now) ?? now
func date(_ day: Date, _ hour: Int, _ minute: Int) -> Date {
    calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day) ?? day
}
let sessions = [
    FocusSession(
        goal: "昨天",
        startedAt: date(yesterday, 9, 0),
        endsAt: date(yesterday, 9, 25),
        endedAt: date(yesterday, 9, 25),
        outcome: .completed
    ),
    FocusSession(
        goal: "今天",
        startedAt: date(now, 10, 0),
        endsAt: date(now, 10, 45),
        endedAt: date(now, 10, 45),
        outcome: .completed
    ),
    FocusSession(
        goal: "退出",
        startedAt: date(now, 11, 0),
        endsAt: date(now, 11, 25),
        endedAt: date(now, 11, 10),
        outcome: .exited
    )
]
let summary = FocusStats.summarize(sessions, now: now, calendar: calendar)
expect(summary.todayMinutes == 55, "today minutes: \(summary.todayMinutes)")
expect(summary.weekMinutes == 80, "week minutes: \(summary.weekMinutes)")
expect(summary.completedCount == 2, "completed count: \(summary.completedCount)")
expect(summary.totalCount == 3, "total count: \(summary.totalCount)")
expect(summary.streakDays == 2, "streak: \(summary.streakDays)")
expect(summary.days.count == 7, "seven chart days")
expect(abs(summary.completionRate - 2.0 / 3.0) < 0.0001, "completion rate")

// Pruning drops days the two-row grid can no longer address.
let old = FocusPlan(enabled: true, rest: ["2000-01-01": [1], key: [9]])
let pruned = FocusPlanMath.prune(old, now: now, calendar: calendar)
expect(pruned.rest[key] == [9], "today's rest survives")
expect(pruned.rest["2000-01-01"] == nil, "old rest is dropped")

if failures > 0 {
    print("focus-check: \(failures) failure(s)")
    exit(1)
}
print("focus-check: ok")
