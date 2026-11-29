import SwiftUI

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
    @State private var calendarError: String?
    @State private var openingEvent = false

    private struct Period: Identifiable {
        let bucket: StatisticsBucket
        let totals: [String: Double]
        var id: Date { bucket.id }
        var total: Double { totals.values.reduce(0, +) }
    }

    private func end(_ session: Session) -> Date {
        session.actualEnd ?? min(now, session.plannedEnd)
    }

    private func name(_ session: Session) -> String {
        session.name.isEmpty ? "Focus session" : session.name
    }

    private func periods(groups: [String]) -> [Period] {
        let sessions = store.sessions.map { session in
            let group = groups.first { sameGroup($0, name(session)) } ?? "Focus session"
            return (group: group, start: session.start, end: end(session))
        }
        return range.buckets(now: now).map { bucket in
            var totals: [String: Double] = [:]
            for session in sessions where session.end > bucket.start && session.start < bucket.end {
                let seconds = min(session.end, bucket.end).timeIntervalSince(max(session.start, bucket.start))
                if seconds > 0 { totals[session.group, default: 0] += seconds }
            }
            return Period(bucket: bucket, totals: totals)
        }
    }

    private func color(for group: String) -> Color {
        group == "Focus session" ? .secondary : store.displayColor(group)
    }

    var body: some View {
        let groups = store.groups() + ["Focus session"]
        let periods = periods(groups: groups)
        let first = periods[0].bucket
        let last = periods[periods.count - 1].bucket
        let summary = StatisticsSummary(sessions: store.sessions, from: first.start, to: last.end, now: now)
        let inspected = periods.first { $0.id == selected }
        let totals = periods.reduce(into: [String: Double]()) { sums, period in
            for (group, seconds) in period.totals { sums[group, default: 0] += seconds }
        }
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                overviewCard(summary: summary, first: first, last: last, periods: periods, groups: groups, totals: totals)
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 16) {
                        panel { sessionList(inspected, first: first, last: last) }
                            .frame(minWidth: 390, maxWidth: .infinity)
                        panel { groupTotals(groups: groups) }
                            .frame(minWidth: 210, idealWidth: 260, maxWidth: 285)
                    }
                    VStack(alignment: .leading, spacing: 16) {
                        panel { sessionList(inspected, first: first, last: last) }
                        panel { groupTotals(groups: groups) }
                    }
                }
            }
            .frame(maxWidth: 960)
            .padding(.horizontal, 24)
            .padding(.vertical, 22)
            .frame(maxWidth: .infinity)
        }
        .onChange(of: range) { _ in selected = nil; groupFilter = nil; showAllSessions = false }
        .alert("Calendar", isPresented: Binding(get: { calendarError != nil }, set: { if !$0 { calendarError = nil } })) {
            Button("OK") { calendarError = nil }
        } message: { Text(calendarError ?? "") }
    }

    private func overviewCard(summary: StatisticsSummary, first: StatisticsBucket, last: StatisticsBucket, periods: [Period], groups: [String], totals: [String: Double]) -> some View {
        panel {
            VStack(alignment: .leading, spacing: 18) {
                heading(summary: summary, first: first, last: last)
                if range == .month {
                    activityGrid(periods)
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
                    .fill(.ultraThinMaterial)
                    .background {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.primary.opacity(0.035))
                    }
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
                    Text("Focus over time").font(.title.weight(.semibold))
                    Text(isDemo ? "Example data" : dateSpan(first.start, min(now, last.end)))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Picker("Time range", selection: $range) {
                    ForEach(StatisticsRange.allCases) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden().frame(width: 150).accessibilityLabel("Time range")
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
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
    }

    private func dateSpan(_ start: Date, _ end: Date) -> String {
        start.formatted(date: .abbreviated, time: .omitted) + " – " + end.formatted(date: .abbreviated, time: .omitted)
    }

    private func barChart(_ periods: [Period], groups: [String]) -> some View {
        let largest = periods.map(\.total).max() ?? 0
        let step = max(1800, ceil(largest / 10800) * 3600)
        let scale = step * 3
        let chartHeight: CGFloat = 146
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
                        Text(period.bucket.label).font(.caption2).lineLimit(1)
                            .foregroundStyle(selected == period.id ? Color.primary : Color.secondary)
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
                Spacer(minLength: 0)
                barSegments(period, groups: groups, scale: scale, height: height)
            }
            .frame(maxWidth: 43)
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
            VStack(spacing: 0) {
                ForEach(groups, id: \.self) { group in
                    if let seconds = period.totals[group], seconds > 0 {
                        let opacity = groupFilter == nil || groupFilter == group ? 0.90 : 0.24
                        Rectangle().fill(color(for: group).opacity(opacity))
                            .frame(height: CGFloat(seconds / scale) * height)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 3))
        }
    }

    private func activityGrid(_ periods: [Period]) -> some View {
        let maximum = max(1, periods.map { displayedTotal($0) }.max() ?? 0)
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 7), count: 7), spacing: 7) {
            ForEach(periods.prefix(7)) { period in
                Text(period.bucket.label).font(.caption2).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            ForEach(periods) { period in activityDay(period, maximum: maximum) }
        }
        .padding(12)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func activityDay(_ period: Period, maximum: Double) -> some View {
        let total = displayedTotal(period)
        let intensity = total == 0 ? 0 : 0.10 + total / maximum * 0.33
        let highlighted = selected == period.id
        let shape = RoundedRectangle(cornerRadius: 7)
        let borderColor = highlighted ? Color.accentColor : Color.clear
        return Button { select(period) } label: {
            VStack(spacing: 3) {
                Text(period.bucket.start.formatted(.dateTime.day()))
                    .font(.system(size: 13, weight: .semibold)).monospacedDigit()
                Text(total > 0 ? durationText(total) : "–")
                    .font(.caption2).lineLimit(1).monospacedDigit()
            }
            .frame(maxWidth: .infinity, minHeight: 38)
            .background(Color.primary.opacity(0.045), in: shape)
            .background(Color.accentColor.opacity(intensity), in: shape)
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
        let start = inspected?.bucket.start ?? first.start
        let stop = inspected?.bucket.end ?? last.end
        let sessions = store.sessions.filter {
            session in
            (showAllSessions || (session.start < stop && end(session) > start))
                && (groupFilter.map { sameGroup(name(session), $0) } ?? true)
        }.sorted { $0.start > $1.start }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Sessions").font(.headline)
                Spacer()
                Toggle("Show all dates", isOn: $showAllSessions).toggleStyle(.checkbox)
            }
            Text(showAllSessions ? "All dates" : inspected?.bucket.detail ?? range.rawValue)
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
                                GroupIconButton(symbol: "calendar.badge.plus", label: "Add \(name(session)) to Calendar") {
                                    addToCalendar(session, end: stop)
                                }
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
        var totals: [String: Double] = [:]
        for session in store.sessions {
            let group = groups.first { sameGroup($0, name(session)) } ?? "Focus session"
            totals[group, default: 0] += max(0, end(session).timeIntervalSince(session.start))
        }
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

    private func addToCalendar(_ session: Session, end: Date) {
        let event = FocusCalendarEvent(id: session.id, title: name(session), start: session.start, end: end)
        openingEvent = true
        Task {
            calendarError = await event.openInCalendar()
            openingEvent = false
        }
    }
}
