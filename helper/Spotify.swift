import AppKit
import ApplicationServices
import SwiftUI

struct SpotifyTrack: Equatable {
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

struct SpotifyPlayback: Equatable {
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
final class SpotifyBridge: @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.focusledger.spotify")
    private var specs: (state: NSAppleEventDescriptor, position: NSAppleEventDescriptor, name: NSAppleEventDescriptor, artist: NSAppleEventDescriptor, album: NSAppleEventDescriptor, duration: NSAppleEventDescriptor, uri: NSAppleEventDescriptor, art: NSAppleEventDescriptor)?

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
        let title = (try? string(specs.name, timeout: timeout)) ?? ""
        guard !title.isEmpty else { return SpotifyPlayback(state: state, track: nil, position: position, captured: .now) }
        let duration = (try? get(specs.duration, timeout: timeout)).map { SpotifyDesktop.trackLength(scalar($0)) } ?? 0
        let artwork = URL(string: (try? string(specs.art, timeout: timeout)) ?? "").flatMap { $0.scheme == "https" ? $0 : nil }
        let track = SpotifyTrack(
            title: title,
            artist: (try? string(specs.artist, timeout: timeout)) ?? "",
            album: (try? string(specs.album, timeout: timeout)) ?? "",
            uri: (try? string(specs.uri, timeout: timeout)) ?? "",
            artwork: artwork,
            duration: duration
        )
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
    @Published var message: String?
    private let bridge = SpotifyBridge()
    private var enabled = false
    private var epoch = 0
    private var commandsInFlight = 0
    private var noticeAt = Date.distantPast
    private var artwork: [String: URL] = [:]
    private var refreshTask: Task<Void, Never>?

    func setActive(_ active: Bool) {
        enabled = active
        if !active { refreshTask?.cancel() }
    }

