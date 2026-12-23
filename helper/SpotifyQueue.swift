import SwiftUI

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
