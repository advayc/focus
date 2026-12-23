import AppKit
import ApplicationServices
import ImageIO
import SwiftUI

struct SpotifyTrack: Hashable {
    let title: String
    let artist: String
    let album: String
    let uri: String
    let artwork: URL?
    let duration: Double

    func withArtwork(_ artwork: URL?) -> SpotifyTrack {
        SpotifyTrack(title: title, artist: artist, album: album, uri: uri, artwork: artwork, duration: duration)
    }
}

struct SpotifyPlayback: Hashable {
    let state: String
    let track: SpotifyTrack?
    let position: Double
    let captured: Date

    var playing: Bool { state == "playing" }

    func position(at date: Date) -> Double {
        min(track?.duration ?? 0, max(0, position + (playing ? date.timeIntervalSince(captured) : 0)))
    }
}

enum SpotifyDesktop {
    static let identifier = "com.spotify.client"
    static let changes = Notification.Name("com.spotify.client.PlaybackStateChanged")
    static var running: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty }
    static var installed: Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) != nil }

    enum Command {
        case toggle, stop, next, previous, seek(Double)
    }

    struct Notice: Equatable {
        var state: String
        var track: SpotifyTrack?
        var position: Double?
    }

    struct ScriptError: LocalizedError {
        let code: Int

        var errorDescription: String? {
            switch code {
            case -1743:
                return "Allow Spotify access under System Settings → Privacy & Security → Automation, then retry."
            case -600, -609:
                return "Open Spotify, then retry."
            case -1712:
                return "Spotify didn’t respond. If macOS is asking for access, choose Allow, then retry."
            default:
                return "Spotify didn’t respond. Check the desktop app and retry."
            }
        }
    }

    /// Spotify posts this as soon as the track or transport changes. It is the fast path for the title.
    static func notice(from userInfo: [AnyHashable: Any]?) -> Notice? {
        guard let state = (userInfo?["Player State"] as? String)?.lowercased(),
              state == "playing" || state == "paused" || state == "stopped" else { return nil }
        guard state != "stopped" else { return Notice(state: state, track: nil, position: 0) }
        let title = userInfo?["Name"] as? String ?? ""
        guard !title.isEmpty else { return Notice(state: state, track: nil, position: seconds(userInfo?["Playback Position"]) ?? seconds(userInfo?["Position"])) }
        let track = SpotifyTrack(
            title: title,
            artist: userInfo?["Artist"] as? String ?? "",
            album: userInfo?["Album"] as? String ?? "",
            uri: userInfo?["Track ID"] as? String ?? "",
            artwork: nil,
            duration: trackLength(userInfo?["Duration"])
        )
        return Notice(state: state, track: track, position: seconds(userInfo?["Playback Position"]) ?? seconds(userInfo?["Position"]))
    }

    static func merge(current: SpotifyPlayback?, notice: Notice, now: Date = .now) -> SpotifyPlayback {
        let sameTrack = same(current?.track, notice.track)
        let position = notice.position ?? (sameTrack ? current?.position(at: now) ?? 0 : 0)
        var track = notice.track
        if track?.artwork == nil, sameTrack, let artwork = current?.track?.artwork {
            track = track?.withArtwork(artwork)
        }
        return SpotifyPlayback(state: notice.state, track: track, position: position, captured: now)
    }

    private static func same(_ current: SpotifyTrack?, _ next: SpotifyTrack?) -> Bool {
        guard let current, let next else { return false }
        if !current.uri.isEmpty && !next.uri.isEmpty { return current.uri == next.uri }
        return current.title == next.title && current.artist == next.artist
    }

    /// Track length arrives in milliseconds from the current desktop client. A short value is already seconds.
    static func trackLength(_ value: Any?) -> Double {
        guard let raw = seconds(value), raw > 0 else { return 0 }
        return raw >= 1000 ? raw / 1000 : raw
    }

    private static func seconds(_ value: Any?) -> Double? {
        let raw: Double?
        switch value {
        case let number as NSNumber: raw = number.doubleValue
        case let number as Double: raw = number
        case let number as Int: raw = Double(number)
        default: raw = nil
        }
        guard let raw, raw.isFinite, raw >= 0 else { return nil }
        return raw
    }

    static func parseSnapshot(_ output: String) -> SpotifyPlayback? {
        guard output.first == "{", output.last == "}" else { return nil }
        var items: [String] = []
        var value = ""
        var quoted = false
        var escaped = false
        var stringValue = false
        for character in output.dropFirst().dropLast() {
            if escaped {
                value.append(character)
                escaped = false
            } else if quoted && character == "\\" {
                escaped = true
            } else if character == "\"" {
                quoted.toggle()
                stringValue = true
            } else if character == "," && !quoted {
                items.append(stringValue ? value : value.trimmingCharacters(in: .whitespaces))
                value = ""
                stringValue = false
            } else if quoted || (!stringValue && (character != " " || !value.isEmpty)) {
                value.append(character)
            }
        }
        items.append(stringValue ? value : value.trimmingCharacters(in: .whitespaces))
        guard !quoted, items.count == 8, let rawDuration = Double(items[6]), let position = Double(items[7]),
              rawDuration.isFinite, rawDuration >= 0, position.isFinite else { return nil }
        // Spotify's current desktop dictionary labels this field seconds, but the player returns milliseconds.
        let artwork = URL(string: items[5]).flatMap { $0.scheme == "https" ? $0 : nil }
        let track = items[1].isEmpty ? nil : SpotifyTrack(
            title: items[1], artist: items[2], album: items[3], uri: items[4], artwork: artwork, duration: rawDuration / 1000
        )
        return SpotifyPlayback(state: items[0], track: track, position: position, captured: .now)
    }

    @MainActor static func open(_ url: URL? = nil, activate: Bool = true) async -> String? {
        let workspace = NSWorkspace.shared
        guard let app = workspace.urlForApplication(withBundleIdentifier: identifier) else {
            return "Install Spotify for Mac to use music controls."
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = activate
        do {
            if let url { _ = try await workspace.open([url], withApplicationAt: app, configuration: config) }
            else { _ = try await workspace.openApplication(at: app, configuration: config) }
            return nil
        } catch {
            return "Could not open Spotify. \(error.localizedDescription)"
        }
    }
}

