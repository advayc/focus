import AppKit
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
    static let changes = Notification.Name("com.spotify.client.PlaybackStateChanged")
    enum Command {
        case toggle, stop, next, previous, seek(Double)
    }

    struct Notice: Equatable {
        var state: String
        var track: SpotifyTrack?
        var position: Double?
    }

    /// Spotify posts this as soon as the track or transport changes. It is the fast path for the title.
    static func notice(from userInfo: [AnyHashable: Any]?) -> Notice? {
        guard let state = (userInfo?["Player State"] as? String)?.lowercased(),
              state == "playing" || state == "paused" || state == "stopped" else { return nil }
        guard state != "stopped" else { return Notice(state: state, track: nil, position: 0) }
        let position = seconds(userInfo?["Playback Position"]) ?? seconds(userInfo?["Position"])
        let title = userInfo?["Name"] as? String ?? ""
        guard !title.isEmpty else { return Notice(state: state, track: nil, position: position) }
        let track = SpotifyTrack(
            title: title,
            artist: userInfo?["Artist"] as? String ?? "",
            album: userInfo?["Album"] as? String ?? "",
            uri: userInfo?["Track ID"] as? String ?? "",
            artwork: nil,
            duration: trackLength(userInfo?["Duration"])
        )
        return Notice(state: state, track: track, position: position)
    }

    static func merge(current: SpotifyPlayback?, notice: Notice, now: Date = .now) -> SpotifyPlayback {
        let sameTrack = Self.sameTrack(current?.track, notice.track)
        let position = notice.position ?? (sameTrack ? current?.position(at: now) ?? 0 : 0)
        var track = notice.track
        if track?.artwork == nil, sameTrack, let artwork = current?.track?.artwork {
            track = track?.withArtwork(artwork)
        }
        return SpotifyPlayback(state: notice.state, track: track, position: position, captured: now)
    }

    static func sameTrack(_ current: SpotifyTrack?, _ next: SpotifyTrack?) -> Bool {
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
        guard let raw = (value as? NSNumber)?.doubleValue, raw.isFinite, raw >= 0 else { return nil }
        return raw
    }
}

@MainActor final class SpotifyController: ObservableObject {
    @Published private(set) var playback: SpotifyPlayback?
    @Published private(set) var connecting = false
    @Published private(set) var playerAvailable = false
    @Published private(set) var source: FocusMusicPlayer = .spotify
    @Published var message: String?
    var preference: FocusMusicSource = .auto
    private let spotify = FocusPlaybackBridge(.spotify)
    private let music = FocusPlaybackBridge(.music)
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
        return await player.open(activate: activate)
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
        if !source.running { message = await openPlayer(activate: false) }
        guard enabled, !Task.isCancelled else { return false }
        if !source.running, preference == .auto, source != .music, FocusMusicPlayer.music.installed {
            select(.music)
            lastPlayer = source
            message = await FocusMusicPlayer.music.open(activate: false)
        }
        guard source.running else {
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
                guard source.running, attempt < 11 else {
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
        let spotifyRunning = FocusMusicPlayer.spotify.running
        let musicRunning = FocusMusicPlayer.music.running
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
                                       spotifyInstalled: !spotifyRunning && !musicRunning && FocusMusicPlayer.spotify.installed)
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

    func apply(_ notice: SpotifyDesktop.Notice, from player: FocusMusicPlayer) {
        guard enabled else { return }
        if player != source {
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
            let running = source.running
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
        guard let current = playback, current.track?.artwork == nil, let art = snap.track?.artwork, SpotifyDesktop.sameTrack(current.track, snap.track) else { return }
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
        if let current = playback, current.playing, snap.playing, SpotifyDesktop.sameTrack(current.track, snap.track) {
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
