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

private struct SpotifyHoverModifier: ViewModifier {
    @State private var hovered = false
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 5)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(hovered ? 0.10 : 0)))
            .contentShape(Rectangle())
            .animation(.easeOut(duration: 0.12), value: hovered)
            .onHover { hovered = $0 }
    }
}

extension View {
    func buttonHover() -> some View {
        modifier(SpotifyHoverModifier())
    }
}

struct AlbumPalette: Equatable {
    var tinted: Bool
    var topR: Double
    var topG: Double
    var topB: Double
    var bottomR: Double
    var bottomG: Double
    var bottomB: Double
    var accentR: Double
    var accentG: Double
    var accentB: Double

    var top: Color { Color(red: topR, green: topG, blue: topB) }
    var bottom: Color { Color(red: bottomR, green: bottomG, blue: bottomB) }
    var accent: Color { Color(red: accentR, green: accentG, blue: accentB) }

    static let neutral = AlbumPalette(
        tinted: false,
        topR: 0.16, topG: 0.16, topB: 0.17,
        bottomR: 0.10, bottomG: 0.10, bottomB: 0.11,
        accentR: 0.78, accentG: 0.78, accentB: 0.80
    )
}

enum AlbumTint {
    static func palette(from image: NSImage) -> AlbumPalette? {
        guard let cover = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return palette(from: cover)
    }

    static func palette(from image: CGImage) -> AlbumPalette? {
        let side = 28
        // Convert the whole thumbnail to sRGB once instead of allocating an NSColor for every pixel.
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: side * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        defer { withExtendedLifetime(context) {} }
        context.setBlendMode(.copy)
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))

        struct Bucket {
            var count = 0
            var hue = 0.0
            var saturation = 0.0
        }
        var buckets = Array(repeating: Bucket(), count: 18)
        for index in 0..<(side * side) {
            let offset = index * 4
            let alpha = Double(pixels[offset + 3])
            if alpha < 0.55 * 255 { continue }
            let b = Double(pixels[offset]), g = Double(pixels[offset + 1]), r = Double(pixels[offset + 2])
            let peak = max(r, g, b)
            let delta = peak - min(r, g, b)
            guard peak >= 0.12 * alpha, peak <= 0.94 * alpha, delta >= 0.16 * peak else { continue }
            let sector: Double
            if peak == r { sector = (g - b) / delta }
            else if peak == g { sector = (b - r) / delta + 2 }
            else { sector = (r - g) / delta + 4 }
            let hue = (sector < 0 ? sector + 6 : sector) / 6
            let key = Int((hue * 18).rounded()) % 18
            buckets[key].count += 1
            // The red bucket straddles 0/1. Keep both sides close together when averaging.
            buckets[key].hue += key == 0 && hue > 0.5 ? hue - 1 : hue
            buckets[key].saturation += delta / peak
        }
        guard let best = buckets.max(by: { Double($0.count) * $0.saturation < Double($1.count) * $1.saturation }),
              best.count > 0 else { return nil }
        let count = Double(best.count)
        let hue = best.hue / count + (best.hue < 0 ? 1 : 0)
        // Keep the wash inside the card and softer than the timer ring, especially near blue.
        var saturation = min(0.58, max(0.32, best.saturation / count * 0.86))
        if hue > 0.54 && hue < 0.72 { saturation = min(saturation, 0.28) }
        let top = rgb(hue: hue, saturation: saturation, brightness: 0.40)
        let bottom = rgb(hue: hue, saturation: min(0.66, saturation + 0.08), brightness: 0.15)
        let accent = rgb(hue: hue, saturation: min(0.46, saturation), brightness: 0.86)
        return AlbumPalette(
            tinted: true,
            topR: top.0, topG: top.1, topB: top.2,
            bottomR: bottom.0, bottomG: bottom.1, bottomB: bottom.2,
            accentR: accent.0, accentG: accent.1, accentB: accent.2
        )
    }

    private static func rgb(hue: Double, saturation: Double, brightness: Double) -> (Double, Double, Double) {
        guard let color = NSColor(hue: hue, saturation: saturation, brightness: brightness, alpha: 1).usingColorSpace(.sRGB) else {
            return (brightness, brightness, brightness)
        }
        return (color.redComponent, color.greenComponent, color.blueComponent)
    }
}

enum SpotifyLyricsPlacement {
    case below
    case trailing
}

enum SpotifyArtwork {
    // The largest album cover in the timer is 176 points wide.
    static let maxPixels = 352

    static func load(_ url: URL) async throws -> CGImage? {
        let source: CGImageSource?
        if url.isFileURL {
            source = CGImageSourceCreateWithURL(url as CFURL, nil)
        } else {
            var request = URLRequest(url: url, timeoutInterval: 12)
            request.cachePolicy = .returnCacheDataElseLoad
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            source = CGImageSourceCreateWithData(data as CFData, nil)
        }
        try Task.checkCancellation()
        return source.flatMap { thumbnail(from: $0) }
    }

    static func thumbnail(from source: CGImageSource) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }
}

struct SpotifyPanel: View {
    let active: Bool
    let isDemo: Bool
    var lyricsPlacement: SpotifyLyricsPlacement = .below
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("spotifyConnected") private var connected = false
    @AppStorage("spotifyAlbumTint") private var albumTintEnabled = true
    @AppStorage("spotifyLargeArtwork") private var largeArtwork = false
    @AppStorage("spotifyCenterLyrics") private var centerLyricsPreferred = false
    @AppStorage("musicSource") private var musicSource = "auto"
    @StateObject private var controller = SpotifyController()
    @State private var volume = 50.0
    @State private var lastAudibleVolume = 50.0
    @State private var volumeTask: Task<Void, Never>?
    @State private var showLyrics = false
    @State private var showQueue = false
    @State private var showSpotifyAccount = false
    @State private var openingPlayer = false
    @State private var scrubPosition: Double?
    @State private var artwork: (url: URL, image: CGImage)?
    @State private var artworkPalette = AlbumPalette.neutral

