import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct FocusCalendarEvent {
    let id: UUID
    let title: String
    let start: Date
    let end: Date

    private static var stampFormatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter
    }

    private var escapedTitle: String {
        title.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\r\n", with: "\\n")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\n")
            .replacingOccurrences(of: ",", with: "\\,")
            .replacingOccurrences(of: ";", with: "\\;")
    }

    var eventLines: [String] {
        let formatter = Self.stampFormatter
        return [
            "BEGIN:VEVENT", "UID:\(id.uuidString)@local.focusledger",
            "DTSTAMP:\(formatter.string(from: Date()))",
            "DTSTART:\(formatter.string(from: start))",
            "DTEND:\(formatter.string(from: end))", "SUMMARY:\(escapedTitle)",
            "END:VEVENT",
        ]
    }

    var ics: String { Self.calendar(events: [self]) }

    static func calendar(events: [FocusCalendarEvent]) -> String {
        let lines = [
            "BEGIN:VCALENDAR", "VERSION:2.0", "CALSCALE:GREGORIAN",
            "PRODID:-//Focus//Focus Calendar//EN", "X-WR-CALNAME:Focus",
        ]
            + events.flatMap(\.eventLines)
            + ["END:VCALENDAR", ""]
        return lines.map { line in
            var folded = ""
            var byteCount = 0
            for scalar in line.unicodeScalars {
                let value = String(scalar)
                if byteCount + value.utf8.count > 75 { folded += "\r\n "; byteCount = 1 }
                folded += value
                byteCount += value.utf8.count
            }
            return folded
        }.joined(separator: "\r\n")
    }

    @MainActor static func open(_ events: [FocusCalendarEvent], filename: String = UUID().uuidString) async -> String? {
        guard !events.isEmpty else { return "No study sessions fall in that date range." }
        guard events.allSatisfy({ $0.end > $0.start }) else { return "Choose blocks with a positive duration." }
        let workspace = NSWorkspace.shared
        guard let calendarApp = workspace.urlForApplication(withBundleIdentifier: "com.apple.iCal") else {
            return "Apple Calendar could not be found."
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Focus Calendar", isDirectory: true)
        // Keep the file available while Calendar presents its import chooser.
        let file = directory.appendingPathComponent(filename).appendingPathExtension("ics")
        do {
            let files = FileManager.default
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            let ages: Set<URLResourceKey> = [.contentModificationDateKey]
            if let oldFiles = try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(ages)) {
                let cutoff = Date().addingTimeInterval(-86400)
                for old in oldFiles where old.pathExtension == "ics" {
                    if let date = try? old.resourceValues(forKeys: ages).contentModificationDate, date < cutoff {
                        try? files.removeItem(at: old)
                    }
                }
            }
            try Self.calendar(events: events).write(to: file, atomically: true, encoding: .utf8)
            _ = try await workspace.open([file], withApplicationAt: calendarApp, configuration: .init())
            return nil
        } catch {
            return "Could not open Calendar. \(error.localizedDescription)"
        }
    }

    @MainActor func openInCalendar() async -> String? {
        await Self.open([self], filename: id.uuidString)
    }

    static func googleURL(for event: FocusCalendarEvent) -> URL? {
        var components = URLComponents(string: "https://calendar.google.com/calendar/render")
        let formatter = stampFormatter
        components?.queryItems = [
            URLQueryItem(name: "action", value: "TEMPLATE"),
            URLQueryItem(name: "text", value: event.title),
            URLQueryItem(name: "dates", value: "\(formatter.string(from: event.start))/\(formatter.string(from: event.end))"),
        ]
        return components?.url
    }

    static func googleImportURL() -> URL {
        URL(string: "https://calendar.google.com/calendar/u/0/r/settings/export")!
    }

    static func notionWebURL() -> URL {
        URL(string: "https://calendar.notion.so")!
    }

    @MainActor static func send(_ events: [FocusCalendarEvent], to destination: CalendarDestination, filename: String = UUID().uuidString) async -> CalendarSendResult? {
        switch destination {
        case .apple:
            return await open(events, filename: filename).map { .message($0) }
        case .google:
            if events.count == 1, let url = googleURL(for: events[0]) {
                NSWorkspace.shared.open(url)
                return nil
            }
            if let result = await saveICS(events, filename: filename) { return result }
            NSWorkspace.shared.open(googleImportURL())
            return nil
        case .notion:
            NSWorkspace.shared.open(notionWebURL())
            return nil
        case .ics:
            return await saveICS(events, filename: filename)
        }
    }

    @MainActor private static func saveICS(_ events: [FocusCalendarEvent], filename: String) async -> CalendarSendResult? {
        guard !events.isEmpty else { return .message("No study sessions fall in that date range.") }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [UTType(filenameExtension: "ics") ?? .data]
        panel.nameFieldStringValue = filename.hasSuffix(".ics") ? filename : "\(filename).ics"
        guard panel.runModal() == .OK, let url = panel.url else { return .cancelled }
        do {
            try calendar(events: events).write(to: url, atomically: true, encoding: .utf8)
            return nil
        } catch {
            return .message("Could not save the calendar file. \(error.localizedDescription)")
        }
    }
}

