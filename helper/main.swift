import SwiftUI
import AppKit
import ImageIO
import Darwin

struct Session: Codable, Identifiable {
    var id: UUID = UUID()
    var name: String
    var start: Date
    var plannedEnd: Date
    var actualEnd: Date?
    var estimatedStart: Bool = false
}
struct Archive: Codable {
    var sessions: [Session] = []
    var nextName: String = ""
    var groupNames: [String]? = nil
    var importedGroupFiles: [String]? = nil
    var groupColors: [String: Int]? = nil
    var customColors: [String: String]? = nil
}
struct BlockState: Equatable {
    var running: Bool
    var end: Date?
    var apps: [String] = []
    var paused = false
    var remaining: TimeInterval? = nil

    /// The saved end stays fixed while paused. Only resume supplies a new deadline.
    var countdownEnd: Date? { running && !paused ? end : nil }

    func isActive(at now: Date) -> Bool {
        running && (countdownEnd.map { $0 > now } ?? true)
    }
}
struct TrackerCommand: Decodable { var type: String; var id: UUID?; var name: String; var oldName: String?; var response: Bool?; var colorIndex: Int? }
struct CommandResponse: Encodable { var ok: Bool; var error: String? }
func groupError(_ message: String) -> NSError {
    NSError(domain: "SelfControlTracker.Groups", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}
func sameGroup(_ first: String, _ second: String) -> Bool {
    first.compare(second, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
}
func validatedGroupName(_ input: String) throws -> String {
    let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { throw groupError("Enter a subject or group.") }
    guard name.count <= 120 && name.rangeOfCharacter(from: .controlCharacters) == nil else { throw groupError("Use a single line of at most 120 characters.") }
    guard !sameGroup(name, "Focus session") else { throw groupError("Choose a name other than the default Focus session.") }
    return name
}

let minBlockMinutes = 5
let maxBlockMinutes = 24 * 60

func durationText(_ seconds: TimeInterval) -> String {
    let mins = max(0, Int(seconds / 60)); let h = mins / 60; let m = mins % 60
    return h > 0 ? "\(h)h \(m)m" : "\(m)m"
}
func sessionTimeText(_ session: Session) -> String {
    let start = session.start.formatted(date: .abbreviated, time: .shortened)
    let prefix = session.estimatedStart ? "Approx. " : ""
    guard let end = session.actualEnd else { return prefix + start + " · In progress" }
    let endText = end.formatted(date: Calendar.current.isDate(session.start, inSameDayAs: end) ? .omitted : .abbreviated, time: .shortened)
    return prefix + start + " – " + endText
}
func promptExtendBlock(_ store: Store) {
    let alert = NSAlert()
    alert.messageText = "Add time to this block?"
    alert.informativeText = "The minutes are added to the time still left. A block cannot be shortened."
    alert.addButton(withTitle: "Extend")
    alert.addButton(withTitle: "Cancel")
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 80, height: 24))
    field.placeholderString = "Minutes"
    field.stringValue = "15"
    alert.accessoryView = field
    NSApp.activate(ignoringOtherApps: true)
    alert.window.makeFirstResponder(field)
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    let minutes = Int(text) ?? 0
    guard (1...240).contains(minutes) else {
        store.readError = "Enter between 1 and 240 minutes."
        return
    }
    store.extendBlock(by: minutes)
}

func countdownText(_ seconds: TimeInterval) -> String {
    let total = max(0, Int(ceil(seconds)))
    let hours = total / 3600, minutes = (total % 3600) / 60, remainder = total % 60
    return String(format: "%02d:%02d:%02d", hours, minutes, remainder)
}

/// Dial readout. Durations under an hour stay `mm:ss`; an hour or more is `hh:mm:ss`.
func clockFace(_ seconds: TimeInterval) -> String {
    let text = countdownText(seconds)
    return text.hasPrefix("00:") ? String(text.dropFirst(3)) : text
}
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

    init(sessions: [Session], from start: Date, to end: Date, now: Date, calendar: Calendar = .current) {
        let today = calendar.startOfDay(for: now)
        days = max(1, (calendar.dateComponents([.day], from: calendar.startOfDay(for: start), to: today).day ?? 0) + 1)
        var total: TimeInterval = 0
        var activeDays = Set<Date>()
        var lastDay: DateInterval?
        var blocks = 0
        var longest: TimeInterval = 0
        for session in sessions {
            let stop = session.actualEnd ?? min(now, session.plannedEnd)
            let overlapStart = max(start, session.start)
            let overlapEnd = min(end, stop)
            let seconds = overlapEnd.timeIntervalSince(overlapStart)
            guard seconds > 0 else { continue }
            total += seconds
            blocks += 1
            longest = max(longest, seconds)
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
        self.activeDays = activeDays.count
        self.blocks = blocks
        self.longestBlock = longest
    }
}

final class Store: ObservableObject {
    @Published var sessions: [Session] = [] { didSet { cachedGroups = nil } }
    @Published var nextName = ""
    @Published var storedGroups: [String] = [] { didSet { cachedGroups = nil } }
    @Published var groupColors: [String: Int] = [:]
    @Published var customColors: [String: String] = [:]
    private var importedGroupFiles: Set<String> = []
    @Published var status = "Ready for your next block"
    @Published var running = false
    /// The block is still on, and the countdown is frozen until resume.
    @Published private(set) var blockPaused = false
    @Published private(set) var blockPausedRemaining: TimeInterval = 0
    private var pauseConfirmation: Task<Void, Never>?
    private var requestedPause: Bool? {
        didSet {
            if requestedPause == nil {
                pauseConfirmation?.cancel()
                pauseConfirmation = nil
            }
        }
    }
    @Published var readError: String? = nil
    @Published var startingBlock = false
    /// True while a break is asking to lift the block it owns.
    @Published var clearingBlock = false
    @Published private(set) var extendingBlock = false
    private var pendingExtensions: [Int] = []
    private var statusTimer: Timer?
    private var directoryWatchers: [DispatchSourceFileSystemObject] = []
    private var watchingAllDirectories = false
    private var monitoring = false
    private var archiveHealthy = true
    private var cachedGroups: [String]?
    private var lastStatus: (revision: FileRevision?, block: BlockState?)?
    private var appRules: (revision: FileRevision?, apps: [String], identifiers: Set<String>, end: Date?, paused: Bool, remaining: TimeInterval?)?
    var onSessionStarted: ((UUID) -> Void)?
    var onSessionEnded: ((Session) -> Void)?
    var onBlockedAppsChanged: ((Set<String>, Date?) -> Void)?

