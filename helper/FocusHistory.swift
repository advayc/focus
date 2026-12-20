import SwiftUI

/// Build the chart and weekly calendar together. Only a visible week needs sorted session rows.
struct StatisticsReport {
    struct Period: Identifiable {
        let bucket: StatisticsBucket
        var totals: [String: TimeInterval] = [:]
        var entries: [Session] = []
        var id: Date { bucket.id }
        var total: TimeInterval { totals.values.reduce(0, +) }
    }

    let periods: [Period]
    let totals: [String: TimeInterval]
    let summary: StatisticsSummary

    init(sessions: [Session], groups: [String], range: StatisticsRange, now: Date, calendar: Calendar = .current) {
        let buckets = range.buckets(now: now, calendar: calendar)
        let start = buckets[0].start, end = buckets[buckets.count - 1].end
        var periods = buckets.map { Period(bucket: $0) }
        var totals: [String: TimeInterval] = [:]
        var names = GroupNames(groups)
        for session in sessions {
            let stop = session.actualEnd ?? min(now, session.plannedEnd)
            guard stop > start, session.start < end,
                  var index = buckets.firstIndex(where: { session.start < $0.end }) else { continue }
            let group = names.resolve(session.name)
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
        self.periods = periods
        self.totals = totals
        summary = StatisticsSummary(sessions: sessions, from: start, to: end, now: now, calendar: calendar)
    }

    static func allTimeTotals(sessions: [Session], groups: [String], now: Date) -> [String: TimeInterval] {
        var names = GroupNames(groups)
        var totals: [String: TimeInterval] = [:]
        for session in sessions {
            let stop = session.actualEnd ?? min(now, session.plannedEnd)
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

struct FocusHistory: View {
    @ObservedObject var store: Store
    let isDemo: Bool
    let now: Date
    let editGroup: (String) -> Void
    let deleteGroup: (String) -> Void
    @Binding var range: StatisticsRange
    @Binding var selected: Date?
    @Binding var groupFilter: String?
    @State private var showAllSessions = false
    @State private var selectedWeek: Date?
    @State private var calendarError: String?
    @State private var openingEvent = false
    @State private var showWeeklySidebar = true
    @State private var weeklySidebar = WeeklySidebar.sessions

    private enum WeeklySidebar: String, CaseIterable { case sessions = "Sessions", groups = "Groups" }
    @Environment(\.dashboardZoom) private var dashboardZoom

    private typealias Period = StatisticsReport.Period

    private func end(_ session: Session) -> Date {
        session.actualEnd ?? min(now, session.plannedEnd)
    }

    private func name(_ session: Session) -> String {
        session.name.isEmpty ? "Focus session" : session.name
    }

    private func color(for group: String) -> Color {
        group == "Focus session" ? .secondary : store.displayColor(group)
    }

    var body: some View {
        let groups = store.groups() + ["Focus session"]
        let report = StatisticsReport(sessions: store.sessions, groups: groups, range: range, now: now)
        let periods = report.periods
        let inspected = periods.first { $0.id == selected }
        weeklyView(summary: report.summary, first: periods[0].bucket, last: periods[periods.count - 1].bucket,
                   periods: periods, inspected: inspected, groups: groups, totals: report.totals)
        .onChange(of: range) { _ in selected = nil; selectedWeek = nil; groupFilter = nil; showAllSessions = false }
        .alert("Calendar", isPresented: Binding(get: { calendarError != nil }, set: { if !$0 { calendarError = nil } })) {
            Button("OK") { calendarError = nil }
        } message: { Text(calendarError ?? "") }
    }

    private func weeklyView(summary: StatisticsSummary, first: StatisticsBucket, last: StatisticsBucket,
                            periods: [Period], inspected: Period?, groups: [String], totals: [String: Double]) -> some View {
        let timeline = VStack(alignment: .leading, spacing: 14) {
            heading(summary: summary, first: first, last: last)
            if !totals.isEmpty { legend(totals, groups: groups) }
            if range == .week {
                weekCalendar(periods)
            } else if range == .month {
                activityGrid(periods, groups: groups)
            } else {
                barChart(periods, groups: groups)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)

        return GeometryReader { geometry in
            if showWeeklySidebar && geometry.size.width >= 880 {
                HStack(spacing: 0) {
                    ScrollView { timeline }
                    Divider()
                    ScrollView { weeklyDetails(inspected, first: first, last: last, groups: groups) }
                        .frame(width: 310)
                        .background(Color(nsColor: .controlBackgroundColor))
                }
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        timeline
                        if showWeeklySidebar {
                            Divider()
                            weeklyDetails(inspected, first: first, last: last, groups: groups)
                                .background(Color(nsColor: .controlBackgroundColor))
                        }
                    }
                }
            }
        }
    }

    private func weeklyDetails(_ inspected: Period?, first: StatisticsBucket, last: StatisticsBucket, groups: [String]) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Picker("Sidebar content", selection: $weeklySidebar) {
                ForEach(WeeklySidebar.allCases, id: \.self) { section in
                    Text(section.rawValue).tag(section)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if weeklySidebar == .sessions {
                sessionList(inspected, first: first, last: last)
            } else {
                groupTotals(groups: groups)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func weekCalendar(_ periods: [Period]) -> some View {
        ViewThatFits(in: .horizontal) {
            calendarColumns(periods)
            ScrollView(.horizontal) { calendarColumns(periods) }
        }
    }

    private func calendarColumns(_ periods: [Period]) -> some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(periods) { period in
                let entries = groupFilter.map { group in
                    period.entries.filter { sameGroup(name($0), group) }
                } ?? period.entries
                let isToday = Calendar.current.isDate(period.id, inSameDayAs: now)
                let isSelected = selected == period.id
                VStack(alignment: .leading, spacing: 5) {
                    Button {
                        select(period)
                        weeklySidebar = .sessions
                        showWeeklySidebar = true
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(period.bucket.label).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                            Text(period.id.formatted(.dateTime.day()))
                                .font(.title2.weight(.semibold)).monospacedDigit()
                                .foregroundStyle(isToday ? Color.white : (isSelected ? Color.accentColor : Color.primary))
                                .frame(width: 32, height: 32)
                                .background {
                                    if isToday { Circle().fill(Color.accentColor) }
                                }
                            Text(durationText(displayedTotal(period)))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .buttonHover()
                    .accessibilityLabel((isToday ? "Today, " : "") + period.bucket.detail + ", " + durationText(displayedTotal(period)))
                    .accessibilityAddTraits(isSelected ? .isSelected : [])

                    Divider().padding(.vertical, 4)
                    ForEach(entries) { session in
                        let start = max(session.start, period.bucket.start)
                        let stop = min(end(session), period.bucket.end)
                        let tint = color(for: name(session))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(name(session)).font(.caption.weight(.semibold)).lineLimit(2)
                            Text("\(session.start.formatted(.dateTime.hour().minute())) – \(end(session).formatted(.dateTime.hour().minute()))")
                                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                            Text(durationText(max(0, end(session).timeIntervalSince(session.start))))
                                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        .padding(7)
                        .frame(maxWidth: .infinity, minHeight: max(44, CGFloat(stop.timeIntervalSince(start) / 60) * 0.65), alignment: .topLeading)
                        .background(tint.opacity(0.17), in: RoundedRectangle(cornerRadius: 7))
                        .help(name(session) + " · " + durationText(stop.timeIntervalSince(start)))
                    }
                }
                .padding(8)
                .frame(minWidth: 80, maxWidth: .infinity, minHeight: 250, alignment: .topLeading)
                .background(isSelected ? Color.accentColor.opacity(0.09) : Color.clear)
                .overlay(alignment: .trailing) {
                    if period.id != periods.last?.id {
                        Rectangle().fill(.primary.opacity(0.11)).frame(width: 1)
                    }
                }
            }
        }
        .frame(minWidth: 560)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.12)) }
    }

    private func overviewCard(summary: StatisticsSummary, first: StatisticsBucket, last: StatisticsBucket, periods: [Period], groups: [String], totals: [String: Double]) -> some View {
        panel {
            VStack(alignment: .leading, spacing: 18) {
                heading(summary: summary, first: first, last: last)
                if range == .month {
                    activityGrid(periods, groups: groups)
                } else {
                    barChart(periods, groups: groups)
                }
                if !totals.isEmpty { legend(totals, groups: groups) }
            }
        }
    }

    private func panel<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            }
    }