/// Talks to the Spotify desktop app with Apple Events on one queue.
/// A fresh osascript process was most of the old delay; a warm event is a few milliseconds.
final class SpotifyBridge: FocusPlaybackBridge, @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.focusledger.spotify")
    private var specs: (state: NSAppleEventDescriptor, position: NSAppleEventDescriptor, name: NSAppleEventDescriptor, artist: NSAppleEventDescriptor, album: NSAppleEventDescriptor, duration: NSAppleEventDescriptor, uri: NSAppleEventDescriptor, art: NSAppleEventDescriptor)?
    /// The last complete track read. Only touched on `queue`.
    private var lastTrack: SpotifyTrack?

    func read(timeout: TimeInterval = 1.2) async throws -> SpotifyPlayback {
        try await enqueue { try self.readSync(timeout: timeout) }
    }

    func send(_ command: SpotifyDesktop.Command, timeout: TimeInterval = 1.2) async throws {
        try await enqueue { try self.perform(command, timeout: timeout) }
    }

    func volume() async throws -> Double {
        try await enqueue { try self.scalar(self.get(self.specifier("pVol"), timeout: 1.2)) }
    }

    func setVolume(_ value: Double) async throws {
        try await enqueue {
            let event = try self.event(AEEventClass(kAECoreSuite), AEEventID(kAESetData))
            event.setParam(try self.specifier("pVol"), forKeyword: keyDirectObject)
            event.setParam(NSAppleEventDescriptor(int32: Int32(value.rounded())), forKeyword: keyAEData)
            _ = try self.send(event, timeout: 1.2)
        }
    }

    private func enqueue<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do { continuation.resume(returning: try work()) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func prepare() throws {
        if specs != nil { return }
        let track = try specifier("pTrk")
        specs = (
            try specifier("pPlS"),
            try specifier("pPos"),
            try specifier("pnam", container: track),
            try specifier("pArt", container: track),
            try specifier("pAlb", container: track),
            try specifier("pDur", container: track),
            try specifier("spur", container: track),
            try specifier("aUrl", container: track)
        )
    }

    private func readSync(timeout: TimeInterval) throws -> SpotifyPlayback {
        try prepare()
        guard let specs else { throw SpotifyDesktop.ScriptError(code: -1712) }
        let state = playerState(try get(specs.state, timeout: timeout))
        if state == "stopped" { return SpotifyPlayback(state: state, track: nil, position: 0, captured: .now) }
        let position = max(0, scalar(try get(specs.position, timeout: timeout)))
        // The track URI identifies the song. While it stays the same, the five other track
        // reads would return the same values, so a refresh costs three events instead of eight.
        let uri = (try? string(specs.uri, timeout: timeout)) ?? ""
        if !uri.isEmpty, let lastTrack, lastTrack.uri == uri {
            return SpotifyPlayback(state: state, track: lastTrack, position: position, captured: .now)
        }
        let title = (try? string(specs.name, timeout: timeout)) ?? ""
        guard !title.isEmpty else {
            lastTrack = nil
            return SpotifyPlayback(state: state, track: nil, position: position, captured: .now)
        }
        let duration = (try? get(specs.duration, timeout: timeout)).map { SpotifyDesktop.trackLength(scalar($0)) } ?? 0
        let artwork = URL(string: (try? string(specs.art, timeout: timeout)) ?? "").flatMap { $0.scheme == "https" ? $0 : nil }
        let track = SpotifyTrack(
            title: title,
            artist: (try? string(specs.artist, timeout: timeout)) ?? "",
            album: (try? string(specs.album, timeout: timeout)) ?? "",
            uri: uri,
            artwork: artwork,
            duration: duration
        )
        // Spotify can report the artwork a moment after a track starts. Cache only complete reads.
        lastTrack = artwork == nil || duration == 0 ? nil : track
        return SpotifyPlayback(state: state, track: track, position: position, captured: .now)
    }

    private func perform(_ command: SpotifyDesktop.Command, timeout: TimeInterval) throws {
        try prepare()
        switch command {
        case .toggle: try emit("PlPs", timeout: timeout)
        case .next: try emit("Next", timeout: timeout)
        case .previous: try emit("Prev", timeout: timeout)
        case .stop:
            try emit("Paus", timeout: timeout)
            try setPosition(0, timeout: timeout)
        case .seek(let seconds): try setPosition(max(0, seconds), timeout: timeout)
        }
    }

    private func emit(_ identifier: String, timeout: TimeInterval) throws {
        _ = try send(try event(four("spfy"), four(identifier)), timeout: timeout)
    }

    private func setPosition(_ seconds: Double, timeout: TimeInterval) throws {
        guard let specs else { throw SpotifyDesktop.ScriptError(code: -1712) }
        let event = try event(AEEventClass(kAECoreSuite), AEEventID(kAESetData))
        event.setParam(specs.position, forKeyword: keyDirectObject)
        event.setParam(NSAppleEventDescriptor(double: seconds), forKeyword: keyAEData)
        _ = try send(event, timeout: timeout)
    }

    private func get(_ object: NSAppleEventDescriptor, timeout: TimeInterval) throws -> NSAppleEventDescriptor {
        let event = try event(AEEventClass(kAECoreSuite), AEEventID(kAEGetData))
        event.setParam(object, forKeyword: keyDirectObject)
        let reply = try send(event, timeout: timeout)
        guard let direct = reply.paramDescriptor(forKeyword: keyDirectObject) else { throw SpotifyDesktop.ScriptError(code: -1712) }
        return direct
    }

    private func string(_ object: NSAppleEventDescriptor, timeout: TimeInterval) throws -> String {
        try get(object, timeout: timeout).stringValue ?? ""
    }

    private func send(_ event: NSAppleEventDescriptor, timeout: TimeInterval) throws -> NSAppleEventDescriptor {
        do {
            let options: NSAppleEventDescriptor.SendOptions = [.waitForReply, .neverInteract]
            let reply = try event.sendEvent(options: options, timeout: timeout)
            if let code = reply.paramDescriptor(forKeyword: keyErrorNumber)?.int32Value, code != 0 {
                throw SpotifyDesktop.ScriptError(code: Int(code))
            }
            return reply
        } catch let error as SpotifyDesktop.ScriptError {
            throw error
        } catch {
            throw SpotifyDesktop.ScriptError(code: (error as NSError).code)
        }
    }

    /// Targeting the running process avoids launching Spotify as a side effect of an event.
    private func event(_ klass: AEEventClass, _ identifier: AEEventID) throws -> NSAppleEventDescriptor {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: SpotifyDesktop.identifier).first,
              app.processIdentifier > 0 else { throw SpotifyDesktop.ScriptError(code: -600) }
        return NSAppleEventDescriptor(
            eventClass: klass,
            eventID: identifier,
            targetDescriptor: NSAppleEventDescriptor(processIdentifier: app.processIdentifier),
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
    }

    private func specifier(_ code: String, container: NSAppleEventDescriptor? = nil) throws -> NSAppleEventDescriptor {
        var key = AEDesc()
        var raw = four(code)
        guard AECreateDesc(typeType, &raw, MemoryLayout<OSType>.size, &key) == noErr else { throw SpotifyDesktop.ScriptError(code: -1712) }
        var containerDesc = AEDesc()
        if let container, let source = container.aeDesc {
            guard AEDuplicateDesc(source, &containerDesc) == noErr else { throw SpotifyDesktop.ScriptError(code: -1712) }
        } else if AECreateDesc(typeNull, nil, 0, &containerDesc) != noErr {
            throw SpotifyDesktop.ScriptError(code: -1712)
        }
        var result = AEDesc()
        let err = CreateObjSpecifier(typeProperty, &containerDesc, DescType(formPropertyID), &key, true, &result)
        guard err == noErr else { throw SpotifyDesktop.ScriptError(code: Int(err)) }
        return NSAppleEventDescriptor(aeDescNoCopy: &result)
    }

    private func playerState(_ descriptor: NSAppleEventDescriptor) -> String {
        switch descriptor.enumCodeValue {
        case four("kPSP"): return "playing"
        case four("kPSp"): return "paused"
        case four("kPSS"): return "stopped"
        default: break
        }
        switch descriptor.stringValue {
        case "kPSP", "playing", "Playing": return "playing"
        case "kPSp", "paused", "Paused": return "paused"
        default: return "stopped"
        }
    }

    private func scalar(_ descriptor: NSAppleEventDescriptor) -> Double {
        if let text = descriptor.stringValue, let value = Double(text), value.isFinite { return value }
        if descriptor.doubleValue.isFinite, descriptor.doubleValue != 0 { return descriptor.doubleValue }
        return Double(descriptor.int32Value)
    }

    private func four(_ text: String) -> OSType {
        text.utf8.prefix(4).reduce(OSType(0)) { ($0 << 8) | OSType($1) }
    }
}

