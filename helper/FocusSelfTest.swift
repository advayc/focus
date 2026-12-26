import AppKit
import SwiftUI
import ImageIO

private extension Store {
    func focus(group: String? = nil, from start: Date, to end: Date, now: Date = Date()) -> TimeInterval {
        sessions.reduce(0) { total, session in
            if let group, !sameGroup(session.name, group) { return total }
            let stop = session.end(at: now)
            return total + max(0, min(end, stop).timeIntervalSince(max(start, session.start)))
        }
    }

    func focus(group: String? = nil, in day: Date) -> TimeInterval {
        let interval = Calendar.current.dateInterval(of: .day, for: day)!
        return focus(group: group, from: interval.start, to: interval.end)
    }
}

private func testHistoryUpdates(at archiveURL: URL) throws {
    let store = Store(archiveURL: archiveURL)
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/Toronto")!
    let start = calendar.date(from: DateComponents(year: 2026, month: 11, day: 1))!
    let now = start.addingTimeInterval(7200)
    let tomorrow = calendar.date(byAdding: .day, value: 1, to: start)!
    func week(_ date: Date) -> StatisticsReport {
        store.statistics(range: .week, now: date, calendar: calendar)
    }

    let first = Session(name: "Café", start: start, plannedEnd: now, actualEnd: now)
    let second = Session(name: "CAFE", start: now, plannedEnd: tomorrow, actualEnd: tomorrow)
    store.sessions = [first, second]
    precondition(week(now).sessions.map(\.id) == [second.id, first.id])
    precondition(week(tomorrow).last.start == tomorrow)
    precondition(week(tomorrow).periods[5].total == 25 * 3600)
    precondition(store.statistics(range: .year, now: tomorrow, calendar: calendar).periods.count == 12)
    store.storedGroups = ["CAFE"]
    precondition(week(now).totals["CAFE"] == 25 * 3600)

    var updates = 0
    let subscription = store.$sessions.dropFirst().sink { _ in updates += 1 }
    defer { subscription.cancel() }
    try store.renameGroup("cafe", to: "Study")
    precondition(updates == 1 && week(now).totals == ["Study": 25 * 3600])
    store.customColors = ["Stúdy": "123456", "Language": "BCDEF0"]
    store.groupColors = ["STUDY": 2, "Language": 5]
    try store.deleteGroup("Study")
    precondition(store.customColors == ["Language": "BCDEF0"] && store.groupColors == ["Language": 5])
    let reloaded = Store(archiveURL: archiveURL)
    precondition(reloaded.customColors == store.customColors && reloaded.groupColors == store.groupColors)
    try reloaded.addGroup("Study")
    let originalIndex = reloaded.colorIndex("Study")
    try reloaded.renameGroup("study", to: "Practice")
    precondition(reloaded.colorIndex("Practice") == originalIndex && reloaded.customColors["Practice"] == nil)
    reloaded.customColors["PRACTICE"] = "43C456"
    try reloaded.renameGroup("Practice", to: "Review")
    precondition(reloaded.customColors["Review"] == "43C456")
    try reloaded.setColor("review", index: 1)
    precondition(reloaded.colorIndex("Review") == 1 && reloaded.customColors == ["Language": "BCDEF0"])
    precondition(updates == 2 && week(now).totals == ["Focus session": 25 * 3600])
    store.sessions = [Session(name: "Live", start: start, plannedEnd: tomorrow)]
    precondition(week(now).summary.total == 7200 && week(now).summary.blocks == 1)
    precondition(week(now.addingTimeInterval(30)).summary.total == 7230)
    store.releaseHistoryCaches()
    precondition(week(now).summary.total == 7200)
    store.sessions[0].actualEnd = now.addingTimeInterval(-60)
    precondition(week(now).summary.total == 7140)
}

