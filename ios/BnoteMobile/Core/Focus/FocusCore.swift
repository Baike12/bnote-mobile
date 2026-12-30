import Foundation

/// Pure model of a focus stretch: one continuous session, no pause and no
/// break phase. The end time is an absolute timestamp, so a restart, a
/// suspended timer or a clock change never shifts the finish line.
struct FocusSession: Codable, Equatable, Identifiable, Sendable {
    enum Source: String, Codable, Sendable {
        case manual
        case scheduled
    }

    enum Outcome: String, Codable, Sendable {
        case completed
        case exited
    }

    let id: UUID
    var goal: String
    var startedAt: Date
    var endsAt: Date
    var endedAt: Date?
    var outcome: Outcome?
    var exitReason: String?
    var source: Source

    init(
        id: UUID = UUID(),
        goal: String,
        startedAt: Date,
        endsAt: Date,
        endedAt: Date? = nil,
        outcome: Outcome? = nil,
        exitReason: String? = nil,
        source: Source = .manual
    ) {
        self.id = id
        self.goal = goal
        self.startedAt = startedAt
        self.endsAt = endsAt
        self.endedAt = endedAt
        self.outcome = outcome
        self.exitReason = exitReason
        self.source = source
    }

    var isActive: Bool { outcome == nil }

    var plannedSeconds: TimeInterval {
        max(0, endsAt.timeIntervalSince(startedAt))
    }

    func remaining(now: Date) -> TimeInterval {
        max(0, endsAt.timeIntervalSince(now))
    }

    func isExpired(now: Date) -> Bool {
        now >= endsAt
    }

    /// Focus time actually spent: a completed stretch counts up to `endsAt`,
    /// an exited one up to the moment it was ended.
    func focusedSeconds(now: Date) -> TimeInterval {
        let end = endedAt ?? min(now, endsAt)
        return max(0, end.timeIntervalSince(startedAt))
    }
}

/// The focus plan: **focus by default, rest by exception**, the same shape as
/// the desktop app. One block is one local hour: the first 50 minutes focus,
/// the last 10 minutes are the break.
struct FocusPlan: Codable, Equatable, Sendable {
    var enabled: Bool
    /// Local date (`YYYY-MM-DD`) → hours that do **not** focus.
    var rest: [String: [Int]]

    init(enabled: Bool = false, rest: [String: [Int]] = [:]) {
        self.enabled = enabled
        self.rest = rest
    }
}

enum FocusPlanLimits {
    static let blockMinutes = 60
    static let focusMinutes = 50
    static let breakMinutes = blockMinutes - focusMinutes
    static let windowDays = 2
    /// The system's DeviceActivity monitor accepts a limited number of
    /// activities; the UI warns when the plan needs more.
    static let maxMonitoredBlocks = 20
}

struct FocusBlock: Equatable, Sendable {
    var dayKey: String
    var hour: Int
    var start: Date
    var end: Date
}

enum FocusPlanMath {
    static func pad2(_ value: Int) -> String {
        value < 10 ? "0\(value)" : "\(value)"
    }

    static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return "\(parts.year ?? 0)-\(pad2(parts.month ?? 0))-\(pad2(parts.day ?? 0))"
    }

    static func dayDate(_ key: String, calendar: Calendar = .current) -> Date? {
        let pieces = key.split(separator: "-")
        guard pieces.count == 3,
              let year = Int(pieces[0]),
              let month = Int(pieces[1]),
              let day = Int(pieces[2]),
              let date = calendar.date(from: DateComponents(year: year, month: month, day: day))
        else { return nil }
        return date
    }

    static func windowDays(now: Date, calendar: Calendar = .current) -> [String] {
        let today = calendar.startOfDay(for: now)
        return (0..<FocusPlanLimits.windowDays).compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: offset, to: today) else { return nil }
            return dayKey(date, calendar: calendar)
        }
    }

    /// Drop entries that cannot be addressed by the two-day grid any more.
    static func prune(_ plan: FocusPlan, now: Date, calendar: Calendar = .current) -> FocusPlan {
        let allowed = Set(windowDays(now: now, calendar: calendar))
        var rest: [String: [Int]] = [:]
        for (key, value) in plan.rest where allowed.contains(key) {
            let hours = Set(value.filter { $0 >= 0 && $0 < 24 })
            if !hours.isEmpty { rest[key] = hours.sorted() }
        }
        return FocusPlan(enabled: plan.enabled, rest: rest)
    }

    static func focusHours(dayKey: String, plan: FocusPlan) -> [Int] {
        let rest = Set(plan.rest[dayKey] ?? [])
        return (0..<24).filter { !rest.contains($0) }
    }

    static func restHours(dayKey: String, plan: FocusPlan) -> Set<Int> {
        Set(plan.rest[dayKey] ?? [])
    }

    static func block(dayKey: String, hour: Int, plan: FocusPlan, calendar: Calendar = .current) -> FocusBlock? {
        guard hour >= 0, hour < 24,
              !restHours(dayKey: dayKey, plan: plan).contains(hour),
              let day = dayDate(dayKey, calendar: calendar),
              let start = calendar.date(byAdding: .hour, value: hour, to: day)
        else { return nil }
        let end = start.addingTimeInterval(TimeInterval(FocusPlanLimits.focusMinutes * 60))
        return FocusBlock(dayKey: dayKey, hour: hour, start: start, end: end)
    }

    /// The block that contains `now`, or nil during a rest hour / the ten
    /// minute break at the end of an hour.
    static func activeBlock(plan: FocusPlan, now: Date, calendar: Calendar = .current) -> FocusBlock? {
        guard plan.enabled else { return nil }
        let key = dayKey(now, calendar: calendar)
        let hour = calendar.component(.hour, from: now)
        guard let block = block(dayKey: key, hour: hour, plan: plan, calendar: calendar),
              now >= block.start, now < block.end
        else { return nil }
        return block
    }

    /// Upcoming focus windows, in order, capped at `limit`. A window that is
    /// currently running is included with its original start.
    static func nextBlocks(
        plan: FocusPlan,
        from now: Date,
        days: Int = FocusPlanLimits.windowDays,
        limit: Int = FocusPlanLimits.maxMonitoredBlocks,
        calendar: Calendar = .current
    ) -> [FocusBlock] {
        guard limit > 0 else { return [] }
        let today = calendar.startOfDay(for: now)
        var result: [FocusBlock] = []
        for offset in 0..<max(1, days) {
            guard let day = calendar.date(byAdding: .day, value: offset, to: today) else { continue }
            let key = dayKey(day, calendar: calendar)
            for hour in focusHours(dayKey: key, plan: plan) {
                guard let block = block(dayKey: key, hour: hour, plan: plan, calendar: calendar),
                      block.end > now
                else { continue }
                result.append(block)
                if result.count >= limit { return result }
            }
        }
        return result
    }
}