    private func heading(summary: StatisticsSummary, first: StatisticsBucket, last: StatisticsBucket) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(range == .week ? "Weekly focus" : "Focus over time").font(.title.weight(.semibold))
                    Text(isDemo ? "Example data" : dateSpan(first.start, min(now, last.end)))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Picker("Time range", selection: $range) {
                    ForEach(StatisticsRange.allCases) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden().frame(width: 150).accessibilityLabel("Time range")
                Button { showWeeklySidebar.toggle() } label: {
                        Image(systemName: "sidebar.right")
                    }
                    .accessibilityLabel(showWeeklySidebar ? "Hide sidebar" : "Show sidebar")
                    .help(showWeeklySidebar ? "Hide sidebar" : "Show sidebar")
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    metric("Focused", durationText(summary.total))
                    metric("Daily average", durationText(summary.total / Double(summary.days)))
                    metric("Active days", "\(summary.activeDays) / \(summary.days)")
                    metric("Blocks", "\(summary.blocks)")
                    metric("Longest block", durationText(summary.longestBlock))
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 3), alignment: .leading, spacing: 10) {
                    metric("Focused", durationText(summary.total))
                    metric("Daily average", durationText(summary.total / Double(summary.days)))
                    metric("Active days", "\(summary.activeDays) / \(summary.days)")
                    metric("Blocks", "\(summary.blocks)")
                    metric("Longest block", durationText(summary.longestBlock))
                }
            }
        }
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value).font(.title3.weight(.semibold)).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func dateSpan(_ start: Date, _ end: Date) -> String {
        start.formatted(date: .abbreviated, time: .omitted) + " – " + end.formatted(date: .abbreviated, time: .omitted)
    }

    private func barChart(_ periods: [Period], groups: [String]) -> some View {
        let largest = periods.map(\.total).max() ?? 0
        let tickUnit: Double = largest > 10800 ? 3600 : 900
        let step = max(tickUnit, ceil(largest / (3 * tickUnit)) * tickUnit)
        let scale = step * 3
        let chartHeight: CGFloat = range == .week ? 164 : 146
        return HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .trailing, spacing: 0) {
                ForEach((0...3).reversed(), id: \.self) { tick in
                    Text(tick == 0 ? "0" : durationText(Double(tick) * step))
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    if tick != 0 { Spacer(minLength: 0) }
                }
            }
            .frame(width: 56, height: chartHeight + 11, alignment: .trailing)
            .accessibilityHidden(true)
            VStack(spacing: 4) {
                ZStack(alignment: .bottom) {
                    VStack {
                        ForEach(0...3, id: \.self) { tick in
                            Rectangle().fill(Color.primary.opacity(tick == 3 ? 0.14 : 0.065)).frame(height: 1)
                            if tick != 3 { Spacer(minLength: 0) }
                        }
                    }
                    .padding(.bottom, 1)
                    .accessibilityHidden(true)
                    HStack(alignment: .bottom, spacing: 4) {
                        ForEach(periods) { period in
                            barColumn(period, groups: groups, scale: scale, height: chartHeight)
                        }
                    }
                }
                .frame(height: chartHeight + 6)
                HStack(spacing: 4) {
                    ForEach(periods) { period in
                        VStack(spacing: 4) {
                            Text(period.bucket.label).font(.caption.weight(.medium)).lineLimit(1)
                            if range == .week {
                                Text(period.id.formatted(.dateTime.day()))
                                    .font(.caption2.monospacedDigit())
                            }
                        }
                            .foregroundStyle(selected == period.id ? Color.accentColor : Color.secondary)
                            .frame(maxWidth: .infinity)
                    }
                }
                .accessibilityHidden(true)
            }
        }
        .padding(12)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func barColumn(_ period: Period, groups: [String], scale: Double, height: CGFloat) -> some View {
        let highlighted = selected == period.id
        return Button { select(period) } label: {
            VStack(spacing: 0) {
                Text(period.total > 0 ? durationText(period.total) : "0m")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(highlighted ? Color.primary : Color.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                barSegments(period, groups: groups, scale: scale, height: height)
            }
            .frame(maxWidth: range == .week ? 54 : 43)
            .padding(.horizontal, 4)
            .padding(.bottom, 1)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(highlighted ? Color.accentColor.opacity(0.11) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .buttonHover()
        .help(period.bucket.detail + " · " + durationText(period.total))
        .accessibilityLabel(period.bucket.detail + ", " + durationText(period.total))
        .accessibilityAddTraits(highlighted ? .isSelected : [])
    }

    @ViewBuilder private func barSegments(_ period: Period, groups: [String], scale: Double, height: CGFloat) -> some View {
        if period.total == 0 {
            Capsule().fill(Color.secondary.opacity(0.22)).frame(height: 2)
        } else {
            let active: [(group: String, seconds: Double)] = groups.compactMap { group in
                guard let seconds = period.totals[group], seconds > 0 else { return nil }
                return (group, seconds)
            }
            VStack(spacing: 0) {
                ForEach(active, id: \.group) { item in
                    let dimmed = groupFilter != nil && groupFilter != item.group
                    let tint = color(for: item.group)
                    Rectangle()
                        .fill(tint.opacity(dimmed ? 0.18 : 0.82))
                        .frame(height: CGFloat(item.seconds / scale) * height)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
    }

    private func activityGrid(_ periods: [Period], groups: [String]) -> some View {
        let weeks = stride(from: 0, to: periods.count, by: 7).map { start in
            Array(periods[start..<min(start + 7, periods.count)])
        }
        let selectedDays = weeks.first { $0.first?.id == selectedWeek } ?? []
        let visibleWeeks = selectedWeek == nil ? weeks : [selectedDays]
        return VStack(alignment: .leading, spacing: 9) {
            if selectedWeek != nil {
                HStack(spacing: 8) {
                    Button {
                        selectedWeek = nil
                        selected = nil
                    } label: {
                        Label("All 4 weeks", systemImage: "chevron.left")
                    }
                    .buttonStyle(.plain)
                    .buttonHover()
                    Spacer()
                    if let first = selectedDays.first, let last = selectedDays.last {
                        Text(dateSpan(first.bucket.start, last.bucket.start))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.bottom, 2)
            }
            if let week = visibleWeeks.first, !week.isEmpty {
                if selectedWeek != nil {
                    barChart(week, groups: groups)
                } else {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 7), count: 7), spacing: 7) {
                        ForEach(week) { period in
                            Text(period.bucket.label)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                    }
                    ForEach(Array(weeks.enumerated()), id: \.offset) { _, week in
                        VStack(alignment: .leading, spacing: 6) {
                            if let first = week.first, let last = week.last {
                                Button {
                                    selectedWeek = first.id
                                    weeklySidebar = .sessions
                                    showWeeklySidebar = true
                                    selected = nil
                                    showAllSessions = false
                                } label: {
                                    HStack(spacing: 6) {
                                        Text("Week · \(dateSpan(first.bucket.start, last.bucket.start))")
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                    }
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .buttonHover()
                                .accessibilityLabel("Show seven-day chart for week \(first.bucket.start.formatted(date: .abbreviated, time: .omitted))")
                            }
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 7), count: 7), spacing: 7) {
                                ForEach(week) { period in activityDay(period) }
                            }
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func activityDay(_ period: Period) -> some View {
        let total = displayedTotal(period)
        let visibleTotals = groupFilter.map { group in
            period.totals[group].map { [(group: group, seconds: $0)] } ?? []
        } ?? period.totals.compactMap { group, seconds in
            seconds > 0 ? (group: group, seconds: seconds) : nil
        }
        let orderedTotals = visibleTotals.sorted { $0.seconds > $1.seconds }
        let dominant = orderedTotals.first?.group
        let highlighted = selected == period.id
        let shape = RoundedRectangle(cornerRadius: 7)
        let borderColor = highlighted ? Color.accentColor : Color.clear
        return Button { select(period) } label: {
            VStack(spacing: 3) {
                Text(period.bucket.start.formatted(.dateTime.day()))
                    .font(.system(size: 13, weight: .semibold)).monospacedDigit()
                Text(total > 0 ? durationText(total) : "–")
                    .font(.caption2).lineLimit(1).monospacedDigit()
                GeometryReader { geometry in
                    HStack(spacing: 2) {
                        ForEach(orderedTotals, id: \.group) { item in
                            Capsule()
                                .fill(color(for: item.group))
                                .frame(width: max(2, (geometry.size.width - CGFloat(max(0, orderedTotals.count - 1) * 2)) * item.seconds / max(total, 1)))
                        }
                    }
                }
                .frame(height: 4)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(dominant.map { color(for: $0).opacity(0.24) } ?? Color.primary.opacity(0.045), in: shape)
            .overlay(alignment: .leading) {
                if let dominant {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(color(for: dominant))
                        .frame(width: 3)
                        .padding(.vertical, 5)
                }
            }
            .overlay { shape.strokeBorder(borderColor, lineWidth: 2) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .buttonHover()
        .help(period.bucket.detail + " · " + durationText(total))
        .accessibilityLabel(period.bucket.detail + ", " + durationText(total))
        .accessibilityAddTraits(highlighted ? .isSelected : [])
    }

    private func displayedTotal(_ period: Period) -> Double {
        groupFilter.map { period.totals[$0] ?? 0 } ?? period.total
    }

    private func select(_ period: Period) {
        selected = selected == period.id ? nil : period.id
        weeklySidebar = .sessions
        showWeeklySidebar = true
        showAllSessions = false
    }

    private func legend(_ totals: [String: Double], groups: [String]) -> some View {
        let visible = groups.filter { totals[$0] != nil }
        return HStack(spacing: 8) {
            Menu {
                Button("All groups") { groupFilter = nil }
                ForEach(visible, id: \.self) { group in
                    Button(group + " · " + durationText(totals[group] ?? 0)) {
                        groupFilter = group
                        showAllSessions = false
                    }
                }
            } label: {
                Label(groupFilter ?? "All groups", systemImage: "line.3.horizontal.decrease.circle")
                    .lineLimit(1)
            }
            .fixedSize()
            .accessibilityLabel("Filter by group, \(groupFilter ?? "All groups")")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(visible, id: \.self) { group in
                        Button {
                            groupFilter = groupFilter == group ? nil : group
                            showAllSessions = false
                        } label: {
                            HStack(spacing: 4) {
                                Circle().fill(color(for: group)).frame(width: 7, height: 7)
                                Text(group).lineLimit(1)
                            }
                            .font(.caption.weight(groupFilter == group ? .semibold : .regular))
                            .foregroundStyle(groupFilter == nil || groupFilter == group ? Color.primary : Color.secondary)
                        }
                        .buttonStyle(.plain)
                        .buttonHover()
                        .accessibilityAddTraits(groupFilter == group ? .isSelected : [])
                    }
                }
            }
        }
    }

    private func sessionList(_ inspected: Period?, first: StatisticsBucket, last: StatisticsBucket) -> some View {
        let selectedWeekEnd = selectedWeek.flatMap { Calendar.current.date(byAdding: .day, value: 7, to: $0) }
        let start = inspected?.bucket.start ?? selectedWeek ?? first.start
        let stop = inspected?.bucket.end ?? selectedWeekEnd ?? last.end
        func matchesGroup(_ session: Session) -> Bool {
            groupFilter.map { sameGroup(name(session), $0) } ?? true
        }
        let sessions: [Session]
        if range == .week, !showAllSessions, let inspected {
            sessions = inspected.entries.reversed().filter(matchesGroup)
        } else {
            sessions = store.sessions.filter { session in
                (showAllSessions || (session.start < stop && end(session) > start)) && matchesGroup(session)
            }.sorted { $0.start > $1.start }
        }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Sessions").font(.headline)
                Spacer()
                Toggle("Show all dates", isOn: $showAllSessions).toggleStyle(.checkbox)
            }
            Text(showAllSessions ? "All dates" : inspected?.bucket.detail ?? (selectedWeek.map { dateSpan($0, Calendar.current.date(byAdding: .day, value: 6, to: $0) ?? $0) } ?? range.rawValue))
                .font(.caption).foregroundStyle(.secondary)
            if sessions.isEmpty {
                Text(store.sessions.isEmpty ? "Completed study blocks will appear here." : "No sessions in this selection.")
                    .foregroundStyle(.secondary).padding(.vertical, 14)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(sessions) { session in
                        HStack(spacing: 8) {
                            Circle().fill(color(for: name(session))).frame(width: 7, height: 7)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(name(session)).fontWeight(.medium).lineLimit(1).help(name(session))
                                Text(sessionTimeText(session)).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            Text(durationText(end(session).timeIntervalSince(session.start)))
                                .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                            SessionGroupButton(store: store, session: session)
                            if let stop = session.actualEnd, stop > session.start {
                                Menu {
                                    ForEach(CalendarDestination.allCases) { destination in
                                        Button(destination.title) {
                                            addToCalendar(session, end: stop, destination: destination)
                                        }
                                    }
                                } label: {
                                    Image(systemName: "calendar.badge.plus")
                                        .font(.system(size: 13))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 26, height: 26)
                                        .contentShape(Rectangle())
                                }
                                .menuStyle(.borderlessButton)
                                .menuIndicator(.hidden)
                                .help("Add \(name(session)) to a calendar")
                                .accessibilityLabel("Add \(name(session)) to a calendar")
                                .disabled(isDemo || openingEvent)
                            }
                        }
                        .padding(.vertical, 9)
                        Divider().opacity(0.55)
                    }
                }
            }
        }
    }

    private func groupTotals(groups: [String]) -> some View {
        let totals = StatisticsReport.allTimeTotals(sessions: store.sessions, groups: groups, now: now)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Groups").font(.headline)
            Text("All-time focus").font(.caption).foregroundStyle(.secondary)
            if groups.count == 1 {
                Text("Create a group to track time by subject.").foregroundStyle(.secondary).padding(.vertical, 10)
            }
            ForEach(groups.filter { $0 != "Focus session" }.sorted { (totals[$0] ?? 0) > (totals[$1] ?? 0) }, id: \.self) { group in
                GroupActions(name: group, duration: durationText(totals[group] ?? 0), color: color(for: group), rename: { editGroup(group) }, remove: { deleteGroup(group) })
                Divider().opacity(0.55)
            }
        }
    }

    private func addToCalendar(_ session: Session, end: Date, destination: CalendarDestination) {
        let event = FocusCalendarEvent(id: session.id, title: name(session), start: session.start, end: end)
        openingEvent = true
        Task {
            switch await FocusCalendarEvent.send([event], to: destination, filename: session.id.uuidString) {
            case .cancelled:
                break
            case .message(let text):
                calendarError = text
            case nil:
                break
            }
            openingEvent = false
        }
    }
}
