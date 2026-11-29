import AppKit
import SwiftUI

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
        let lines = ["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//SelfControl Tracker//Focus Calendar//EN"]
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
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: Store
    let now: Date
    @State private var start: Date
    @State private var end: Date
    @State private var opening = false
    @State private var error: String?

    init(store: Store, now: Date = .now) {
        self.store = store
        self.now = now
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        _end = State(initialValue: calendar.date(byAdding: .day, value: 1, to: today) ?? today)
        _start = State(initialValue: calendar.date(byAdding: .day, value: -6, to: today) ?? today)
    }

    private var rangeStart: Date { min(start, end) }
    private var rangeEnd: Date { max(start, end) }

    private var events: [FocusCalendarEvent] {
        store.sessions.compactMap { session in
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

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Export to Calendar").font(.title2.weight(.semibold))
            Text("Choose a date range of completed study blocks to import into Apple Calendar.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Form {
                DatePicker("From", selection: $start, displayedComponents: .date)
                DatePicker("To", selection: $end, displayedComponents: .date)
            }
            Text(events.isEmpty ? "No sessions in this range." : "\(events.count) session\(events.count == 1 ? "" : "s") will be exported.")
                .font(.callout).foregroundStyle(.secondary)
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(opening ? "Opening…" : "Open in Calendar") {
                    opening = true
                    Task {
                        error = await FocusCalendarEvent.open(events, filename: "focus-export-\(UUID().uuidString)")
                        opening = false
                        if error == nil { dismiss() }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(opening || events.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 420)
    }
}
