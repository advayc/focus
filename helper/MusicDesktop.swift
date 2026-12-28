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

    var identifier: String { self == .spotify ? "com.spotify.client" : "com.apple.Music" }
    var running: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty }
    var installed: Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) != nil }

    @MainActor func open(activate: Bool) async -> String? {
        let workspace = NSWorkspace.shared
        guard let app = workspace.urlForApplication(withBundleIdentifier: identifier) else {
            return self == .spotify ? "Install Spotify for Mac to use music controls." : "Music.app is missing."
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = activate
        do {
            _ = try await workspace.openApplication(at: app, configuration: config)
            return nil
        } catch {
            return "Could not open \(title). \(error.localizedDescription)"
        }
    }
}

enum FocusMusicSource: String {
    case auto
    case spotify
    case music

    var explicitPlayer: FocusMusicPlayer? {
        switch self {
        case .spotify: return .spotify
        case .music: return .music
        case .auto: return nil
        }
    }

    func player(spotifyPlaying: Bool, musicPlaying: Bool, spotifyRunning: Bool, musicRunning: Bool,
                last: FocusMusicPlayer, spotifyInstalled: Bool) -> FocusMusicPlayer {
        if let explicitPlayer { return explicitPlayer }
        if spotifyPlaying { return .spotify }
        if musicPlaying { return .music }
        if spotifyRunning { return .spotify }
        if musicRunning { return .music }
        if last == .spotify && spotifyInstalled { return .spotify }
        return .music
    }
}

enum MusicDesktop {
    static let changes = Notification.Name("com.apple.Music.playerInfo")
    static let iTunesChanges = Notification.Name("com.apple.iTunes.playerInfo")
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
}

