import Foundation

enum StatisticsRange: String, CaseIterable, Identifiable {
    case week = "Last 7 days", month = "Last 4 weeks", year = "Last 12 months"
    var id: String { rawValue }

    func buckets(now: Date, calendar: Calendar = .current) -> [StatisticsBucket] {
        let today = calendar.startOfDay(for: now)
        switch self {
        case .week, .month:
            let count = self == .week ? 7 : 28
            var bucketCalendar = calendar
            if self == .month { bucketCalendar.firstWeekday = 2 }
            let rangeStart: Date
            if self == .month {
                let currentWeekStart = bucketCalendar.dateInterval(of: .weekOfYear, for: today)?.start ?? today
                rangeStart = bucketCalendar.date(byAdding: .day, value: -(count - 7), to: currentWeekStart)!
            } else {
                rangeStart = bucketCalendar.date(byAdding: .day, value: -(count - 1), to: today)!
            }
            return (0..<count).map { index in
                let start = bucketCalendar.date(byAdding: .day, value: index, to: rangeStart)!
                let stop = bucketCalendar.date(byAdding: .day, value: 1, to: start)!
                let label = start.formatted(.dateTime.weekday(.abbreviated))
                return StatisticsBucket(start: start, end: stop, label: label)
            }
        case .year:
            let currentMonth = calendar.date(from: calendar.dateComponents([.year, .month], from: today))!
            return (0..<12).map { index in
                let start = calendar.date(byAdding: .month, value: index - 11, to: currentMonth)!
                let end = calendar.date(byAdding: .month, value: 1, to: start)!
                return StatisticsBucket(start: start, end: end, label: start.formatted(.dateTime.month(.abbreviated)))
            }
        }
    }
}
struct StatisticsBucket: Identifiable {
    let start: Date
    let end: Date
    let label: String
    var id: Date { start }
    var detail: String {
        let lastDay = Calendar.current.date(byAdding: .day, value: -1, to: end)!
        let first = start.formatted(date: .abbreviated, time: .omitted)
        return Calendar.current.isDate(start, inSameDayAs: lastDay) ? first : first + " – " + lastDay.formatted(date: .abbreviated, time: .omitted)
    }
}
struct StatisticsSummary {
    let total: TimeInterval
    let days: Int
    let activeDays: Int
    let blocks: Int
    let longestBlock: TimeInterval

    init(sessions: [Session], from start: Date, to end: Date, now: Date, calendar: Calendar = .current,
         knownActiveDays: Int? = nil) {
        let today = calendar.startOfDay(for: now)
        days = max(1, (calendar.dateComponents([.day], from: calendar.startOfDay(for: start), to: today).day ?? 0) + 1)
        var total: TimeInterval = 0
        var activeDays = Set<Date>()
        var lastDay: DateInterval?
        var blocks = 0
        var longest: TimeInterval = 0
        for session in sessions {
            let stop = session.end(at: now)
            let overlapStart = max(start, session.start)
            let overlapEnd = min(end, stop)
            let seconds = overlapEnd.timeIntervalSince(overlapStart)
            guard seconds > 0 else { continue }
            total += seconds
            blocks += 1
            longest = max(longest, seconds)
            if knownActiveDays != nil { continue }
            // Most adjacent sessions share a day. Only ask Calendar for new boundaries
            // on a day change, including when a block spans midnight.
            if let lastDay, overlapStart >= lastDay.start, overlapEnd <= lastDay.end { continue }
            var cursor = overlapStart
            while cursor < overlapEnd {
                guard let day = calendar.dateInterval(of: .day, for: cursor), day.end > cursor else { break }
                activeDays.insert(day.start)
                lastDay = day
                cursor = day.end
            }
        }
        self.total = total
        self.activeDays = knownActiveDays ?? activeDays.count
        self.blocks = blocks
        self.longestBlock = longest
    }
}

/// The chart, sidebar and summary share the sessions in the selected date range.
struct StatisticsReport {
    struct Period: Identifiable {
        let bucket: StatisticsBucket
        var totals: [String: TimeInterval] = [:]
        var entries: [Session] = []
        var id: Date { bucket.id }
        var total: TimeInterval { totals.values.reduce(0, +) }
    }

    let groups: [String]
    let sessions: [Session]
    let hasOpenSession: Bool
    let periods: [Period]
    var first: StatisticsBucket { periods[0].bucket }
    var last: StatisticsBucket { periods[periods.count - 1].bucket }
    let totals: [String: TimeInterval]
    let summary: StatisticsSummary