@MainActor final class SpotifyController: ObservableObject {
    @Published private(set) var playback: SpotifyPlayback?
    @Published private(set) var connecting = false
    @Published private(set) var playerAvailable = false
    @Published private(set) var source: FocusMusicPlayer = .spotify
    @Published var message: String?
    var preference: FocusMusicSource = .auto
    private let spotify = SpotifyBridge()
    private let music = MusicBridge()
    private var enabled = false
    private var epoch = 0
    private var commandsInFlight = Set<Int>()
    private var noticeAt = Date.distantPast
    private let artwork: NSCache<NSString, NSURL> = {
        let cache = NSCache<NSString, NSURL>()
        cache.countLimit = FocusIdle.artworkCacheLimit
        return cache
    }()
    private var refreshTask: Task<Void, Never>?

    private var bridge: FocusPlaybackBridge { source == .music ? music : spotify }
    private var sourceRunning: Bool { source == .music ? MusicDesktop.running : SpotifyDesktop.running }

    private var lastPlayer: FocusMusicPlayer {
        get {
            if let stored = FocusMusicPlayer(rawValue: UserDefaults.standard.string(forKey: "lastMusicPlayer") ?? "") {
                return stored
            }
            return .spotify
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "lastMusicPlayer") }
    }

    static func refreshInterval(monitoring: Bool, available: Bool, playing: Bool) -> TimeInterval? {
        guard monitoring, available else { return nil }
        return playing ? FocusIdle.playbackRefreshPlaying : FocusIdle.playbackRefreshPaused
    }

    static func selfTest() {
        precondition(refreshInterval(monitoring: false, available: true, playing: true) == nil)
        precondition(refreshInterval(monitoring: true, available: false, playing: false) == nil)
        precondition(refreshInterval(monitoring: true, available: true, playing: true) == FocusIdle.playbackRefreshPlaying)
        precondition(refreshInterval(monitoring: true, available: true, playing: false) == FocusIdle.playbackRefreshPaused)

        let controller = SpotifyController()
        let track = SpotifyTrack(title: "Test", artist: "Artist", album: "Album", uri: "spotify:track:test",
                                 artwork: URL(string: "https://example.com/test.jpg"), duration: 90)
        let paused = SpotifyDesktop.Notice(state: "paused", track: track, position: 22)
        controller.apply(paused, from: .spotify)
        precondition(controller.playback == nil)
        controller.setActive(true)
        controller.apply(paused, from: .spotify)
        let initial = controller.playback
        precondition(controller.playerAvailable && initial?.position == 22)
        var changes = 0
        let observation = controller.objectWillChange.sink { changes += 1 }
        controller.apply(paused, from: .spotify)
        observation.cancel()
        precondition(controller.playback == initial && changes == 0)
        controller.apply(.init(state: "playing", track: track, position: 25), from: .spotify)
        controller.apply(.init(state: "playing", track: track, position: 24.5), from: .spotify)
        precondition(controller.playback?.position == 24.5)
        // Hide during a command's confirmation window. Reopening must allow an immediate read.
        controller.commandsInFlight.insert(controller.epoch)
        controller.setActive(false)
        controller.apply(.init(state: "playing", track: track, position: 40), from: .spotify)
        precondition(!controller.playerAvailable && controller.playback?.position == 24.5)
        controller.setActive(true)
        precondition(controller.commandsInFlight.isEmpty)
        SpotifyPlayHistory.reset()
    }

    func setActive(_ active: Bool) {
        guard enabled != active else { return }
        enabled = active
        if !active { invalidatePlayback() }
    }

    private func invalidatePlayback() {
        epoch += 1
        // Old confirmations must neither block the next activation nor retire its new commands.
        commandsInFlight.removeAll()
        refreshTask?.cancel()
        if playerAvailable { playerAvailable = false }
    }

    func refresh(selectPlayer: Bool = false) async {
        guard enabled, !connecting, !Task.isCancelled else { return }
        if selectPlayer {
            let started = Date()
            let token = epoch
            let selected = await resolveSource()
            guard enabled, token == epoch, noticeAt <= started, !Task.isCancelled else { return }
            select(selected.player)
            if let snapshot = selected.snapshot {
                adopt(snapshot)
                return
            }
        }
        await pull(token: epoch)
    }

    func requestRefresh() {
        guard enabled else { return }
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(30))
            guard !Task.isCancelled else { return }
            await self?.refresh()
        }
    }

    func volume() async throws -> Double {
        guard enabled, !Task.isCancelled else { throw CancellationError() }
        return try await bridge.volume()
    }

    func setVolume(_ value: Double) async throws {
        guard enabled, !Task.isCancelled else { return }
        try await bridge.setVolume(value)
    }

    func openPlayer(activate: Bool = true) async -> String? {
        let player: FocusMusicPlayer
        switch preference {
        case .music: player = .music
        case .spotify: player = .spotify
        case .auto: player = source
        }
        switch player {
        case .music: return await MusicDesktop.open(activate: activate)
        case .spotify: return await SpotifyDesktop.open(activate: activate)
        }
    }

    func connect() async -> Bool {
        guard enabled, !connecting else { return false }
        connecting = true
        defer { connecting = false }
        let selected = await resolveSource()
        guard enabled, !Task.isCancelled else { return false }
        select(selected.player)
        lastPlayer = source
        if let snapshot = selected.snapshot {
            adopt(snapshot)
            return true
        }
        if !sourceRunning { message = await openPlayer(activate: false) }
        guard enabled, !Task.isCancelled else { return false }
        if !sourceRunning, preference == .auto, source != .music, MusicDesktop.installed {
            select(.music)
            lastPlayer = source
            message = await MusicDesktop.open(activate: false)
        }
        guard sourceRunning else {
            if message == nil { message = "Open \(source.title), then retry." }
            return false
        }
        for attempt in 0..<12 {
            guard enabled, !Task.isCancelled else { return false }
            do {
                let snapshot = try await bridge.read(timeout: 2)
                guard enabled, !Task.isCancelled else { return false }
                adopt(snapshot)
                return true
            } catch {
                guard sourceRunning, attempt < 11 else {
                    message = error.localizedDescription
                    return false
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        return false
    }

    private func select(_ player: FocusMusicPlayer) {
        guard source != player else { return }
        invalidatePlayback()
        source = player
        if playback != nil { playback = nil }
    }

    private func resolveSource() async -> (player: FocusMusicPlayer, snapshot: SpotifyPlayback?) {
        if preference == .spotify { return (.spotify, nil) }
        if preference == .music { return (.music, nil) }
        let spotifyRunning = SpotifyDesktop.running
        let musicRunning = MusicDesktop.running
        // Probe both players only when they are competing, and reuse the chosen snapshot.
        var spotifySnapshot: SpotifyPlayback?
        var musicSnapshot: SpotifyPlayback?
        if spotifyRunning && musicRunning {
            spotifySnapshot = try? await spotify.read(timeout: 0.8)
            if spotifySnapshot?.playing != true, enabled, !Task.isCancelled {
                musicSnapshot = try? await music.read(timeout: 0.8)
            }
        }
        let player = preference.player(spotifyPlaying: spotifySnapshot?.playing == true, musicPlaying: musicSnapshot?.playing == true,
                                       spotifyRunning: spotifyRunning, musicRunning: musicRunning, last: lastPlayer,
                                       spotifyInstalled: !spotifyRunning && !musicRunning && SpotifyDesktop.installed)
        return (player, player == .music ? musicSnapshot : spotifySnapshot)
    }

    func perform(_ command: SpotifyDesktop.Command) {
        guard enabled else { return }
        epoch += 1
        let token = epoch
        let beforeURI = playback?.track?.uri ?? ""
        let beforePosition = playback?.position(at: .now) ?? 0
        applyOptimistic(command)
        let expected = playback
        let target = bridge
        commandsInFlight.insert(token)
        Task {
            defer { commandsInFlight.remove(token) }
            guard enabled, commandsInFlight.contains(token), target === bridge else { return }
            let started = Date()
            do {
                try await target.send(command)
            } catch {
                guard token == epoch else { return }
                message = error.localizedDescription
                if let snap = try? await bridge.read(), token == epoch, !shouldKeepNotice(started: started, snap: snap) {
                    adopt(snap)
                }
                return
            }
            // The event returns before Spotify publishes the new track. The button already moved.
            guard token == epoch else { return }
            await confirm(command, token: token, started: started, expected: expected, beforeURI: beforeURI, beforePosition: beforePosition)
        }
    }

    private func confirm(_ command: SpotifyDesktop.Command, token: Int, started: Date, expected: SpotifyPlayback?, beforeURI: String, beforePosition: Double) async {
        try? await Task.sleep(for: .milliseconds(340))
        guard token == epoch, let snap = try? await bridge.read(), token == epoch else { return }
        if shouldKeepNotice(started: started, snap: snap) {
            absorbArtwork(snap)
            guard playback?.track?.artwork == nil else { return }
            try? await Task.sleep(for: .milliseconds(180))
            guard token == epoch, let later = try? await bridge.read(), token == epoch else { return }
            if shouldKeepNotice(started: started, snap: later) { absorbArtwork(later) } else { adopt(later) }
            return
        }
        if confirms(command, expected: expected, beforeURI: beforeURI, beforePosition: beforePosition, snap: snap) {
            adopt(snap)
            return
        }
        try? await Task.sleep(for: .milliseconds(220))
        guard token == epoch, let again = try? await bridge.read(), token == epoch else { return }
        if shouldKeepNotice(started: started, snap: again) { absorbArtwork(again) } else { adopt(again) }
    }

    private func confirms(_ command: SpotifyDesktop.Command, expected: SpotifyPlayback?, beforeURI: String, beforePosition: Double, snap: SpotifyPlayback) -> Bool {
        switch command {
        case .toggle:
            return snap.playing == (expected?.playing == true)
        case .stop:
            return !snap.playing && snap.position < 1.5
        case .seek(let seconds):
            let limit = snap.track?.duration ?? 0
            let target = limit > 0 ? min(limit, max(0, seconds)) : max(0, seconds)
            return abs(snap.position - target) < 1.5
        case .next, .previous:
            let uri = snap.track?.uri ?? ""
            if !beforeURI.isEmpty && !uri.isEmpty && uri != beforeURI { return true }
            return beforePosition > 3 && snap.position + 1 < beforePosition
        }
    }

    func apply(_ notice: SpotifyDesktop.Notice, from player: FocusMusicPlayer? = nil) {
        guard enabled else { return }
        if let player, player != source {
            guard preference == .auto, notice.state == "playing" else { return }
            select(player)
            lastPlayer = player
        }
        noticeAt = Date()
        // Suppress duplicate notices, but honor small explicit seeks more precisely than drift checks.
        adopt(SpotifyDesktop.merge(current: playback, notice: notice), tolerance: 0.05)
        if commandsInFlight.isEmpty && notice.state != "stopped" && (playback?.track?.artwork == nil || notice.position == nil) {
            requestRefresh()
        }
    }

    private func pull(token: Int) async {
        guard commandsInFlight.isEmpty else { return }
        let started = Date()
        do {
            let snap = try await bridge.read()
            guard token == epoch, enabled, !Task.isCancelled else { return }
            if shouldKeepNotice(started: started, snap: snap) { return }
            adopt(snap)
        } catch {
            guard token == epoch, enabled, !Task.isCancelled else { return }
            let running = sourceRunning
            if playerAvailable != running { playerAvailable = running }
            if !running, playback != nil { playback = nil }
            if playback == nil, message != error.localizedDescription { message = error.localizedDescription }
        }
    }

    private func shouldKeepNotice(started: Date, snap: SpotifyPlayback) -> Bool {
        guard noticeAt > started, let current = playback else { return false }
        if let left = current.track?.uri, let right = snap.track?.uri, !left.isEmpty, !right.isEmpty, left != right { return true }
        return current.state != snap.state
    }

    private func absorbArtwork(_ snap: SpotifyPlayback) {
        guard let current = playback, current.track?.artwork == nil, let art = snap.track?.artwork, sameTrack(current.track, snap.track) else { return }
        playback = SpotifyPlayback(state: current.state, track: current.track?.withArtwork(art), position: current.position, captured: current.captured)
        rememberArtwork(playback)
    }

    private func applyOptimistic(_ command: SpotifyDesktop.Command) {
        let now = Date()
        guard let current = playback else { return }
        switch command {
        case .toggle:
            let state = current.playing ? "paused" : "playing"
            playback = SpotifyPlayback(state: state, track: current.track, position: current.position(at: now), captured: now)
        case .stop:
            playback = SpotifyPlayback(state: "paused", track: current.track, position: 0, captured: now)
        case .seek(let seconds):
            let limit = current.track?.duration ?? 0
            let position = limit > 0 ? min(limit, max(0, seconds)) : max(0, seconds)
            playback = SpotifyPlayback(state: current.state, track: current.track, position: position, captured: now)
        case .next, .previous:
            break
        }
    }

    private func adopt(_ snap: SpotifyPlayback, tolerance: TimeInterval = 0.75) {
        if !playerAvailable { playerAvailable = true }
        var snap = decorate(snap)
        if let current = playback, current.playing, snap.playing, sameTrack(current.track, snap.track) {
            let local = current.position(at: .now)
            if abs(local - snap.position) < tolerance {
                snap = SpotifyPlayback(state: snap.state, track: snap.track, position: current.position, captured: current.captured)
            }
        }
        if let current = playback, !current.playing, !snap.playing {
            snap = SpotifyPlayback(state: snap.state, track: snap.track, position: snap.position, captured: current.captured)
        }
        if playback != snap {
            SpotifyPlayHistory.observe(snap)
            playback = snap
            rememberArtwork(snap)
        }
        if message != nil { message = nil }
    }

    private func decorate(_ snap: SpotifyPlayback) -> SpotifyPlayback {
        guard let track = snap.track, track.artwork == nil, !track.uri.isEmpty,
              let cached = artwork.object(forKey: track.uri as NSString) else { return snap }
        return SpotifyPlayback(state: snap.state, track: track.withArtwork(cached as URL), position: snap.position, captured: snap.captured)
    }

    private func rememberArtwork(_ snap: SpotifyPlayback?) {
        if let uri = snap?.track?.uri, let art = snap?.track?.artwork, !uri.isEmpty {
            artwork.setObject(art as NSURL, forKey: uri as NSString)
        }
    }

    private func sameTrack(_ current: SpotifyTrack?, _ next: SpotifyTrack?) -> Bool {
        guard let current, let next else { return false }
        if !current.uri.isEmpty && !next.uri.isEmpty { return current.uri == next.uri }
        return current.title == next.title && current.artist == next.artist
    }
}

enum SpotifyPlayHistory {
    private(set) static var tracks: [SpotifyTrack] = []
    private static var current: SpotifyTrack?
    private static let limit = 40

    static func reset() {
        tracks = []
        current = nil
    }

    static func observe(_ playback: SpotifyPlayback?) {
        let track = playback?.track
        guard track?.uri != current?.uri else { return }
        if let previous = current, !previous.uri.isEmpty {
            tracks.removeAll { $0.uri == previous.uri }
            tracks.insert(previous, at: 0)
            if tracks.count > limit { tracks.removeLast(tracks.count - limit) }
        }
        current = track.flatMap { $0.uri.isEmpty ? nil : $0 }
    }
}

extension SpotifyTrack: Identifiable {
    var id: String { uri.isEmpty ? title : uri }
}