enum CalendarDestination: String, CaseIterable, Identifiable {
    case apple, google, notion, ics
    var id: String { rawValue }
    var title: String {
        switch self {
        case .apple: return "Apple Calendar"
        case .google: return "Google Calendar"
        case .notion: return "Notion Calendar"
        case .ics: return "ICS file"
        }
    }
}

enum CalendarSendResult {
    case cancelled
    case message(String)
}

enum FocusDateText {
    static func display(_ date: Date, locale: Locale = .current, calendar: Calendar = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        formatter.doesRelativeDateFormatting = false
        return formatter.string(from: date)
    }

    static func parse(_ raw: String, now: Date = Date(), locale: Locale = .current, calendar: Calendar = .current) -> Date? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        switch text.lowercased() {
        case "today": return calendar.startOfDay(for: now)
        case "yesterday": return calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now))
        default: break
        }

        let iso = DateFormatter()
        iso.calendar = calendar
        iso.locale = Locale(identifier: "en_US_POSIX")
        iso.timeZone = calendar.timeZone
        iso.isLenient = false
        for format in ["yyyy-MM-dd", "yyyy/MM/dd", "yyyyMMdd"] {
            iso.dateFormat = format
            if let date = iso.date(from: text) { return calendar.startOfDay(for: date) }
        }

        let localized = DateFormatter()
        localized.calendar = calendar
        localized.locale = locale
        localized.timeZone = calendar.timeZone
        localized.timeStyle = .none
        localized.isLenient = false
        localized.doesRelativeDateFormatting = false
        for style: DateFormatter.Style in [.full, .long, .medium, .short] {
            localized.dateStyle = style
            if let date = localized.date(from: text) { return calendar.startOfDay(for: date) }
        }

        iso.locale = locale
        for format in [
            "yy-MM-dd", "dd-MM-yyyy", "MM/dd/yyyy", "M/d/yyyy", "MM/dd/yy", "M/d/yy",
            "dd/MM/yyyy", "d/M/yyyy", "dd/MM/yy", "MMM d, yyyy", "MMMM d, yyyy",
            "MMM d yyyy", "d MMM yyyy", "d MMMM yyyy", "MMM d, yy",
        ] {
            iso.dateFormat = format
            if let date = iso.date(from: text) { return calendar.startOfDay(for: date) }
        }
        return nil
    }
}

enum FocusDateRange {
    struct Pick {
        var start: Date
        var end: Date
        var anchor: Date?
    }

    static func exclusiveEnd(_ inclusiveEnd: Date, calendar: Calendar = .current) -> Date {
        calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: inclusiveEnd)) ?? inclusiveEnd
    }

    static func click(_ day: Date, start: Date, end: Date, anchor: Date?, calendar: Calendar = .current) -> Pick {
        let day = calendar.startOfDay(for: day)
        if let anchor {
            if day < anchor { return Pick(start: day, end: anchor, anchor: nil) }
            return Pick(start: anchor, end: day, anchor: nil)
        }
        return Pick(start: day, end: day, anchor: day)
    }
}

enum FocusCalendarExport {
    static func events(sessions: [Session], from: Date, to: Date, now: Date, calendar: Calendar = .current) -> [FocusCalendarEvent] {
        let rangeStart = calendar.startOfDay(for: min(from, to))
        let rangeEnd = FocusDateRange.exclusiveEnd(max(from, to), calendar: calendar)
        return sessions.compactMap { session in
            let stop = session.actualEnd ?? min(now, session.plannedEnd)
            guard stop > session.start, session.start < rangeEnd, stop > rangeStart else { return nil }
            let title = session.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return FocusCalendarEvent(
                id: session.id,
                title: title.isEmpty || title == "Focus session" ? "Study session" : title,
                start: session.start,
                end: stop
            )
        }.sorted { $0.start < $1.start }
    }
}

