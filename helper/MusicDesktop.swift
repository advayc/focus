import AppKit
import ApplicationServices

enum FocusMusicPlayer: String {
    case spotify
    case music

    var title: String {
        switch self {
        case .spotify: return "Spotify"
        case .music: return "Apple Music"
        }
    }

    var identifier: String {
        switch self {
        case .spotify: return SpotifyDesktop.identifier
        case .music: return MusicDesktop.identifier
        }
    }
}

enum FocusMusicSource: String {
    case auto
    case spotify
    case music

    func player(spotifyPlaying: Bool, musicPlaying: Bool, spotifyRunning: Bool, musicRunning: Bool,
                last: FocusMusicPlayer, spotifyInstalled: Bool) -> FocusMusicPlayer {
        switch self {
        case .spotify: return .spotify
        case .music: return .music
        case .auto:
            if spotifyPlaying { return .spotify }
            if musicPlaying { return .music }
            if spotifyRunning { return .spotify }
            if musicRunning { return .music }
            if last == .spotify && spotifyInstalled { return .spotify }
            return .music
        }
    }
}

protocol FocusPlaybackBridge: AnyObject {
    func read(timeout: TimeInterval) async throws -> SpotifyPlayback
    func send(_ command: SpotifyDesktop.Command, timeout: TimeInterval) async throws
    func volume() async throws -> Double
    func setVolume(_ value: Double) async throws
}

extension FocusPlaybackBridge {
    func read() async throws -> SpotifyPlayback { try await read(timeout: 1.2) }
    func send(_ command: SpotifyDesktop.Command) async throws { try await send(command, timeout: 1.2) }
}

enum MusicDesktop {
    static let identifier = "com.apple.Music"
    static let changes = Notification.Name("com.apple.Music.playerInfo")
    static let iTunesChanges = Notification.Name("com.apple.iTunes.playerInfo")
    static var running: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty }
    static var installed: Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) != nil }

    struct ScriptError: LocalizedError {
        let code: Int

        var errorDescription: String? {
            switch code {
            case -1743:
                return "Allow Music access under System Settings → Privacy & Security → Automation, then retry."
            case -600, -609:
                return "Open Music, then retry."
            case -1712:
                return "Music didn’t respond. If macOS is asking for access, choose Allow, then retry."
            default:
                return "Music didn’t respond. Check the Music app and retry."
            }
        }
    }

    static func notice(from userInfo: [AnyHashable: Any]?) -> SpotifyDesktop.Notice? {
        guard var info = userInfo else { return nil }
        if info["Duration"] == nil, let total = info["Total Time"] {
            info["Duration"] = total
        }
        if info["Track ID"] == nil, let persistent = info["Persistent ID"] as? String, !persistent.isEmpty {
            info["Track ID"] = "music://track/\(persistent)"
        }
        return SpotifyDesktop.notice(from: info)
    }

    @MainActor static func open(_ url: URL? = nil, activate: Bool = true) async -> String? {
        let workspace = NSWorkspace.shared
        guard let app = workspace.urlForApplication(withBundleIdentifier: identifier) else {
            return "Music.app is missing."
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = activate
        do {
            if let url { _ = try await workspace.open([url], withApplicationAt: app, configuration: config) }
            else { _ = try await workspace.openApplication(at: app, configuration: config) }
            return nil
        } catch {
            return "Could not open Music. \(error.localizedDescription)"
        }
    }
}

enum MusicArtworkCache {
    static func store(_ data: Data, id: String) -> URL? {
        let safe = id.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        guard !safe.isEmpty, let encoded = imageFile(data) else { return nil }
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Focus Ledger/MusicArtwork", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("\(safe).\(encoded.ext)")
            try encoded.data.write(to: file, options: .atomic)
            return file
        } catch {
            return nil
        }
    }

    private static func imageFile(_ data: Data) -> (data: Data, ext: String)? {
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return (data, "jpg") }
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return (data, "png") }
        guard let image = NSImage(data: data),
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.86]) else { return nil }
        return (jpeg, "jpg")
    }
}