enum FocusExitReason {
    static let minChars = 20

    /// Nil when the reason is acceptable; otherwise the Chinese reason shown
    /// next to the editor. Whitespace is not an argument, and a run of the same
    /// character is not a reason.
    static func validate(_ text: String) -> String? {
        let chars = Array(text.filter { !$0.isWhitespace })
        guard chars.count >= minChars else {
            return "理由至少 \(minChars) 个字，现在 \(chars.count) 个"
        }
        for index in 1..<chars.count where chars[index] == chars[index - 1] {
            return "理由里不能连续重复同一个字"
        }
        return nil
    }

    static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct FocusDay: Identifiable, Equatable, Sendable {
    var id: String
    var date: Date
    var minutes: Int
}

struct FocusSummary: Equatable, Sendable {
    var todayMinutes: Int
    var weekMinutes: Int
    var streakDays: Int
    var completedCount: Int
    var totalCount: Int
    var completionRate: Double
    var days: [FocusDay]
}

enum FocusStats {
    static let historyLimit = 500

    /// Finished sessions only: a running stretch is not history yet.
    static func ended(_ session: FocusSession, now: Date) -> (end: Date, outcome: FocusSession.Outcome?)? {
        if let endedAt = session.endedAt {
            return (endedAt, session.outcome)
        }
        guard session.isExpired(now: now) else { return nil }
        return (session.endsAt, .completed)
    }

    static func minutes(_ session: FocusSession, end: Date) -> Int {
        max(0, Int(end.timeIntervalSince(session.startedAt) / 60))
    }

    static func summarize(_ sessions: [FocusSession], now: Date, calendar: Calendar = .current) -> FocusSummary {
        let startOfToday = calendar.startOfDay(for: now)
        let weekStart = calendar.date(byAdding: .day, value: -6, to: startOfToday) ?? startOfToday
        let monthStart = calendar.date(byAdding: .day, value: -29, to: startOfToday) ?? startOfToday

        var todayMinutes = 0
        var weekMinutes = 0
        var completed = 0
        var total = 0
        var completedDays = Set<String>()
        var minutesByDay: [String: Int] = [:]

        for session in sessions {
            guard let finished = ended(session, now: now) else { continue }
            let spent = minutes(session, end: finished.end)
            let key = FocusPlanMath.dayKey(session.startedAt, calendar: calendar)
            minutesByDay[key, default: 0] += spent
            if session.startedAt >= startOfToday { todayMinutes += spent }
            if session.startedAt >= weekStart { weekMinutes += spent }
            if session.startedAt >= monthStart {
                total += 1
                if finished.outcome == .completed {
                    completed += 1
                    completedDays.insert(key)
                }
            }
        }

        var streak = 0
        var cursor = startOfToday
        if !completedDays.contains(FocusPlanMath.dayKey(cursor, calendar: calendar)) {
            cursor = calendar.date(byAdding: .day, value: -1, to: cursor) ?? cursor
        }
        while completedDays.contains(FocusPlanMath.dayKey(cursor, calendar: calendar)) {
            streak += 1
            guard let previous = calendar.date(byAdding: .day, value: -1, to: cursor) else { break }
            cursor = previous
        }

        let days = (0..<7).compactMap { index -> FocusDay? in
            guard let date = calendar.date(byAdding: .day, value: index - 6, to: startOfToday) else { return nil }
            let key = FocusPlanMath.dayKey(date, calendar: calendar)
            return FocusDay(id: key, date: date, minutes: minutesByDay[key] ?? 0)
        }

        return FocusSummary(
            todayMinutes: todayMinutes,
            weekMinutes: weekMinutes,
            streakDays: streak,
            completedCount: completed,
            totalCount: total,
            completionRate: total == 0 ? 0 : Double(completed) / Double(total),
            days: days
        )
    }
}

enum FocusShieldMode: String, Codable, CaseIterable, Sendable {
    case off
    case selected
    case everythingExceptAllowed
}