enum MusicArtworkCache {
    static func store(_ data: Data, id: String) -> URL? {
        let safe = id.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        guard let encoded = imageFile(data) else { return nil }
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

/// Each player has its own serial queue. Its Apple Event descriptors and caches stay on that queue.
final class FocusPlaybackBridge: @unchecked Sendable {
    private let player: FocusMusicPlayer
    private let queue: DispatchQueue
    private var lastArtwork: (id: String, url: URL?, expires: Date)?
    private var lastTrack: SpotifyTrack?

    private struct Properties {
        let state, position, track, name, artist, album, duration, id: NSAppleEventDescriptor
        let artwork: NSAppleEventDescriptor?
    }
    private var cachedProperties: Properties?

    init(_ player: FocusMusicPlayer) {
        self.player = player
        queue = DispatchQueue(label: "local.focusledger.\(player.rawValue)")
    }

    private struct PlaybackError: LocalizedError {
        let player: FocusMusicPlayer
        let code: Int

        var errorDescription: String? {
            let app = player == .music ? "Music" : "Spotify"
            switch code {
            case -1743:
                return "Allow \(app) access under System Settings → Privacy & Security → Automation, then retry."
            case -600, -609:
                return "Open \(app), then retry."
            case -1712:
                return "\(app) didn’t respond. If macOS is asking for access, choose Allow, then retry."
            default:
                return "\(app) didn’t respond. Check the desktop app and retry."
            }
        }
    }

    private func failure(_ code: Int) -> PlaybackError { PlaybackError(player: player, code: code) }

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

    private func properties() throws -> Properties {
        if let cachedProperties { return cachedProperties }
        let track = try specifier("pTrk")
        let values = try Properties(
            state: specifier("pPlS"), position: specifier("pPos"), track: track,
            name: specifier("pnam", container: track), artist: specifier("pArt", container: track),
            album: specifier("pAlb", container: track), duration: specifier("pDur", container: track),
            id: specifier(player == .spotify ? "spur" : "pPIS", container: track),
            artwork: player == .spotify ? specifier("aUrl", container: track) : nil
        )
        cachedProperties = values
        return values
    }

    private func readSync(timeout: TimeInterval) throws -> SpotifyPlayback {
        let specs = try properties()
        let state = playerState(try get(specs.state, timeout: timeout))
        if state == "stopped" { return SpotifyPlayback(state: state, track: nil, position: 0, captured: .now) }
        let position = max(0, scalar(try get(specs.position, timeout: timeout)))
        let id = (try? string(specs.id, timeout: timeout)) ?? ""
        let uri = player == .music && !id.isEmpty ? "music://track/\(id)" : id
        // Only state, position and identity need refreshing while the same track is playing.
        if !uri.isEmpty, let lastTrack, lastTrack.uri == uri,
           player == .spotify || (lastArtwork?.expires ?? .distantPast) > .now {
            return SpotifyPlayback(state: state, track: lastTrack, position: position, captured: .now)
        }
        let title = (try? string(specs.name, timeout: timeout)) ?? ""
        guard !title.isEmpty else {
            lastTrack = nil
            return SpotifyPlayback(state: state, track: nil, position: position, captured: .now)
        }
        let artist = (try? string(specs.artist, timeout: timeout)) ?? ""
        let album = (try? string(specs.album, timeout: timeout)) ?? ""
        let rawDuration = (try? get(specs.duration, timeout: timeout)).map(scalar) ?? 0
        let duration = player == .spotify ? SpotifyDesktop.trackLength(rawDuration) : max(0, rawDuration)
        let artwork: URL?
        if let url = specs.artwork {
            artwork = URL(string: (try? string(url, timeout: timeout)) ?? "").flatMap { $0.scheme == "https" ? $0 : nil }
        } else {
            let artworkID = id.isEmpty ? "\(title)-\(artist)-\(album)" : id
            artwork = musicArtwork(track: specs.track, id: artworkID, timeout: timeout)
        }
        let track = SpotifyTrack(title: title, artist: artist, album: album, uri: uri, artwork: artwork, duration: duration)
        // Spotify can publish the artwork URL after the title. Music artwork has its own retry deadline.
        lastTrack = uri.isEmpty || duration == 0 || (player == .spotify && artwork == nil) ? nil : track
        return SpotifyPlayback(state: state, track: track, position: position, captured: .now)
    }

    private func musicArtwork(track: NSAppleEventDescriptor, id: String, timeout: TimeInterval) -> URL? {
        if let lastArtwork, lastArtwork.id == id, lastArtwork.expires > .now { return lastArtwork.url }
        let artwork = artworkURL(track: track, id: id, timeout: timeout)
        lastArtwork = (id, artwork, Date().addingTimeInterval(artwork == nil ? 30 : 600))
        return artwork
    }

    private func artworkURL(track: NSAppleEventDescriptor, id: String, timeout: TimeInterval) -> URL? {
        guard let art = try? specifier("cArt", container: track, index: 1) else { return nil }
        for code in ["pRaw", "pPCT"] {
            if let spec = try? specifier(code, container: art), let value = try? get(spec, timeout: timeout),
               let data = imageData(value), let url = MusicArtworkCache.store(data, id: id) {
                return url
            }
        }
        return nil
    }

    private func imageData(_ descriptor: NSAppleEventDescriptor) -> Data? {
        if descriptor.numberOfItems > 0 {
            for index in 1...descriptor.numberOfItems {
                if let child = descriptor.atIndex(index), let data = imageData(child) {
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

    private var commandSuite: OSType { four(player == .spotify ? "spfy" : "hook") }

    private func emit(_ identifier: String, timeout: TimeInterval) throws {
        _ = try send(try event(commandSuite, four(identifier)), timeout: timeout)
    }

    private func setPosition(_ seconds: Double, timeout: TimeInterval) throws {
        let specs = try properties()
        let event = try event(AEEventClass(kAECoreSuite), AEEventID(kAESetData))
        event.setParam(specs.position, forKeyword: keyDirectObject)
        event.setParam(NSAppleEventDescriptor(double: seconds), forKeyword: keyAEData)
        _ = try send(event, timeout: timeout)
    }

    private func get(_ object: NSAppleEventDescriptor, timeout: TimeInterval) throws -> NSAppleEventDescriptor {
        let event = try event(AEEventClass(kAECoreSuite), AEEventID(kAEGetData))
        event.setParam(object, forKeyword: keyDirectObject)
        let reply = try send(event, timeout: timeout)
        guard let direct = reply.paramDescriptor(forKeyword: keyDirectObject) else { throw failure(-1712) }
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
                throw failure(Int(code))
            }
            return reply
        } catch let error as PlaybackError {
            throw error
        } catch {
            throw failure((error as NSError).code)
        }
    }

    // A PID target never launches a closed player when a delayed refresh arrives.
    private func event(_ klass: AEEventClass, _ identifier: AEEventID) throws -> NSAppleEventDescriptor {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: player.identifier).first,
              app.processIdentifier > 0 else { throw failure(-600) }
        return NSAppleEventDescriptor(
            eventClass: klass,
            eventID: identifier,
            targetDescriptor: NSAppleEventDescriptor(processIdentifier: app.processIdentifier),
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
    }

    private func specifier(_ code: String, container: NSAppleEventDescriptor? = nil, index: Int32? = nil) throws -> NSAppleEventDescriptor {
        let parent = container ?? NSAppleEventDescriptor.null()
        let key = index.map { NSAppleEventDescriptor(int32: $0) } ?? NSAppleEventDescriptor(typeCode: four(code))
        guard var containerDesc = parent.aeDesc?.pointee, var keyDesc = key.aeDesc?.pointee else { throw failure(-1712) }
        let target = index == nil ? typeProperty : four(code)
        let form = index == nil ? formPropertyID : formAbsolutePosition
        var result = AEDesc()
        // Foundation owns both input descriptors. Only the returned descriptor transfers ownership.
        let error = withExtendedLifetime((parent, key)) {
            CreateObjSpecifier(target, &containerDesc, DescType(form), &keyDesc, false, &result)
        }
        guard error == noErr else { throw failure(Int(error)) }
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
        let value = descriptor.doubleValue
        if value.isFinite, value != 0 { return value }
        return Double(descriptor.int32Value)
    }

    static func selfTest() throws {
        // Build and inspect both dictionaries without sending events to either desktop app.
        let spotify = FocusPlaybackBridge(.spotify), music = FocusPlaybackBridge(.music)
        let stream = try spotify.properties(), library = try music.properties()
        precondition(spotify.commandSuite == spotify.four("spfy") && music.commandSuite == music.four("hook"))
        precondition(stream.id.forKeyword(AEKeyword(keyAEKeyData))?.typeCodeValue == spotify.four("spur"))
        precondition(stream.artwork?.forKeyword(AEKeyword(keyAEKeyData))?.typeCodeValue == spotify.four("aUrl"))
        precondition(library.id.forKeyword(AEKeyword(keyAEKeyData))?.typeCodeValue == music.four("pPIS") && library.artwork == nil)
        let art = try music.specifier("cArt", container: library.track, index: 1)
        precondition(art.forKeyword(AEKeyword(keyAEKeyData))?.int32Value == 1)
        precondition(art.forKeyword(AEKeyword(keyAEDesiredClass))?.typeCodeValue == music.four("cArt"))
        precondition(spotify.playerState(NSAppleEventDescriptor(enumCode: spotify.four("kPSP"))) == "playing")
        precondition(music.playerState(NSAppleEventDescriptor(string: "Paused")) == "paused")
        precondition(spotify.scalar(NSAppleEventDescriptor(double: 10.5)) == 10.5)
    }

    private func four(_ text: String) -> OSType {
        text.utf8.prefix(4).reduce(OSType(0)) { ($0 << 8) | OSType($1) }
    }
}