/// Talks to Music.app with Apple Events on one queue.
final class MusicBridge: FocusPlaybackBridge, @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.focusledger.music")
    private var specs: (state: NSAppleEventDescriptor, position: NSAppleEventDescriptor, name: NSAppleEventDescriptor, artist: NSAppleEventDescriptor, album: NSAppleEventDescriptor, duration: NSAppleEventDescriptor, uri: NSAppleEventDescriptor, track: NSAppleEventDescriptor)?
    private var lastArtwork: (id: String, url: URL?, expires: Date)?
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
            event.setParam(NSAppleEventDescriptor(int32: Int32(min(100, max(0, value.rounded())))), forKeyword: keyAEData)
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
            try specifier("pPIS", container: track),
            track
        )
    }

    private func readSync(timeout: TimeInterval) throws -> SpotifyPlayback {
        try prepare()
        guard let specs else { throw MusicDesktop.ScriptError(code: -1712) }
        let state = playerState(try get(specs.state, timeout: timeout))
        if state == "stopped" { return SpotifyPlayback(state: state, track: nil, position: 0, captured: .now) }
        let position = max(0, scalar(try get(specs.position, timeout: timeout)))
        // The persistent ID identifies the song. While it stays the same, reuse the last read.
        let persistent = (try? string(specs.uri, timeout: timeout)) ?? ""
        if !persistent.isEmpty, let lastTrack, lastTrack.uri == "music://track/\(persistent)", lastArtwork?.expires ?? .distantPast > .now {
            return SpotifyPlayback(state: state, track: lastTrack, position: position, captured: .now)
        }
        let title = (try? string(specs.name, timeout: timeout)) ?? ""
        guard !title.isEmpty else {
            lastTrack = nil
            return SpotifyPlayback(state: state, track: nil, position: position, captured: .now)
        }
        let duration = max(0, (try? get(specs.duration, timeout: timeout)).map { scalar($0) } ?? 0)
        let uri = persistent.isEmpty ? "" : "music://track/\(persistent)"
        let artist = (try? string(specs.artist, timeout: timeout)) ?? ""
        let album = (try? string(specs.album, timeout: timeout)) ?? ""
        let artworkID = persistent.isEmpty ? "\(title)-\(artist)-\(album)" : persistent
        let artwork: URL?
        if let lastArtwork, lastArtwork.id == artworkID, lastArtwork.expires > .now {
            artwork = lastArtwork.url
        } else {
            artwork = artworkURL(track: specs.track, id: artworkID, timeout: timeout)
            // Retry missing artwork sooner in case Music is still downloading it.
            lastArtwork = (artworkID, artwork, Date().addingTimeInterval(artwork == nil ? 30 : 600))
        }
        let track = SpotifyTrack(
            title: title,
            artist: artist,
            album: album,
            uri: uri,
            artwork: artwork,
            duration: duration
        )
        lastTrack = uri.isEmpty || duration == 0 ? nil : track
        return SpotifyPlayback(state: state, track: track, position: position, captured: .now)
    }

    private func artworkURL(track: NSAppleEventDescriptor, id: String, timeout: TimeInterval) -> URL? {
        guard let art = try? indexedSpecifier("cArt", index: 1, container: track) else { return nil }
        if let spec = try? specifier("pRaw", container: art),
           let raw = try? get(spec, timeout: timeout),
           let data = imageData(raw),
           let url = MusicArtworkCache.store(data, id: id) {
            return url
        }
        if let spec = try? specifier("pPCT", container: art),
           let pict = try? get(spec, timeout: timeout),
           let data = imageData(pict),
           let url = MusicArtworkCache.store(data, id: id) {
            return url
        }
        return nil
    }

    private func imageData(_ descriptor: NSAppleEventDescriptor) -> Data? {
        if descriptor.numberOfItems > 0 {
            for index in 1...descriptor.numberOfItems {
                if let child = descriptor.atIndex(index), let data = imageData(child), data.count > 16 {
                    return data
                }
            }
        }
        let data = descriptor.data
        guard data.count > 16 else { return nil }
        if NSImage(data: data) != nil { return data }
        if data.count > 32, NSImage(data: data.dropFirst(16)) != nil { return Data(data.dropFirst(16)) }
        return nil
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
        _ = try send(try event(four("hook"), four(identifier)), timeout: timeout)
    }

    private func setPosition(_ seconds: Double, timeout: TimeInterval) throws {
        guard let specs else { throw MusicDesktop.ScriptError(code: -1712) }
        let event = try event(AEEventClass(kAECoreSuite), AEEventID(kAESetData))
        event.setParam(specs.position, forKeyword: keyDirectObject)
        event.setParam(NSAppleEventDescriptor(double: seconds), forKeyword: keyAEData)
        _ = try send(event, timeout: timeout)
    }

    private func get(_ object: NSAppleEventDescriptor, timeout: TimeInterval) throws -> NSAppleEventDescriptor {
        let event = try event(AEEventClass(kAECoreSuite), AEEventID(kAEGetData))
        event.setParam(object, forKeyword: keyDirectObject)
        let reply = try send(event, timeout: timeout)
        guard let direct = reply.paramDescriptor(forKeyword: keyDirectObject) else { throw MusicDesktop.ScriptError(code: -1712) }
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
                throw MusicDesktop.ScriptError(code: Int(code))
            }
            return reply
        } catch let error as MusicDesktop.ScriptError {
            throw error
        } catch {
            throw MusicDesktop.ScriptError(code: (error as NSError).code)
        }
    }

    private func event(_ klass: AEEventClass, _ identifier: AEEventID) throws -> NSAppleEventDescriptor {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: MusicDesktop.identifier).first,
              app.processIdentifier > 0 else { throw MusicDesktop.ScriptError(code: -600) }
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
        guard AECreateDesc(typeType, &raw, MemoryLayout<OSType>.size, &key) == noErr else { throw MusicDesktop.ScriptError(code: -1712) }
        var containerDesc = AEDesc()
        if let container, let source = container.aeDesc {
            guard AEDuplicateDesc(source, &containerDesc) == noErr else { throw MusicDesktop.ScriptError(code: -1712) }
        } else if AECreateDesc(typeNull, nil, 0, &containerDesc) != noErr {
            throw MusicDesktop.ScriptError(code: -1712)
        }
        var result = AEDesc()
        let err = CreateObjSpecifier(typeProperty, &containerDesc, DescType(formPropertyID), &key, true, &result)
        guard err == noErr else { throw MusicDesktop.ScriptError(code: Int(err)) }
        return NSAppleEventDescriptor(aeDescNoCopy: &result)
    }

    private func indexedSpecifier(_ classCode: String, index: Int32, container: NSAppleEventDescriptor) throws -> NSAppleEventDescriptor {
        var key = AEDesc()
        var value = index
        guard AECreateDesc(typeSInt32, &value, MemoryLayout<Int32>.size, &key) == noErr else {
            throw MusicDesktop.ScriptError(code: -1712)
        }
        var containerDesc = AEDesc()
        guard let source = container.aeDesc, AEDuplicateDesc(source, &containerDesc) == noErr else {
            throw MusicDesktop.ScriptError(code: -1712)
        }
        var result = AEDesc()
        let desired = four(classCode)
        let err = CreateObjSpecifier(desired, &containerDesc, DescType(formAbsolutePosition), &key, true, &result)
        guard err == noErr else { throw MusicDesktop.ScriptError(code: Int(err)) }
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