    private var canvas: AlbumPalette {
        artworkURL == artwork?.url && albumTintEnabled ? artworkPalette : .neutral
    }

    private var sourcePreference: FocusMusicSource { FocusMusicSource(rawValue: musicSource) ?? .auto }
    private var sourceName: String { controller.source.title }
    private var openName: String {
        switch sourcePreference {
        case .spotify: return FocusMusicPlayer.spotify.title
        case .music: return FocusMusicPlayer.music.title
        case .auto: return sourceName
        }
    }
    private var showsQueue: Bool { !isDemo && controller.source == .spotify }
    private var connectTitle: String {
        switch sourcePreference {
        case .spotify: return "Connect Spotify"
        case .music: return "Connect Apple Music"
        case .auto: return "Connect"
        }
    }
    private var connectHint: String {
        switch sourcePreference {
        case .spotify: return "Connect to your Spotify desktop app."
        case .music: return "Connect to Apple Music."
        case .auto: return "Connect to Spotify or Apple Music."
        }
    }
    private var idleArtist: String { "Open \(sourceName) or resume playback." }

    private var playback: SpotifyPlayback? {
        if isDemo {
            return SpotifyPlayback(state: "paused", track: SpotifyTrack(
                title: "Study playlist", artist: "Example track", album: "", uri: "", artwork: nil, duration: 242
            ), position: 82, captured: .now)
        }
        return controller.playback
    }

    private var activity: Int { !active || isDemo ? 0 : connected ? 2 : 1 }

    private var refreshInterval: TimeInterval? {
        SpotifyController.refreshInterval(monitoring: activity == 2, available: controller.playerAvailable,
                                          playing: controller.playback?.playing == true)
    }

    private var volumeSource: FocusMusicPlayer? {
        activity == 2 && controller.playerAvailable && controller.playback != nil ? controller.source : nil
    }

    private func load() async {
        controller.preference = sourcePreference
        controller.setActive(active && !isDemo)
        guard activity == 2, !controller.playerAvailable else { return }
        await controller.refresh(selectPlayer: true)
    }

