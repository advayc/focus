import SwiftUI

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