    private struct FileRevision: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        init?(_ url: URL) {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
        }
    }

    let archiveURL: URL
    init(archiveURL: URL? = nil, startTimer: Bool = true) {
        self.archiveURL = archiveURL ?? FocusBlock.supportURL.appendingPathComponent("sessions.json")
        if FileManager.default.fileExists(atPath: self.archiveURL.path) {
            do {
                let data = try Data(contentsOf: self.archiveURL)
                let archive = try JSONDecoder().decode(Archive.self, from: data)
                sessions = archive.sessions; nextName = archive.nextName
                storedGroups = archive.groupNames ?? []
                groupColors = archive.groupColors ?? [:]
                customColors = archive.customColors ?? [:]
                importedGroupFiles = Set(archive.importedGroupFiles ?? [])
            } catch {
                archiveHealthy = false
                status = "History unavailable"
                readError = "Could not read the existing session history. It has not been changed."
            }
        }
        if archiveHealthy {
            importLegacyGroups()
            seedRememberedGroup()
        }
        if startTimer { startMonitoring() }
    }
    /// The group preselected for the next block. Empty means no group.
    func rememberedGroup() -> String {
        let trimmed = nextName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || sameGroup(trimmed, "Focus session") { return "" }
        return groups().first { sameGroup($0, trimmed) } ?? trimmed
    }
    func rememberGroup(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || sameGroup(trimmed, "Focus session") {
            nextName = "Focus session"
        } else if let existing = groups().first(where: { sameGroup($0, trimmed) }) {
            nextName = existing
        } else if let valid = try? validatedGroupName(trimmed) {
            nextName = valid
        } else {
            nextName = "Focus session"
        }
        save()
    }
    private func seedRememberedGroup() {
        guard nextName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let recent = sessions.first(where: { !sameGroup($0.name, "Focus session") }),
              let name = try? validatedGroupName(recent.name) else { return }
        nextName = groups().first { sameGroup($0, name) } ?? name
        save()
    }
    func startMonitoring() {
        guard !monitoring else { return }
        monitoring = true
        watchDirectories()
        poll(importGroups: true, processIncoming: true)
    }

    private func watchDirectories() {
        directoryWatchers.forEach { $0.cancel() }
        let groups = groupDirectory, commands = commandDirectory
        let directories = [FocusBlock.supportURL, groups, commands]
        directoryWatchers = directories.compactMap { directory in
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let descriptor = open(directory.path, O_EVTONLY)
            guard descriptor >= 0 else { return nil }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor, eventMask: [.write, .rename, .delete, .revoke], queue: .main
            )
            source.setCancelHandler { close(descriptor) }
            source.setEventHandler { [weak self, weak source] in
                guard let self, let source else { return }
                if !source.data.intersection([.rename, .delete, .revoke]).isEmpty {
                    self.watchDirectories()
                }
                self.poll(importGroups: directory == groups, processIncoming: directory == commands)
            }
            source.resume()
            return source
        }
        watchingAllDirectories = directoryWatchers.count == directories.count
    }

    private func scheduleStatusCheck(deadline: Date? = nil, retry: Bool = false) {
        guard monitoring else { return }
        let watching = watchingAllDirectories
        let retryDate = retry || !watching ? Date().addingTimeInterval(FocusIdle.statusRetryInterval) : nil
        let nextCheck = [deadline, retryDate].compactMap { $0 }.min()
        if statusTimer?.fireDate == nextCheck { return }
        statusTimer?.invalidate()
        statusTimer = nil
        guard let nextCheck else { return }
        let timer = Timer(fire: nextCheck, interval: 0, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.statusTimer = nil
            if !watching { self.watchDirectories() }
            self.poll(importGroups: !watching, processIncoming: !watching)
        }
        timer.tolerance = FocusIdle.timerTolerance(until: nextCheck)
        RunLoop.main.add(timer, forMode: .common)
        statusTimer = timer
    }

    deinit {
        pauseConfirmation?.cancel()
        statusTimer?.invalidate()
        directoryWatchers.forEach { $0.cancel() }
    }
    /// `completion` receives whether the block started.
    func startBlock(minutes: Int, completion: ((Bool) -> Void)? = nil) {
        startBlock(until: Date().addingTimeInterval(Double(minutes * 60)), completion: completion)
    }

    /// `completion` receives whether the block started. `end` is the absolute end, so a break can match its clock.
    func startBlock(until end: Date, completion: ((Bool) -> Void)? = nil) {
        guard !startingBlock && !extendingBlock && !clearingBlock && !running else { completion?(false); return }
        guard end > Date() else {
            readError = "Choose a block that ends in the future."
            completion?(false)
            return
        }
        startingBlock = true
        readError = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await FocusBlock.start(until: end)
                self.startingBlock = false
                self.poll()
                completion?(true)
            } catch {
                self.startingBlock = false
                self.readError = error.localizedDescription
                completion?(false)
            }
        }
    }

    /// Lifts a block that a Pomodoro break owns. A focus round never calls this.
    func clearOwnedBlock(completion: ((Bool) -> Void)? = nil) {
        guard !clearingBlock && !startingBlock else { completion?(false); return }
        clearingBlock = true
        readError = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await FocusBlock.clearEarly()
                self.clearingBlock = false
                self.poll()
                completion?(true)
            } catch {
                self.clearingBlock = false
                self.readError = error.localizedDescription
                completion?(false)
            }
        }
    }
    @discardableResult func save() -> Bool {
        guard archiveHealthy else { return false }
        do {
            try FileManager.default.createDirectory(at: archiveURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(Archive(sessions: sessions, nextName: nextName, groupNames: storedGroups, importedGroupFiles: importedGroupFiles.sorted(), groupColors: groupColors, customColors: customColors))
            try data.write(to: archiveURL, options: .atomic)
            return true
        } catch { readError = "Could not save session history: \(error.localizedDescription)"; return false }
    }
    func extendBlock(by minutes: Int) {
        guard (1...240).contains(minutes) else {
            readError = "Enter between 1 and 240 minutes."
            return
        }
        guard !startingBlock else { return }
        pendingExtensions.append(minutes)
        processPendingExtensions()
    }

    private func processPendingExtensions() {
        guard !extendingBlock, !pendingExtensions.isEmpty else { return }
        extendingBlock = true
        let minutes = pendingExtensions.removeFirst()
        Task { @MainActor in
            defer {
                extendingBlock = false
                processPendingExtensions()
            }
            do {
                try await FocusBlock.extend(by: minutes)
                readError = nil
                poll()
            } catch {
                let message = error.localizedDescription
                if message == "The block was not changed." { return }
                readError = message
            }
        }
    }
    func poll(now: Date = Date(), importGroups: Bool = false, processIncoming: Bool = false) {
        guard archiveHealthy else { return }
        if importGroups { importLegacyGroups() }
        if processIncoming { processCommands() }
        do {
            // Sample the identity before reading so an atomic replacement during the read
            // cannot leave the cache keyed to a newer file than the data it contains.
            let revision = FileRevision(FocusBlock.statusURL)
            let unchanged = lastStatus.map { $0.revision == revision } ?? false
            let block: BlockState?
            if unchanged {
                block = lastStatus?.block
            } else {
                block = try FocusBlock.readStatus()
                lastStatus = (revision, block)
            }
            if let block {
                let active = block.isActive(at: now)
                if !unchanged || (running && !active) { apply(block, now: now) }
                scheduleStatusCheck(deadline: active ? block.countdownEnd : nil)
                updateBlockedApps(active ? block : nil)
            } else {
                scheduleStatusCheck()
                if status != "Ready for your next block" { status = "Ready for your next block" }
                setRunning(false)
                if requestedPause != nil { requestedPause = nil }
                if blockPaused { blockPaused = false }
                updateBlockedApps(nil)
            }
        } catch {
            lastStatus = nil
            scheduleStatusCheck(retry: true)
            if status != "Connection unavailable" { status = "Connection unavailable" }
            let message = "Could not read the block status. History is preserved; tracking will retry."
            if readError != message { readError = message }
        }
    }

    private func updateBlockedApps(_ block: BlockState?) {
        guard let onBlockedAppsChanged else { return }
        guard let block else {
            let wasBlockingApps = appRules?.identifiers.isEmpty == false
            appRules = nil
            if wasBlockingApps { onBlockedAppsChanged([], nil) }
            return
        }
        let revision = FileRevision(FocusBlock.blocklistURL)
        let previous = appRules
        let identifiers: Set<String>
        if let previous, previous.revision == revision, previous.apps == block.apps {
            identifiers = previous.identifiers
        } else {
            identifiers = FocusBlock.appIdentifiers(for: block.apps)
        }
        let remaining = block.paused ? block.remaining : nil
        appRules = (revision, block.apps, identifiers, block.end, block.paused, remaining)
        let changed: Bool
        if let previous {
            changed = identifiers != previous.identifiers || block.end != previous.end
                || block.paused != previous.paused || remaining != previous.remaining
        } else {
            changed = true
        }
        if changed { onBlockedAppsChanged(identifiers, block.countdownEnd) }
    }
    private func setRunning(_ next: Bool) {
        guard running != next else { return }
        running = next
    }

    func toggleBlockPause() {
        guard running, !startingBlock, requestedPause == nil else { return }
        do {
            let pause = !blockPaused
            try FocusBlock.writeHold(pause ? "pause" : "resume")
            if pause {
                let remaining = (try? FocusBlock.readStatus())?.end?.timeIntervalSinceNow
                    ?? sessions.first(where: { $0.actualEnd == nil })?.plannedEnd.timeIntervalSinceNow
                    ?? blockPausedRemaining
                blockPausedRemaining = max(0, remaining)
            } else {
                blockPausedRemaining = 0
            }
            blockPaused = pause
            requestedPause = pause
            readError = nil
            // The status file normally confirms the request immediately. Keep one cancellable
            // fallback for a missed event, then reconcile the optimistic state on timeout.
            pauseConfirmation = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(500))
                    self?.poll()
                    try await Task.sleep(for: .milliseconds(5500))
                } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.poll()
                guard self.requestedPause != nil else { return }
                self.requestedPause = nil
                self.lastStatus = nil
                self.poll()
                self.readError = "The block service did not confirm the pause change. Please try again."
            }
        } catch {
            readError = error.localizedDescription
        }
    }

    func apply(_ block: BlockState, now: Date) {
        guard archiveHealthy else { return }
        if readError != nil { readError = nil }
        let paused = block.running && block.paused
        if let requestedPause {
            if paused == requestedPause { self.requestedPause = nil }
            else if block.running { return }
            else { self.requestedPause = nil }
        }
        if blockPaused != paused { blockPaused = paused }
        if paused {
            let remaining = max(0, block.remaining ?? 0)
            if blockPausedRemaining != remaining { blockPausedRemaining = remaining }
        }
        if block.isActive(at: now) {
            guard let end = block.end else { status = "Waiting for the block to finish"; return }
            setRunning(true)
            if paused {
                if status != "Paused" { status = "Paused" }
            } else if status != "Block in progress" { status = "Block in progress" }
            if let i = sessions.firstIndex(where: { $0.actualEnd == nil }) {
                // Leave the committed end alone while paused so the history does not jump to a stale time.
                if !paused && sessions[i].plannedEnd != end { sessions[i].plannedEnd = end; save() }
            } else {
                let chosen = nextName.trimmingCharacters(in: .whitespacesAndNewlines)
                let sessionName = (chosen.isEmpty || sameGroup(chosen, "Focus session")) ? "Focus session" : chosen
                let session = Session(name: sessionName, start: now, plannedEnd: end, estimatedStart: false)
                sessions.insert(session, at: 0)
                save()
                onSessionStarted?(session.id)
            }
        } else {
            if blockPaused { blockPaused = false }
            setRunning(false)
            if status != "Ready for your next block" { status = "Ready for your next block" }
            var ended: Session?
            if let i = sessions.firstIndex(where: { $0.actualEnd == nil }) {
                if block.running, let end = block.end { sessions[i].plannedEnd = end }
                sessions[i].actualEnd = max(sessions[i].start, min(now, sessions[i].plannedEnd)); save()
                ended = sessions[i]
            }
            if let ended { onSessionEnded?(ended) }
        }
    }
    func setSessionGroup(_ id: UUID, to input: String, now: Date = Date()) throws {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { throw groupError("That session no longer exists.") }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = sameGroup(trimmed, "Focus session") ? "Focus session" : try validatedGroupName(trimmed)
        let canonical = groups().first { sameGroup($0, name) } ?? name
        // An open block that has already started keeps the elapsed time on its current group.
        if sessions[index].actualEnd == nil, !sameGroup(sessions[index].name, canonical), now > sessions[index].start {
            try splitActiveSession(at: index, to: canonical, now: now)
            return
        }
        let previousSessions = sessions
        let previousGroups = storedGroups
        let previousNextName = nextName
        // Keep groups that were previously represented only by this session.
        storedGroups = groups()
        if !sameGroup(canonical, "Focus session"), !storedGroups.contains(where: { sameGroup($0, canonical) }) {
            storedGroups.append(canonical)
        }
        sessions[index].name = canonical
        if sessions[index].actualEnd == nil {
            nextName = sameGroup(canonical, "Focus session") ? "Focus session" : canonical
        }
        if !save() {
            sessions = previousSessions
            storedGroups = previousGroups
            nextName = previousNextName
            throw groupError("Could not save the session. Try again.")
        }
    }

    /// Ends the open session at `now` and continues the same block under `name`.
    /// Time already spent stays with the original group. The time left belongs to `name`.
    private func splitActiveSession(at index: Int, to name: String, now: Date) throws {
        let current = sessions[index]
        let newEnd: Date
        if blockPaused {
            newEnd = now.addingTimeInterval(max(0, blockPausedRemaining))
        } else {
            newEnd = max(current.plannedEnd, now)
        }
        let previousSessions = sessions
        let previousGroups = storedGroups
        let previousNextName = nextName
        storedGroups = groups()
        if !sameGroup(name, "Focus session"), !storedGroups.contains(where: { sameGroup($0, name) }) {
            storedGroups.append(name)
        }
        var closed = current
        closed.actualEnd = now
        sessions[index] = closed
        sessions.insert(Session(name: name, start: now, plannedEnd: newEnd), at: 0)
        nextName = sameGroup(name, "Focus session") ? "Focus session" : name
        if !save() {
            sessions = previousSessions
            storedGroups = previousGroups
            nextName = previousNextName
            throw groupError("Could not save the session. Try again.")
        }
    }
    var groupDirectory: URL { archiveURL.deletingLastPathComponent().appendingPathComponent("groups", isDirectory: true) }
    func importLegacyGroups() {
        let urls = (try? FileManager.default.contentsOfDirectory(at: groupDirectory, includingPropertiesForKeys: nil)) ?? []
        let oldGroups = storedGroups
        let oldImported = importedGroupFiles
        for url in urls where url.pathExtension == "json" && !importedGroupFiles.contains(url.lastPathComponent) {
            guard let data = try? Data(contentsOf: url), let name = try? JSONDecoder().decode(String.self, from: data) else { continue }
            importedGroupFiles.insert(url.lastPathComponent)
            if let valid = try? validatedGroupName(name), !storedGroups.contains(where: { sameGroup($0, valid) }) { storedGroups.append(valid) }
        }
        if oldImported != importedGroupFiles && !save() {
            storedGroups = oldGroups
            importedGroupFiles = oldImported
        }
    }
    func groups() -> [String] {
        if let cachedGroups { return cachedGroups }
        var seen = Set<String>()
        var result: [String] = []
        func include(_ rawName: String) {
            guard seen.insert(rawName).inserted, let name = try? validatedGroupName(rawName) else { return }
            if !result.contains(where: { sameGroup($0, name) }) { result.append(name) }
        }
        storedGroups.forEach(include)
        for session in sessions { include(session.name) }
        result.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        cachedGroups = result
        return result
    }
    func addGroup(_ input: String, color: Color? = nil) throws {
        let name = try validatedGroupName(input)
        let exists = groups().contains(where: { sameGroup($0, name) })
        if exists {
            if color != nil { throw groupError("A group with that name already exists.") }
            return
        }
        let hex = try color.map(Self.colorHex)
        let previousGroups = storedGroups
        let previousColors = customColors
        let previousNextName = nextName
        storedGroups.append(name)
        if let hex {
            customColors[name] = hex
            nextName = name
        }
        if !save() {
            storedGroups = previousGroups
            customColors = previousColors
            nextName = previousNextName
            throw groupError("Could not save the group. Try again.")
        }
    }
    func renameGroup(_ oldInput: String, to newInput: String, color: Color? = nil) throws {
        let oldName = try validatedGroupName(oldInput)
        let newName = try validatedGroupName(newInput)
        let existing = groups()
        guard existing.contains(where: { sameGroup($0, oldName) }) else { throw groupError("That group no longer exists.") }
        guard !existing.contains(where: { sameGroup($0, newName) && !sameGroup($0, oldName) }) else { throw groupError("A group with that name already exists.") }
        let hex = try color.map(Self.colorHex)
        let previousGroups = storedGroups
        let previousSessions = sessions
        let previousNextName = nextName
        let previousColors = groupColors
        let previousCustomColors = customColors
        if let key = customColors.keys.first(where: { sameGroup($0, oldName) }), let color = customColors.removeValue(forKey: key) { customColors[newName] = color }
        if let key = groupColors.keys.first(where: { sameGroup($0, oldName) }), let color = groupColors.removeValue(forKey: key) { groupColors[newName] = color }
        if let hex { customColors[newName] = hex }
        storedGroups.removeAll { sameGroup($0, oldName) }
        storedGroups.append(newName)
        for index in sessions.indices where sameGroup(sessions[index].name, oldName) { sessions[index].name = newName }
        if sameGroup(nextName, oldName) { nextName = newName }
        if !save() {
            storedGroups = previousGroups; sessions = previousSessions; nextName = previousNextName; groupColors = previousColors; customColors = previousCustomColors
            throw groupError("Could not save the group. Try again.")
        }
    }
    static let palette: [Color] = [.blue, .green, .orange, .purple, .pink, .teal]
    func colorIndex(_ name: String) -> Int {
        if let key = groupColors.keys.first(where: { sameGroup($0, name) }), let index = groupColors[key], (0..<Self.palette.count).contains(index) { return index }
        return name.lowercased().utf8.reduce(0) { ($0 + Int($1)) % Self.palette.count }
    }
    func displayColor(_ name: String) -> Color {
        if let key = customColors.keys.first(where: { sameGroup($0, name) }), let hex = customColors[key], let value = UInt(hex, radix: 16) {
            return Color(red: Double((value >> 16) & 255) / 255, green: Double((value >> 8) & 255) / 255, blue: Double(value & 255) / 255)
        }
        return Self.palette[colorIndex(name)]
    }
    private static func colorHex(_ color: Color) throws -> String {
        guard let value = NSColor(color).usingColorSpace(.sRGB) else { throw groupError("Could not use that color.") }
        return String(format: "%02X%02X%02X", Int((value.redComponent * 255).rounded()), Int((value.greenComponent * 255).rounded()), Int((value.blueComponent * 255).rounded()))
    }
    func setCustomColor(_ name: String, color: Color) throws {
        let hex = try Self.colorHex(color)
        let previous = customColors
        if let key = customColors.keys.first(where: { sameGroup($0, name) }) { customColors.removeValue(forKey: key) }
        customColors[name] = hex
        if !save() { customColors = previous; throw groupError("Could not save the color.") }
    }
    func setColor(_ name: String, index: Int) throws {
        guard (0..<Self.palette.count).contains(index) else { throw groupError("Choose a color.") }
        let previous = groupColors
        let previousCustom = customColors
        if let key = customColors.keys.first(where: { sameGroup($0, name) }) { customColors.removeValue(forKey: key) }
        if let key = groupColors.keys.first(where: { sameGroup($0, name) }) { groupColors.removeValue(forKey: key) }
        groupColors[name] = index
        if !save() { groupColors = previous; customColors = previousCustom; throw groupError("Could not save the color.") }
    }
    func deleteGroup(_ input: String) throws {
        let name = try validatedGroupName(input)
        guard groups().contains(where: { sameGroup($0, name) }) else { throw groupError("That group no longer exists.") }
        let previousGroups = storedGroups, previousSessions = sessions, previousNextName = nextName
        storedGroups.removeAll { sameGroup($0, name) }
        for index in sessions.indices where sameGroup(sessions[index].name, name) { sessions[index].name = "Focus session" }
        if sameGroup(nextName, name) { nextName = "Focus session" }
        if !save() {
            storedGroups = previousGroups; sessions = previousSessions; nextName = previousNextName
            throw groupError("Could not delete the group. Try again.")
        }
    }
    var commandDirectory: URL { archiveURL.deletingLastPathComponent().appendingPathComponent("commands", isDirectory: true) }
    func processCommands() {
        let urls = (try? FileManager.default.contentsOfDirectory(at: commandDirectory, includingPropertiesForKeys: nil)) ?? []
        for url in urls.filter({ $0.pathExtension == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let data = try? Data(contentsOf: url), let command = try? JSONDecoder().decode(TrackerCommand.self, from: data) else { continue }
            var failure: String?
            do {
                switch command.type {
                case "renameSession":
                    guard let id = command.id else { throw groupError("That session no longer exists.") }
                    try setSessionGroup(id, to: command.name)
                case "setGroupColor":
                    guard let color = command.colorIndex, groups().contains(where: { sameGroup($0, command.name) }) else { throw groupError("That group no longer exists.") }
                    try setColor(command.name, index: color)
                case "deleteGroup":
                    try deleteGroup(command.name)
                case "addGroup":
                    try addGroup(command.name)
                case "renameGroup":
                    guard let oldName = command.oldName else { throw groupError("Choose a group to rename.") }
                    try renameGroup(oldName, to: command.name)
                case "show":
                    NotificationCenter.default.post(name: Notification.Name("FocusShowWindow"), object: nil)
                default:
                    throw groupError("The tracker could not understand this request.")
                }
            } catch { failure = error.localizedDescription }
            if command.response == true {
                let responseURL = url.deletingPathExtension().appendingPathExtension("result")
                let result = CommandResponse(ok: failure == nil, error: failure)
                guard let responseData = try? JSONEncoder().encode(result), (try? responseData.write(to: responseURL, options: .atomic)) != nil else { continue }
                try? FileManager.default.removeItem(at: url)
            } else if failure == nil {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
    func focus(group: String? = nil, from start: Date, to end: Date, now: Date = Date()) -> TimeInterval {
        sessions.reduce(0) { total, session in
            guard group == nil || sameGroup(session.name, group!) else { return total }
            let stop = session.actualEnd ?? min(now, session.plannedEnd)
            return total + max(0, min(end, stop).timeIntervalSince(max(start, session.start)))
        }
    }
    func focus(group: String, in day: Date, now: Date = Date()) -> TimeInterval {
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: day)
        let end = calendar.date(byAdding: .day, value: 1, to: start)!
        return sessions.filter { sameGroup($0.name, group) }.reduce(0) { sum, session in
            let stop = session.actualEnd ?? min(now, session.plannedEnd)
            return sum + max(0, min(end, stop).timeIntervalSince(max(start, session.start)))
        }
    }
    func focus(in day: Date, now: Date = Date()) -> TimeInterval {
        let cal = Calendar.current; let start = cal.startOfDay(for: day); let end = cal.date(byAdding: .day, value: 1, to: start)!
        return sessions.reduce(0) { total, session in
            let sessionEnd = session.actualEnd ?? min(now, session.plannedEnd)
            return total + max(0, min(end, sessionEnd).timeIntervalSince(max(start, session.start)))
        }
    }
}
func menuBarIcon() -> NSImage {
    let image = NSImage(size: NSSize(width: 24, height: 24), flipped: false) { _ in
        NSColor.black.setStroke()
        let spade = NSBezierPath()
        spade.move(to: NSPoint(x: 12, y: 23))
        spade.curve(to: NSPoint(x: 2, y: 9), controlPoint1: NSPoint(x: 9, y: 19), controlPoint2: NSPoint(x: 2, y: 15))
        spade.curve(to: NSPoint(x: 10, y: 6), controlPoint1: NSPoint(x: 2, y: 4), controlPoint2: NSPoint(x: 7, y: 4))
        spade.line(to: NSPoint(x: 8, y: 1.5)); spade.line(to: NSPoint(x: 16, y: 1.5)); spade.line(to: NSPoint(x: 14, y: 6))
        spade.curve(to: NSPoint(x: 22, y: 9), controlPoint1: NSPoint(x: 17, y: 4), controlPoint2: NSPoint(x: 22, y: 4))
        spade.curve(to: NSPoint(x: 12, y: 23), controlPoint1: NSPoint(x: 22, y: 15), controlPoint2: NSPoint(x: 15, y: 19))
        spade.close(); spade.lineWidth = 1.5; spade.lineJoinStyle = .round; spade.stroke()
        let skull = NSBezierPath(roundedRect: NSRect(x: 7, y: 9, width: 10, height: 9), xRadius: 4, yRadius: 4)
        skull.lineWidth = 1.3; skull.stroke()
        NSColor.black.setFill()
        NSBezierPath(ovalIn: NSRect(x: 8.5, y: 12, width: 2.3, height: 2.8)).fill()
        NSBezierPath(ovalIn: NSRect(x: 13.2, y: 12, width: 2.3, height: 2.8)).fill()
        let jaw = NSBezierPath(); jaw.move(to: NSPoint(x: 9, y: 10)); jaw.line(to: NSPoint(x: 9, y: 7)); jaw.line(to: NSPoint(x: 15, y: 7)); jaw.line(to: NSPoint(x: 15, y: 10)); jaw.lineWidth = 1.3; jaw.stroke()
        return true
    }
    if let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 48, pixelsHigh: 48, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0), let context = NSGraphicsContext(bitmapImageRep: bitmap) {
        bitmap.size = NSSize(width: 24, height: 24)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: 2, y: 2)
        image.draw(in: NSRect(x: 0, y: 0, width: 24, height: 24), from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        let rendered = NSImage(size: NSSize(width: 18, height: 18))
        rendered.addRepresentation(bitmap)
        rendered.isTemplate = true
        return rendered
    }
    image.size = NSSize(width: 18, height: 18)
    image.isTemplate = true
    return image
}
struct GroupIconButton: View {
    let symbol: String
    let label: String
    var destructive = false
    let action: () -> Void
    @State private var hovered = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13))
                .foregroundColor(hovered ? (destructive ? .red : .accentColor) : .secondary)
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: 5).fill((destructive ? Color.red : Color.accentColor).opacity(hovered ? 0.16 : 0)))
        }.buttonStyle(.plain).help(label).accessibilityLabel(label)
        .animation(.easeOut(duration: 0.12), value: hovered).onHover { hovered = $0 }
    }
}
struct GroupActions: View {
    let name: String
    let duration: String?
    let color: Color
    let rename: () -> Void
    let remove: () -> Void
    @State private var hovered = false
    var body: some View {
        HStack {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(name)
            Spacer()
            if let duration { Text(duration).monospacedDigit().foregroundColor(.secondary) }
            GroupIconButton(symbol: "pencil", label: "Rename " + name, action: rename)
            GroupIconButton(symbol: "trash", label: "Delete " + name, destructive: true, action: remove)
        }.padding(.horizontal, 6).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(hovered ? 0.08 : 0)))
        .animation(.easeOut(duration: 0.15), value: hovered).onHover { hovered = $0 }
    }
}
struct GroupEditorRequest: Identifiable {
    let id = UUID()
    let original: String?
}
struct GroupEditor: View {
    @ObservedObject var store: Store
    let original: String?
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var selectedColor: Color
    @State private var error: String?
    @FocusState private var nameFocused: Bool
    init(store: Store, original: String?) {
        self.store = store
        self.original = original
        _name = State(initialValue: original ?? "")
        _selectedColor = State(initialValue: original.map { store.displayColor($0) } ?? .blue)
    }
    private func save() {
        do {
            if let original { try store.renameGroup(original, to: name, color: selectedColor) }
            else { try store.addGroup(name, color: selectedColor) }
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(original == nil ? "New Group" : "Edit Group").font(.headline)
            TextField("Subject or group", text: $name)
                .focused($nameFocused)
                .onSubmit(save)
            HStack(spacing: 8) {
                ForEach(Array(Store.palette.enumerated()), id: \.offset) { index, color in
                    Button { selectedColor = color } label: {
                        Circle().fill(color).frame(width: 18, height: 18)
                            .overlay {
                                if selectedColor == color {
                                    Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                                }
                            }
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(["Blue", "Green", "Orange", "Purple", "Pink", "Teal"][index])
                    .accessibilityAddTraits(selectedColor == color ? .isSelected : [])
                }
                Spacer()
                ColorPicker("Custom color", selection: $selectedColor, supportsOpacity: false)
                    .labelsHidden()
                    .help("Choose a custom color")
            }
            if let error { Text(error).font(.caption).foregroundColor(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 360)
        .defaultFocus($nameFocused, true)
    }
}
struct SessionGroupEditor: View {
    @ObservedObject var store: Store
    let session: Session
    @Environment(\.dismiss) private var dismiss
    @State private var selectedGroup: String
    @State private var newGroup = ""
    @State private var error: String?
    @FocusState private var newGroupFocused: Bool

    init(store: Store, session: Session) {
        self.store = store
        self.session = session
        let current = store.groups().first { sameGroup($0, session.name) } ?? "Focus session"
        _selectedGroup = State(initialValue: current)
    }

    private func save() {
        do {
            try store.setSessionGroup(session.id, to: selectedGroup.isEmpty ? newGroup : selectedGroup)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }

    private var switchesLiveBlock: Bool { session.actualEnd == nil }
    private var currentGroupLabel: String {
        sameGroup(session.name, "Focus session") ? "No group" : session.name
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(switchesLiveBlock ? "Switch group" : "Edit Session").font(.headline)
            if switchesLiveBlock {
                Text("Time already spent stays with \(currentGroupLabel). The time left counts toward the group you choose.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(sessionTimeText(session)).font(.caption).foregroundColor(.secondary)
            }
            Picker("Group", selection: $selectedGroup) {
                Text("No group").tag("Focus session")
                ForEach(store.groups(), id: \.self) { name in Text(name).tag(name) }
                Divider()
                Text("New group…").tag("")
            }
            .onChange(of: selectedGroup) { value in
                error = nil
                newGroupFocused = value.isEmpty
            }
            if selectedGroup.isEmpty {
                TextField("New group name", text: $newGroup)
                    .focused($newGroupFocused)
                    .onSubmit(save)
            }
            if let error { Text(error).font(.caption).foregroundColor(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(switchesLiveBlock ? "Switch" : "Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedGroup.isEmpty && newGroup.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(16).frame(width: 300)
    }
}
struct SessionGroupButton: View {
    @ObservedObject var store: Store
    let session: Session
    @State private var isEditing = false

    private var switchesLiveBlock: Bool { session.actualEnd == nil }

    var body: some View {
        GroupIconButton(
            symbol: switchesLiveBlock ? "arrow.left.arrow.right" : "pencil",
            label: switchesLiveBlock ? "Switch the rest of this block to another group" : "Change this session’s group"
        ) { isEditing = true }
        .accessibilityLabel(switchesLiveBlock
            ? "Switch group for \(session.name)"
            : "Edit group for \(session.name), \(sessionTimeText(session))")
        .accessibilityIdentifier("edit-session-\(session.id.uuidString)")
        .popover(isPresented: $isEditing) { SessionGroupEditor(store: store, session: session) }
    }
}
let focusActionTint = Color(nsColor: .systemBlue)

let focusControlTint = Color(nsColor: NSColor(name: nil) { appearance in
    let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    return NSColor(white: dark ? 0.68 : 0.34, alpha: 1)
})

private let dashboardBackground = NSColor(name: nil) { appearance in
    if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
        return NSColor(calibratedWhite: 0.14, alpha: 1)
    }
    return NSColor(calibratedWhite: 0.96, alpha: 1)
}

private struct WeeklyWindowMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let material = NSVisualEffectView()
        material.material = .underWindowBackground
        material.blendingMode = .behindWindow
        material.state = .followsWindowActiveState
        return material
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// Page zoom steps, matching the sizes Chrome offers around 100%.
/// Zoom scales the content inside the current window. The window frame stays put.
enum WindowZoom {
    static let steps: [Double] = [0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3]

    static func nearestIndex(_ value: Double) -> Int {
        steps.indices.min { abs(steps[$0] - value) < abs(steps[$1] - value) } ?? steps.firstIndex(of: 1) ?? 0
    }

    /// `direction` is 1 to zoom in, -1 to zoom out, and 0 to return to 100%.
    static func step(_ value: Double, by direction: Int) -> Double {
        if direction == 0 { return 1 }
        let index = nearestIndex(value)
        return steps[min(max(0, index + direction), steps.count - 1)]
    }

    /// Size to lay out before `scaleEffect(zoom)`, so the scaled content fills `window`.
    static func layoutSize(fitting window: CGSize, zoom: Double) -> CGSize {
        let scale = max(zoom, steps[0])
        return CGSize(width: max(window.width / scale, 1), height: max(window.height / scale, 1))
    }

    /// Layout points that become `points` on screen after `scaleEffect(zoom)`.
    /// The window's side margin stays the same size while the panes reflow.
    static func screenInset(_ points: CGFloat, zoom: Double) -> CGFloat {
        let scale = max(zoom, steps[0])
        return points / scale
    }

    /// Inner geometry readers can report the scaled window. Cap them to the layout box.
    static func fitted(_ measured: CGSize, limit: CGSize) -> CGSize {
        guard limit.width > 1, limit.height > 1 else { return measured }
        return CGSize(width: min(max(measured.width, 1), limit.width), height: min(max(measured.height, 1), limit.height))
    }
}

private struct DashboardZoomKey: EnvironmentKey {
    static let defaultValue = 1.0
}

private struct DashboardLayoutSizeKey: EnvironmentKey {
    static let defaultValue = CGSize.zero
}

extension EnvironmentValues {
    var dashboardZoom: Double {
        get { self[DashboardZoomKey.self] }
        set { self[DashboardZoomKey.self] = newValue }
    }

    var dashboardLayoutSize: CGSize {
        get { self[DashboardLayoutSizeKey.self] }
        set { self[DashboardLayoutSizeKey.self] = newValue }
    }
}

/// Measures the layout box, not the scaled window, and clips to it.
struct MeasuredPage<Content: View>: View {
    @Environment(\.dashboardLayoutSize) private var layoutSize
    @ViewBuilder var content: (CGSize) -> Content

    var body: some View {
        GeometryReader { geometry in
            let size = WindowZoom.fitted(geometry.size, limit: layoutSize)
            content(size)
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .clipped()
        }
    }
}

final class DashboardWindowState: ObservableObject {
    let shortcuts = FocusShortcuts()
    @Published var visible = false
    @Published var zoom: Double
    @Published var zoomHUD = false
    var resize: ((Bool, Bool, String, Bool) -> Void)?
    var updateChrome: ((Bool, Bool) -> Void)?
    private var hideZoomHUD: DispatchWorkItem?

    init() {
        let stored = UserDefaults.standard.double(forKey: "windowZoom")
        zoom = stored == 0 ? 1 : WindowZoom.steps[WindowZoom.nearestIndex(stored)]
    }

    func changeZoom(by direction: Int) {
        let next = WindowZoom.step(zoom, by: direction)
        if next != zoom {
            zoom = next
            UserDefaults.standard.set(next, forKey: "windowZoom")
        }
        zoomHUD = true
        hideZoomHUD?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.zoomHUD = false }
        hideZoomHUD = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: work)
    }
    var wantsLargeWindow = false
    var wantsSpotifyWindow = false
    var spotifyPosition = "bottom"
    var spotifyCenterLyrics = false

    func requestSize(large: Bool, showsSpotify: Bool, spotifyPosition: String, centerLyrics: Bool = false) {
        wantsLargeWindow = large
        wantsSpotifyWindow = showsSpotify && !large
        self.spotifyPosition = spotifyPosition
        self.spotifyCenterLyrics = centerLyrics && spotifyPosition == "center"
        resize?(large, wantsSpotifyWindow, spotifyPosition, self.spotifyCenterLyrics)
    }
}

private struct HoverNavButton: View {
    let title: String
    let icon: String
    let selected: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.callout.weight(selected ? .semibold : .regular))
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(selected ? Color.primary.opacity(0.09) : Color.primary.opacity(hovered ? 0.07 : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.12), value: hovered)
        .onHover { hovered = $0 }
    }
}

struct Dashboard: View {
    @ObservedObject var store: Store
    @ObservedObject var pomodoro: PomodoroController
    @ObservedObject var windowState: DashboardWindowState
    let isDemo: Bool
    let previewTimer: Bool
    var snapshot = false
    @AppStorage("expandedFocusMode") private var expanded = true
    @AppStorage("showSpotify") private var showSpotify = true
    @AppStorage("musicSource") private var musicSource = "auto"
    @AppStorage("spotifyPosition") private var spotifyPosition = "bottom"
    @AppStorage("spotifySplit") private var spotifySplit = 50.0
    @AppStorage("spotifyAlbumTint") private var spotifyAlbumTint = true
    @AppStorage("spotifyLargeArtwork") private var spotifyLargeArtwork = false
    @AppStorage("spotifyCenterLyrics") private var spotifyCenterLyrics = false
    @AppStorage("focusTimerPosition") private var focusTimerPosition = 50.0
    @AppStorage("focusSpotifyGap") private var focusSpotifyGap = 8.0
    @AppStorage("focusBottomSpotifyGap") private var focusBottomSpotifyGap = 16.0
    @AppStorage("focusDialScale") private var focusDialScale = 100.0
    @AppStorage("focusSpotifyWidth") private var focusSpotifyWidth = 100.0
    @State private var page: Page
    @State private var range: StatisticsRange
    @State private var selectedPeriod: Date?
    @State private var groupFilter: String?
    @State private var groupEditor: GroupEditorRequest?
    @State private var scheduleBlock = false
    @State private var exportSessions = false
    @AppStorage(FocusThemeCatalog.dialColorKey) private var dialColor = "007AFF"
    @AppStorage("timerMode") private var timerMode = "block"
    @AppStorage(PomodoroSettings.Key.display) private var pomodoroDisplay = PomodoroDisplay.digits
    @AppStorage("showBlockTimer") private var showBlockTimer = true
    @AppStorage("settingsStyle") private var settingsStyle = "popup"
    @State private var showSettings = false
    @State private var showLayoutControls = false
    @State private var showBlocklist = false
    @State private var blockMinutes: Double = 35

    private enum Page { case timer, history, groups, settings, blocklist }
    private var previewPomodoro: Bool {
        CommandLine.arguments.contains("--preview-pomodoro") || CommandLine.arguments.contains("--export-pomodoro")
    }
    private var previewSettings: Bool {
        CommandLine.arguments.contains("--preview-settings") || CommandLine.arguments.contains("--export-settings")
    }
    private var previewBlocklist: Bool {
        CommandLine.arguments.contains("--preview-blocklist") || CommandLine.arguments.contains("--export-blocklist")
    }
    private var selectedTimerMode: String {
        if isDemo && previewPomodoro { return "pomodoro" }
        return showBlockTimer || store.running || store.startingBlock ? timerMode : "pomodoro"
    }
    private var largeTimer: Bool { isDemo ? previewTimer : expanded }
    private var settingsAsOverlay: Bool { settingsStyle == "overlay" || (isDemo && previewSettings) }
    private var useLargeWindow: Bool {
        page == .history || page == .blocklist || (page == .settings && settingsAsOverlay) || (page == .timer && largeTimer)
    }
    private var showsWeeklyCalendar: Bool { page == .history }

    private var useRegularSpotifyWindow: Bool { page == .timer && !largeTimer && showSpotify && !isDemo }

    init(store: Store, pomodoro: PomodoroController, windowState: DashboardWindowState, isDemo: Bool, previewTimer: Bool, snapshot: Bool = false) {
        self.store = store
        self.pomodoro = pomodoro
        self.windowState = windowState
        self.isDemo = isDemo
        self.previewTimer = previewTimer
        self.snapshot = snapshot
        let arguments = CommandLine.arguments
        let settingsPreview = arguments.contains("--preview-settings") || arguments.contains("--export-settings")
        let blocklistPreview = arguments.contains("--preview-blocklist") || arguments.contains("--export-blocklist")
        _page = State(initialValue: settingsPreview ? .settings : blocklistPreview ? .blocklist : (isDemo && !previewTimer ? .history : .timer))
        _range = State(initialValue: isDemo && arguments.contains("--preview-month") ? .month : .week)
    }

    var body: some View {
        let zoom = windowState.zoom
        GeometryReader { proxy in
            let viewport = proxy.size
            let layout = WindowZoom.layoutSize(fitting: viewport, zoom: zoom)
            ZStack(alignment: .topTrailing) {
                dashboardBody
                    .environment(\.dashboardZoom, zoom)
                    .environment(\.dashboardLayoutSize, layout)
                    .frame(width: layout.width, height: layout.height, alignment: .topLeading)
                    .clipped()
                    .scaleEffect(zoom, anchor: .center)
                    .frame(width: viewport.width, height: viewport.height)
                if windowState.zoomHUD {
                    Text("\(Int((zoom * 100).rounded()))%")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                        )
                        .padding(12)
                        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .topTrailing)))
                        .accessibilityLabel("Zoom \(Int((zoom * 100).rounded())) percent")
                }
            }
            .frame(width: viewport.width, height: viewport.height)
            .clipped()
        }
        .animation(.easeOut(duration: 0.16), value: windowState.zoomHUD)
        .animation(.easeOut(duration: 0.12), value: zoom)
        .onReceive(windowState.shortcuts.dashboardCommands) { invocation in
            invocation.handled = performShortcut(invocation)
        }
        .sheet(item: $groupEditor) { GroupEditor(store: store, original: $0.original) }
        .sheet(isPresented: $scheduleBlock) {
            CalendarPlanSheet(start: Calendar.current.date(byAdding: .hour, value: 1, to: .now) ?? .now,
                              minutes: Int(blockMinutes))
        }
        .sheet(isPresented: $exportSessions) {
            CalendarExportSheet(store: store, initialGroup: groupFilter)
        }
        .sheet(isPresented: $showBlocklist) {
            BlocklistEditor(isDemo: isDemo)
        }
        .environmentObject(windowState.shortcuts)
    }

    private var dashboardBody: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            switch page {
            case .timer:
                if largeTimer {
                    FocusMode(store: store, pomodoro: pomodoro, minutes: $blockMinutes, timerMode: selectedTimerMode,
                              musicEnabled: (showSpotify || isDemo) && !previewPomodoro,
                              windowActive: windowState.visible, isDemo: isDemo)
                } else { compactTimer }
            case .history:
                FocusCountdown(active: store.running && !store.blockPaused && windowState.visible, interval: FocusIdle.historyInterval) { date in
                    FocusHistory(store: store, isDemo: isDemo, now: max(date, Date()), editGroup: editGroup,
                                 deleteGroup: deleteGroup, range: $range, selected: $selectedPeriod, groupFilter: $groupFilter)
                }
            case .groups:
                groupManagement
            case .settings:
                settingsOverlay
            case .blocklist:
                BlocklistEditor(isDemo: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if showsWeeklyCalendar {
                WeeklyWindowMaterial()
                    .overlay(Color(nsColor: dashboardBackground).opacity(0.35))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            } else {
                Color(nsColor: dashboardBackground)
            }
        }
        .onAppear {
            if !snapshot {
                updateWindowSize()
                updateWindowChrome()
            }
        }
        .onChange(of: page) { _ in if !snapshot { updateWindowChrome() } }
        .onChange(of: range) { _ in if !snapshot { updateWindowChrome() } }
        .onChange(of: useLargeWindow) { _ in updateWindowSize() }
        .onChange(of: useRegularSpotifyWindow) { _ in updateWindowSize() }
        .onChange(of: spotifyPosition) { _ in updateWindowSize() }
        .onChange(of: settingsStyle) { style in
            if style == "overlay" {
                showSettings = false
                page = .settings
            } else if page == .settings {
                page = .timer
                showSettings = true
            }
            updateWindowSize()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("SelfControlTrackerSessionStarted"))) { _ in
            page = .timer
        }
    }

    private var toolbar: some View {
        HStack(spacing: useLargeWindow ? 12 : 7) {
            HStack(spacing: 4) {
                navButton("Timer", icon: "timer", destination: .timer)
                navButton("Statistics", icon: "chart.bar", destination: .history)
            }
            .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 0)
            if page == .history {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Button { exportSessions = true } label: { Label("Export", systemImage: "square.and.arrow.up") }
                            .help("Export study blocks to Apple Calendar, Google Calendar, Notion Calendar, or an ICS file.")
                            .fixedSize()
                            .buttonHover()
                        Button { scheduleBlock = true } label: { Label("Schedule", systemImage: "calendar.badge.plus") }
                            .fixedSize()
                            .buttonHover()
                    }
                    HStack(spacing: 6) {
                        Button { exportSessions = true } label: { Image(systemName: "square.and.arrow.up") }
                            .accessibilityLabel("Export sessions to Calendar")
                            .buttonHover()
                        Button { scheduleBlock = true } label: { Image(systemName: "calendar.badge.plus") }
                            .accessibilityLabel("Schedule Block")
                            .buttonHover()
                    }
                }
                .disabled(isDemo)
            }
            if page == .timer {
                if showBlockTimer {
                    TimerModePicker(mode: Binding(get: { selectedTimerMode }, set: { timerMode = $0 }))
                        .disabled(isDemo || store.running || store.startingBlock || pomodoro.cycle.isActive)
                }
                Button { showBlocklist = true } label: {
                    Image(systemName: "list.bullet.rectangle").frame(width: 20)
                }
                .buttonStyle(.borderless)
                .tint(focusControlTint)
                .accessibilityLabel("Edit blocklist")
                .help("Edit the apps and websites blocked by both timers")
                .disabled(isDemo)
                .buttonHover()

                let showsMusic = showSpotify || isDemo
                let stacksMusic = showsMusic && (spotifyPosition == "bottom" || spotifyPosition == "center")
                if largeTimer {
                    Button { showLayoutControls.toggle() } label: {
                        Label("Layout", systemImage: "slider.horizontal.3")
                    }
                    .tint(focusControlTint)
                    .help("Adjust the timer and music layout")
                    .buttonHover()
                    .popover(isPresented: $showLayoutControls) {
                        VStack(alignment: .leading, spacing: 12) {
                            if stacksMusic {
                                Slider(value: $focusTimerPosition, in: 20...80) {
                                    Text("Timer position")
                                } minimumValueLabel: {
                                    Text("Higher")
                                } maximumValueLabel: {
                                    Text("Lower")
                                }
                                .tint(focusActionTint)
                            }
                            TimerSizeSlider()
                            if stacksMusic {
                                Slider(value: spotifyPosition == "bottom" ? $focusBottomSpotifyGap : $focusSpotifyGap,
                                       in: 0...120) {
                                    Text("Spotify gap")
                                }
                                .tint(focusActionTint)
                                Slider(value: $focusSpotifyWidth, in: 60...140, step: 5) {
                                    Text("Spotify width")
                                }
                                .tint(focusActionTint)
                                .accessibilityValue("\(Int(focusSpotifyWidth)) percent")
                            } else if showsMusic {
                                Slider(value: $spotifySplit, in: 30...70) {
                                    Text("Timer width")
                                }
                                .tint(focusActionTint)
                                .accessibilityValue("\(Int(spotifySplit)) percent")
                            }
                            Button("Reset Layout") {
                                focusDialScale = 100
                                if stacksMusic {
                                    focusTimerPosition = 50
                                    focusSpotifyWidth = 100
                                    if spotifyPosition == "bottom" {
                                        focusBottomSpotifyGap = 16
                                    } else {
                                        focusSpotifyGap = 8
                                    }
                                } else if showsMusic {
                                    spotifySplit = 50
                                }
                            }
                        }
                        .padding(16)
                        .frame(width: 320)
                    }
                }
                Button {
                    expanded.toggle()
                } label: {
                    Image(systemName: largeTimer ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .frame(width: 20)
                }
                .buttonStyle(.borderless)
                .tint(focusControlTint)
                .accessibilityLabel(largeTimer ? "Compact" : "Focus Mode")
                .help(largeTimer ? "Compact" : "Focus Mode")
                .disabled(isDemo)
                .buttonHover()
            }
            Button(action: toggleSettings) {
                Image(systemName: page == .settings || showSettings ? "gearshape.fill" : "gearshape").frame(width: 20)
            }
            .buttonStyle(.borderless)
            .tint(focusControlTint)
            .accessibilityLabel("Settings")
            .help(settingsAsOverlay ? "Open settings overlay" : "Open settings popup")
            .buttonHover()
            .popover(isPresented: Binding(
                get: { showSettings && !settingsAsOverlay },
                set: { showSettings = $0 }
            ), arrowEdge: .bottom) {
                ScrollView {
                    settingsForm
                }
                .frame(width: 440)
                .frame(maxHeight: 560)
            }

        }
        .padding(.horizontal, WindowZoom.screenInset(useLargeWindow ? 22 : 10, zoom: windowState.zoom))
        .padding(.vertical, useLargeWindow ? 12 : 7)
    }

    private var settingsOverlay: some View {
        VStack(spacing: 0) {
            ScrollView {
                settingsForm
                    .frame(maxWidth: 620, alignment: .leading)
                    .frame(maxWidth: .infinity)
            }
            Divider()
            HStack {
                Text("Settings stay over this window until you close them.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done") { page = .timer }
                    .keyboardShortcut(.cancelAction)
                    .buttonHover()
            }
            .padding(.horizontal, WindowZoom.screenInset(22, zoom: windowState.zoom))
            .padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var settingsForm: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Settings").font(.headline)

            settingsSection("Window") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Open settings as")
                    Picker("Open settings as", selection: $settingsStyle) {
                        Text("Popup").tag("popup")
                        Text("Overlay").tag("overlay")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .help("Popup opens next to the gear. Overlay fills this window.")
                }
            }

            settingsSection("Theme") {
                FocusThemeSettings()
            }

            settingsSection("Focus") {
                Toggle("Expanded Focus Mode", isOn: $expanded)
                    .onChange(of: expanded) { _ in page = .timer }
                Toggle("Show music panel", isOn: $showSpotify)
                if showSpotify {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Music source")
                        Picker("Music source", selection: $musicSource) {
                            Text("Automatic").tag("auto")
                            Text("Spotify").tag("spotify")
                            Text("Apple Music").tag("music")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .help("Automatic uses whichever player is playing, or the one that is open.")
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Panel position")
                        Picker("Panel position", selection: $spotifyPosition) {
                            Text("Bottom").tag("bottom")
                            Text("Left").tag("left")
                            Text("Center").tag("center")
                            Text("Right").tag("right")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                    Toggle("Tint panel from album art", isOn: $spotifyAlbumTint)
                    Toggle("Use large album artwork", isOn: $spotifyLargeArtwork)
                    if spotifyPosition == "center" {
                        Toggle("Show lyrics on the right", isOn: $spotifyCenterLyrics)
                            .onChange(of: spotifyCenterLyrics) { _ in updateWindowSize() }
                    }

                    if spotifyPosition != "center" && spotifyPosition != "bottom" {
                        HStack {
                            Text("Timer").font(.caption)
                            Spacer()
                            Text("\(Int(spotifySplit)) / \(Int(100 - spotifySplit))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("Music").font(.caption)
                        }
                        Slider(value: $spotifySplit, in: 30...70, step: 5)
                            .tint(focusActionTint)
                            .accessibilityLabel("Timer and music split")
                            .accessibilityValue("\(Int(spotifySplit)) percent timer")
                        HStack(spacing: 6) {
                            splitPreset("1:1", 50)
                            splitPreset("60/40", 60)
                            splitPreset("70/30", 70)
                        }
                    }
                }
            }

            settingsSection("Block") {
                Toggle("Show Block timer", isOn: $showBlockTimer)
                    .disabled(isDemo || store.running || store.startingBlock || pomodoro.cycle.isActive)
                Text("Turn this off to show only Pomodoro. Pomodoro focus rounds still use your blocklist.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !isDemo {
                    if FocusBlock.touchIDConfigured {
                        FocusTouchIDSettings(disabled: store.running || store.startingBlock)
                    } else {
                        Text("Touch ID for sudo is not configured on this Mac, so Focus will ask for your administrator password. To enable it, add `auth sufficient pam_tid.so` to `/etc/pam.d/sudo_local`.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Button {
                    showSettings = false
                    showBlocklist = true
                } label: {
                    Label("Edit blocklist…", systemImage: "list.bullet.rectangle")
                }
                .help("Choose the websites and apps this block closes.")
                .buttonHover()
                Button {
                    showSettings = false
                    promptExtend()
                } label: {
                    Label("Extend block…", systemImage: "goforward.plus")
                }
                .disabled(isDemo || !store.running)
                .help(store.running
                      ? "Add minutes to the block that is already running."
                      : "Start a block first, then add more time here.")
                .buttonHover()
                Text(store.running
                     ? "Pause freezes the countdown while you step away. The block stays on, and it still cannot be ended early."
                     : "You can add time once a block starts. Pause freezes the countdown without ending the block.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            FocusShortcutSettings()
            Divider()

            settingsSection("End sound") {
                SessionEndSoundControls(showsHeading: false)
                Text("Plays with the green finish HUD when a block or Pomodoro phase ends.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            settingsSection("Spotify") {
                if showSpotify {
                    Button("Queue account…") {
                        page = .timer
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NotificationCenter.default.post(name: Notification.Name("SelfControlTrackerSpotifyAccount"), object: nil) }
                    }
                    .help("Sign in with Spotify Web API to show the upcoming queue.")
                    .buttonHover()
                } else {
                    Text("Turn on the music panel and use Spotify to connect queue access.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            settingsSection("Organization") {
                Button("Manage groups") { page = .groups; showSettings = false }
                    .buttonHover()
                Button {
                    showSettings = false
                    page = .history
                    exportSessions = true
                } label: {
                    Label("Export sessions…", systemImage: "square.and.arrow.up")
                }
                .help("Export study blocks to Apple Calendar, Google Calendar, Notion Calendar, or an ICS file.")
                .disabled(isDemo)
                .buttonHover()
            }

            settingsSection("About", showsDivider: false) {
                FocusAboutSettings(isDemo: isDemo)
            }
        }
        .toggleStyle(.checkbox)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func settingsSection<Content: View>(_ title: String, showsDivider: Bool = true, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
            if showsDivider { Divider().padding(.top, 4) }
        }
    }

    private func splitPreset(_ title: String, _ value: Double) -> some View {
        Button(title) { spotifySplit = value }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .help("Set layout to \(title)")
            .buttonHover()
    }

    private func navButton(_ title: String, icon: String, destination: Page) -> some View {
        HoverNavButton(title: title, icon: icon, selected: page == destination) {
            page = destination
        }
        .accessibilityAddTraits(page == destination ? .isSelected : [])
    }

    private var showsPomodoro: Bool {
        if pomodoro.cycle.phase == .focus || pomodoro.cycle.phase.isBreak { return true }
        return !store.running && (selectedTimerMode == "pomodoro" || pomodoro.cycle.isActive)
    }

    @ViewBuilder private var compactTimer: some View {
        if showSpotify && !isDemo {
            MeasuredPage { size in
                let inset = WindowZoom.screenInset(22, zoom: windowState.zoom)
                let contentWidth = max(0, size.width - inset * 2)
                ScrollView(.vertical) {
                    Group {
                        if spotifyPosition == "bottom" {
                            VStack(spacing: 16) {
                                compactTimerContent
                                    .frame(maxWidth: .infinity)
                                SpotifyPanel(active: windowState.visible, isDemo: false)
                                    .frame(maxWidth: min(760, contentWidth))
                                    .frame(minHeight: 180)
                            }
                        } else if spotifyPosition == "center" {
                            VStack(spacing: 12) {
                                Spacer(minLength: 4)
                                compactTimerContent
                                    .frame(maxWidth: .infinity)
                                Spacer(minLength: 8)
                                SpotifyPanel(
                                    active: windowState.visible,
                                    isDemo: false,
                                    lyricsPlacement: spotifyCenterLyrics ? .trailing : .below
                                )
                                .frame(maxWidth: min(spotifyCenterLyrics ? 920 : 660, contentWidth))
                            }
                            .frame(minHeight: size.height)
                        } else {
                            let widths = FocusMode.sidePaneWidths(total: contentWidth, split: spotifySplit)
                            HStack(spacing: 0) {
                                if spotifyPosition == "left" {
                                    SpotifyPanel(active: windowState.visible, isDemo: false)
                                        .frame(width: widths.spotify, alignment: .topLeading)
                                        .clipped()
                                    FocusSplitDivider(width: contentWidth, timerIsLeft: false, split: $spotifySplit)
                                    compactTimerContent.frame(width: widths.timer).clipped()
                                } else {
                                    compactTimerContent.frame(width: widths.timer).clipped()
                                    FocusSplitDivider(width: contentWidth, timerIsLeft: true, split: $spotifySplit)
                                    SpotifyPanel(active: windowState.visible, isDemo: false)
                                        .frame(width: widths.spotify, alignment: .topLeading)
                                        .clipped()
                                }
                            }
                            .frame(minHeight: size.height)
                        }
                    }
                    .frame(width: contentWidth, alignment: .center)
                    .clipped()
                    .padding(.horizontal, inset)
                    .frame(width: size.width, alignment: .top)
                }
            }
        } else if showsPomodoro {
            GeometryReader { geometry in
                ScrollView {
                    compactTimerContent.frame(minHeight: geometry.size.height)
                }
            }
        } else {
            compactTimerContent
        }
    }

    private var compactTimerContent: some View {
        VStack(spacing: 16) {
            if showsPomodoro {
                PomodoroPanel(store: store, pomodoro: pomodoro, disabled: isDemo, windowActive: windowState.visible)
            } else if store.running, let session = store.sessions.first(where: { $0.actualEnd == nil }) {
                HStack(spacing: 6) {
                    Circle().fill(store.displayColor(session.name)).frame(width: 8, height: 8)
                    Text(session.name == "Focus session" ? "No group" : session.name).lineLimit(1)
                    SessionGroupButton(store: store, session: session)
                }
                .font(.callout).foregroundStyle(.secondary)
                FocusCountdown(active: windowState.visible && !store.blockPaused) { date in
                    let seconds = store.blockPaused ? store.blockPausedRemaining : session.plannedEnd.timeIntervalSince(date)
                    VStack(spacing: 4) {
                        Text(countdownText(seconds))
                            .font(.system(size: 42)).monospacedDigit().lineLimit(1)
                        if store.blockPaused {
                            Text("Paused").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                BlockTimeControls(disabled: isDemo, extend: { store.extendBlock(by: $0) }, custom: { promptExtendBlock(store) },
                                  paused: store.blockPaused, pause: isDemo ? nil : { store.toggleBlockPause() })
            } else {
                Text(store.status).font(.headline)
                BlockStartControls(store: store, minutes: $blockMinutes, disabled: isDemo || store.running)
            }
            if let error = store.readError {
                Text(error).font(.caption).foregroundStyle(.red).multilineTextAlignment(.center)
            }
            Button("Groups") { page = .groups }
                .buttonHover()
                .padding(.top, 4)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func updateWindowChrome() {
        windowState.updateChrome?(page == .settings, showsWeeklyCalendar)
    }

    private func toggleSettings() {
        if settingsAsOverlay {
            showSettings = false
            page = page == .settings ? .timer : .settings
        } else {
            if page == .settings { page = .timer }
            showSettings.toggle()
        }
    }

    private func performShortcut(_ invocation: FocusShortcutInvocation) -> Bool {
        let action = invocation.action
        switch action {
        case .settings:
            toggleSettings()
            return true
        case .zoomIn, .zoomOut, .actualSize:
            let step = action == .zoomIn ? 1 : action == .zoomOut ? -1 : 0
            windowState.changeZoom(by: step)
            return true
        default: break
        }
        guard !showSettings, !showLayoutControls, page != .settings else { return false }
        switch action {
        case .timerPage:
            page = .timer
            return true
        case .statistics:
            page = .history
            return true
        default: break
        }
        guard page == .timer, !isDemo else { return false }
        switch action {
        case .blocklist:
            showBlocklist = true
        case .focusMode:
            expanded.toggle()
        case .timerMode:
            guard showBlockTimer, !store.running, !store.startingBlock, !pomodoro.cycle.isActive else { return false }
            timerMode = selectedTimerMode == "pomodoro" ? "block" : "pomodoro"
        case .pauseTimer:
            if pomodoro.cycle.isBreakRunning { pomodoro.togglePause() }
            else if store.running { store.toggleBlockPause() }
            else { return false }
        case .extend15, .extend30, .extendCustom:
            guard store.running, !store.startingBlock, !pomodoro.cycle.phase.isBreak else { return false }
            if action == .extendCustom { promptExtendBlock(store) }
            else { store.extendBlock(by: action == .extend15 ? 15 : 30) }
        case .dialLarger, .dialSmaller:
            let hasDial = showsPomodoro ? pomodoroDisplay == .dial : largeTimer
            guard hasDial else { return false }
            let range = TimerSizeSlider.range
            focusDialScale = min(range.upperBound, max(range.lowerBound, focusDialScale + (action == .dialLarger ? 5 : -5)))
        default:
            windowState.shortcuts.timerCommands.send(invocation)
            return invocation.handled
        }
        return true
    }

    private func updateWindowSize() {
        windowState.requestSize(
            large: useLargeWindow,
            showsSpotify: useRegularSpotifyWindow,
            spotifyPosition: spotifyPosition,
            centerLyrics: spotifyCenterLyrics
        )
    }

    private var groupManagement: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Groups").font(.title2.weight(.semibold))
                Spacer()
                Button("New Group") { groupEditor = GroupEditorRequest(original: nil) }
                    .buttonHover()
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(store.groups(), id: \.self) { name in
                        GroupActions(name: name, duration: nil, color: store.displayColor(name),
                                     rename: { editGroup(name) }, remove: { deleteGroup(name) })
                        Divider()
                    }
                    if store.groups().isEmpty {
                        Text("Create a group to track focus time by subject.")
                            .foregroundStyle(.secondary).padding(.vertical, 20)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: 670)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func promptExtend() {
        promptExtendBlock(store)
    }

    private func editGroup(_ name: String) { groupEditor = GroupEditorRequest(original: name) }

    private func deleteGroup(_ name: String) {
        let alert = NSAlert()
        alert.messageText = "Delete this group?"
        alert.informativeText = "Its sessions will stay in your history without a subject."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            do {
                try store.deleteGroup(name)
                if groupFilter == name { groupFilter = nil }
            } catch { NSAlert(error: error).runModal() }
        }
    }
}
final class Delegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let store: Store
    let pomodoro: PomodoroController
    let isDemo: Bool
    let previewTimer: Bool
    let windowState = DashboardWindowState()
    var window: NSWindow!
    private var largeWindow = false
    private var spotifyWindow = false
    private var spotifyWindowPosition = "right"
    private var spotifySideLyrics = false
    private var compactFrame: NSRect?
    private var closedFrame: NSRect?
    private var shortcutMonitor: Any?
    var statusItem: NSStatusItem?
    static let reopenNotification = Notification.Name("local.controltrack.tracker.reopen")
    private var showWindowObserver: NSObjectProtocol?
    private var reopenObserver: NSObjectProtocol?
    private var screensAsleep = false
    private var subjectPromptOpen = false
    override init() {
        let arguments = CommandLine.arguments
        let timerDemo = arguments.contains("--preview-timer") || arguments.contains("--export-timer")
        let pomodoroDemo = arguments.contains("--preview-pomodoro") || arguments.contains("--export-pomodoro")
        let settingsDemo = arguments.contains("--preview-settings") || arguments.contains("--export-settings")
        let blocklistDemo = arguments.contains("--preview-blocklist") || arguments.contains("--export-blocklist")
        let demo = timerDemo || pomodoroDemo || settingsDemo || blocklistDemo
            || arguments.contains("--demo") || arguments.contains("--export-demo")
        isDemo = demo
        previewTimer = timerDemo || pomodoroDemo
        if demo {
            let archive = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("sessions.json")
            let exampleStore = Store(archiveURL: archive, startTimer: false)
            let calendar = Calendar.current
            let startOfToday = calendar.startOfDay(for: Date())
            let minutes = [65, 120, 90, 0, 150, 110, 0]
            let subjects = ["Mathematics", "Biology", "Literature", "", "Mathematics", "Biology", ""]
            for index in minutes.indices where minutes[index] > 0 {
                let day = calendar.date(byAdding: .day, value: index - 6, to: startOfToday)!
                let start = calendar.date(byAdding: .hour, value: 9, to: day)!
                let end = start.addingTimeInterval(TimeInterval(minutes[index] * 60))
                exampleStore.sessions.insert(Session(name: subjects[index], start: start, plannedEnd: end, actualEnd: end), at: 0)
            }
            if timerDemo {
                let now = Date()
                exampleStore.sessions = [Session(name: "Example", start: now.addingTimeInterval(-510), plannedEnd: now.addingTimeInterval(1590))]
                exampleStore.running = true
            }
            store = exampleStore
        } else {
            store = Store(startTimer: false)
        }
        pomodoro = PomodoroController(store: store, persists: !demo)
        super.init()
    }
    private func createDashboard() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: isDemo && !previewTimer ? 440 : 330), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Focus"; window.center(); window.delegate = self; window.isReleasedWhenClosed = false
        window.backgroundColor = dashboardBackground
        window.isOpaque = true
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.titlebarAppearsTransparent = true
        if isDemo { window.appearance = NSAppearance(named: .darkAqua) }
        if let closedFrame {
            if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(closedFrame) }) {
                window.setFrame(closedFrame, display: false)
            } else {
                largeWindow = false
                spotifyWindow = false
                spotifySideLyrics = false
                compactFrame = nil
            }
        }
        if CommandLine.arguments.contains("--retina"),
           let screen = NSScreen.screens.max(by: { $0.backingScaleFactor < $1.backingScaleFactor }) {
            window.setFrame(screen.visibleFrame.insetBy(dx: 44, dy: 44), display: false)
        }
        attachDashboard()
        window.contentMinSize = NSSize(width: 360, height: 220)
    }

    private func attachDashboard() {
        let hostingView = NSHostingView(rootView: Dashboard(store: store, pomodoro: pomodoro, windowState: windowState, isDemo: isDemo, previewTimer: previewTimer))
        hostingView.sizingOptions = []
        windowState.resize = { [weak self] large, showsSpotify, position, centerLyrics in
            self?.resizeWindow(large: large, showsSpotify: showsSpotify, position: position, centerLyrics: centerLyrics)
        }
        windowState.updateChrome = { [weak window] settings, weekly in
            guard let window else { return }
            window.title = settings ? "Focus Settings" : "Focus"
            window.titlebarAppearsTransparent = !(settings || weekly)
            window.isOpaque = true
            window.backgroundColor = dashboardBackground
        }
        window.contentView = hostingView
        installShortcutMonitor()
    }

    /// Puts the window on screen at `frame`. Zoom does not change this rectangle.
    private func placeDesignedFrame(_ frame: NSRect) {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        var placed = frame
        if let screen = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame {
            placed.size.width = min(placed.width, screen.width)
            placed.size.height = min(placed.height, screen.height)
            placed.origin.x = min(max(placed.minX, screen.minX), screen.maxX - placed.width)
            placed.origin.y = min(max(placed.minY, screen.minY), screen.maxY - placed.height)
        }
        window.setFrame(placed, display: window.isVisible, animate: false)
    }

    private func installShortcutMonitor() {
        guard shortcutMonitor == nil else { return }
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.window else { return event }
            return self.windowState.shortcuts.handle(event, dashboardWindow: window) ? nil : event
        }
    }

    private func installMainMenu() {
        let bar = NSMenu()
        func menu(_ title: String) -> NSMenu {
            let submenu = NSMenu(title: title)
            bar.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = submenu
            return submenu
        }
        let app = menu("Focus")
        app.addItem(withTitle: "About Focus", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Focus", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h").keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit Focus", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let edit = menu("Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let windows = menu("Window")
        windows.addItem(withTitle: "Show Focus", action: #selector(showWindow), keyEquivalent: "").target = self
        windows.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        NSApp.mainMenu = bar
        NSApp.windowsMenu = windows
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !isDemo {
            NSApp.setActivationPolicy(.regular)
            installMainMenu()
            BlockedAppEnforcer.shared.store = store
            store.onBlockedAppsChanged = { identifiers, end in
                MainActor.assumeIsolated { BlockedAppEnforcer.shared.configure(identifiers: identifiers, end: end) }
            }
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            item.autosaveName = NSStatusItem.AutosaveName("SelfControlTracker")
            item.isVisible = true
            item.button?.image = menuBarIcon()
            item.button?.imagePosition = .imageOnly
            item.button?.toolTip = "Focus"
            item.button?.setAccessibilityLabel("Open Focus")
            item.button?.target = self
            item.button?.action = #selector(toggleWindow)
            statusItem = item
            showWindowObserver = NotificationCenter.default.addObserver(forName: Notification.Name("FocusShowWindow"), object: nil, queue: .main) { [weak self] _ in
                self?.showWindow()
            }
            reopenObserver = DistributedNotificationCenter.default().addObserver(
                forName: Self.reopenNotification, object: nil, queue: .main
            ) { [weak self] _ in
                self?.showWindow()
            }
            let workspace = NSWorkspace.shared.notificationCenter
            for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification] {
                workspace.addObserver(self, selector: #selector(screenStateChanged(_:)), name: name, object: nil)
            }
            store.startMonitoring()
            // A block restored at login should keep Focus in the menu bar.
            store.onSessionStarted = { [weak self] _ in
                NotificationCenter.default.post(name: Notification.Name("SelfControlTrackerSessionStarted"), object: nil)
                self?.showWindow()
            }
            store.onSessionEnded = { [weak self] session in
                guard let self, !self.pomodoro.cycle.isActive else { return }
                SessionFinish.announce(title: SessionFinish.hudTitle(sessionName: session.name), playSound: true)
            }
            pomodoro.onAlert = { [weak self] in self?.showWindow() }
            pomodoro.activate()
            FocusUpdate.scheduleAutomaticCheck { [weak self] in
                guard let self, !self.store.running, !self.store.startingBlock,
                      !self.pomodoro.cycle.isBreakRunning else { return false }
                do { return try FocusBlock.readStatus()?.isActive(at: .now) != true }
                catch { return false }
            }
        }
        if CommandLine.arguments.contains("--preview-prompt") { DispatchQueue.main.async { self.askForSubject(UUID()) } }
        if CommandLine.arguments.contains("--preview-finish") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                SessionFinish.announce(title: "Session finished", playSound: true)
            }
        }
        if !CommandLine.arguments.contains("--background") { showWindow() }
        if let index = CommandLine.arguments.firstIndex(of: "--write-frames"), index + 3 < CommandLine.arguments.count {
            if window == nil { createDashboard() }
            let directory = CommandLine.arguments[index + 1]
            let count = Int(CommandLine.arguments[index + 2]) ?? 8
            let interval = Double(CommandLine.arguments[index + 3]) ?? 0.3
            writeDemoFrames(directory: directory, count: count, interval: interval)
        }
        if let argument = CommandLine.arguments.firstIndex(where: {
            $0 == "--export-demo" || $0 == "--export-timer" || $0 == "--export-pomodoro" || $0 == "--export-settings"
        }), argument + 1 < CommandLine.arguments.count {
            if window == nil { createDashboard() }
            let destination = URL(fileURLWithPath: CommandLine.arguments[argument + 1])
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                guard let view = self.window.contentView, let representation = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(1) }
                view.cacheDisplay(in: view.bounds, to: representation)
                guard let composited = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: representation.pixelsWide, pixelsHigh: representation.pixelsHigh, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { exit(1) }
                composited.size = view.bounds.size
                view.effectiveAppearance.performAsCurrentDrawingAppearance {
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: composited)
                    NSColor(calibratedWhite: 0.14, alpha: 1).setFill()
                    view.bounds.fill()
                    let captured = NSImage(size: view.bounds.size)
                    captured.addRepresentation(representation)
                    captured.draw(in: view.bounds, from: .zero, operation: .sourceOver, fraction: 1)
                    NSGraphicsContext.restoreGraphicsState()
                }
                guard let png = composited.representation(using: .png, properties: [:]) else { exit(1) }
                do { try png.write(to: destination, options: .atomic); NSApp.terminate(nil) }
                catch { NSLog("Could not export demo: %@", error.localizedDescription); exit(1) }
            }
        }
    }
    func askForSubject(_ id: UUID) {
        guard !subjectPromptOpen else { return }
        subjectPromptOpen = true
        defer { subjectPromptOpen = false }
        let alert = NSAlert(); alert.messageText = "What are you focusing on?"; alert.informativeText = "Enter a subject or group for this block."
        alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Skip")
        let box = NSComboBox(frame: NSRect(x: 0, y: 0, width: 260, height: 26))
        box.placeholderString = "Subject or group"
        let names = store.groups()
        box.addItems(withObjectValues: names); alert.accessoryView = box
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            let name = box.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                do { try store.setSessionGroup(id, to: name) }
                catch { NSAlert(error: error).runModal() }
            }
        }
    }
    @objc func showWindow() {
        if window == nil { createDashboard() }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        setWindowVisible(true)
    }
    @objc func toggleWindow() {
        if let window, window.isVisible && window.isKeyWindow { window.close() } else { showWindow() }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // App blocking depends on this process, even with the dashboard closed.
        guard !isDemo, store.running || store.startingBlock || store.clearingBlock || pomodoro.cycle.isBreakRunning else {
            return .terminateNow
        }
        // Never hold up logout, restart or shutdown.
        if let reason = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.typeCodeValue,
           [kAEShutDown, kAERestart, kAEReallyLogOut].contains(reason) {
            return .terminateNow
        }
        let alert = NSAlert()
        alert.messageText = "A session is in progress"
        alert.informativeText = "Focus needs to stay open to manage your timer and blocking. You can close the window and return from the Dock."
        alert.addButton(withTitle: "OK")
        alert.runModal()
        return .terminateCancel
    }
    func applicationWillTerminate(_ notification: Notification) {
        if !isDemo { FocusInstall.finishLegacyUpgradeOnQuit() }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { showWindow(); return true }
    private func resizeWindow(large: Bool, showsSpotify: Bool, position: String, centerLyrics: Bool) {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        let showsSpotify = showsSpotify && !large
        let sideLyrics = showsSpotify && position == "center" && centerLyrics
        let targetCentered = showsSpotify && position == "center"
        let targetStacked = showsSpotify && (position == "center" || position == "bottom")
        let currentlyCentered = spotifyWindow && spotifyWindowPosition == "center"
        let currentlyStacked = spotifyWindow && (spotifyWindowPosition == "center" || spotifyWindowPosition == "bottom")
        guard large != largeWindow || showsSpotify != spotifyWindow
                || targetCentered != currentlyCentered || targetStacked != currentlyStacked
                || sideLyrics != spotifySideLyrics else { return }
        if large {
            if !largeWindow && !spotifyWindow { compactFrame = window.frame }
            largeWindow = true
            spotifyWindow = false
            spotifySideLyrics = false
            let available = (window.screen ?? NSScreen.main)?.visibleFrame ?? window.frame
            let margin: CGFloat = isDemo ? 44 : 28
            placeDesignedFrame(available.insetBy(dx: margin, dy: margin))
        } else if showsSpotify {
            if !largeWindow && !spotifyWindow { compactFrame = window.frame }
            largeWindow = false
            spotifyWindow = true
            spotifyWindowPosition = position
            spotifySideLyrics = sideLyrics
            let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? window.frame
            let stackedWidth: CGFloat = sideLyrics ? 1100 : 760
            let size = targetStacked
                ? NSSize(width: min(stackedWidth, screen.width - 40), height: min(660, screen.height - 40))
                : NSSize(width: min(1000, screen.width - 40), height: min(480, screen.height - 40))
            placeDesignedFrame(NSRect(
                x: screen.midX - size.width / 2,
                y: screen.midY - size.height / 2,
                width: size.width,
                height: size.height
            ))
        } else {
            largeWindow = false
            spotifyWindow = false
            spotifyWindowPosition = "right"
            spotifySideLyrics = false
            if let compactFrame { placeDesignedFrame(compactFrame) }
        }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window else { return }
        let visible = window.occlusionState.contains(.visible) && !window.isMiniaturized
        setWindowVisible(visible)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        resizeWindow(
            large: windowState.wantsLargeWindow,
            showsSpotify: windowState.wantsSpotifyWindow,
            position: windowState.spotifyPosition,
            centerLyrics: windowState.spotifyCenterLyrics
        )
    }

    func windowDidBecomeKey(_ notification: Notification) { setWindowVisible(true) }
    func windowDidMiniaturize(_ notification: Notification) { setWindowVisible(false) }
    func windowDidDeminiaturize(_ notification: Notification) { setWindowVisible(true) }

    private func writeDemoFrames(directory: String, count: Int, interval: TimeInterval) {
        let dir = URL(fileURLWithPath: directory, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let scale: CGFloat = 3
        func tick(_ index: Int) {
            MainActor.assumeIsolated {
                guard let view = window.contentView else {
                    print("FRAME_FAIL no-view")
                    fflush(stdout)
                    NSApp.terminate(nil)
                    return
                }
                let bounds = view.bounds.size
                guard index < count, bounds.width > 100, bounds.height > 100 else {
                    print("WROTE \(min(index, count)) \(Int(bounds.width))x\(Int(bounds.height)) scale \(Int(scale))")
                    fflush(stdout)
                    NSApp.terminate(nil)
                    return
                }
                guard let cg = rasterize(view, scale: scale), let framed = frameWindow(cg, scale: scale) else {
                    print("FRAME_FAIL \(index)")
                    fflush(stdout)
                    NSApp.terminate(nil)
                    return
                }
                let rep = NSBitmapImageRep(cgImage: framed)
                if let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.93]) {
                    try? data.write(to: dir.appendingPathComponent(String(format: "%05d.jpg", index + 1)))
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + interval) { tick(index + 1) }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { tick(0) }
    }

    private func rasterize(_ view: NSView, scale: CGFloat) -> CGImage? {
        let bounds = view.bounds
        let pixelsWide = Int((bounds.width * scale).rounded())
        let pixelsHigh = Int((bounds.height * scale).rounded())
        guard pixelsWide > 0, pixelsHigh > 0,
              let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pixelsWide,
                pixelsHigh: pixelsHigh,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
              ) else { return nil }
        rep.size = bounds.size
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSGraphicsContext.current?.imageInterpolation = .high
            NSColor(calibratedWhite: 0.14, alpha: 1).setFill()
            bounds.fill()
            view.cacheDisplay(in: bounds, to: rep)
            NSGraphicsContext.restoreGraphicsState()
        }
        return rep.cgImage
    }

    private func frameWindow(_ content: CGImage, scale: CGFloat) -> CGImage? {
        let bar = Int((28 * scale).rounded())
        let width = content.width
        let height = content.height + bar
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.setFillColor(CGColor(gray: 0.14, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.draw(content, in: CGRect(x: 0, y: 0, width: content.width, height: content.height))
        let titleY = CGFloat(content.height)
        ctx.setFillColor(CGColor(gray: 0.14, alpha: 1))
        ctx.fill(CGRect(x: 0, y: titleY, width: CGFloat(width), height: CGFloat(bar)))
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.08))
        ctx.setLineWidth(1)
        ctx.move(to: CGPoint(x: 0, y: titleY))
        ctx.addLine(to: CGPoint(x: CGFloat(width), y: titleY))
        ctx.strokePath()
        let lights: [(CGFloat, CGFloat, CGFloat)] = [(1, 0.373, 0.341), (0.996, 0.737, 0.180), (0.157, 0.784, 0.251)]
        let radius = 6 * scale
        var centerX = 20 * scale
        let centerY = titleY + CGFloat(bar) / 2
        for light in lights {
            ctx.setFillColor(CGColor(red: light.0, green: light.1, blue: light.2, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: centerX - radius, y: centerY - radius, width: radius * 2, height: radius * 2))
            centerX += 20 * scale
        }
        let title = "Focus" as NSString
        let font = NSFont.systemFont(ofSize: 13 * scale, weight: .medium)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor(calibratedWhite: 0.93, alpha: 1),
        ]
        let titleSize = title.size(withAttributes: attributes)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        title.draw(
            in: CGRect(x: (CGFloat(width) - titleSize.width) / 2, y: centerY - titleSize.height / 2, width: titleSize.width, height: titleSize.height),
            withAttributes: attributes
        )
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }

    @objc private func screenStateChanged(_ notification: Notification) {
        screensAsleep = notification.name == NSWorkspace.screensDidSleepNotification
        guard let window else { return }
        setWindowVisible(window.occlusionState.contains(.visible) && !window.isMiniaturized)
    }

    private func setWindowVisible(_ onScreen: Bool) {
        let visible = onScreen && !screensAsleep
        if windowState.visible != visible { windowState.visible = visible }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window else { return }
        windowState.shortcuts.cancelRecording()
        setWindowVisible(false)
        if !isDemo {
            if window.styleMask.contains(.fullScreen) {
                closedFrame = compactFrame
                largeWindow = false
                spotifyWindow = false
                spotifySideLyrics = false
            } else {
                closedFrame = window.frame
            }
            windowState.resize = nil
            window.contentView = nil
            self.window = nil
        }
    }
}
if CommandLine.arguments.contains("--self-test") {
    try FocusInstall.selfTest()
    FocusShortcuts.selfTest()
    StatisticsReport.selfTest()
    FocusBlock.selfTest()
    MainActor.assumeIsolated {
        BlockedAppEnforcer.selfTest()
        SpotifyController.selfTest()
    }
    precondition(FocusUpdate.isNewer("1.2.0", than: "1.1"))
    precondition(!FocusUpdate.isNewer("1.2.0", than: "1.2.0"))
    precondition(FocusUpdate.decide(current: .adHoc, update: .adHoc, gatekeeperAccepted: false) == .accept)
    precondition(FocusUpdate.decide(current: .adHoc, update: .team("ABC"), gatekeeperAccepted: true) == .accept)
    precondition(FocusUpdate.decide(current: .adHoc, update: .team("ABC"), gatekeeperAccepted: false) == .reject("macOS did not accept this update. A signed update has to be notarized."))
    precondition(FocusUpdate.decide(current: .team("ABC"), update: .team("OTHER"), gatekeeperAccepted: true) == .reject("The update was signed by a different developer."))
    precondition(FocusUpdate.decide(current: .team("ABC"), update: .adHoc, gatekeeperAccepted: false) == .reject("This update is not signed by the same developer."))
    let pausedBlock = BlockState(running: true, end: Date(timeIntervalSince1970: 0), paused: true, remaining: 90)
    precondition(pausedBlock.isActive(at: Date()) && pausedBlock.countdownEnd == nil)
    let resumedEnd = Date().addingTimeInterval(90)
    precondition(BlockState(running: true, end: resumedEnd).countdownEnd == resumedEnd)
    precondition(BlockState(running: false, end: resumedEnd).countdownEnd == nil)
    precondition(!BlockState(running: true, end: Date(timeIntervalSince1970: 0)).isActive(at: Date()))
    precondition(!FocusInstall.shouldAdopt(running: FocusInstall.installedApp, arguments: ["Focus"], environment: [:]))
    precondition(!FocusInstall.shouldAdopt(running: URL(fileURLWithPath: "/tmp/Focus.app"), arguments: ["Focus", "--self-test"], environment: [:]))
    precondition(FocusInstall.shouldAdopt(running: URL(fileURLWithPath: "/tmp/Focus.app"), arguments: ["Focus"], environment: [:]))
    precondition(WindowZoom.step(1, by: 1) == 1.1)
    precondition(WindowZoom.step(1, by: -1) == 0.9)
    precondition(WindowZoom.step(3, by: 1) == 3)
    precondition(WindowZoom.step(1.12, by: 0) == 1)
    let zoomedOut = WindowZoom.layoutSize(fitting: CGSize(width: 1000, height: 600), zoom: 0.5)
    precondition(zoomedOut.width == 2000 && zoomedOut.height == 1200)
    let zoomedIn = WindowZoom.layoutSize(fitting: CGSize(width: 1000, height: 600), zoom: 2)
    precondition(zoomedIn.width == 500 && zoomedIn.height == 300)
    let actual = WindowZoom.layoutSize(fitting: CGSize(width: 800, height: 500), zoom: 1)
    precondition(actual.width == 800 && actual.height == 500)
    precondition(WindowZoom.screenInset(22, zoom: 1) == 22)
    precondition(WindowZoom.screenInset(22, zoom: 2) == 11)
    precondition(WindowZoom.screenInset(22, zoom: 0.5) == 44)
    let capped = WindowZoom.fitted(CGSize(width: 1400, height: 800), limit: CGSize(width: 700, height: 400))
    precondition(capped.width == 700 && capped.height == 400)
    let within = WindowZoom.fitted(CGSize(width: 500, height: 300), limit: CGSize(width: 700, height: 400))
    precondition(within.width == 500 && within.height == 300)
    let unset = WindowZoom.fitted(CGSize(width: 500, height: 300), limit: .zero)
    precondition(unset.width == 500 && unset.height == 300)
    let widePanes = FocusMode.sidePaneWidths(total: 900, split: 40)
    precondition(widePanes.timer >= 260 && widePanes.spotify >= 260)
    precondition(widePanes.timer + widePanes.spotify + 12 <= 900)
    let squeezedPanes = FocusMode.sidePaneWidths(total: 280, split: 65)
    precondition(squeezedPanes.timer > 0 && squeezedPanes.spotify > 0)
    precondition(squeezedPanes.timer + squeezedPanes.spotify + 12 <= 280)
    precondition(countdownText(15) == "00:00:15")
    precondition(countdownText(61) == "00:01:01")
    precondition(countdownText(3601) == "01:00:01")
    precondition(clockFace(15) == "00:15")
    precondition(clockFace(25 * 60) == "25:00")
    precondition(clockFace(69 * 60 + 28) == "01:09:28")
    precondition(clockFace(90 * 60) == "01:30:00")
    let sample = SpotifyDesktop.parseSnapshot(#"{"playing", "Track, with \"quotes\"", "Artist", "Album", "spotify:track:1xt1TX045OgURfw0MAcVNF", "", 241000, 10.5}"#)
    precondition(sample?.track?.title == #"Track, with "quotes""# && sample?.track?.duration == 241 && sample?.playing == true)
    precondition(SpotifyDesktop.parseSnapshot(#"{"stopped", "", "", "", "", "", 0, 0}"#)?.state == "stopped")
    let paused = SpotifyDesktop.notice(from: ["Player State": "Paused", "Name": "No Pole", "Artist": "Don Toliver", "Album": "Life of a Don", "Track ID": "spotify:track:abc", "Duration": 184000])
    precondition(paused?.state == "paused" && paused?.position == nil && paused?.track?.duration == 184)
    let playing = SpotifyPlayback(state: "playing", track: paused?.track?.withArtwork(URL(string: "https://example.com/a.jpg")), position: 12, captured: Date(timeIntervalSince1970: 0))
    let held = SpotifyDesktop.merge(current: playing, notice: paused!, now: Date(timeIntervalSince1970: 5))
    precondition(held.state == "paused" && held.position == 17 && held.track?.artwork?.host == "example.com")
    let skipped = SpotifyDesktop.notice(from: ["Player State": "Playing", "Name": "Next", "Artist": "A", "Album": "", "Track ID": "spotify:track:next", "Duration": 90, "Playback Position": 1.5])
    let moved = SpotifyDesktop.merge(current: held, notice: skipped!, now: Date(timeIntervalSince1970: 6))
    precondition(moved.track?.title == "Next" && moved.position == 1.5 && moved.track?.duration == 90 && moved.track?.artwork == nil)
    precondition(SpotifyDesktop.notice(from: [:]) == nil)
    precondition(SpotifyDesktop.notice(from: ["Player State": "Stopped"])?.track == nil)
    let musicNotice = MusicDesktop.notice(from: ["Player State": "Playing", "Name": "Helium", "Artist": "Sia", "Album": "This Is Acting", "Total Time": 241000, "Persistent ID": "ABCD1234"])
    precondition(musicNotice?.state == "playing" && musicNotice?.track?.duration == 241 && musicNotice?.track?.uri == "music://track/ABCD1234")
    precondition(FocusMusicSource.auto.player(spotifyPlaying: false, musicPlaying: true, spotifyRunning: true, musicRunning: true, last: .spotify, spotifyInstalled: true) == .music)
    precondition(FocusMusicSource.auto.player(spotifyPlaying: false, musicPlaying: false, spotifyRunning: false, musicRunning: false, last: .spotify, spotifyInstalled: false) == .music)
    precondition(FocusMusicSource.music.player(spotifyPlaying: true, musicPlaying: false, spotifyRunning: true, musicRunning: false, last: .spotify, spotifyInstalled: true) == .music)
    let verifier = "sample-code-verifier-value-0123456789abcdef"
    precondition(SpotifyAPI.codeChallenge(for: verifier) == "0lncBWiFW8HaG5_bW4kIreuqqvDvFxqWmiOQvrgzkkc")
    precondition(SpotifyAPI.authorizationURL(clientID: "client", verifier: verifier, state: "state")?.absoluteString.contains("code_challenge_method=S256") == true)
    let queueJSON = Data(#"{"currently_playing":{"type":"track","name":"Now","uri":"spotify:track:now","duration_ms":120000,"artists":[{"name":"A"}],"album":{"name":"Alb","images":[{"url":"https://example.com/a.jpg"}]}},"queue":[{"type":"track","name":"Next","uri":"spotify:track:next","duration_ms":180000,"artists":[{"name":"B"},{"name":"C"}],"album":{"name":"","images":[]}},{"type":"episode","name":"Skip me","uri":"spotify:episode:1"}]}"#.utf8)
    let queue = try! SpotifyAPI.parseQueue(queueJSON)
    precondition(queue.currentlyPlaying?.title == "Now" && queue.currentlyPlaying?.duration == 120)
    precondition(queue.upcoming.count == 1 && queue.upcoming[0].artist == "B, C" && queue.upcoming[0].uri == "spotify:track:next")
    precondition(SpotifyAPI.authorizationURL(clientID: "client", verifier: verifier, state: "state")?.absoluteString.contains("user-modify-playback-state") == true)
    let played = SpotifyTrack(title: "Played", artist: "P", album: "", uri: "spotify:track:played", artwork: nil, duration: 90)
    let next = SpotifyTrack(title: "Next", artist: "N", album: "", uri: "spotify:track:next", artwork: nil, duration: 90)
    let later = SpotifyTrack(title: "Later", artist: "L", album: "", uri: "spotify:track:later", artwork: nil, duration: 90)
    precondition(SpotifyQueueEdit.moved([played, next, later], from: 2, by: -2)?.map(\.uri) == ["spotify:track:later", "spotify:track:played", "spotify:track:next"])
    precondition(SpotifyQueueEdit.reordered([played, next, later], from: 0, to: 2)?.map(\.uri) == ["spotify:track:next", "spotify:track:later", "spotify:track:played"])
    precondition(SpotifyQueueEdit.reordered([played, next], from: 1, to: 1) == nil)
    precondition(SpotifyQueueEdit.moved([played], from: 0, by: 1) == nil)
    precondition(SpotifyQueueEdit.mergeHistory(local: [next], remote: [played, next], excluding: "spotify:track:now").map(\.uri) == ["spotify:track:next", "spotify:track:played"])
    let recentJSON = Data(#"{"items":[{"track":{"type":"track","name":"Old","uri":"spotify:track:old","duration_ms":1000,"artists":[{"name":"Q"}],"album":{"name":"","images":[]}}}]}"#.utf8)
    precondition(try! SpotifyAPI.parseRecent(recentJSON).first?.title == "Old")
    SpotifyPlayHistory.reset()
    SpotifyPlayHistory.observe(SpotifyPlayback(state: "playing", track: played, position: 1, captured: .now))
    precondition(SpotifyPlayHistory.tracks.isEmpty)
    SpotifyPlayHistory.observe(SpotifyPlayback(state: "playing", track: next, position: 1, captured: .now))
    precondition(SpotifyPlayHistory.tracks.map(\.uri) == ["spotify:track:played"])
    SpotifyPlayHistory.reset()
    let date = Date(timeIntervalSince1970: 0)
    let title = "Read, write; review\n" + String(repeating: "é", count: 52)
    let event = FocusCalendarEvent(id: UUID(), title: title, start: date, end: date.addingTimeInterval(1800))
    precondition(event.ics.contains("DTSTART:19700101T000000Z\r\nDTEND:19700101T003000Z"))
    precondition(event.ics.replacingOccurrences(of: "\r\n ", with: "").contains(#"SUMMARY:Read\, write\; review\n"#))
    precondition(event.ics.components(separatedBy: "\r\n").allSatisfy { $0.utf8.count <= 75 })
    let second = FocusCalendarEvent(id: UUID(), title: "Math", start: date.addingTimeInterval(3600), end: date.addingTimeInterval(5400))
    let exported = FocusCalendarEvent.calendar(events: [event, second])
    precondition(exported.components(separatedBy: "BEGIN:VEVENT").count == 3)
    precondition(exported.contains("SUMMARY:Math"))
    precondition(exported.contains("CALSCALE:GREGORIAN") && exported.contains("X-WR-CALNAME:Focus"))
    let google = FocusCalendarEvent.googleURL(for: event)?.absoluteString ?? ""
    precondition(google.contains("action=TEMPLATE") && google.contains("19700101T000000Z") && google.contains("calendar.google.com"))
    precondition(FocusCalendarEvent.googleImportURL().absoluteString.contains("settings/export"))
    precondition(FocusCalendarEvent.notionWebURL().host == "calendar.notion.so")
    precondition(FocusCalendarEvent.notionCalendarIdentifiers() == ["com.cron.electron", "notion.id.cron"])
    precondition(FocusCalendarEvent.isCalendarFile("/tmp/FocusCalendar/focus-export.ics") && !FocusCalendarEvent.isCalendarFile("/tmp/notes.txt"))
    if let notionApp = FocusCalendarEvent.notionCalendarApp() {
        precondition(notionApp.lastPathComponent == "Notion Calendar.app")
    }
    precondition(CalendarDestination.allCases.map(\.title) == ["Apple Calendar", "Google Calendar", "Notion Calendar", "ICS file"])
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = TimeZone(secondsFromGMT: 0)!
    let posix = Locale(identifier: "en_US_POSIX")
    let parsedDay = FocusDateText.parse("2026-11-25", now: date, locale: posix, calendar: utc)!
    precondition(utc.component(.year, from: parsedDay) == 2026 && utc.component(.month, from: parsedDay) == 11 && utc.component(.day, from: parsedDay) == 25)
    precondition(FocusDateText.parse("Nov 25, 2026", now: date, locale: posix, calendar: utc).map { utc.component(.day, from: $0) } == 25)
    precondition(FocusDateText.parse("today", now: parsedDay, locale: posix, calendar: utc) == utc.startOfDay(for: parsedDay))
    let firstClick = FocusDateRange.click(parsedDay, start: parsedDay, end: parsedDay, anchor: nil, calendar: utc)
    precondition(firstClick.anchor != nil && utc.isDate(firstClick.start, inSameDayAs: parsedDay))
    let endDay = utc.date(byAdding: .day, value: 3, to: utc.startOfDay(for: parsedDay))!
    let rangeClick = FocusDateRange.click(endDay, start: firstClick.start, end: firstClick.end, anchor: firstClick.anchor, calendar: utc)
    precondition(rangeClick.anchor == nil && utc.dateComponents([.day], from: rangeClick.start, to: rangeClick.end).day == 3)
    let sameDaySession = Session(name: "Math", start: parsedDay.addingTimeInterval(3600), plannedEnd: parsedDay.addingTimeInterval(7200), actualEnd: parsedDay.addingTimeInterval(7200))
    precondition(FocusCalendarExport.events(sessions: [sameDaySession], from: parsedDay, to: parsedDay, now: parsedDay.addingTimeInterval(8000), calendar: utc).count == 1)
    precondition(FocusCalendarExport.events(sessions: [sameDaySession], from: endDay, to: endDay, now: parsedDay.addingTimeInterval(8000), calendar: utc).isEmpty)
    let csSession = Session(name: "CS", start: sameDaySession.start, plannedEnd: sameDaySession.plannedEnd, actualEnd: sameDaySession.actualEnd)
    let defaultSession = Session(name: "Focus session", start: sameDaySession.start, plannedEnd: sameDaySession.plannedEnd, actualEnd: sameDaySession.actualEnd)
    let ranged = [sameDaySession, csSession, defaultSession]
    let exportNow = parsedDay.addingTimeInterval(8000)
    precondition(FocusCalendarExport.groupName(for: defaultSession) == "Focus session")
    precondition(FocusCalendarExport.groups(sessions: ranged, from: parsedDay, to: parsedDay, now: exportNow, calendar: utc) == ["CS", "Math", "Focus session"])
    precondition(FocusCalendarExport.events(sessions: ranged, from: parsedDay, to: parsedDay, now: exportNow, calendar: utc, groups: ["Math"]).map(\.title) == ["Math"])
    precondition(FocusCalendarExport.events(sessions: ranged, from: parsedDay, to: parsedDay, now: exportNow, calendar: utc, groups: ["cs"]).map(\.title) == ["CS"])
    precondition(FocusCalendarExport.events(sessions: ranged, from: parsedDay, to: parsedDay, now: exportNow, calendar: utc, groups: ["Focus session"]).map(\.title) == ["Study session"])
    precondition(FocusCalendarExport.events(sessions: ranged, from: parsedDay, to: parsedDay, now: exportNow, calendar: utc, groups: []).isEmpty)
    precondition(FocusCalendarExport.events(sessions: ranged, from: parsedDay, to: parsedDay, now: exportNow, calendar: utc).count == 3)

    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("sessions.json")
    let s = Store(archiveURL: path, startTimer: false)
    let start = Date(timeIntervalSince1970: 1800000000); let end = start.addingTimeInterval(3600)
    let calendar = Calendar.current
    for range in StatisticsRange.allCases {
        let buckets = range.buckets(now: start)
        precondition(buckets.count == (range == .week ? 7 : range == .month ? 28 : 12))
        precondition(buckets.first!.start <= start && buckets.last!.end > start)
        precondition(zip(buckets, buckets.dropFirst()).allSatisfy { $0.end == $1.start })
        if range == .month {
            precondition(Calendar.current.component(.weekday, from: buckets[0].start) == 2)
            precondition((0..<4).allSatisfy { week in
                calendar.dateComponents([.day], from: buckets[week * 7].start, to: buckets[week * 7 + 6].start).day == 6
            })
        }
    }
    let today = calendar.startOfDay(for: start)
    let yesterday = calendar.date(byAdding: .day, value: -1, to: today)!
    let tomorrow = calendar.date(byAdding: .day, value: 1, to: today)!
    let crossing = Session(name: "Study", start: yesterday.addingTimeInterval(-1800), plannedEnd: yesterday.addingTimeInterval(1800), actualEnd: yesterday.addingTimeInterval(1800))
    let ongoing = Session(name: "Study", start: today.addingTimeInterval(3600), plannedEnd: today.addingTimeInterval(10800))
    let summary = StatisticsSummary(sessions: [crossing, ongoing], from: yesterday, to: tomorrow, now: today.addingTimeInterval(7200), calendar: calendar)
    precondition(summary.days == 2 && summary.activeDays == 2 && summary.blocks == 2)
    precondition(summary.total == 5400 && summary.longestBlock == 3600)
    let emptySummary = StatisticsSummary(sessions: [], from: yesterday, to: tomorrow, now: today, calendar: calendar)
    precondition(emptySummary.total == 0 && emptySummary.activeDays == 0 && emptySummary.blocks == 0)
    var prompts = 0; s.onSessionStarted = { _ in prompts += 1 }
    var ended = 0; s.onSessionEnded = { _ in ended += 1 }
    s.nextName = "Study"; s.apply(BlockState(running: true, end: end), now: start)
    precondition(s.sessions.count == 1 && s.sessions[0].name == "Study" && s.nextName == "Study")
    s.apply(BlockState(running: true, end: end.addingTimeInterval(600)), now: start.addingTimeInterval(10))
    precondition(s.sessions.count == 1 && s.sessions[0].plannedEnd == end.addingTimeInterval(600) && prompts == 1 && ended == 0)
    let expiredBlock = BlockState(running: true, end: end.addingTimeInterval(600))
    s.apply(expiredBlock, now: end.addingTimeInterval(600))
    precondition(!s.running && s.sessions[0].actualEnd == expiredBlock.end && ended == 1)
    s.apply(expiredBlock, now: end.addingTimeInterval(620))
    precondition(s.sessions.count == 1 && prompts == 1 && ended == 1)
    try! s.addGroup("Calculus")
    let restored = Store(archiveURL: path, startTimer: false)
    precondition(restored.sessions.count == 1 && restored.sessions[0].name == "Study")
    precondition(restored.groups().contains("Calculus") && restored.groups().contains("Study"))
    try! FileManager.default.createDirectory(at: restored.commandDirectory, withIntermediateDirectories: true)
    let commandPath = restored.commandDirectory.appendingPathComponent("test.json")
    let commandData = try! JSONSerialization.data(withJSONObject: ["type": "renameSession", "id": restored.sessions[0].id.uuidString, "name": "calculus"])
    try! commandData.write(to: commandPath)
    restored.processCommands()
    precondition(restored.sessions[0].name == "Calculus" && !FileManager.default.fileExists(atPath: commandPath.path))
    precondition(Store(archiveURL: path, startTimer: false).sessions[0].name == "Calculus")
    let sessionID = restored.sessions[0].id
    let sessionEnd = restored.sessions[0].actualEnd
    try! restored.renameGroup("calculus", to: "Mathematics")
    precondition(restored.sessions[0].name == "Mathematics" && restored.sessions[0].id == sessionID && restored.sessions[0].actualEnd == sessionEnd)
    precondition(!restored.groups().contains(where: { sameGroup($0, "Calculus") }))
    try! restored.addGroup("Physics")
    try! restored.renameGroup("Physics", to: "Physics II")
    precondition(Store(archiveURL: path, startTimer: false).groups().contains("Physics II"))
    let beforeConflict = try! Data(contentsOf: path)
    do { try restored.renameGroup("Mathematics", to: "Physics II"); preconditionFailure("Group collision must be rejected") }
    catch { precondition((try! Data(contentsOf: path)) == beforeConflict) }
    try! restored.renameGroup("Mathematics", to: "MATHEMATICS")
    precondition(restored.sessions[0].name == "MATHEMATICS")
    try! FileManager.default.createDirectory(at: restored.groupDirectory, withIntermediateDirectories: true)
    let legacy = restored.groupDirectory.appendingPathComponent("legacy.json")
    try! JSONEncoder().encode("Essay").write(to: legacy)
    restored.importLegacyGroups()
    precondition(restored.groups().contains("Essay"))
    try! restored.renameGroup("Essay", to: "Writing")
    let migrated = Store(archiveURL: path, startTimer: false)
    precondition(migrated.groups().contains("Writing") && !migrated.groups().contains("Essay"))
    let renameRequest = migrated.commandDirectory.appendingPathComponent("group-test.json")
    let renameData = try! JSONSerialization.data(withJSONObject: ["type": "renameGroup", "oldName": "MATHEMATICS", "name": "Algebra", "response": true])
    try! renameData.write(to: renameRequest)
    migrated.processCommands()
    let responseURL = migrated.commandDirectory.appendingPathComponent("group-test.result")
    let response = try! JSONSerialization.jsonObject(with: Data(contentsOf: responseURL)) as! [String: Any]
    precondition(response["ok"] as? Bool == true && migrated.sessions[0].name == "Algebra")
    precondition(!FileManager.default.fileExists(atPath: renameRequest.path))
    let conflictRequest = migrated.commandDirectory.appendingPathComponent("conflict-test.json")
    let conflictData = try! JSONSerialization.data(withJSONObject: ["type": "renameGroup", "oldName": "Algebra", "name": "Physics II", "response": true])
    try! conflictData.write(to: conflictRequest)
    migrated.processCommands()
    let conflictResponseURL = migrated.commandDirectory.appendingPathComponent("conflict-test.result")
    let conflictResponse = try! JSONSerialization.jsonObject(with: Data(contentsOf: conflictResponseURL)) as! [String: Any]
    precondition(conflictResponse["ok"] as? Bool == false && migrated.sessions[0].name == "Algebra")
    precondition(Store(archiveURL: path, startTimer: false).sessions[0].name == "Algebra")
    let oldDirectory = path.deletingLastPathComponent().appendingPathComponent("old-format")
    try! FileManager.default.createDirectory(at: oldDirectory.appendingPathComponent("groups"), withIntermediateDirectories: true)
    let oldArchiveURL = oldDirectory.appendingPathComponent("sessions.json")
    let oldSession = Session(name: "Old subject", start: start, plannedEnd: end, actualEnd: end)
    try! JSONEncoder().encode(Archive(sessions: [oldSession], nextName: "")).write(to: oldArchiveURL)
    let oldGroupFile = oldDirectory.appendingPathComponent("groups/unassigned.json")
    try! JSONEncoder().encode("Unassigned").write(to: oldGroupFile)
    let oldStore = Store(archiveURL: oldArchiveURL, startTimer: false)
    precondition(oldStore.sessions.count == 1 && oldStore.sessions[0].id == oldSession.id && oldStore.groups().contains("Unassigned"))
    precondition(FileManager.default.fileExists(atPath: oldGroupFile.path))
    try! oldStore.renameGroup("Unassigned", to: "New name")
    let oldReload = Store(archiveURL: oldArchiveURL, startTimer: false)
    precondition(oldReload.groups().contains("New name") && !oldReload.groups().contains("Unassigned") && oldReload.sessions[0].id == oldSession.id)
    let countBeforeDelete = migrated.sessions.count
    let endBeforeDelete = migrated.sessions[0].actualEnd
    try! migrated.deleteGroup("Algebra")
    precondition(migrated.sessions.count == countBeforeDelete && migrated.sessions[0].actualEnd == endBeforeDelete)
    precondition(migrated.sessions[0].name == "Focus session" && !migrated.groups().contains("Algebra"))
    let splitStore = Store(archiveURL: path.deletingLastPathComponent().appendingPathComponent("split.json"), startTimer: false)
    let splitStart = Calendar.current.date(byAdding: .hour, value: 12, to: Calendar.current.startOfDay(for: start))!
    splitStore.sessions = [Session(name: "Study A", start: splitStart, plannedEnd: splitStart.addingTimeInterval(1200), actualEnd: splitStart.addingTimeInterval(1200)), Session(name: "Study B", start: splitStart, plannedEnd: splitStart.addingTimeInterval(1800), actualEnd: splitStart.addingTimeInterval(1800))]
    precondition(splitStore.focus(group: "Study A", in: splitStart) == 1200 && splitStore.focus(group: "Study B", in: splitStart) == 1800)
    precondition(splitStore.focus(group: "Study A", from: splitStart.addingTimeInterval(600), to: splitStart.addingTimeInterval(1500)) == 600)
    let completed = splitStore.sessions[0]
    let dailyTotal = splitStore.focus(in: splitStart)
    splitStore.groupColors = ["Study A": 2, "Study B": 1]
    splitStore.customColors = ["Study B": "123456"]
    splitStore.nextName = "Next session"
    try! splitStore.setSessionGroup(completed.id, to: "  study b  ")
    precondition(splitStore.sessions[0].name == "Study B")
    precondition(splitStore.sessions[0].id == completed.id && splitStore.sessions[0].start == completed.start && splitStore.sessions[0].plannedEnd == completed.plannedEnd && splitStore.sessions[0].actualEnd == completed.actualEnd && splitStore.sessions[0].estimatedStart == completed.estimatedStart)
    let otherSession = splitStore.sessions[1]
    precondition(otherSession.id != completed.id && otherSession.name == "Study B" && otherSession.start == splitStart && otherSession.actualEnd == splitStart.addingTimeInterval(1800))
    precondition(splitStore.focus(group: "Study A", in: splitStart) == 0 && splitStore.focus(group: "Study B", in: splitStart) == 3000 && splitStore.focus(in: splitStart) == dailyTotal)
    precondition(splitStore.groups().contains("Study A") && splitStore.groupColors["Study A"] == 2 && splitStore.customColors["Study B"] == "123456" && splitStore.nextName == "Next session")
    let editedReload = Store(archiveURL: splitStore.archiveURL, startTimer: false)
    precondition(editedReload.sessions[0].name == "Study B" && editedReload.sessions[0].id == completed.id && editedReload.groups().contains("Study A"))
    let beforeInvalidEdit = try! Data(contentsOf: splitStore.archiveURL)
    for invalid in ["", "\n", "Invalid\nGroup", String(repeating: "A", count: 121)] {
        do { try splitStore.setSessionGroup(completed.id, to: invalid); preconditionFailure("Invalid session groups must be rejected") }
        catch { precondition((try! Data(contentsOf: splitStore.archiveURL)) == beforeInvalidEdit && splitStore.sessions[0].name == "Study B") }
    }
    do { try splitStore.setSessionGroup(UUID(), to: "Missing"); preconditionFailure("Missing sessions must be rejected") }
    catch { precondition((try! Data(contentsOf: splitStore.archiveURL)) == beforeInvalidEdit && !splitStore.groups().contains("Missing")) }
    try! splitStore.setSessionGroup(completed.id, to: "Focus session")
    precondition(splitStore.sessions[0].name == "Focus session" && splitStore.focus(group: "Focus session", in: splitStart) == 1200)
    try! splitStore.setSessionGroup(completed.id, to: "New subject")
    precondition(splitStore.sessions[0].name == "New subject" && splitStore.groups().contains("New subject"))
    let active = Session(name: "Study A", start: splitStart, plannedEnd: splitStart.addingTimeInterval(3600), estimatedStart: true)
    splitStore.sessions.append(active)
    splitStore.running = true
    try! splitStore.setSessionGroup(active.id, to: "Study B", now: active.start)
    precondition(splitStore.sessions.last?.id == active.id && splitStore.sessions.last?.name == "Study B" && splitStore.sessions.last?.actualEnd == nil && splitStore.sessions.last?.plannedEnd == active.plannedEnd && splitStore.sessions.last?.estimatedStart == true && splitStore.running && splitStore.nextName == "Study B")
    let switchStart = splitStart.addingTimeInterval(7200)
    let switchMid = switchStart.addingTimeInterval(600)
    let liveMath = Session(name: "Math", start: switchStart, plannedEnd: switchStart.addingTimeInterval(3600))
    splitStore.sessions = [liveMath]
    splitStore.running = true
    try! splitStore.setSessionGroup(liveMath.id, to: "Physics", now: switchMid)
    precondition(splitStore.sessions.count == 2)
    let switched = splitStore.sessions[0]
    let kept = splitStore.sessions[1]
    precondition(switched.name == "Physics" && switched.actualEnd == nil && switched.start == switchMid && switched.plannedEnd == liveMath.plannedEnd)
    precondition(kept.id == liveMath.id && kept.name == "Math" && kept.start == switchStart && kept.actualEnd == switchMid)
    precondition(splitStore.nextName == "Physics" && splitStore.running)
    precondition(splitStore.focus(group: "Math", from: switchStart, to: switchStart.addingTimeInterval(4000), now: switchMid.addingTimeInterval(3000)) == 600)
    precondition(splitStore.focus(group: "Physics", from: switchStart, to: switchStart.addingTimeInterval(4000), now: switchMid.addingTimeInterval(3000)) == 3000)
    precondition(splitStore.focus(from: switchStart, to: switchStart.addingTimeInterval(4000), now: switchMid.addingTimeInterval(3000)) == 3600)
    try! splitStore.setSessionGroup(switched.id, to: "physics", now: switchMid.addingTimeInterval(60))
    precondition(splitStore.sessions.count == 2 && splitStore.sessions[0].id == switched.id && splitStore.sessions[0].actualEnd == nil)
    let pauseStart = switchStart.addingTimeInterval(8000)
    let pauseAt = pauseStart.addingTimeInterval(900)
    let pausedSession = Session(name: "History", start: pauseStart, plannedEnd: pauseStart.addingTimeInterval(3600))
    splitStore.sessions = [pausedSession]
    splitStore.apply(BlockState(running: true, end: pausedSession.plannedEnd, paused: true, remaining: 1800), now: pauseAt)
    try! splitStore.setSessionGroup(pausedSession.id, to: "English", now: pauseAt)
    precondition(splitStore.sessions.contains { $0.id == pausedSession.id && $0.name == "History" && $0.actualEnd == pauseAt })
    let english = splitStore.sessions.first { $0.actualEnd == nil }
    precondition(english?.name == "English" && english?.start == pauseAt && english?.plannedEnd == pauseAt.addingTimeInterval(1800))
    precondition(splitStore.focus(group: "History", from: pauseStart, to: pauseStart.addingTimeInterval(5000), now: pauseAt.addingTimeInterval(1800)) == 900)
    precondition(splitStore.focus(group: "English", from: pauseStart, to: pauseStart.addingTimeInterval(5000), now: pauseAt.addingTimeInterval(1800)) == 1800)
    let blockerURL = path.deletingLastPathComponent().appendingPathComponent("write-failure")
    let blockerData = Data("existing file".utf8)
    try! blockerData.write(to: blockerURL)
    let failingStore = Store(archiveURL: blockerURL.appendingPathComponent("sessions.json"), startTimer: false)
    failingStore.sessions = [completed]
    failingStore.storedGroups = ["Study A"]
    do { try failingStore.setSessionGroup(completed.id, to: "Unsaved group"); preconditionFailure("Failed writes must report an error") }
    catch {
        precondition(failingStore.sessions[0].name == completed.name && failingStore.sessions[0].id == completed.id && failingStore.storedGroups == ["Study A"])
        precondition(!failingStore.groups().contains("Unsaved group") && (try! Data(contentsOf: blockerURL)) == blockerData)
    }
    let corruptPath = path.deletingLastPathComponent().appendingPathComponent("corrupt.json")
    try! Data("not a valid archive".utf8).write(to: corruptPath)
    let corruptStore = Store(archiveURL: corruptPath, startTimer: false)
    corruptStore.apply(BlockState(running: true, end: end), now: start)
    precondition((try! Data(contentsOf: corruptPath)) == Data("not a valid archive".utf8))
    let memoryURL = path.deletingLastPathComponent().appendingPathComponent("remembered-group.json")
    let remembered = Store(archiveURL: memoryURL, startTimer: false)
    let blank = Session(name: "Focus session", start: end, plannedEnd: end.addingTimeInterval(60), actualEnd: end.addingTimeInterval(60))
    let math = Session(name: "Math", start: start, plannedEnd: end, actualEnd: end)
    remembered.sessions = [blank, math]
    remembered.nextName = ""
    precondition(remembered.save())
    let seeded = Store(archiveURL: memoryURL, startTimer: false)
    precondition(seeded.nextName == "Math" && seeded.rememberedGroup() == "Math")
    seeded.rememberGroup("")
    precondition(seeded.nextName == "Focus session" && seeded.rememberedGroup().isEmpty)
    let explicitNone = Store(archiveURL: memoryURL, startTimer: false)
    precondition(explicitNone.nextName == "Focus session" && explicitNone.rememberedGroup().isEmpty)
    explicitNone.apply(BlockState(running: true, end: end.addingTimeInterval(5000)), now: end.addingTimeInterval(120))
    precondition(explicitNone.sessions[0].name == "Focus session" && explicitNone.nextName == "Focus session")
    explicitNone.rememberGroup("Math")
    let noneEnd = explicitNone.sessions[0].plannedEnd
    explicitNone.apply(BlockState(running: true, end: noneEnd), now: noneEnd)
    explicitNone.apply(BlockState(running: true, end: noneEnd.addingTimeInterval(600)), now: noneEnd.addingTimeInterval(10))
    precondition(explicitNone.sessions[0].name == "Math" && explicitNone.nextName == "Math")
    try! explicitNone.setSessionGroup(explicitNone.sessions[0].id, to: "Physics", now: explicitNone.sessions[0].start)
    precondition(explicitNone.sessions[0].name == "Physics" && explicitNone.nextName == "Physics" && explicitNone.rememberedGroup() == "Physics")
    precondition(BlockedAppChrome.showsGroupColor(for: "calc (apsc 171)"))
    precondition(!BlockedAppChrome.showsGroupColor(for: "Focus session"))
    precondition(!BlockedAppChrome.showsGroupColor(for: "  "))
    precondition(FocusBlocklistInput.sites(from: "reddit.com\n instagram.com\n") == ["reddit.com", "instagram.com"])
    precondition(FocusBlocklistInput.sites(from: "reddit.com, x.com; dmoj.ca") == ["reddit.com", "x.com", "dmoj.ca"])
    precondition(FocusBlocklistInput.sites(from: "Reddit.com\nreddit.com") == ["Reddit.com"])
    precondition(FocusBlocklistInput.appName(for: "/tmp/Notes.app") == "Notes")
    SiteIconStore.selfTest()
    PomodoroController.selfTest()
    FocusThemeCatalog.selfTest()
    FocusIdle.selfTest()
    PomodoroAlarm.selfTest()
    precondition(SessionFinish.hudTitle(sessionName: "Focus session") == "Session finished")
    precondition(SessionFinish.hudTitle(sessionName: "  ") == "Session finished")
    precondition(SessionFinish.hudTitle(sessionName: "Math") == "Math finished")
    let hud = SessionFinish.hudFrame(in: NSRect(x: 0, y: 0, width: 1440, height: 900), size: NSSize(width: 200, height: 44))
    precondition(abs(hud.midX - 720) < 0.001 && hud.minY == 72 && hud.width == 200 && hud.height == 44)
    precondition(BlockedAppFeedback.resourceName == "Blocked")
    precondition(FileManager.default.fileExists(atPath: BlockedAppFeedback.soundPath))
    precondition(BlockedAppFeedback.soundPath.hasSuffix("Blocked.wav") || BlockedAppFeedback.soundPath == BlockedAppFeedback.fallbackPath)
    precondition(BlockedAppFeedback.shouldPlay(now: 10, last: 0, cooldown: 0.85))
    precondition(!BlockedAppFeedback.shouldPlay(now: 10.4, last: 10, cooldown: 0.85))
    precondition(BlockedAppFeedback.shouldPlay(now: 11, last: 10, cooldown: 0.85))
    let instrumentalDoc = LyricDocument(source: .lrclib, body: .instrumental)
    precondition(LyricsHold.shouldReplace(existingHasLyrics: true, with: instrumentalDoc))
    precondition(LyricsHold.shouldReplace(existingHasLyrics: true, with: nil))
    precondition(LyricsHold.shouldReplace(existingHasLyrics: false, with: instrumentalDoc))
    precondition(LyricsHold.shouldReplace(existingHasLyrics: false, with: nil))
    precondition(LyricsHold.shouldReplace(existingHasLyrics: true, with: LyricDocument(source: .lrclib, body: .plain(["Hello"]))))
    let lyric = LyricsCatalog.parseLRC("[01:02.50] Hello\nnot a stamp\n[00:03] Next")
    precondition(lyric.count == 2 && abs(lyric[0].seconds - 62.5) < 0.001 && lyric[0].text == "Hello" && lyric[1].text == "Next")
    let timedLines = lyric.sorted { $0.seconds < $1.seconds }
    precondition(LyricsTiming.nextLine(in: timedLines, after: 0) == 0)
    precondition(LyricsTiming.nextLine(in: timedLines, after: 2.96) == 1)
    precondition(LyricsTiming.nextLine(in: timedLines, after: 62.6) == 2)
    let musix = LyricsCatalog.parseMusixmatchSubtitle(#"[{"text":"One","time":{"total":1.25}},{"text":"Two","time":{"total":4}}]"#)
    precondition(musix.count == 2 && abs(musix[0].seconds - 1.25) < 0.001 && musix[1].text == "Two")
    var timing = Data(count: 0xCE)
    timing[0x19] = 1
    timing[0x1A] = 0x34
    timing[0x1B] = 0x12
    timing[0x38] = 1
    var key = 0x1234
    key = ((key & 0x3) | ((key & 0xC) << 2) | ((key & 0x30) >> 2) | ((key & 0xC0) << 2) | ((key & 0x300) >> 2) | ((key & 0xC00) << 2) | ((key & 0x3000) >> 2) | (key & 0xC000)) & 0xFFFF
    let centiseconds = 250 ^ key
    timing[0xCC] = UInt8(centiseconds & 0xFF)
    timing[0xCD] = UInt8((centiseconds >> 8) & 0xFF)
    let decoded = LyricsCatalog.decodePetitLineSync(timing: timing, text: "Hello")
    precondition(decoded.count == 1 && decoded[0].text == "Hello" && abs(decoded[0].seconds - 2.5) < 0.001)
    let wordSync = LyricsCatalog.parsePetitWordSync("<line><linestring>A &amp; B</linestring><word><starttime>1500</starttime></word></line>")
    precondition(wordSync.count == 1 && wordSync[0].text == "A & B" && abs(wordSync[0].seconds - 1.5) < 0.001)
    let swatch = NSImage(size: NSSize(width: 12, height: 12))
    swatch.lockFocus()
    NSColor(calibratedRed: 0.86, green: 0.18, blue: 0.12, alpha: 1).setFill()
    NSRect(x: 0, y: 0, width: 12, height: 12).fill()
    swatch.unlockFocus()
    let wash = AlbumTint.palette(from: swatch)
    precondition(wash?.tinted == true && (wash?.topR ?? 0) > (wash?.topB ?? 1) && (wash?.topG ?? 1) < (wash?.topR ?? 0))
    let cover = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 512, bitsPerSample: 8,
                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    memset(cover.bitmapData!, 0xFF, cover.bytesPerPlane)
    let coverData = cover.representation(using: .png, properties: [:])!
    let icon = SiteIconStore.thumbnail(coverData)
    precondition(icon?.width == 64 && icon?.height == 32)
    precondition(SiteIconStore.thumbnail(Data()) == nil)
    let coverSource = CGImageSourceCreateWithData(coverData as CFData, nil)!
    let thumbnail = SpotifyArtwork.thumbnail(from: coverSource)
    precondition(thumbnail?.width == SpotifyArtwork.maxPixels && thumbnail?.height == SpotifyArtwork.maxPixels / 2)

    try? FileManager.default.removeItem(at: path.deletingLastPathComponent()); print("Self-test passed")
} else {
    FocusInstall.adoptPersistentInstall()
    let arguments = CommandLine.arguments
    let isPreview = arguments.contains { $0 == "--demo" || $0.hasPrefix("--preview-") || $0.hasPrefix("--export-") }
    var instanceLock: Int32 = -1
    if !isPreview {
        let support = FocusBlock.supportURL
        do {
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            instanceLock = open(support.appendingPathComponent("helper.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            guard instanceLock >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            if flock(instanceLock, LOCK_EX | LOCK_NB) != 0 {
                let code = errno
                close(instanceLock)
                guard code == EWOULDBLOCK else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
                if !arguments.contains("--background") {
                    DistributedNotificationCenter.default().postNotificationName(
                        Delegate.reopenNotification, object: nil, userInfo: nil, deliverImmediately: true
                    )
                }
                exit(0)
            }
        } catch {
            NSLog("Could not start Focus: %@", error.localizedDescription)
            exit(1)
        }
    }
    let app = NSApplication.shared
    if isPreview { app.setActivationPolicy(.accessory) }
    let delegate = Delegate()
    app.delegate = delegate
    app.run()
    if instanceLock >= 0 { close(instanceLock) }
}