    // Track changes arrive via distributed notifications. Only a running player needs drift checks.
    private func refreshPlayback(every delay: TimeInterval) async {
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(delay), tolerance: .seconds(delay * 0.3)) } catch { break }
            guard !Task.isCancelled, refreshInterval == delay else { break }
            await controller.refresh()
        }
    }

    private func applyMusicNotice(_ notification: Notification) {
        guard active, connected, !isDemo else { return }
        if let notice = MusicDesktop.notice(from: notification.userInfo) {
            controller.apply(notice, from: .music)
        } else {
            controller.requestRefresh()
        }
    }

    var body: some View {
        Group {
            if lyricsPlacement == .trailing, showLyrics {
                HStack(alignment: .top, spacing: 16) {
                    panelContent
                        .frame(maxWidth: .infinity, alignment: .leading)
                    SpotifyLyricsPanel(
                        track: playback?.track,
                        playback: playback,
                        active: active && controller.playerAvailable,
                        isDemo: isDemo,
                        seek: { controller.perform(.seek($0)) }
                    )
                    .padding(18)
                    .frame(minWidth: 160, idealWidth: 320, maxWidth: 380)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .background {
                        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
                        shape.fill(.ultraThinMaterial)
                            .background { shape.fill(Color.primary.opacity(0.035)) }
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                    }
                    .transition(.opacity.combined(with: .move(edge: .trailing)))
                }
            } else {
                panelContent
            }
        }
        .task(id: activity) { await load() }
        .task(id: refreshInterval) {
            if let refreshInterval { await refreshPlayback(every: refreshInterval) }
        }
        // Read once per player, outside the alternate transport layouts. Reading volume must
        // never trigger a write back to the player.
        .task(id: volumeSource) {
            volumeTask?.cancel()
            volumeTask = nil
            guard let source = volumeSource else { return }
            let initial = volume
            guard let current = try? await controller.volume(), !Task.isCancelled,
                  volumeSource == source, volume == initial else { return }
            volume = current
            if current > 0 { lastAudibleVolume = current }
        }
        .task(id: artworkURL) { await loadArtwork(artworkURL) }
        .onChange(of: albumTintEnabled) { enabled in
            if enabled, let artwork {
                artworkPalette = AlbumTint.palette(from: artwork.image) ?? .neutral
            }
        }
        .onDisappear {
            controller.setActive(false)
            volumeTask?.cancel()
        }
        .onChange(of: controller.playback != nil) { if $0 { connected = true } }
        .onChange(of: musicSource) { value in
            let next = FocusMusicSource(rawValue: value) ?? .auto
            controller.preference = next
            guard activity == 2 else { return }
            if (next == .spotify && controller.source != .spotify) || (next == .music && controller.source != .music) {
                Task { _ = await controller.connect() }
            } else if next == .auto {
                Task { await controller.refresh(selectPlayer: true) }
            }
        }
        .onChange(of: playback?.track?.uri) { _ in
            if playback?.track != nil, lyricsPlacement == .trailing && centerLyricsPreferred {
                showLyrics = true
            }
        }
        .onChange(of: lyricsPlacement) { placement in
            if placement == .trailing && centerLyricsPreferred && playback?.track != nil {
                showLyrics = true
            }
        }
        .onAppear {
            controller.preference = sourcePreference
            if isDemo { showLyrics = true }
            if lyricsPlacement == .trailing && centerLyricsPreferred && playback?.track != nil {
                showLyrics = true
            }
        }
        .background {
            if activity == 2 { playbackEvents }
        }
        .sheet(isPresented: $showQueue) { SpotifyQueueSheet(controller: controller, isDemo: isDemo) }
        .sheet(isPresented: $showSpotifyAccount) {
            SpotifyAccountSheet(onSignedIn: { showSpotifyAccount = false; showQueue = true })
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("SelfControlTrackerSpotifyAccount"))) { _ in
            guard !isDemo else { return }
            showSpotifyAccount = true
        }
        .onFocusTimerShortcut(performShortcut)
    }

    private func openQueue() {
        if SpotifyAPI.isSignedIn { showQueue = true } else { showSpotifyAccount = true }
    }

    private func toggleLyrics() {
        withAnimation(.easeInOut(duration: 0.22)) { showLyrics.toggle() }
    }

    private func performShortcut(_ action: FocusShortcutAction) -> Bool {
        guard active, !isDemo, !showQueue, !showSpotifyAccount else { return false }
        switch action {
        case .queue where showsQueue: openQueue()
        case .lyrics where showLyrics || playback?.track != nil: toggleLyrics()
        case .playPause where playback != nil: controller.perform(.toggle)
        case .previousTrack where playback != nil: controller.perform(.previous)
        case .nextTrack where playback != nil: controller.perform(.next)
        case .stopMusic where playback?.track != nil: controller.perform(.stop)
        case .volumeUp where playback != nil: changeVolume(min(100, volume + 5))
        case .volumeDown where playback != nil: changeVolume(max(0, volume - 5))
        default: return false
        }
        return true
    }

    private var playbackEvents: some View {
        Color.clear
            .onReceive(DistributedNotificationCenter.default().publisher(for: SpotifyDesktop.changes)) { notification in
                if let notice = SpotifyDesktop.notice(from: notification.userInfo) {
                    controller.apply(notice, from: .spotify)
                } else {
                    controller.requestRefresh()
                }
            }
            .onReceive(DistributedNotificationCenter.default().publisher(for: MusicDesktop.changes)) { applyMusicNotice($0) }
            .onReceive(DistributedNotificationCenter.default().publisher(for: MusicDesktop.iTunesChanges)) { applyMusicNotice($0) }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { notification in
                let id = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
                guard id == controller.source.identifier ||
                    (sourcePreference == .auto && (id == SpotifyDesktop.identifier || id == MusicDesktop.identifier)) else { return }
                Task { await controller.refresh(selectPlayer: true) }
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { notification in
                let id = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
                guard id == controller.source.identifier else { return }
                Task { await controller.refresh(selectPlayer: true) }
            }
    }

    private func panelHeader(showsTitles: Bool) -> some View {
        HStack(spacing: 8) {
            Label(connected || playback != nil ? sourceName : "Music", systemImage: "music.note")
                .font(.headline)
                .labelStyle(.titleAndIcon)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: showsTitles ? 8 : 4)
            if showsQueue {
                Button(action: openQueue) {
                    if showsTitles {
                        Label("Queue", systemImage: "list.bullet")
                    } else {
                        Image(systemName: "list.bullet").frame(width: 20)
                    }
                }
                .tint(focusControlTint)
                .help("Show the Spotify queue or connect your account")
                .accessibilityLabel("Queue")
                .buttonHover()
            }
            if showLyrics || playback?.track != nil {
                Button(action: toggleLyrics) {
                    if showsTitles {
                        Label(showLyrics ? "Hide Lyrics" : "Lyrics", systemImage: "text.quote")
                    } else {
                        Image(systemName: "text.quote").frame(width: 20)
                    }
                }
                .tint(focusControlTint)
                .help(showLyrics
                      ? (lyricsPlacement == .trailing ? "Hide side lyrics" : "Hide lyrics")
                      : (lyricsPlacement == .trailing ? "Show lyrics on the right" : "Show synced lyrics for this track"))
                .accessibilityLabel(showLyrics ? "Hide Lyrics" : "Lyrics")
                .buttonHover()
            } else if !isDemo {
                Button {
                    openPlayer()
                } label: {
                    if showsTitles {
                        Label("Open \(openName)", systemImage: "arrow.up.right.square")
                    } else {
                        Image(systemName: "arrow.up.right.square").frame(width: 20)
                    }
                }
                .disabled(openingPlayer)
                .accessibilityLabel("Open \(openName)")
                .buttonHover()
            }
        }
    }

    private var panelContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            ViewThatFits(in: .horizontal) {
                panelHeader(showsTitles: true)
                    .fixedSize(horizontal: true, vertical: false)
                panelHeader(showsTitles: false)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let playback {
                trackRow(playback)
                    .layoutPriority(1)
                if playback.track != nil {
                    FocusCountdown(active: active && controller.playerAvailable && playback.playing) { date in
                        playbackProgress(playback, at: date)
                    }
                    .layoutPriority(1)
                }
            } else {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(connected ? "\(sourceName) is unavailable" : "Play music while you focus").font(.subheadline.weight(.semibold))
                        Text(connected ? "Open \(sourceName) or retry the connection." : connectHint)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(controller.connecting ? "Connecting…" : connected ? "Reconnect" : connectTitle) {
                        Task { if await controller.connect() { connected = true } }
                    }
                    .disabled(controller.connecting)
                    .buttonHover()
                }
            }
            if showLyrics, lyricsPlacement == .below {
                SpotifyLyricsPanel(
                    track: playback?.track,
                    playback: playback,
                    active: active && controller.playerAvailable,
                    isDemo: isDemo,
                    seek: { controller.perform(.seek($0)) }
                )
                .layoutPriority(-1)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
            if let message = controller.message {
                Text(message).foregroundStyle(.red).font(.caption)
                if playback != nil {
                    Button("Retry connection") { Task { await controller.refresh() } }
                        .buttonHover()
                }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background {
            let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
            if canvas.tinted && albumTintEnabled {
                shape.fill(LinearGradient(colors: [canvas.top, canvas.bottom], startPoint: .top, endPoint: .bottom))
            } else {
                shape.fill(.ultraThinMaterial)
                    .background { shape.fill(Color.primary.opacity(0.035)) }
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(canvas.tinted && albumTintEnabled ? canvas.accent.opacity(0.28) : Color.primary.opacity(0.08), lineWidth: 1)
        }
        .environment(\.colorScheme, canvas.tinted && albumTintEnabled ? .dark : colorScheme)
    }

    private var artworkURL: URL? {
        if isDemo { return playback?.track?.artwork }
        return active && controller.playerAvailable ? playback?.track?.artwork : nil
    }

    @MainActor private func loadArtwork(_ url: URL?) async {
        guard !Task.isCancelled else { return }
        artwork = nil
        artworkPalette = .neutral
        guard let url, let image = try? await SpotifyArtwork.load(url), !Task.isCancelled else { return }
        let palette = albumTintEnabled ? AlbumTint.palette(from: image) ?? .neutral : .neutral
        withAnimation(.easeInOut(duration: 0.45)) {
            artwork = (url, image)
            artworkPalette = palette
        }
    }

    private func openPlayer() {
        guard !openingPlayer else { return }
        openingPlayer = true
        Task {
            if let error = await controller.openPlayer() {
                controller.message = error
            }
            openingPlayer = false
        }
    }

    @ViewBuilder private func trackRow(_ playback: SpotifyPlayback) -> some View {
        Group {
            if largeArtwork {
                largeTrackRow(playback)
            } else {
                standardTrackRow(playback)
            }
        }
        .contextMenu {
            Button("Add to Queue") { Task { await addPlayingToQueue() } }
                .disabled(isDemo || playback.track?.uri.hasPrefix("spotify:") != true)
        }
    }

    private func addPlayingToQueue() async {
        guard let track = playback?.track else { return }
        guard SpotifyAPI.isSignedIn else {
            showSpotifyAccount = true
            return
        }
        do {
            try await SpotifyAPI.addToQueue(uri: track.uri)
        } catch {
            controller.message = error.localizedDescription
        }
    }

    private func largeTrackRow(_ playback: SpotifyPlayback) -> some View {
        VStack(alignment: .leading, spacing: 14) {
                GeometryReader { geometry in
                    let side = min(176, max(0, geometry.size.width))
                    trackArtwork(playback, size: side)
                        .frame(width: side, height: side)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
                .frame(height: 176)
                .frame(maxWidth: .infinity)
                VStack(alignment: .leading, spacing: 4) {
                    Text(playback.track?.title ?? "Nothing playing")
                        .font(.title3.weight(.semibold))
                        .lineLimit(2)
                    Text(playback.track?.artist ?? idleArtist)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .help([playback.track?.title, playback.track?.artist].compactMap { $0 }.joined(separator: " — "))
                transport(playback)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func standardTrackRow(_ playback: SpotifyPlayback) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                trackDetails(playback).frame(minWidth: 180)
                Spacer(minLength: 0)
                transport(playback)
            }
            VStack(alignment: .leading, spacing: 10) {
                trackDetails(playback)
                transport(playback)
            }
        }
    }

    private func trackDetails(_ playback: SpotifyPlayback) -> some View {
        HStack(spacing: 12) {
            trackArtwork(playback, size: 52)
            VStack(alignment: .leading, spacing: 4) {
                Text(playback.track?.title ?? "Nothing playing").font(.headline).lineLimit(1)
                Text(playback.track?.artist ?? idleArtist)
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            .help([playback.track?.title, playback.track?.artist].compactMap { $0 }.joined(separator: " — "))
        }
    }

    private func trackArtwork(_ playback: SpotifyPlayback, size: CGFloat) -> some View {
        Group {
            if active, let artwork, artwork.url == playback.track?.artwork {
                Image(decorative: artwork.image, scale: 1).resizable().scaledToFill()
            } else {
                artworkPlaceholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size > 80 ? 12 : 8))
        .accessibilityHidden(true)
    }

    private var artworkPlaceholder: some View {
        RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06))
            .overlay { Image(systemName: "music.note").foregroundStyle(.secondary) }
    }

    private func transport(_ playback: SpotifyPlayback) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 3) {
                transportButtons(playback)
                Spacer(minLength: 8)
                volumeControl(minWidth: 64)
            }
            VStack(alignment: .leading, spacing: 8) {
                transportButtons(playback)
                volumeControl(minWidth: 48)
                    .frame(maxWidth: .infinity)
            }
        }
        .disabled(isDemo)
    }

    private func changeVolume(_ value: Double, immediate: Bool = false) {
        guard let source = volumeSource, value != volume || (immediate && volumeTask != nil) else { return }
        volume = value
        if value > 0 { lastAudibleVolume = value }
        volumeTask?.cancel()
        volumeTask = Task {
            if !immediate {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            guard !Task.isCancelled, source == controller.source else { return }
            volumeTask = nil
            try? await controller.setVolume(value)
        }
    }

    private func transportButtons(_ playback: SpotifyPlayback) -> some View {
        HStack(spacing: 3) {
            transportButton("backward.end.fill", label: "Previous track", command: .previous)
            transportButton(playback.playing ? "pause.fill" : "play.fill", label: playback.playing ? "Pause" : "Play", command: .toggle)
            transportButton("forward.end.fill", label: "Next track", command: .next)
            if playback.track != nil { transportButton("stop.fill", label: "Stop and rewind", command: .stop) }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func volumeControl(minWidth: CGFloat) -> some View {
        HStack(spacing: 6) {
            Button {
                let nextVolume = volume > 0 ? 0 : lastAudibleVolume
                withAnimation(.easeInOut(duration: 0.25)) {
                    changeVolume(nextVolume, immediate: true)
                }
            } label: {
                Image(systemName: volume > 0 ? (volume < 50 ? "speaker.wave.1.fill" : "speaker.wave.2.fill") : "speaker.slash.fill")
                    .contentTransition(.opacity)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(volume > 0 ? "Mute" : "Unmute")
            .accessibilityLabel(volume > 0 ? "Mute" : "Unmute")
            .buttonHover()
            Slider(value: Binding(get: { volume }, set: { changeVolume($0) }), in: 0...100, onEditingChanged: { editing in
                if !editing { changeVolume(volume, immediate: true) }
            })
            .tint(focusActionTint)
            .frame(minWidth: minWidth, idealWidth: 200, maxWidth: 220)
            .layoutPriority(-1)
            .accessibilityLabel("Volume")
        }
    }

    private func transportButton(_ icon: String, label: String, command: SpotifyDesktop.Command) -> some View {
        Button { controller.perform(command) } label: {
            Image(systemName: icon).frame(width: 29, height: 21)
        }
        .buttonStyle(.bordered).help(label).accessibilityLabel(label)
        .tint(focusControlTint)
        .buttonHover()
    }

    private func playbackProgress(_ playback: SpotifyPlayback, at date: Date) -> some View {
        let live = playback.position(at: date)
        let duration = max(1, playback.track?.duration ?? 0)
        let shown = scrubPosition ?? live
        return HStack(spacing: 8) {
            Text(trackTime(shown))
                .frame(minWidth: 32, alignment: .leading)
                .layoutPriority(1)
            Slider(
                value: Binding(
                    get: { scrubPosition ?? live },
                    set: { scrubPosition = min(duration, max(0, $0)) }
                ),
                in: 0...duration,
                onEditingChanged: { editing in
                    if editing {
                        if scrubPosition == nil { scrubPosition = live }
                        return
                    }
                    let target = scrubPosition ?? live
                    scrubPosition = nil
                    guard !isDemo else { return }
                    controller.perform(.seek(target))
                }
            )
            .tint(canvas.tinted && albumTintEnabled ? canvas.accent : focusActionTint)
            .frame(minWidth: 24)
            .layoutPriority(-1)
            .accessibilityLabel("Track position")
            .accessibilityValue("\(trackTime(shown)) of \(trackTime(duration))")
            Text(trackTime(duration))
                .frame(minWidth: 32, alignment: .trailing)
                .layoutPriority(1)
        }
        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        .disabled(isDemo || (playback.track?.duration ?? 0) == 0)
        .onChange(of: playback.track?.uri) { _ in scrubPosition = nil }
    }

    private func trackTime(_ seconds: Double) -> String {
        let amount = Int(seconds)
        return String(format: "%d:%02d", amount / 60, amount % 60)
    }
}

extension SpotifyTrack: Identifiable {
    var id: String { uri.isEmpty ? title : uri }
}

struct SpotifyAccountSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var clientID = SpotifyAPI.clientID
    @State private var busy = false
    @State private var signedIn = false
    @State private var message: String?
    var onSignedIn: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Spotify Queue").font(.title2.weight(.semibold))
            Text("Play, skip, volume, and lyrics use the Spotify app on this Mac. That does not need a Client ID. A Client ID is only for the queue: upcoming tracks, reorder, and add from recently played. Create a free app in the Spotify developer dashboard, add this redirect URI, paste the Client ID, then sign in.")
                .foregroundStyle(.secondary)
            Text(SpotifyAPI.redirectURI)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            Button("Open Spotify Developer Dashboard") { NSWorkspace.shared.open(SpotifyAPI.dashboardURL) }
                .buttonHover()
            TextField("Client ID", text: $clientID)
                .textFieldStyle(.roundedBorder)
                .disabled(busy)
            if let message {
                Text(message).font(.caption).foregroundStyle(.red)
            }
            HStack {
                if signedIn {
                    Button("Sign Out") {
                        do {
                            try SpotifyAPI.signOut()
                            signedIn = false
                            message = "Signed out of Spotify queue access."
                        } catch {
                            message = error.localizedDescription
                        }
                    }
                    .disabled(busy)
                    .buttonHover()
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).buttonHover()
                Button(busy ? "Signing In…" : signedIn ? "Reauthorize" : "Sign In") {
                    Task { await signIn() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(busy || clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .buttonHover()
            }
        }
        .padding(24)
        .frame(width: 460)
        .onAppear { signedIn = SpotifyAPI.isSignedIn }
    }

    @MainActor private func signIn() async {
        busy = true
        message = nil
        SpotifyAPI.clientID = clientID
        defer { busy = false }
        guard let anchor = NSApp.keyWindow ?? NSApp.windows.first(where: \.isVisible) else {
            message = "Open Focus Mode, then try signing in again."
            return
        }
        do {
            try await SpotifyAPI.signIn(anchor: anchor)
            onSignedIn()
        } catch {
            message = error.localizedDescription
        }
    }
}

private struct QueueDragModifier: ViewModifier {
    var enabled: Bool
    var drag: () -> NSItemProvider
    var targeted: Binding<Bool>
    var drop: () -> Bool

    func body(content: Content) -> some View {
        if enabled {
            content
                .onDrag(drag)
                .onDrop(of: [.plainText], isTargeted: targeted, perform: { _ in drop() })
        } else {
            content
        }
    }
}

struct SpotifyQueueSheet: View {
    private struct Entry: Identifiable {
        enum Kind { case now, upcoming(Int), earlier }
        let id: String
        let track: SpotifyTrack
        let kind: Kind
    }

    @Environment(\.dismiss) private var dismiss
    @ObservedObject var controller: SpotifyController
    let isDemo: Bool
    @State private var queue: SpotifyQueue?
    @State private var remoteHistory: [SpotifyTrack] = []
    @State private var message = "Loading queue…"
    @State private var notice: String?
    @State private var noticeIsError = false
    @State private var loading = true
    @State private var busy = false
    @State private var showAccount = false
    @State private var selectedID: String?
    @State private var draggedIndex: Int?
    @State private var dropTarget: Int?

    private var playingTrack: SpotifyTrack? {
        if isDemo { return queue?.currentlyPlaying }
        if let track = controller.playback?.track, !track.uri.isEmpty { return track }
        return queue?.currentlyPlaying
    }

    private var earlierTracks: [SpotifyTrack] {
        let local = isDemo ? demoHistory : SpotifyPlayHistory.tracks
        return SpotifyQueueEdit.mergeHistory(local: local, remote: remoteHistory, excluding: playingTrack?.uri ?? "")
    }

    private var entries: [Entry] {
        var rows: [Entry] = []
        if let playingTrack {
            rows.append(Entry(id: "now", track: playingTrack, kind: .now))
        }
        for (index, track) in (queue?.upcoming ?? []).enumerated() {
            rows.append(Entry(id: "up-\(index)", track: track, kind: .upcoming(index)))
        }
        for track in earlierTracks {
            let key = track.uri.isEmpty ? "\(track.title)|\(track.artist)" : track.uri
            rows.append(Entry(id: "played-\(key)", track: track, kind: .earlier))
        }
        return rows
    }

    private var selectedEntry: Entry? { entries.first { $0.id == selectedID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Queue").font(.title2.weight(.semibold))
                Spacer()
                Button {
                    Task { await load() }
                } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .disabled(loading || busy || isDemo)
                .buttonHover()
            }
            if entries.isEmpty {
                Text(message).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        section("Now Playing", caption: "Right-click or press ⌘A to queue it again.", rows: entries.filter { if case .now = $0.kind { return true }; return false })
                        section("Up Next", caption: "Drag a song to move it. Right-click, or press ⌘↑ and ⌘↓, also works.", rows: entries.filter { if case .upcoming = $0.kind { return true }; return false })
                        section("Previously Played", caption: "Right-click or press ⌘A to add one back.", rows: entries.filter { if case .earlier = $0.kind { return true }; return false })
                    }
                }
            }
            if let notice {
                Text(notice).font(.caption).foregroundStyle(noticeIsError ? Color.red : Color.secondary)
            }
            actionBar
            HStack {
                if !isDemo {
                    Button("Account…") { showAccount = true }
                        .buttonHover()
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).buttonHover()
            }
        }
        .padding(24)
        .frame(width: 500, height: 560)
        .task { await load() }
        .sheet(isPresented: $showAccount) {
            SpotifyAccountSheet(onSignedIn: {
                showAccount = false
                Task { await load() }
            })
        }
    }

    private var actionBar: some View {
        HStack(spacing: 8) {
            Button("Add to Queue") { Task { await addSelected() } }
                .disabled(busy || addTarget == nil)
                .keyboardShortcut("a", modifiers: .command)
                .help("Add the selected song, or the one playing, to the end of the queue")
                .buttonHover()
            Button("Add to Queue") { Task { await addSelected() } }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(busy || addTarget == nil)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
            Button("Move Up") { Task { await moveSelected(by: -1) } }
                .disabled(busy || !canMove(by: -1))
                .keyboardShortcut(.upArrow, modifiers: .command)
                .help("Move the selected Up Next song earlier")
                .buttonHover()
            Button("Move Down") { Task { await moveSelected(by: 1) } }
                .disabled(busy || !canMove(by: 1))
                .keyboardShortcut(.downArrow, modifiers: .command)
                .help("Move the selected Up Next song later")
                .buttonHover()
            Spacer(minLength: 0)
        }
        .controlSize(.small)
    }

    private var addTarget: SpotifyTrack? {
        if let selectedEntry {
            switch selectedEntry.kind {
            case .now, .earlier: return selectedEntry.track
            case .upcoming: break
            }
        }
        return playingTrack
    }

    @ViewBuilder private func section(_ title: String, caption: String, rows: [Entry]) -> some View {
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.headline)
                Text(caption).font(.caption).foregroundStyle(.secondary)
                ForEach(rows) { row in
                    rowView(row)
                }
            }
        }
    }

    private func rowView(_ row: Entry) -> some View {
        HStack(spacing: 10) {
            Text(rowNumber(row))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 22, alignment: .trailing)
            Group {
                if let artwork = row.track.artwork {
                    AsyncImage(url: artwork) { phase in
                        if let image = phase.image { image.resizable().scaledToFill() }
                        else { Color.primary.opacity(0.06) }
                    }
                } else {
                    Color.primary.opacity(0.06)
                }
            }
            .frame(width: 36, height: 36)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 2) {
                Text(row.track.title).lineLimit(1)
                Text(row.track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if case .upcoming = row.kind {
                Image(systemName: "line.3.horizontal")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(rowBackground(row), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            if case .upcoming(let index) = row.kind, dropTarget == index, draggedIndex != index {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor.opacity(0.8), lineWidth: 1.5)
            }
        }
        .contentShape(Rectangle())
        .opacity(draggedUpcoming(row) ? 0.45 : 1)
        .modifier(QueueDragModifier(enabled: upcomingIndex(row) != nil, drag: { dragProvider(for: row) }, targeted: dropBinding(for: row), drop: { drop(on: row) }))
        .onTapGesture { selectedID = row.id }
        .onTapGesture(count: 2) {
            selectedID = row.id
            if case .upcoming = row.kind { return }
            Task { await add(row.track) }
        }
        .contextMenu {
            switch row.kind {
            case .now, .earlier:
                Button("Add to Queue") { Task { await add(row.track) } }
            case .upcoming(let index):
                Button("Move Up") { Task { await move(from: index, by: -1) } }
                    .disabled(index == 0)
                Button("Move Down") { Task { await move(from: index, by: 1) } }
                    .disabled(index + 1 >= (queue?.upcoming.count ?? 0))
                Button("Play Next") { Task { await move(from: index, by: -index) } }
                    .disabled(index == 0)
                Button("Add to Queue Again") { Task { await add(row.track) } }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(row.track.title), \(row.track.artist)")
        .accessibilityAddTraits(selectedID == row.id ? .isSelected : [])
    }

    private func rowNumber(_ row: Entry) -> String {
        switch row.kind {
        case .now: return "0"
        case .upcoming(let index): return "\(index + 1)"
        case .earlier: return "•"
        }
    }

    private func rowBackground(_ row: Entry) -> Color {
        if selectedID == row.id { return Color.accentColor.opacity(0.16) }
        if case .upcoming(let index) = row.kind, dropTarget == index, draggedIndex != index {
            return Color.accentColor.opacity(0.08)
        }
        return .clear
    }

    private func upcomingIndex(_ row: Entry) -> Int? {
        guard case .upcoming(let index) = row.kind else { return nil }
        return index
    }

    private func draggedUpcoming(_ row: Entry) -> Bool {
        guard let index = upcomingIndex(row) else { return false }
        return draggedIndex == index
    }

    private func dragProvider(for row: Entry) -> NSItemProvider {
        guard case .upcoming(let index) = row.kind, !busy else { return NSItemProvider() }
        draggedIndex = index
        selectedID = row.id
        return NSItemProvider(object: NSString(string: "\(index)"))
    }

    private func dropBinding(for row: Entry) -> Binding<Bool> {
        Binding(
            get: {
                guard case .upcoming(let index) = row.kind else { return false }
                return dropTarget == index
            },
            set: { targeted in
                guard case .upcoming(let index) = row.kind else { return }
                if targeted {
                    dropTarget = index
                } else if dropTarget == index {
                    dropTarget = nil
                }
            }
        )
    }

    private func drop(on row: Entry) -> Bool {
        guard case .upcoming(let destination) = row.kind, let from = draggedIndex, !busy else { return false }
        draggedIndex = nil
        dropTarget = nil
        Task { await reorder(from: from, to: destination) }
        return true
    }

    private func canMove(by delta: Int) -> Bool {
        guard case .upcoming(let index) = selectedEntry?.kind else { return false }
        return SpotifyQueueEdit.moved(queue?.upcoming ?? [], from: index, by: delta) != nil
    }

    private func addSelected() async {
        guard let track = addTarget else { return }
        await add(track)
    }

    private func moveSelected(by delta: Int) async {
        guard case .upcoming(let index) = selectedEntry?.kind else { return }
        await move(from: index, by: delta)
    }

    private func add(_ track: SpotifyTrack) async {
        guard !busy else { return }
        guard track.uri.hasPrefix("spotify:") || isDemo else {
            report("This track can’t be added to the Spotify queue.", error: true)
            return
        }
        busy = true
        defer { busy = false }
        do {
            if isDemo {
                queue?.upcoming.append(track)
            } else {
                try await SpotifyAPI.addToQueue(uri: track.uri)
                await reloadQueue()
            }
            report("Added “\(track.title)” to the queue.", error: false)
        } catch {
            report(error.localizedDescription, error: true)
        }
    }

    private func move(from index: Int, by delta: Int) async {
        await reorder(from: index, to: index + delta)
    }

    private func reorder(from index: Int, to destination: Int) async {
        guard !busy, var queue, let reordered = SpotifyQueueEdit.reordered(queue.upcoming, from: index, to: destination) else { return }
        guard let current = playingTrack else {
            report("Play a song before moving the queue.", error: true)
            return
        }
        busy = true
        defer { busy = false }
        queue.upcoming = reordered
        self.queue = queue
        selectedID = "up-\(destination)"
        do {
            if !isDemo {
                let position = controller.playback?.position(at: .now) ?? 0
                try await SpotifyAPI.playOrder(current: current, position: position, upcoming: reordered)
                await reloadQueue()
                if entries.contains(where: { $0.id == "up-\(destination)" }) == false {
                    selectedID = nil
                }
            }
            report("Moved “\(reordered[destination].title)”.", error: false)
        } catch {
            await reloadQueue()
            report(error.localizedDescription, error: true)
        }
    }

    private func report(_ text: String, error: Bool) {
        notice = text
        noticeIsError = error
    }

    private func load() async {
        if isDemo {
            queue = SpotifyQueue(
                currentlyPlaying: SpotifyTrack(title: "Study playlist", artist: "Example track", album: "", uri: "spotify:track:demo", artwork: nil, duration: 242),
                upcoming: [
                    SpotifyTrack(title: "Deep Work", artist: "Focus Beats", album: "", uri: "spotify:track:demo1", artwork: nil, duration: 180),
                    SpotifyTrack(title: "Quiet Hours", artist: "Lo-Fi Desk", album: "", uri: "spotify:track:demo2", artwork: nil, duration: 210),
                ]
            )
            remoteHistory = []
            loading = false
            message = ""
            return
        }
        loading = true
        message = "Loading queue…"
        defer { loading = false }
        do {
            async let upcoming = SpotifyAPI.queue()
            async let recent = SpotifyAPI.recentlyPlayed()
            queue = try await upcoming
            remoteHistory = (try? await recent) ?? []
            if queue?.upcoming.isEmpty != false && playingTrack == nil && earlierTracks.isEmpty {
                message = "Nothing is queued in Spotify right now."
            }
        } catch {
            queue = nil
            message = error.localizedDescription
        }
    }

    private func reloadQueue() async {
        guard !isDemo else { return }
        if let result = try? await SpotifyAPI.queue() { queue = result }
    }

    private var demoHistory: [SpotifyTrack] {
        [SpotifyTrack(title: "Earlier song", artist: "Example", album: "", uri: "spotify:track:earlier", artwork: nil, duration: 200)]
    }
}

private enum LyricsPayload: Equatable {
    case loading
    case message(String)
    case plain([String])
    case synced([SyncedLyricLine])

    var hasLyrics: Bool {
        switch self {
        case .plain, .synced: return true
        default: return false
        }
    }
}

enum LyricsTiming {
    // The lyric providers can return timestamps out of order. The panel sorts once on load.
    static func nextLine(in lines: [SyncedLyricLine], after position: Double) -> Int {
        var lower = 0
        var upper = lines.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if lines[middle].seconds <= position + 0.05 {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower
    }
}

struct SpotifyLyricsPanel: View {
    let track: SpotifyTrack?
    let playback: SpotifyPlayback?
    let active: Bool
    let isDemo: Bool
    let seek: (Double) -> Void

    @State private var payload: LyricsPayload = .loading
    @State private var sourceName = ""
    @State private var displayedTrackKey = ""
    @State private var hoveredLine: Int?
    @State private var activeLine: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider().opacity(0.45).padding(.bottom, 12)
            Group {
                switch payload {
                case .loading:
                    Text("Looking up lyrics…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                case .message(let text):
                    Text(text)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                case .plain(let lines):
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(size: 22, weight: .semibold, design: .default))
                                    .foregroundStyle(Color.primary.opacity(0.92))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.vertical, 8)
                    }
                case .synced(let lines):
                    if followsCurrentTrack, let playback {
                        syncedLyrics(lines, activeIndex: activeLine, interactive: true)
                            .task(id: active ? playback : nil) {
                                await followLyrics(lines, playback: playback)
                            }
                            .id(displayedTrackKey)
                    } else {
                        syncedLyrics(lines, activeIndex: nil, interactive: false)
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 72, idealHeight: 280, maxHeight: 340, alignment: .topLeading)
            .layoutPriority(-1)
            Text(sourceName.isEmpty ? " " : "Lyrics from \(sourceName)")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.top, 10)
                .layoutPriority(1)
        }
        .task(id: active || isDemo ? trackKey : "") {
            if active || isDemo { await loadLyrics() }
        }
    }

    private var trackKey: String {
        guard let track else { return "" }
        return [track.uri, track.title, track.artist, track.album, String(Int(track.duration.rounded()))].joined(separator: "|")
    }

    private var followsCurrentTrack: Bool {
        !displayedTrackKey.isEmpty && displayedTrackKey == trackKey
    }

    private func syncedLyrics(_ lines: [SyncedLyricLine], activeIndex: Int?, interactive: Bool) -> some View {
        let current = activeIndex.flatMap { lines.indices.contains($0) ? lines[$0] : nil }
        let activeID = current?.id
        let activeTime = current?.seconds ?? 0
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(lines) { line in
                        let isActive = line.id == activeID
                        let isPast = line.seconds < activeTime
                        Button {
                            guard !isDemo, interactive else { return }
                            seek(line.seconds)
                        } label: {
                            Text(line.text.isEmpty ? " " : line.text)
                                .font(.system(size: isActive ? 26 : 20, weight: isActive ? .bold : .semibold, design: .default))
                                .foregroundStyle(isActive ? Color.primary : Color.primary.opacity(isPast ? 0.38 : 0.62))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.vertical, 2)
                                .padding(.horizontal, 8)
                                .background {
                                    if hoveredLine == line.id {
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(Color.primary.opacity(0.06))
                                    }
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isDemo || !interactive)
                        .help(isDemo || !interactive ? line.text : "Jump to \(trackTime(line.seconds))")
                        .accessibilityLabel(line.text)
                        .accessibilityAddTraits(isActive ? .isSelected : [])
                        .onHover { hovering in hoveredLine = hovering ? line.id : (hoveredLine == line.id ? nil : hoveredLine) }
                        .id(line.id)
                        .animation(.easeInOut(duration: 0.18), value: isActive)
                    }
                }
                .padding(.vertical, 10)
                .padding(.trailing, 4)
            }
            .onChange(of: activeID) { id in
                guard let id else { return }
                withAnimation(.easeInOut(duration: 0.28)) {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
            .onAppear {
                if let activeID {
                    proxy.scrollTo(activeID, anchor: .center)
                }
            }
        }
    }

    @MainActor private func followLyrics(_ lines: [SyncedLyricLine], playback: SpotifyPlayback) async {
        while !Task.isCancelled {
            let position = playback.position(at: .now)
            let next = LyricsTiming.nextLine(in: lines, after: position)
            let current = lines.isEmpty ? nil : max(0, next - 1)
            if activeLine != current { activeLine = current }
            guard active, playback.playing, lines.indices.contains(next),
                  let duration = playback.track?.duration, lines[next].seconds - 0.05 <= duration else { return }
            let delay = max(0.01, lines[next].seconds - position - 0.05)
            do { try await Task.sleep(for: .seconds(delay), tolerance: FocusIdle.lyricsSleepTolerance) }
            catch { return }
        }
    }

    private func trackTime(_ seconds: Double) -> String {
        let amount = Int(max(0, seconds))
        return String(format: "%d:%02d", amount / 60, amount % 60)
    }

    private func loadLyrics() async {
        if isDemo {
            sourceName = "LRCLIB"
            displayedTrackKey = trackKey
            payload = .synced([
                SyncedLyricLine(id: 0, seconds: 0, text: "A quiet room, a page in the light"),
                SyncedLyricLine(id: 1, seconds: 18, text: "One clear thought, and the noise drifts away"),
                SyncedLyricLine(id: 2, seconds: 36, text: "The next small step is all I need"),
                SyncedLyricLine(id: 3, seconds: 54, text: "I find my rhythm, line by line"),
                SyncedLyricLine(id: 4, seconds: 62, text: "And let the morning take its time"),
            ])
            return
        }
        guard let track else {
            displayedTrackKey = ""
            activeLine = nil
            hoveredLine = nil
            sourceName = ""
            payload = .message("No track is playing.")
            return
        }
        displayedTrackKey = ""
        activeLine = nil
        hoveredLine = nil
        payload = .loading
        sourceName = ""
        let loadingTrackKey = trackKey
        let document = await LyricsCatalog.lookup(title: track.title, artist: track.artist, album: track.album, duration: track.duration)
        guard !Task.isCancelled, trackKey == loadingTrackKey else { return }
        guard LyricsHold.shouldReplace(existingHasLyrics: payload.hasLyrics, with: document) else { return }
        displayedTrackKey = trackKey
        switch document?.body {
        case .synced(let lines):
            sourceName = document?.source.rawValue ?? ""
            payload = .synced(lines.sorted { ($0.seconds, $0.id) < ($1.seconds, $1.id) })
        case .plain(let lines):
            sourceName = document?.source.rawValue ?? ""
            payload = .plain(lines)
        case .instrumental:
            sourceName = ""
            payload = .message("This track is instrumental.")
        case nil:
            sourceName = ""
            payload = .message("Lyrics are unavailable for this track.")
        }
    }
}