func runSelfTests() throws {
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
    for flag in ["--demo", "--preview-prompt", "--preview-month", "--preview-finish", "--export-blocklist"] {
        precondition(FocusInstall.isPreview(["Focus", flag]))
        precondition(!FocusInstall.shouldAdopt(running: URL(fileURLWithPath: "/tmp/Focus.app"), arguments: ["Focus", flag], environment: [:]))
    }
    precondition(!FocusInstall.isPreview(["Focus", "--background"]))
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
    try FocusPlaybackBridge.selfTest()
    let sample = SpotifyDesktop.notice(from: ["Player State": "Playing", "Name": #"Track, with "quotes""#, "Duration": 241000])
    precondition(sample?.track?.title == #"Track, with "quotes""# && sample?.track?.duration == 241 && sample?.state == "playing")
    let paused = SpotifyDesktop.notice(from: ["Player State": "Paused", "Name": "No Pole", "Artist": "Don Toliver", "Album": "Life of a Don", "Track ID": "spotify:track:abc", "Duration": 184000])
    precondition(paused?.state == "paused" && paused?.position == nil && paused?.track?.duration == 184)
    let playing = SpotifyPlayback(state: "playing", track: paused?.track?.withArtwork(URL(string: "https://example.com/a.jpg")), position: 12, captured: Date(timeIntervalSince1970: 0))
    let held = SpotifyDesktop.merge(current: playing, notice: paused!, now: Date(timeIntervalSince1970: 5))
    precondition(held.state == "paused" && held.position == 17 && held.track?.artwork?.host == "example.com")
    let skipped = SpotifyDesktop.notice(from: ["Player State": "Playing", "Name": "Next", "Artist": "A", "Album": "", "Track ID": "spotify:track:next", "Duration": 90, "Playback Position": 1.5])
    let moved = SpotifyDesktop.merge(current: held, notice: skipped!, now: Date(timeIntervalSince1970: 6))
    precondition(moved.track?.title == "Next" && moved.position == 1.5 && moved.track?.duration == 90 && moved.track?.artwork == nil)
    precondition(SpotifyDesktop.notice(from: [:]) == nil)
    precondition(SpotifyDesktop.trackLength(Double.infinity) == 0 && SpotifyDesktop.trackLength(-1) == 0)
    precondition(SpotifyDesktop.trackLength(3.5) == 3.5 && SpotifyDesktop.trackLength(3600) == 3.6)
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
    let singleICS = FocusCalendarEvent.calendar(events: [event])
    precondition(singleICS.contains("DTSTART:19700101T000000Z\r\nDTEND:19700101T003000Z"))
    precondition(singleICS.replacingOccurrences(of: "\r\n ", with: "").contains(#"SUMMARY:Read\, write\; review\n"#))
    precondition(singleICS.components(separatedBy: "\r\n").allSatisfy { $0.utf8.count <= 75 })
    let second = FocusCalendarEvent(id: UUID(), title: "Math", start: date.addingTimeInterval(3600), end: date.addingTimeInterval(5400))
    let exported = FocusCalendarEvent.calendar(events: [event, second])
    precondition(exported.components(separatedBy: "BEGIN:VEVENT").count == 3)
    precondition(exported.contains("SUMMARY:Math"))
    precondition(exported.contains("CALSCALE:GREGORIAN") && exported.contains("X-WR-CALNAME:Focus"))
    let google = FocusCalendarEvent.googleURL(for: event)?.absoluteString ?? ""
    precondition(google.contains("action=TEMPLATE") && google.contains("19700101T000000Z") && google.contains("calendar.google.com"))
    precondition(FocusCalendarEvent.googleImportURL().absoluteString.contains("settings/export"))
    precondition(FocusCalendarEvent.notionCalendarIdentifiers() == ["com.cron.electron", "notion.id.cron"])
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
    let firstClick = FocusDateRange.click(parsedDay, anchor: nil, calendar: utc)
    precondition(firstClick.anchor != nil && utc.isDate(firstClick.start, inSameDayAs: parsedDay))
    let endDay = utc.date(byAdding: .day, value: 3, to: utc.startOfDay(for: parsedDay))!
    let rangeClick = FocusDateRange.click(endDay, anchor: firstClick.anchor, calendar: utc)
    precondition(rangeClick.anchor == nil && utc.dateComponents([.day], from: rangeClick.start, to: rangeClick.end).day == 3)
    let sameDaySession = Session(name: "Math", start: parsedDay.addingTimeInterval(3600), plannedEnd: parsedDay.addingTimeInterval(7200), actualEnd: parsedDay.addingTimeInterval(7200))
    precondition(FocusCalendarExport(sessions: [sameDaySession], from: parsedDay, to: parsedDay, now: parsedDay.addingTimeInterval(8000), calendar: utc).events.count == 1)
    precondition(FocusCalendarExport(sessions: [sameDaySession], from: endDay, to: endDay, now: parsedDay.addingTimeInterval(8000), calendar: utc).events.isEmpty)
    let csSession = Session(name: "CS", start: sameDaySession.start, plannedEnd: sameDaySession.plannedEnd, actualEnd: sameDaySession.actualEnd)
    let defaultSession = Session(name: "Focus session", start: sameDaySession.start, plannedEnd: sameDaySession.plannedEnd, actualEnd: sameDaySession.actualEnd)
    let ranged = [sameDaySession, csSession, defaultSession]
    let exportNow = parsedDay.addingTimeInterval(8000)
    func selection(_ groups: Set<String>? = nil) -> FocusCalendarExport {
        FocusCalendarExport(sessions: ranged, from: parsedDay, to: parsedDay, now: exportNow,
                            calendar: utc, selectedGroups: groups)
    }
    let all = selection()
    precondition(all.groups == ["CS", "Math", "Focus session"] && all.events.count == 3 && all.allGroupsSelected)
    precondition(selection(["Math"]).events.map(\.title) == ["Math"])
    precondition(selection(["cs"]).events.map(\.title) == ["CS"])
    precondition(selection(["Focus session"]).events.map(\.title) == ["Study session"])
    precondition(selection([]).events.isEmpty && !selection([]).allGroupsSelected)
    precondition(selection(["math", "cs", "focus session"]).allGroupsSelected)
    let prior = Session(name: "Café", start: parsedDay.addingTimeInterval(-120), plannedEnd: parsedDay.addingTimeInterval(90))
    let live = Session(name: "CAFE", start: parsedDay.addingTimeInterval(60), plannedEnd: endDay)
    let reversed = FocusCalendarExport(sessions: [live, sameDaySession, prior], from: endDay, to: parsedDay,
                                        now: exportNow, calendar: utc, selectedGroups: ["cafe"])
    precondition(reversed.groups == ["CAFE", "Math"] && !reversed.allGroupsSelected)
    precondition(reversed.events.map(\.id) == [prior.id, live.id])
    precondition(reversed.events.first?.start == prior.start && reversed.events.last?.end == exportNow)

    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("sessions.json")
    try testHistoryUpdates(at: path.deletingLastPathComponent().appendingPathComponent("history.json"))
    let s = Store(archiveURL: path)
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
    var started = 0; s.onSessionStarted = { started += 1 }
    var ended = 0; s.onSessionEnded = { _ in ended += 1 }
    s.nextName = "Study"; s.apply(BlockState(running: true, end: end), now: start)
    precondition(s.sessions.count == 1 && s.sessions[0].name == "Study" && s.nextName == "Study")
    s.apply(BlockState(running: true, end: end.addingTimeInterval(600)), now: start.addingTimeInterval(10))
    precondition(s.sessions.count == 1 && s.sessions[0].plannedEnd == end.addingTimeInterval(600) && started == 1 && ended == 0)
    let expiredBlock = BlockState(running: true, end: end.addingTimeInterval(600))
    s.apply(expiredBlock, now: end.addingTimeInterval(600))
    precondition(!s.running && s.sessions[0].actualEnd == expiredBlock.end && ended == 1)
    s.apply(expiredBlock, now: end.addingTimeInterval(620))
    precondition(s.sessions.count == 1 && started == 1 && ended == 1)
    try! s.addGroup("Calculus")
    let restored = Store(archiveURL: path)
    precondition(restored.sessions.count == 1 && restored.sessions[0].name == "Study")
    precondition(restored.groups().contains("Calculus") && restored.groups().contains("Study"))
    try! FileManager.default.createDirectory(at: restored.commandDirectory, withIntermediateDirectories: true)
    let commandPath = restored.commandDirectory.appendingPathComponent("test.json")
    let commandData = try! JSONSerialization.data(withJSONObject: ["type": "renameSession", "id": restored.sessions[0].id.uuidString, "name": "calculus"])
    try! commandData.write(to: commandPath)
    restored.processCommands()
    precondition(restored.sessions[0].name == "Calculus" && !FileManager.default.fileExists(atPath: commandPath.path))
    precondition(Store(archiveURL: path).sessions[0].name == "Calculus")
    let sessionID = restored.sessions[0].id
    let sessionEnd = restored.sessions[0].actualEnd
    try! restored.renameGroup("calculus", to: "Mathematics")
    precondition(restored.sessions[0].name == "Mathematics" && restored.sessions[0].id == sessionID && restored.sessions[0].actualEnd == sessionEnd)
    precondition(!restored.groups().contains(where: { sameGroup($0, "Calculus") }))
    try! restored.addGroup("Physics")
    try! restored.renameGroup("Physics", to: "Physics II")
    precondition(Store(archiveURL: path).groups().contains("Physics II"))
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
    let migrated = Store(archiveURL: path)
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
    precondition(Store(archiveURL: path).sessions[0].name == "Algebra")
    let oldDirectory = path.deletingLastPathComponent().appendingPathComponent("old-format")
    try! FileManager.default.createDirectory(at: oldDirectory.appendingPathComponent("groups"), withIntermediateDirectories: true)
    let oldArchiveURL = oldDirectory.appendingPathComponent("sessions.json")
    let oldSession = Session(name: "Old subject", start: start, plannedEnd: end, actualEnd: end)
    try! JSONEncoder().encode(Archive(sessions: [oldSession], nextName: "")).write(to: oldArchiveURL)
    let oldGroupFile = oldDirectory.appendingPathComponent("groups/unassigned.json")
    try! JSONEncoder().encode("Unassigned").write(to: oldGroupFile)
    let oldStore = Store(archiveURL: oldArchiveURL)
    precondition(oldStore.sessions.count == 1 && oldStore.sessions[0].id == oldSession.id && oldStore.groups().contains("Unassigned"))
    precondition(FileManager.default.fileExists(atPath: oldGroupFile.path))
    try! oldStore.renameGroup("Unassigned", to: "New name")
    let oldReload = Store(archiveURL: oldArchiveURL)
    precondition(oldReload.groups().contains("New name") && !oldReload.groups().contains("Unassigned") && oldReload.sessions[0].id == oldSession.id)
    let countBeforeDelete = migrated.sessions.count
    let endBeforeDelete = migrated.sessions[0].actualEnd
    try! migrated.deleteGroup("Algebra")
    precondition(migrated.sessions.count == countBeforeDelete && migrated.sessions[0].actualEnd == endBeforeDelete)
    precondition(migrated.sessions[0].name == "Focus session" && !migrated.groups().contains("Algebra"))
    let splitStore = Store(archiveURL: path.deletingLastPathComponent().appendingPathComponent("split.json"))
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
    let editedReload = Store(archiveURL: splitStore.archiveURL)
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
    let failingStore = Store(archiveURL: blockerURL.appendingPathComponent("sessions.json"))
    failingStore.sessions = [completed]
    failingStore.storedGroups = ["Study A"]
    do { try failingStore.setSessionGroup(completed.id, to: "Unsaved group"); preconditionFailure("Failed writes must report an error") }
    catch {
        precondition(failingStore.sessions[0].name == completed.name && failingStore.sessions[0].id == completed.id && failingStore.storedGroups == ["Study A"])
        precondition(!failingStore.groups().contains("Unsaved group") && (try! Data(contentsOf: blockerURL)) == blockerData)
    }
    failingStore.groupColors = ["STUDY A": 3]
    failingStore.customColors = ["Study A": "494CFF"]
    failingStore.nextName = "Study A"
    do { try failingStore.deleteGroup("Study A"); preconditionFailure("An unsaved delete must roll back") }
    catch {
        precondition(failingStore.sessions[0].name == completed.name && failingStore.storedGroups == ["Study A"])
        precondition(failingStore.groupColors["STUDY A"] == 3 && failingStore.customColors["Study A"] == "494CFF")
        precondition(failingStore.nextName == "Study A")
    }
    let corruptPath = path.deletingLastPathComponent().appendingPathComponent("corrupt.json")
    try! Data("not a valid archive".utf8).write(to: corruptPath)
    let corruptStore = Store(archiveURL: corruptPath)
    corruptStore.apply(BlockState(running: true, end: end), now: start)
    precondition((try! Data(contentsOf: corruptPath)) == Data("not a valid archive".utf8))
    let memoryURL = path.deletingLastPathComponent().appendingPathComponent("remembered-group.json")
    let remembered = Store(archiveURL: memoryURL)
    let blank = Session(name: "Focus session", start: end, plannedEnd: end.addingTimeInterval(60), actualEnd: end.addingTimeInterval(60))
    let math = Session(name: "Math", start: start, plannedEnd: end, actualEnd: end)
    remembered.sessions = [blank, math]
    remembered.nextName = ""
    precondition(remembered.save())
    let seeded = Store(archiveURL: memoryURL)
    precondition(seeded.nextName == "Math" && seeded.rememberedGroup() == "Math")
    seeded.rememberGroup("")
    precondition(seeded.nextName == "Focus session" && seeded.rememberedGroup().isEmpty)
    let explicitNone = Store(archiveURL: memoryURL)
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
    let wash = AlbumTint.palette(from: swatch.cgImage(forProposedRect: nil, context: nil, hints: nil)!)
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
}
