import SwiftUI

struct SpotifyAccountSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var clientID = SpotifyAPI.clientID
    @State private var busy = false
    @State private var signedIn = false
    @State private var message: String?
    let onSignedIn: () -> Void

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

        var upcomingIndex: Int? {
            guard case .upcoming(let index) = kind else { return nil }
            return index
        }
    }

    @Environment(\.dismiss) private var dismiss
    @ObservedObject var controller: SpotifyController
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
        if let track = controller.playback?.track, !track.uri.isEmpty { return track }
        return queue?.currentlyPlaying
    }

    private var earlierTracks: [SpotifyTrack] {
        SpotifyQueueEdit.mergeHistory(local: SpotifyPlayHistory.tracks, remote: remoteHistory, excluding: playingTrack?.uri ?? "")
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
            rows.append(Entry(id: "played-\(track.historyKey)", track: track, kind: .earlier))
        }
        return rows
    }

    private var selectedEntry: Entry? { entries.first { $0.id == selectedID } }

    var body: some View {
        let rows = entries
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Queue").font(.title2.weight(.semibold))
                Spacer()
                Button {
                    Task { await load() }
                } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .disabled(loading || busy)
                .buttonHover()
            }
            if rows.isEmpty {
                Text(message).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        section("Now Playing", caption: "Right-click or press ⌘A to queue it again.", rows: rows.filter { if case .now = $0.kind { return true }; return false })
                        section("Up Next", caption: "Drag a song to move it. Right-click, or press ⌘↑ and ⌘↓, also works.", rows: rows.filter { $0.upcomingIndex != nil })
                        section("Previously Played", caption: "Right-click or press ⌘A to add one back.", rows: rows.filter { if case .earlier = $0.kind { return true }; return false })
                    }
                }
            }
            if let notice {
                Text(notice).font(.caption).foregroundStyle(noticeIsError ? Color.red : Color.secondary)
            }
            actionBar(selected: rows.first { $0.id == selectedID })
            HStack {
                Button("Account…") { showAccount = true }
                    .buttonHover()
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

    private func actionBar(selected: Entry?) -> some View {
        let addDisabled = busy || addTarget(for: selected) == nil
        return HStack(spacing: 8) {
            Button("Add to Queue") { Task { await addSelected() } }
                .disabled(addDisabled)
                .keyboardShortcut("a", modifiers: .command)
                .help("Add the selected song, or the one playing, to the end of the queue")
                .buttonHover()
            Button("Add to Queue") { Task { await addSelected() } }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(addDisabled)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
            Button("Move Up") { Task { await moveSelected(by: -1) } }
                .disabled(busy || !canMove(selected, by: -1))
                .keyboardShortcut(.upArrow, modifiers: .command)
                .help("Move the selected Up Next song earlier")
                .buttonHover()
            Button("Move Down") { Task { await moveSelected(by: 1) } }
                .disabled(busy || !canMove(selected, by: 1))
                .keyboardShortcut(.downArrow, modifiers: .command)
                .help("Move the selected Up Next song later")
                .buttonHover()
            Spacer(minLength: 0)
        }
        .controlSize(.small)
    }

    private func addTarget(for selected: Entry?) -> SpotifyTrack? {
        if let selected, selected.upcomingIndex == nil { return selected.track }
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
        let index = row.upcomingIndex
        let isDropTarget = index != nil && dropTarget == index && draggedIndex != index
        let highlight = selectedID == row.id ? 0.16 : isDropTarget ? 0.08 : 0
        return HStack(spacing: 10) {
            Text(rowNumber(row))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 22, alignment: .trailing)
            AsyncImage(url: row.track.artwork) { phase in
                if let image = phase.image { image.resizable().scaledToFill() }
                else { Color.primary.opacity(0.06) }
            }
            .frame(width: 36, height: 36)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 2) {
                Text(row.track.title).lineLimit(1)
                Text(row.track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if index != nil {
                Image(systemName: "line.3.horizontal")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(Color.accentColor.opacity(highlight), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor.opacity(0.8), lineWidth: 1.5)
            }
        }
        .contentShape(Rectangle())
        .opacity(index != nil && draggedIndex == index ? 0.45 : 1)
        .modifier(QueueDragModifier(enabled: index != nil, drag: { dragProvider(for: row) }, targeted: dropBinding(for: row), drop: { drop(on: row) }))
        .onTapGesture { selectedID = row.id }
        .onTapGesture(count: 2) {
            selectedID = row.id
            if index != nil { return }
            Task { await add(row.track) }
        }
        .contextMenu {
            switch row.kind {
            case .now, .earlier:
                Button("Add to Queue") { Task { await add(row.track) } }
            case .upcoming(let index):
                Button("Move Up") { Task { await reorder(from: index, to: index - 1) } }
                    .disabled(index == 0)
                Button("Move Down") { Task { await reorder(from: index, to: index + 1) } }
                    .disabled(index + 1 >= (queue?.upcoming.count ?? 0))
                Button("Play Next") { Task { await reorder(from: index, to: 0) } }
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

    private func dragProvider(for row: Entry) -> NSItemProvider {
        guard let index = row.upcomingIndex, !busy else { return NSItemProvider() }
        draggedIndex = index
        selectedID = row.id
        return NSItemProvider(object: NSString(string: "\(index)"))
    }

    private func dropBinding(for row: Entry) -> Binding<Bool> {
        Binding(
            get: {
                guard let index = row.upcomingIndex else { return false }
                return dropTarget == index
            },
            set: { targeted in
                guard let index = row.upcomingIndex else { return }
                if targeted {
                    dropTarget = index
                } else if dropTarget == index {
                    dropTarget = nil
                }
            }
        )
    }

    private func drop(on row: Entry) -> Bool {
        guard let destination = row.upcomingIndex, let from = draggedIndex, !busy else { return false }
        draggedIndex = nil
        dropTarget = nil
        Task { await reorder(from: from, to: destination) }
        return true
    }

    private func canMove(_ selected: Entry?, by delta: Int) -> Bool {
        guard let index = selected?.upcomingIndex else { return false }
        return queue?.upcoming.indices.contains(index + delta) == true
    }

    private func addSelected() async {
        guard let track = addTarget(for: selectedEntry) else { return }
        await add(track)
    }

    private func moveSelected(by delta: Int) async {
        guard let index = selectedEntry?.upcomingIndex else { return }
        await reorder(from: index, to: index + delta)
    }

    private func add(_ track: SpotifyTrack) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await SpotifyAPI.addToQueue(uri: track.uri)
            await reloadQueue()
            report("Added “\(track.title)” to the queue.", error: false)
        } catch {
            report(error.localizedDescription, error: true)
        }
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
            let position = controller.playback?.position(at: .now) ?? 0
            try await SpotifyAPI.playOrder(current: current, position: position, upcoming: reordered)
            await reloadQueue()
            if self.queue?.upcoming.indices.contains(destination) != true {
                selectedID = nil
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
        if let result = try? await SpotifyAPI.queue() { queue = result }
    }
}