struct CalendarPlanSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var title = "Study block"
    @State private var start: Date
    @State private var minutes: Int
    @State private var opening = false
    @State private var error: String?
    @State private var eventID = UUID()

    init(start: Date, minutes: Int) {
        _start = State(initialValue: start)
        _minutes = State(initialValue: minutes)
    }

    private var name: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Schedule a block").font(.title2.weight(.semibold))
            Form {
                TextField("Title", text: $title)
                DatePicker("Starts", selection: $start)
                Stepper("Duration: \(durationText(Double(minutes) * 60))", value: $minutes, in: minBlockMinutes...maxBlockMinutes, step: 5)
            }
            Text("Choose the destination in Apple Calendar. The event is a reminder for your study block.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(opening ? "Opening…" : "Open in Calendar") {
                    let event = FocusCalendarEvent(id: eventID, title: name, start: start, end: start.addingTimeInterval(Double(minutes) * 60))
                    opening = true
                    Task {
                        error = await event.openInCalendar()
                        opening = false
                        if error == nil { dismiss() }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(opening || name.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 410)
    }
}

struct CalendarExportSheet: View {
    private enum Field { case from, to }
    private enum Preset: String, CaseIterable, Identifiable {
        case week = "7 days"
        case month = "30 days"
        case thisMonth = "This month"
        case all = "All"
        var id: String { rawValue }
    }

    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: Store
    let now: Date
    @State private var start: Date
    @State private var end: Date
    @State private var fromText = ""
    @State private var toText = ""
    @State private var fromError = false
    @State private var toError = false
    @State private var anchor: Date?
    @State private var hovered: Date?
    @State private var visibleMonth: Date
    @State private var destination: CalendarDestination = .apple
    @State private var opening = false
    @State private var error: String?
    @FocusState private var focused: Field?

    init(store: Store, now: Date = .now) {
        self.store = store
        self.now = now
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let from = calendar.date(byAdding: .day, value: -6, to: today) ?? today
        _start = State(initialValue: from)
        _end = State(initialValue: today)
        _visibleMonth = State(initialValue: from)
        _fromText = State(initialValue: FocusDateText.display(from))
        _toText = State(initialValue: FocusDateText.display(today))
    }

    private var calendar: Calendar { .current }

    private var events: [FocusCalendarEvent] {
        FocusCalendarExport.events(sessions: store.sessions, from: start, to: end, now: now, calendar: calendar)
    }

    private var previewStart: Date {
        if let anchor, let hovered { return min(anchor, hovered) }
        return min(start, end)
    }

    private var previewEnd: Date {
        if let anchor, let hovered { return max(anchor, hovered) }
        return max(start, end)
    }

