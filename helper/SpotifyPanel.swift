import AppKit
import SwiftUI
import ImageIO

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