    init(sessions: [Session], groups: [String], range: StatisticsRange, now: Date, calendar: Calendar = .current) {
        let buckets = range.buckets(now: now, calendar: calendar)
        let start = buckets[0].start, end = buckets[buckets.count - 1].end
        var periods = buckets.map { Period(bucket: $0) }
        var totals: [String: TimeInterval] = [:]
        var names = GroupNames(groups)
        var visible: [Session] = []
        var hasOpenSession = false
        var bucketIndex = buckets.count - 1
        for session in sessions {
            if session.actualEnd == nil { hasOpenSession = true }
            let stop = session.end(at: now)
            guard stop > start, session.start < end else { continue }
            visible.append(session)
            let group = names.resolve(session.name)
            // Adjacent sessions usually share a bucket. Imported histories can be unordered.
            while bucketIndex > 0 && session.start < buckets[bucketIndex].start { bucketIndex -= 1 }
            while session.start >= buckets[bucketIndex].end { bucketIndex += 1 }
            var index = bucketIndex
            // Use calendar boundaries, including short and long days at daylight saving changes.
            while index < buckets.count && buckets[index].start < stop {
                let bucket = buckets[index]
                if range == .week { periods[index].entries.append(session) }
                let seconds = min(stop, bucket.end).timeIntervalSince(max(session.start, bucket.start))
                if seconds > 0 {
                    periods[index].totals[group, default: 0] += seconds
                    totals[group, default: 0] += seconds
                }
                index += 1
            }
        }
        if range == .week {
            for i in periods.indices { periods[i].entries.sort { $0.start < $1.start } }
        }
        self.groups = groups
        self.hasOpenSession = hasOpenSession
        visible.sort { $0.start > $1.start }
        self.sessions = visible
        self.periods = periods
        self.totals = totals
        // Week and month charts already have one bucket per local day.
        let activeDays = range == .year ? nil : periods.filter { !$0.totals.isEmpty }.count
        summary = StatisticsSummary(sessions: visible, from: start, to: end, now: now,
                                    calendar: calendar, knownActiveDays: activeDays)
    }

    static func allTimeTotals(sessions: [Session], groups: [String], now: Date) -> [String: TimeInterval] {
        var names = GroupNames(groups)
        var totals: [String: TimeInterval] = [:]
        for session in sessions {
            let stop = session.end(at: now)
            totals[names.resolve(session.name), default: 0] += max(0, stop.timeIntervalSince(session.start))
        }
        return totals
    }

    static func selfTest() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Toronto")!
        let midnight = calendar.date(from: DateComponents(year: 2026, month: 3, day: 8))!
        let next = calendar.date(byAdding: .day, value: 1, to: midnight)!
        let now = next.addingTimeInterval(1800)
        let groups = ["Café", "Focus session"]
        let across = Session(name: "CAFE", start: midnight.addingTimeInterval(-60),
                             plannedEnd: next, actualEnd: next)
        let active = Session(name: "Café", start: next, plannedEnd: now.addingTimeInterval(600))
        let early = Session(name: "", start: midnight.addingTimeInterval(-180),
                            plannedEnd: midnight, actualEnd: midnight.addingTimeInterval(-60))
        let old = Session(name: "cafe", start: .distantPast, plannedEnd: .distantPast,
                          actualEnd: Date.distantPast.addingTimeInterval(100))
        let sessions = [active, across, early, old]
        let week = StatisticsReport(sessions: sessions, groups: groups, range: .week, now: now, calendar: calendar)
        precondition(week.periods[4].entries.map(\.id) == [early.id, across.id])
        precondition(week.periods[5].total == 23 * 3600 && week.periods[6].total == 1800)
        precondition(week.periods[6].entries.map(\.id) == [active.id])
        precondition(week.totals == ["Café": 23 * 3600 + 1860, "Focus session": 120])
        precondition(week.summary.activeDays == 3 && week.summary.blocks == 3)
        precondition(week.summary.total == week.totals.values.reduce(0, +))
        let all = allTimeTotals(sessions: sessions, groups: groups, now: now)
        precondition(all["Café"] == week.totals["Café"]! + 100)
        for range in [StatisticsRange.month, .year] {
            let report = StatisticsReport(sessions: sessions, groups: groups, range: range, now: now, calendar: calendar)
            precondition(report.periods.allSatisfy { $0.entries.isEmpty })
            precondition(report.totals == week.totals && report.summary.activeDays == 3)
        }
    }

    /// Resolve case and accent variants once per distinct spelling, preserving the displayed name.
    private struct GroupNames {
        let groups: [String]
        var resolved: [String: String] = [:]

        init(_ groups: [String]) {
            self.groups = groups
            for group in groups { resolved[group] = group }
        }

        mutating func resolve(_ name: String) -> String {
            if let known = resolved[name] { return known }
            let group = groups.first { sameGroup($0, name) } ?? "Focus session"
            resolved[name] = group
            return group
        }
    }
}