    private var activePreset: Preset? {
        let today = calendar.startOfDay(for: now)
        if calendar.isDate(end, inSameDayAs: today),
           calendar.isDate(start, inSameDayAs: calendar.date(byAdding: .day, value: -6, to: today) ?? today) {
            return .week
        }
        if calendar.isDate(end, inSameDayAs: today),
           calendar.isDate(start, inSameDayAs: calendar.date(byAdding: .day, value: -29, to: today) ?? today) {
            return .month
        }
        if let interval = calendar.dateInterval(of: .month, for: today),
           calendar.isDate(start, inSameDayAs: interval.start),
           calendar.isDate(end, inSameDayAs: today) {
            return .thisMonth
        }
        if let earliest = store.sessions.map(\.start).min().map({ calendar.startOfDay(for: $0) }),
           calendar.isDate(start, inSameDayAs: earliest),
           calendar.isDate(end, inSameDayAs: today) {
            return .all
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Export to Calendar").font(.title2.weight(.semibold))
                Text("Pick a range of completed study blocks, or type the dates.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 6) {
                ForEach(Preset.allCases) { preset in
                    Button {
                        apply(preset)
                    } label: {
                        Text(preset.rawValue)
                            .font(.system(size: 12, weight: activePreset == preset ? .semibold : .medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(activePreset == preset ? Color.accentColor.opacity(0.2) : Color.primary.opacity(0.06))
                            )
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder(activePreset == preset ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.08))
                            )
                    }
                    .buttonStyle(.plain)
                    .buttonHover()
                }
            }

            HStack(alignment: .top, spacing: 12) {
                dateField("From", text: $fromText, error: fromError, field: .from)
                Image(systemName: "arrow.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.top, 28)
                dateField("To", text: $toText, error: toError, field: .to)
            }

            HStack(spacing: 18) {
                monthPanel(visibleMonth)
                monthPanel(calendar.date(byAdding: .month, value: 1, to: visibleMonth) ?? visibleMonth)
            }

            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(rangeCaption)
                        .font(.callout.weight(.medium))
                    Text(events.isEmpty ? "No sessions in this range." : "\(events.count) session\(events.count == 1 ? "" : "s") will be exported.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Picker("Send to", selection: $destination) {
                        ForEach(CalendarDestination.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                    Spacer()
                    Button("Cancel") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .buttonHover()
                    Button(confirmTitle) {
                        opening = true
                        Task {
                            switch await FocusCalendarEvent.send(events, to: destination, filename: "focus-export-\(UUID().uuidString)") {
                            case .cancelled:
                                break
                            case .message(let text):
                                error = text
                            case nil:
                                dismiss()
                            }
                            opening = false
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(opening || events.isEmpty)
                    .buttonHover()
                }
            }
            if let error { Text(error).foregroundStyle(.red).font(.callout) }
        }
        .padding(22)
        .frame(width: 560)
        .onChange(of: focused) { next in
            if next != .from { commit(.from) }
            if next != .to { commit(.to) }
        }
        .onChange(of: fromText) { value in
            if focused == .from, let date = FocusDateText.parse(value, now: now) {
                applyTyped(date, field: .from, reformat: false)
            }
        }
        .onChange(of: toText) { value in
            if focused == .to, let date = FocusDateText.parse(value, now: now) {
                applyTyped(date, field: .to, reformat: false)
            }
        }
    }

    private var confirmTitle: String {
        switch destination {
        case .apple: return opening ? "Opening…" : "Open in Calendar"
        case .google: return opening ? "Opening…" : "Open Google Calendar"
        case .notion: return opening ? "Opening…" : "Open Notion Calendar"
        case .ics: return opening ? "Saving…" : "Save ICS"
        }
    }

    private var rangeCaption: String {
        let first = previewStart.formatted(date: .abbreviated, time: .omitted)
        if calendar.isDate(previewStart, inSameDayAs: previewEnd) { return first }
        return first + " – " + previewEnd.formatted(date: .abbreviated, time: .omitted)
    }

    private func dateField(_ title: String, text: Binding<String>, error: Bool, field: Field) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Image(systemName: "calendar")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 12, weight: .semibold))
                TextField("Nov 25, 2026", text: text)
                    .textFieldStyle(.plain)
                    .focused($focused, equals: field)
                    .onSubmit { commit(field) }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.055))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(error ? Color.red.opacity(0.75) : Color.primary.opacity(0.12))
            )
        }
    }

    private func monthPanel(_ month: Date) -> some View {
        VStack(spacing: 8) {
            HStack {
                if calendar.isDate(month, equalTo: visibleMonth, toGranularity: .month) {
                    Button {
                        visibleMonth = calendar.date(byAdding: .month, value: -1, to: visibleMonth) ?? visibleMonth
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .buttonHover()
                    .accessibilityLabel("Previous month")
                } else {
                    Color.clear.frame(width: 22, height: 22)
                }
                Spacer(minLength: 0)
                Text(month.formatted(.dateTime.month(.wide).year()))
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
                if calendar.isDate(month, equalTo: calendar.date(byAdding: .month, value: 1, to: visibleMonth) ?? visibleMonth, toGranularity: .month) {
                    Button {
                        visibleMonth = calendar.date(byAdding: .month, value: 1, to: visibleMonth) ?? visibleMonth
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .buttonHover()
                    .accessibilityLabel("Next month")
                } else {
                    Color.clear.frame(width: 22, height: 22)
                }
            }
            CalendarMonthGrid(
                month: month,
                rangeStart: previewStart,
                rangeEnd: previewEnd,
                picking: anchor != nil,
                calendar: calendar,
                onSelect: select,
                onHover: { hovered = $0 }
            )
        }
        .frame(maxWidth: .infinity)
    }

    private func apply(_ preset: Preset) {
        let today = calendar.startOfDay(for: now)
        switch preset {
        case .week:
            start = calendar.date(byAdding: .day, value: -6, to: today) ?? today
            end = today
        case .month:
            start = calendar.date(byAdding: .day, value: -29, to: today) ?? today
            end = today
        case .thisMonth:
            start = calendar.dateInterval(of: .month, for: today)?.start ?? today
            end = today
        case .all:
            start = store.sessions.map(\.start).min().map { calendar.startOfDay(for: $0) } ?? calendar.date(byAdding: .day, value: -6, to: today) ?? today
            end = today
        }
        anchor = nil
        hovered = nil
        visibleMonth = start
        syncFields()
    }

    private func select(_ day: Date) {
        let picked = FocusDateRange.click(day, start: start, end: end, anchor: anchor, calendar: calendar)
        start = picked.start
        end = picked.end
        anchor = picked.anchor
        hovered = picked.anchor == nil ? nil : hovered
        visibleMonth = calendar.date(from: calendar.dateComponents([.year, .month], from: picked.anchor ?? picked.start)) ?? visibleMonth
        syncFields()
    }

    private func applyTyped(_ date: Date, field: Field, reformat: Bool) {
        let day = calendar.startOfDay(for: date)
        switch field {
        case .from:
            start = day
            if start > end { end = start }
            fromError = false
        case .to:
            end = day
            if end < start { start = end }
            toError = false
        }
        anchor = nil
        if reformat { syncFields() }
        else {
            if field == .from { toText = FocusDateText.display(end) }
            if field == .to { fromText = FocusDateText.display(start) }
        }
        visibleMonth = start
    }

    private func commit(_ field: Field) {
        switch field {
        case .from:
            if let date = FocusDateText.parse(fromText, now: now) {
                applyTyped(date, field: .from, reformat: true)
            } else {
                fromError = !fromText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                fromText = FocusDateText.display(start)
            }
        case .to:
            if let date = FocusDateText.parse(toText, now: now) {
                applyTyped(date, field: .to, reformat: true)
            } else {
                toError = !toText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                toText = FocusDateText.display(end)
            }
        }
    }

    private func syncFields() {
        fromText = FocusDateText.display(start)
        toText = FocusDateText.display(end)
        fromError = false
        toError = false
    }
}

private struct CalendarMonthGrid: View {
    let month: Date
    let rangeStart: Date
    let rangeEnd: Date
    let picking: Bool
    let calendar: Calendar
    let onSelect: (Date) -> Void
    let onHover: (Date?) -> Void

    private var weeks: [[Date?]] {
        let start = calendar.date(from: calendar.dateComponents([.year, .month], from: month)) ?? month
        let daysInMonth = calendar.range(of: .day, in: .month, for: start)?.count ?? 30
        let weekday = calendar.component(.weekday, from: start)
        let leading = (weekday - calendar.firstWeekday + 7) % 7
        var days: [Date?] = Array(repeating: nil, count: leading)
        for day in 0..<daysInMonth {
            days.append(calendar.date(byAdding: .day, value: day, to: start))
        }
        while days.count % 7 != 0 { days.append(nil) }
        return stride(from: 0, to: days.count, by: 7).map { Array(days[$0..<min($0 + 7, days.count)]) }
    }

    private var weekdaySymbols: [String] {
        let symbols = calendar.veryShortWeekdaySymbols
        let offset = calendar.firstWeekday - 1
        return Array(symbols[offset...] + symbols[..<offset])
    }

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 0) {
                ForEach(Array(weekdaySymbols.enumerated()), id: \.offset) { _, symbol in
                    Text(symbol)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
            }
            ForEach(Array(weeks.enumerated()), id: \.offset) { _, week in
                HStack(spacing: 0) {
                    ForEach(Array(week.enumerated()), id: \.offset) { _, day in
                        if let day {
                            dayCell(day)
                        } else {
                            Color.clear.frame(height: 32)
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
            }
        }
    }

    private func dayCell(_ day: Date) -> some View {
        let inRange = day >= rangeStart && day <= rangeEnd
        let isStart = calendar.isDate(day, inSameDayAs: rangeStart)
        let isEnd = calendar.isDate(day, inSameDayAs: rangeEnd)
        let isToday = calendar.isDateInToday(day)
        let endpoint = isStart || isEnd
        return Button {
            onSelect(day)
        } label: {
            Text("\(calendar.component(.day, from: day))")
                .font(.system(size: 12, weight: endpoint ? .semibold : .medium))
                .foregroundStyle(endpoint ? Color.white : Color.primary)
                .frame(maxWidth: .infinity)
                .frame(height: 32)
                .background {
                    ZStack {
                        if inRange {
                            UnevenRoundedRectangle(
                                topLeadingRadius: isStart ? 16 : 0,
                                bottomLeadingRadius: isStart ? 16 : 0,
                                bottomTrailingRadius: isEnd ? 16 : 0,
                                topTrailingRadius: isEnd ? 16 : 0,
                                style: .continuous
                            )
                            .fill(endpoint ? Color.accentColor : Color.accentColor.opacity(picking ? 0.28 : 0.18))
                        }
                        if isToday && !endpoint {
                            Circle()
                                .strokeBorder(Color.accentColor.opacity(0.7), lineWidth: 1)
                                .frame(width: 26, height: 26)
                        }
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in onHover(hovering ? calendar.startOfDay(for: day) : nil) }
        .accessibilityLabel(day.formatted(date: .complete, time: .omitted))
        .accessibilityAddTraits(endpoint ? [.isButton, .isSelected] : .isButton)
    }
}
