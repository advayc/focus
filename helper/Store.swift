import AppKit
import SwiftUI
import Darwin

struct Session: Codable, Identifiable {
    var id: UUID = UUID()
    var name: String
    var start: Date
    var plannedEnd: Date
    var actualEnd: Date?
    var estimatedStart: Bool = false

    func end(at now: Date) -> Date {
        actualEnd ?? min(now, plannedEnd)
    }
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

final class Store: ObservableObject {
    @Published var sessions: [Session] = [] { didSet { releaseHistoryCaches() } }
    @Published var nextName = ""
    @Published var storedGroups: [String] = [] { didSet { releaseHistoryCaches() } }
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
    private var cachedReport: (range: StatisticsRange, date: Date, calendar: Calendar, locale: Locale, report: StatisticsReport)?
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
                var completed = sessions[i]
                if block.running, let end = block.end { completed.plannedEnd = end }
                completed.actualEnd = max(completed.start, min(now, completed.plannedEnd))
                sessions[i] = completed
                save()
                ended = completed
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
        var updated = sessions
        updated[index].actualEnd = now
        updated.insert(Session(name: name, start: now, plannedEnd: newEnd), at: 0)
        sessions = updated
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

    func releaseHistoryCaches() {
        cachedGroups = nil
        cachedReport = nil
    }

    /// Selection and filtering can redraw a report several times per clock tick.
    /// A live report is valid only for that exact instant.
    func statistics(range: StatisticsRange, now: Date, calendar: Calendar = .current) -> StatisticsReport {
        if let cachedReport, cachedReport.range == range, cachedReport.calendar == calendar,
           cachedReport.locale == .current,
           cachedReport.date == now || (!cachedReport.report.hasOpenSession && calendar.isDate(cachedReport.date, inSameDayAs: now)) {
            return cachedReport.report
        }
        let report = StatisticsReport(sessions: sessions, groups: groups() + ["Focus session"],
                                      range: range, now: now, calendar: calendar)
        cachedReport = (range, now, calendar, .current, report)
        return report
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

    /// Edit a local copy so SwiftUI receives one history update for the entire group.
    private func reassignSessions(from oldName: String, to newName: String) {
        var updated = sessions
        var changed = false
        for index in updated.indices where sameGroup(updated[index].name, oldName) {
            updated[index].name = newName
            changed = true
        }
        if changed { sessions = updated }
        if sameGroup(nextName, oldName) { nextName = newName }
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
        reassignSessions(from: oldName, to: newName)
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
        reassignSessions(from: name, to: "Focus session")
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
}
