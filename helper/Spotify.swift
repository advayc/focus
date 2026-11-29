import AppKit
import SwiftUI

struct SpotifyMark: View {
    var body: some View {
        Canvas { context, size in
            let side = min(size.width, size.height)
            let origin = CGPoint(x: (size.width - side) / 2, y: (size.height - side) / 2)
            let bounds = CGRect(origin: origin, size: CGSize(width: side, height: side))
            context.fill(Path(ellipseIn: bounds), with: .color(Color(red: 0.11, green: 0.73, blue: 0.33)))

            let inset = side * 0.23
            let area = bounds.insetBy(dx: inset, dy: inset)
            let stroke = side * 0.085
            let arcs: [(y: CGFloat, inset: CGFloat, lift: CGFloat)] = [
                (0.30, 0.00, 0.20),
                (0.52, 0.10, 0.16),
                (0.74, 0.20, 0.12),
            ]
            for arc in arcs {
                var path = Path()
                let start = CGPoint(x: area.minX + area.width * arc.inset, y: area.minY + area.height * arc.y)
                let end = CGPoint(x: area.maxX - area.width * arc.inset, y: start.y)
                let control = CGPoint(x: area.midX, y: start.y - area.height * arc.lift)
                path.move(to: start)
                path.addQuadCurve(to: end, control: control)
                context.stroke(path, with: .color(.black.opacity(0.9)), style: StrokeStyle(lineWidth: stroke, lineCap: .round))
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }
}

struct SpotifyTrack: Equatable {
    let title: String
    let artist: String
    let album: String
    let uri: String
    let artwork: URL?
    let duration: Double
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
        case toggle, stop, next, previous, seek(Int)

        var script: String {
            switch self {
            case .toggle: return "playpause"
            case .stop: return "pause\nset player position to 0"
            case .next: return "next track"
            case .previous: return "previous track"
            case .seek(let seconds): return "set player position to \(seconds)"
            }
        }
    }

    static var snapshotScript: String {
        """
        set playerStatus to player state as string
        if playerStatus is "stopped" then return {playerStatus, "", "", "", "", "", 0, 0}
        set playingTrack to current track
        if playingTrack is missing value then return {playerStatus, "", "", "", "", "", 0, 0}
        set cover to artwork url of playingTrack
        if cover is missing value then set cover to ""
        return {playerStatus, name of playingTrack, artist of playingTrack, album of playingTrack, spotify url of playingTrack, cover, duration of playingTrack, player position}
        """
    }

    struct ScriptError: LocalizedError {
        let details: String

        var errorDescription: String? {
            if details.contains("-1743") {
                return "Allow Spotify access under System Settings → Privacy & Security → Automation, then retry."
            }
            if details.contains("-600") { return "Open Spotify, then retry." }
            if details.contains("-1712") { return "Spotify didn’t respond. If macOS is asking for access, choose Allow, then retry." }
            return "Spotify didn’t respond. Check the desktop app and retry."
        }
    }

    static func run(_ script: String, timeout: Int = 10) async throws -> String {
        try await Task.detached(priority: .utility) {
            let process = Process()
            let pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-s", "s", "-e", """
                with timeout of \(timeout) seconds
                tell application id "\(identifier)"
                if it is not running then error "Spotify isn’t running." number -600
                \(script)
                end tell
                end timeout
                """]
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let output = String(decoding: data, as: UTF8.self)
            guard process.terminationStatus == 0 else { throw ScriptError(details: output) }
            return output.trimmingCharacters(in: .newlines)
        }.value
    }

    static func readPlayback(timeout: Int = 10) async throws -> SpotifyPlayback {
        // AppleScript lists printed in source form preserve commas and line breaks inside quoted values.
        let output = try await run(snapshotScript, timeout: timeout)
        guard let playback = parseSnapshot(output) else { throw ScriptError(details: "") }
        return playback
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

@MainActor final class SpotifyController: ObservableObject {
    @Published private(set) var playback: SpotifyPlayback?
    @Published private(set) var busy = false
    @Published private(set) var connecting = false
    @Published var message: String?
    private var refreshing = false
    private var refreshQueued = false
    private var enabled = false
    private var pausedAfterError = false

    func setActive(_ active: Bool) {
        enabled = active
        if !active { refreshQueued = false }
    }

    func refresh(force: Bool = false) async {
        guard force || (enabled && !pausedAfterError) else { return }
        if busy || refreshing {
            refreshQueued = true
            return
        }
        repeat {
            refreshQueued = false
            guard SpotifyDesktop.running else {
                playback = nil
                return
            }
            refreshing = true
            do {
                playback = try await SpotifyDesktop.readPlayback(timeout: connecting ? 30 : 10)
                pausedAfterError = false
                message = nil
            } catch {
                playback = nil
                message = error.localizedDescription
                pausedAfterError = true
            }
            refreshing = false
        } while enabled && refreshQueued && !pausedAfterError && !busy
    }

    func connect() async -> Bool {
        guard !busy, !connecting else { return false }
        connecting = true
        defer { connecting = false }
        busy = true
        if !SpotifyDesktop.running { message = await SpotifyDesktop.open(activate: false) }
        busy = false
        guard SpotifyDesktop.running else {
            if message == nil { message = "Open Spotify, then retry." }
            return false
        }
        await refresh(force: true)
        return playback != nil
    }

    func perform(_ command: SpotifyDesktop.Command) async {
        guard !busy else { return }
        busy = true
        do {
            _ = try await SpotifyDesktop.run(command.script)
            try? await Task.sleep(for: .milliseconds(350))
            busy = false
            await refresh(force: true)
        } catch {
            message = error.localizedDescription
            pausedAfterError = true
            busy = false
        }
    }
}

struct SpotifyPanel: View {
    let active: Bool
    let isDemo: Bool
    @AppStorage("spotifyConnected") private var connected = false
    @StateObject private var controller = SpotifyController()
    @State private var lyricsTrack: SpotifyTrack?
    @State private var showQueue = false
    @State private var showSpotifyAccount = false
    @State private var openingSpotify = false
    @State private var scrubPosition: Double?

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
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Label {
                    Text("Spotify")
                } icon: {
                    SpotifyMark().frame(width: 15, height: 15)
                }
                .font(.headline)
                .labelStyle(.titleAndIcon)
                Spacer()
                if !isDemo {
                    Button {
                        if SpotifyAPI.isSignedIn { showQueue = true } else { showSpotifyAccount = true }
                    } label: { Label("Queue", systemImage: "list.bullet") }
                    .help(SpotifyAPI.isSignedIn ? "Show the Spotify queue" : "Sign in with Spotify to see the queue")
                }
                if playback?.track != nil {
                    Button {
                        lyricsTrack = playback?.track
                    } label: { Label("Lyrics", systemImage: "text.quote") }
                        .disabled(isDemo)
                        .help("Find this track’s lyrics with LRCLIB")
                } else if !isDemo {
                    Button {
                        openSpotify()
                    } label: { Label("Open Spotify", systemImage: "arrow.up.right.square") }
                    .disabled(openingSpotify)
                }
            }
            if let playback {
                trackRow(playback)
                if playback.track != nil {
                    TimelineView(.animation(minimumInterval: 1, paused: !active || !playback.playing)) { context in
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
                    .disabled(controller.busy || controller.connecting)
                }
            }
            if let message = controller.message {
                Text(message).foregroundStyle(.red).font(.caption)
                if playback != nil {
                    Button("Retry connection") { Task { await controller.refresh(force: true) } }
                }
            }
        }
        .padding(18)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 14))
        .task(id: activity) { await load() }
        .onDisappear { controller.setActive(false) }
        .onChange(of: controller.playback != nil) { if $0 { connected = true } }
        .onReceive(DistributedNotificationCenter.default().publisher(for: SpotifyDesktop.changes)) { _ in
            guard active, connected, !isDemo else { return }
            Task { await controller.refresh() }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { notification in
            guard active, connected, !isDemo,
                  (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == SpotifyDesktop.identifier else { return }
            Task { await controller.refresh() }
        }
        .sheet(item: $lyricsTrack) { SpotifyLyrics(track: $0) }
        .sheet(isPresented: $showQueue) { SpotifyQueueSheet(isDemo: isDemo) }
        .sheet(isPresented: $showSpotifyAccount) {
            SpotifyAccountSheet(onSignedIn: { showSpotifyAccount = false; showQueue = true })
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("SelfControlTrackerSpotifyAccount"))) { _ in
            guard !isDemo else { return }
            showSpotifyAccount = true
        }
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

    private func trackRow(_ playback: SpotifyPlayback) -> some View {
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
            Group {
                if active && playback.track?.artwork != nil {
                    AsyncImage(url: playback.track?.artwork) { phase in
                        if let art = phase.image { art.resizable().scaledToFill() }
                        else { artworkPlaceholder }
                    }
                } else { artworkPlaceholder }
            }
            .frame(width: 52, height: 52).clipShape(RoundedRectangle(cornerRadius: 8))
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(playback.track?.title ?? "Nothing playing").font(.headline).lineLimit(1)
                Text(playback.track?.artist ?? "Open Spotify or resume playback.")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            .help([playback.track?.title, playback.track?.artist].compactMap { $0 }.joined(separator: " — "))
        }
    }

    private var artworkPlaceholder: some View {
        RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06))
            .overlay { Image(systemName: "music.note").foregroundStyle(.secondary) }
    }

    private func transport(_ playback: SpotifyPlayback) -> some View {
        HStack(spacing: 7) {
            transportButton("backward.end.fill", label: "Previous track", command: .previous)
            transportButton(playback.playing ? "pause.fill" : "play.fill", label: playback.playing ? "Pause" : "Play", command: .toggle)
            transportButton("forward.end.fill", label: "Next track", command: .next)
            if playback.track != nil { transportButton("stop.fill", label: "Stop and rewind", command: .stop) }
        }
        .disabled(isDemo || controller.busy)
    }

    private func transportButton(_ icon: String, label: String, command: SpotifyDesktop.Command) -> some View {
        Button { Task { await controller.perform(command) } } label: {
            Image(systemName: icon).frame(width: 29, height: 21)
        }
        .buttonStyle(.bordered).help(label).accessibilityLabel(label)
    }

    private func playbackProgress(_ playback: SpotifyPlayback, at date: Date) -> some View {
        let live = playback.position(at: date)
        let duration = max(1, playback.track?.duration ?? 0)
        let shown = scrubPosition ?? live
        return HStack(spacing: 10) {
            Text(trackTime(shown)).frame(minWidth: 34, alignment: .leading)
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
                    let target = Int((scrubPosition ?? live).rounded())
                    scrubPosition = nil
                    guard !isDemo else { return }
                    Task { await controller.perform(.seek(target)) }
                }
            )
            .accessibilityLabel("Track position")
            .accessibilityValue("\(trackTime(shown)) of \(trackTime(duration))")
            Text(trackTime(duration)).frame(minWidth: 34, alignment: .trailing)
        }
        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        .disabled(isDemo || controller.busy || (playback.track?.duration ?? 0) == 0)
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
            Text("Create a free Spotify developer app, then paste its Client ID here. Add this redirect URI exactly:")
                .foregroundStyle(.secondary)
            Text(SpotifyAPI.redirectURI)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            Button("Open Spotify Developer Dashboard") { NSWorkspace.shared.open(SpotifyAPI.dashboardURL) }
            TextField("Client ID", text: $clientID)
                .textFieldStyle(.roundedBorder)
                .disabled(busy)
            if let message {
                Text(message).font(.caption).foregroundStyle(.red)
            }
            HStack {
                if SpotifyAPI.isSignedIn {
                    Button("Sign Out") {
                        SpotifyAPI.signOut()
                        message = "Signed out of Spotify queue access."
                    }
                    .disabled(busy)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(busy ? "Signing In…" : SpotifyAPI.isSignedIn ? "Reauthorize" : "Sign In") {
                    Task { await signIn() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(busy || clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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
    @Environment(\.dismiss) private var dismiss
    let isDemo: Bool
    @State private var queue: SpotifyQueue?
    @State private var message = "Loading queue…"
    @State private var loading = true
    @State private var showAccount = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Queue").font(.title2.weight(.semibold))
                Spacer()
                Button {
                    Task { await load() }
                } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .disabled(loading || isDemo)
            }
            if let queue, !queue.upcoming.isEmpty || queue.currentlyPlaying != nil {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if let current = queue.currentlyPlaying {
                            section("Now Playing", tracks: [current], start: 0)
                        }
                        if !queue.upcoming.isEmpty {
                            section("Up Next", tracks: queue.upcoming, start: 1)
                        }
                    }
                }
            } else {
                Text(message).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            HStack {
                if !isDemo {
                    Button("Account…") { showAccount = true }
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 460, height: 420)
        .task { await load() }
        .sheet(isPresented: $showAccount) {
            SpotifyAccountSheet(onSignedIn: {
                showAccount = false
                Task { await load() }
            })
        }
    }

    private func section(_ title: String, tracks: [SpotifyTrack], start: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                HStack(spacing: 10) {
                    Text("\(start + index)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 18, alignment: .trailing)
                    Group {
                        if let artwork = track.artwork {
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
                        Text(track.title).lineLimit(1)
                        Text(track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(track.title), \(track.artist)")
            }
        }
    }

    private func load() async {
        if isDemo {
            queue = SpotifyQueue(
                currentlyPlaying: SpotifyTrack(title: "Study playlist", artist: "Example track", album: "", uri: "", artwork: nil, duration: 242),
                upcoming: [
                    SpotifyTrack(title: "Deep Work", artist: "Focus Beats", album: "", uri: "demo:1", artwork: nil, duration: 180),
                    SpotifyTrack(title: "Quiet Hours", artist: "Lo-Fi Desk", album: "", uri: "demo:2", artwork: nil, duration: 210),
                ]
            )
            loading = false
            return
        }
        loading = true
        message = "Loading queue…"
        defer { loading = false }
        do {
            let result = try await SpotifyAPI.queue()
            queue = result
            if result.upcoming.isEmpty && result.currentlyPlaying == nil {
                message = "Nothing is queued in Spotify right now."
            }
        } catch {
            queue = nil
            message = error.localizedDescription
        }
    }
}

struct SpotifyLyrics: View {
    private struct LyricsResponse: Decodable {
        let instrumental: Bool
        let plainLyrics: String?
        let syncedLyrics: String?
    }

    @Environment(\.dismiss) private var dismiss
    @State private var text = "Looking up lyrics…"
    let track: SpotifyTrack

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(track.title).font(.title2.weight(.semibold)).lineLimit(2)
            Text(track.artist).foregroundStyle(.secondary)
            Divider()
            ScrollView {
                Text(text).font(.body).lineSpacing(5).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                Text("Lyrics from LRCLIB").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 460, height: 420)
        .task { await loadLyrics() }
    }

    private func loadLyrics() async {
        var endpoint = URLComponents(string: "https://lrclib.net/api/get")!
        endpoint.queryItems = [
            URLQueryItem(name: "track_name", value: track.title),
            URLQueryItem(name: "artist_name", value: track.artist),
            URLQueryItem(name: "album_name", value: track.album)
        ]
        if track.duration > 0 && track.duration <= 3600 {
            endpoint.queryItems?.append(URLQueryItem(name: "duration", value: String(Int(track.duration.rounded()))))
        }
        guard let url = endpoint.url else { text = "Could not look up this track."; return }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue("SelfControlTracker/1.1 (macOS focus timer)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard !Task.isCancelled else { return }
            switch (response as? HTTPURLResponse)?.statusCode {
            case 200:
                let lyrics = try JSONDecoder().decode(LyricsResponse.self, from: data)
                let untimed = lyrics.syncedLyrics?.replacingOccurrences(of: #"(?m)^\s*\[\d+:\d+(?:\.\d+)?\]\s*"#, with: "", options: .regularExpression)
                text = lyrics.instrumental ? "This track is instrumental." : lyrics.plainLyrics ?? untimed ?? "Lyrics are unavailable for this track."
            case 404: text = "LRCLIB doesn’t have lyrics for this track. Check the Lyrics panel in Spotify."
            case 429: text = "Lyrics lookup is rate limited. Try again later."
            default: text = "The lyrics service is unavailable. Try again later."
            }
        } catch {
            if !Task.isCancelled { text = "Could not load lyrics. Check your connection or try Spotify’s Lyrics panel." }
        }
    }
}