    func refresh() async {
        guard enabled else { return }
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

    func connect() async -> Bool {
        guard !connecting else { return false }
        connecting = true
        defer { connecting = false }
        if !SpotifyDesktop.running { message = await SpotifyDesktop.open(activate: false) }
        guard SpotifyDesktop.running else {
            if message == nil { message = "Open Spotify, then retry." }
            return false
        }
        for attempt in 0..<12 {
            do {
                adopt(try await bridge.read(timeout: 2))
                return true
            } catch {
                guard SpotifyDesktop.running, attempt < 11 else {
                    message = error.localizedDescription
                    return false
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        return false
    }

    func perform(_ command: SpotifyDesktop.Command) {
        epoch += 1
        let token = epoch
        let beforeURI = playback?.track?.uri ?? ""
        let beforePosition = playback?.position(at: .now) ?? 0
        applyOptimistic(command)
        let expected = playback
        commandsInFlight += 1
        Task {
            defer { commandsInFlight -= 1 }
            let started = Date()
            do {
                try await bridge.send(command)
            } catch {
                guard token == epoch else { return }
                message = error.localizedDescription
                if let snap = try? await bridge.read(), token == epoch, !shouldKeepNotice(started: started, snap: snap) {
                    adopt(snap)
                }
                return
            }
            // The event returns before Spotify publishes the new track. The button already moved.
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

    func apply(_ notice: SpotifyDesktop.Notice) {
        noticeAt = Date()
        var notice = notice
        if notice.track?.artwork == nil, let uri = notice.track?.uri, let cached = artwork[uri] {
            notice.track = notice.track?.withArtwork(cached)
        }
        let merged = SpotifyDesktop.merge(current: playback, notice: notice)
        SpotifyPlayHistory.observe(merged)
        playback = merged
        rememberArtwork(playback)
        message = nil
        if commandsInFlight == 0 && (playback?.track?.artwork == nil || notice.position == nil) {
            requestRefresh()
        }
    }

    private func pull(token: Int) async {
        if commandsInFlight > 0 { return }
        let started = Date()
        do {
            let snap = try await bridge.read()
            guard token == epoch, enabled else { return }
            if shouldKeepNotice(started: started, snap: snap) { return }
            adopt(snap)
        } catch {
            guard token == epoch else { return }
            if !SpotifyDesktop.running { playback = nil }
            if playback == nil { message = error.localizedDescription }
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

    private func adopt(_ snap: SpotifyPlayback) {
        var snap = decorate(snap)
        if let current = playback, current.playing, snap.playing, sameTrack(current.track, snap.track) {
            let local = current.position(at: .now)
            if abs(local - snap.position) < 0.75 {
                snap = SpotifyPlayback(state: snap.state, track: snap.track, position: local, captured: .now)
            }
        }
        SpotifyPlayHistory.observe(snap)
        playback = snap
        rememberArtwork(snap)
        message = nil
    }

    private func decorate(_ snap: SpotifyPlayback) -> SpotifyPlayback {
        guard let track = snap.track, track.artwork == nil, !track.uri.isEmpty, let cached = artwork[track.uri] else { return snap }
        return SpotifyPlayback(state: snap.state, track: track.withArtwork(cached), position: snap.position, captured: snap.captured)
    }

    private func rememberArtwork(_ snap: SpotifyPlayback?) {
        if let uri = snap?.track?.uri, let art = snap?.track?.artwork, !uri.isEmpty { artwork[uri] = art }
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
        let side = 28
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: side,
            pixelsHigh: side,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: side * 4,
            bitsPerPixel: 32
        ), let pixels = rep.bitmapData else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()

        struct Bucket {
            var count = 0
            var hue = 0.0
            var saturation = 0.0
        }
        var buckets: [Int: Bucket] = [:]
        for index in 0..<(side * side) {
            let offset = index * 4
            let alpha = Double(pixels[offset + 3]) / 255
            if alpha < 0.55 { continue }
            let color = NSColor(
                calibratedRed: Double(pixels[offset]) / 255,
                green: Double(pixels[offset + 1]) / 255,
                blue: Double(pixels[offset + 2]) / 255,
                alpha: 1
            )
            var hue: CGFloat = 0
            var saturation: CGFloat = 0
            var brightness: CGFloat = 0
            var unused: CGFloat = 0
            guard let rgb = color.usingColorSpace(.sRGB) else { continue }
            rgb.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &unused)
            if saturation < 0.16 || brightness < 0.12 || brightness > 0.94 { continue }
            let key = Int((Double(hue) * 18).rounded()) % 18
            var bucket = buckets[key, default: Bucket()]
            bucket.count += 1
            bucket.hue += Double(hue)
            bucket.saturation += Double(saturation)
            buckets[key] = bucket
        }
        guard let best = buckets.values.max(by: { Double($0.count) * $0.saturation < Double($1.count) * $1.saturation }),
              best.count > 0 else { return nil }
        let count = Double(best.count)
        let hue = best.hue / count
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

struct SpotifyPanel: View {
    let active: Bool
    let isDemo: Bool
    var lyricsPlacement: SpotifyLyricsPlacement = .below
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("spotifyConnected") private var connected = false
    @AppStorage("spotifyAlbumTint") private var albumTintEnabled = true
    @AppStorage("spotifyLargeArtwork") private var largeArtwork = false
    @AppStorage("spotifyCenterLyrics") private var centerLyricsPreferred = false
    @StateObject private var controller = SpotifyController()
    @State private var volume = 50.0
    @State private var volumeTask: Task<Void, Never>?
    private let volumeBridge = SpotifyBridge()
    @State private var showLyrics = false
    @State private var showQueue = false
    @State private var showSpotifyAccount = false
    @State private var openingSpotify = false
    @State private var scrubPosition: Double?
    @State private var canvas = AlbumPalette.neutral

    private var playback: SpotifyPlayback? {
        if isDemo {
            return SpotifyPlayback(state: "paused", track: SpotifyTrack(
                title: "Study playlist", artist: "Example track", album: "", uri: "", artwork: nil, duration: 242
            ), position: 82, captured: .now)
        }
        return controller.playback
    }

    private var activity: Int { !active || isDemo ? 0 : connected ? 2 : 1 }

    private func load() async {
        controller.setActive(active && !isDemo)
        guard active, !isDemo, connected else { return }
        await controller.refresh()
        // Notifications handle track changes. A sparse refresh corrects seek drift and missed events.
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(15)) } catch { break }
            guard !Task.isCancelled else { break }
            await controller.refresh()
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
                        active: active,
                        isDemo: isDemo,
                        seek: { controller.perform(.seek($0)) }
                    )
                    .padding(18)
                    .frame(minWidth: 280, idealWidth: 320, maxWidth: 380)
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
        .task(id: canvasKey) { await loadCanvas() }
        .onDisappear { controller.setActive(false) }
        .onChange(of: controller.playback != nil) { if $0 { connected = true } }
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
            if lyricsPlacement == .trailing && centerLyricsPreferred && playback?.track != nil {
                showLyrics = true
            }
        }
        .onReceive(DistributedNotificationCenter.default().publisher(for: SpotifyDesktop.changes)) { notification in
            guard active, connected, !isDemo else { return }
            if let notice = SpotifyDesktop.notice(from: notification.userInfo) {
                controller.apply(notice)
            } else {
                controller.requestRefresh()
            }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { notification in
            guard active, connected, !isDemo,
                  (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == SpotifyDesktop.identifier else { return }
            Task { await controller.refresh() }
        }
        .sheet(isPresented: $showQueue) { SpotifyQueueSheet(controller: controller, isDemo: isDemo) }
        .sheet(isPresented: $showSpotifyAccount) {
            SpotifyAccountSheet(onSignedIn: { showSpotifyAccount = false; showQueue = true })
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("SelfControlTrackerSpotifyAccount"))) { _ in
            guard !isDemo else { return }
            showSpotifyAccount = true
        }
    }

    private var panelContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Label("Spotify", systemImage: "music.note")
                    .font(.headline)
                    .labelStyle(.titleAndIcon)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if !isDemo {
                    Button {
                        if SpotifyAPI.isSignedIn { showQueue = true } else { showSpotifyAccount = true }
                    } label: { Label("Queue", systemImage: "list.bullet") }
                    .help(SpotifyAPI.isSignedIn ? "Show the Spotify queue" : "Sign in with Spotify to see the queue")
                    .layoutPriority(1)
                    .buttonHover()
                }
                if showLyrics || playback?.track != nil {
                    Button {
                        withAnimation(.easeInOut(duration: 0.22)) { showLyrics.toggle() }
                    } label: {
                        Label(showLyrics ? "Hide Lyrics" : "Lyrics", systemImage: "text.quote")
                    }
                    .help(showLyrics
                          ? (lyricsPlacement == .trailing ? "Hide side lyrics" : "Hide lyrics")
                          : (lyricsPlacement == .trailing ? "Show lyrics on the right" : "Show synced lyrics for this track"))
                    .layoutPriority(1)
                    .buttonHover()
                } else if !isDemo {
                    Button {
                        openSpotify()
                    } label: { Label("Open Spotify", systemImage: "arrow.up.right.square") }
                    .disabled(openingSpotify)
                    .layoutPriority(1)
                    .buttonHover()
                }
            }
            .frame(maxWidth: .infinity)
            if let playback {
                trackRow(playback)
                if playback.track != nil {
                    TimelineView(.animation(minimumInterval: 0.2, paused: !active || !playback.playing)) { context in
                        playbackProgress(playback, at: context.date)
                    }
                }
            } else {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(connected ? "Spotify is unavailable" : "Play music while you focus").font(.subheadline.weight(.semibold))
                        Text(connected ? "Open Spotify or retry the connection." : "Connect to your Spotify desktop app.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(controller.connecting ? "Connecting…" : connected ? "Reconnect" : "Connect Spotify") {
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
                    active: active,
                    isDemo: isDemo,
                    seek: { controller.perform(.seek($0)) }
                )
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
        .frame(maxWidth: .infinity, alignment: .leading)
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

    private var canvasKey: String {
        guard !isDemo else { return "demo" }
        return playback?.track?.artwork?.absoluteString ?? "none"
    }

    private func loadCanvas() async {
        guard active, !isDemo, let url = playback?.track?.artwork else {
            canvas = .neutral
            return
        }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.cachePolicy = .returnCacheDataElseLoad
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard !Task.isCancelled,
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let image = NSImage(data: data),
                  let palette = AlbumTint.palette(from: image) else { return }
            withAnimation(.easeInOut(duration: 0.45)) { canvas = palette }
        } catch {}
    }

    private func openSpotify() {
        guard !openingSpotify else { return }
        openingSpotify = true
        Task {
            if let error = await SpotifyDesktop.open() {
                controller.message = error
            }
            openingSpotify = false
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
                    let side = min(176, max(96, geometry.size.width))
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
                    Text(playback.track?.artist ?? "Open Spotify or resume playback.")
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
                Text(playback.track?.artist ?? "Open Spotify or resume playback.")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            .help([playback.track?.title, playback.track?.artist].compactMap { $0 }.joined(separator: " — "))
        }
    }

    private func trackArtwork(_ playback: SpotifyPlayback, size: CGFloat) -> some View {
        Group {
            if active && playback.track?.artwork != nil {
                AsyncImage(url: playback.track?.artwork) { phase in
                    if let art = phase.image { art.resizable().scaledToFill() }
                    else { artworkPlaceholder }
                }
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
        HStack(spacing: 3) {
            transportButton("backward.end.fill", label: "Previous track", command: .previous)
            transportButton(playback.playing ? "pause.fill" : "play.fill", label: playback.playing ? "Pause" : "Play", command: .toggle)
            transportButton("forward.end.fill", label: "Next track", command: .next)
            if playback.track != nil { transportButton("stop.fill", label: "Stop and rewind", command: .stop) }
            Spacer(minLength: 8)
            Image(systemName: "speaker.fill").foregroundStyle(.secondary)
            Slider(value: $volume, in: 0...100, onEditingChanged: { editing in
                if !editing { volumeTask?.cancel(); volumeTask = Task { try? await volumeBridge.setVolume(volume) } }
            })
            .frame(minWidth: 120, idealWidth: 200, maxWidth: 220)
            .accessibilityLabel("Spotify volume")
            .onChange(of: volume) { value in
                volumeTask?.cancel()
                volumeTask = Task { try? await Task.sleep(nanoseconds: 100_000_000); if !Task.isCancelled { try? await volumeBridge.setVolume(value) } }
            }
        }
        .task { if !isDemo, let current = try? await volumeBridge.volume() { volume = current } }
        .disabled(isDemo)
    }

    private func transportButton(_ icon: String, label: String, command: SpotifyDesktop.Command) -> some View {
        Button { controller.perform(command) } label: {
            Image(systemName: icon).frame(width: 29, height: 21)
        }
        .buttonStyle(.bordered).help(label).accessibilityLabel(label)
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
            .accessibilityLabel("Track position")
            .accessibilityValue("\(trackTime(shown)) of \(trackTime(duration))")
            .tint(canvas.tinted && albumTintEnabled ? canvas.accent : Color.accentColor)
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
                if SpotifyAPI.isSignedIn {
                    Button("Sign Out") {
                        do {
                            try SpotifyAPI.signOut()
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
                Button(busy ? "Signing In…" : SpotifyAPI.isSignedIn ? "Reauthorize" : "Sign In") {
                    Task { await signIn() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(busy || clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .buttonHover()
            }
        }
        .padding(24)
        .frame(width: 460)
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
                        section("Up Next", caption: "Right-click, or press ⌘↑ and ⌘↓, to move a song.", rows: entries.filter { if case .upcoming = $0.kind { return true }; return false })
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
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(selectedID == row.id ? Color.accentColor.opacity(0.16) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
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
        guard !busy, var queue, let reordered = SpotifyQueueEdit.moved(queue.upcoming, from: index, by: delta) else { return }
        guard let current = playingTrack else {
            report("Play a song before moving the queue.", error: true)
            return
        }
        busy = true
        defer { busy = false }
        queue.upcoming = reordered
        self.queue = queue
        selectedID = "up-\(index + delta)"
        do {
            if !isDemo {
                let position = controller.playback?.position(at: .now) ?? 0
                try await SpotifyAPI.playOrder(current: current, position: position, upcoming: reordered)
                await reloadQueue()
                if entries.contains(where: { $0.id == "up-\(index + delta)" }) == false {
                    selectedID = nil
                }
            }
            report("Moved “\(reordered[index + delta].title)”.", error: false)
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
                        TimelineView(.animation(minimumInterval: 0.12, paused: !active || !playback.playing)) { context in
                            syncedLyrics(lines, at: playback.position(at: context.date), interactive: true)
                        }
                    } else {
                        syncedLyrics(lines, at: -1, interactive: false)
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 220, idealHeight: 280, maxHeight: 340, alignment: .topLeading)
            Text(sourceName.isEmpty ? " " : "Lyrics from \(sourceName)")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.top, 10)
        }
        .task(id: trackKey) { await loadLyrics() }
    }

    private var trackKey: String {
        guard let track else { return "" }
        return [track.uri, track.title, track.artist, track.album, String(Int(track.duration.rounded()))].joined(separator: "|")
    }

    private var followsCurrentTrack: Bool {
        !displayedTrackKey.isEmpty && displayedTrackKey == trackKey
    }

    private func syncedLyrics(_ lines: [SyncedLyricLine], at position: Double, interactive: Bool) -> some View {
        let activeID = interactive ? activeLineID(in: lines, at: position) : nil
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(lines) { line in
                        let isActive = line.id == activeID
                        let isPast = line.seconds < (lines.first { $0.id == activeID }?.seconds ?? 0)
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

    private func activeLineID(in lines: [SyncedLyricLine], at position: Double) -> Int? {
        guard !lines.isEmpty else { return nil }
        var current = lines[0].id
        for line in lines {
            if line.seconds <= position + 0.05 { current = line.id } else { break }
        }
        return current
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
        guard let track else { return }
        let keeping = payload.hasLyrics
        if !keeping {
            payload = .loading
            sourceName = ""
        }
        let document = await LyricsCatalog.lookup(title: track.title, artist: track.artist, album: track.album, duration: track.duration)
        guard !Task.isCancelled else { return }
        guard LyricsHold.shouldReplace(existingHasLyrics: keeping, with: document) else { return }
        displayedTrackKey = trackKey
        switch document?.body {
        case .synced(let lines):
            sourceName = document?.source.rawValue ?? ""
            payload = .synced(lines)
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
