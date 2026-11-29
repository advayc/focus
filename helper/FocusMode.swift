import AppKit
import SwiftUI

struct BlockStartControls: View {
    @ObservedObject var store: Store
    @Binding var minutes: Double
    var disabled = false

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Block length").foregroundStyle(.secondary)
                Spacer()
                Text(durationText(minutes * 60)).monospacedDigit()
            }
            .font(.callout)
            Slider(
                value: Binding(
                    get: { minutes },
                    set: { minutes = Self.clamp($0) }
                ),
                in: Double(minBlockMinutes)...Double(maxBlockMinutes),
                step: 1
            )
            .accessibilityLabel("Block length")
            .accessibilityValue("\(Int(minutes)) minutes")
            Button(store.startingBlock ? "Starting…" : "Start Block") {
                store.startBlock(minutes: Int(minutes.rounded()))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        }
        .frame(maxWidth: 340)
        .disabled(store.startingBlock || disabled)
    }

    static func clamp(_ value: Double) -> Double {
        min(Double(maxBlockMinutes), max(Double(minBlockMinutes), value.rounded()))
    }
}

struct FocusSplitDivider: View {
    let width: CGFloat
    let timerIsLeft: Bool
    @Binding var split: Double
    @State private var hovered = false
    @State private var dragging = false
    @State private var dragStartSplit: Double?

    var body: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: 12)
            .overlay(alignment: .center) {
                if hovered || dragging {
                    HStack(spacing: 1) {
                        Image(systemName: "chevron.left")
                        Image(systemName: "chevron.right")
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 7)
                    .frame(height: 36)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
                }
            }
            .contentShape(Rectangle())
            .onHover { hovering in
                hovered = hovering
                if hovering {
                    NSCursor.resizeLeftRight.push()
                } else {
                    NSCursor.pop()
                }
            }
            .animation(.easeOut(duration: 0.12), value: hovered)
            .animation(.easeOut(duration: 0.12), value: dragging)
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        if dragStartSplit == nil { dragStartSplit = split }
                        dragging = true
                        let movement = timerIsLeft ? value.translation.width : -value.translation.width
                        let timerWidth = max(300, width * ((dragStartSplit ?? split) / 100)) + movement
                        split = min(70, max(30, Double(timerWidth / width * 100))).rounded()
                    }
                    .onEnded { _ in
                        dragging = false
                        dragStartSplit = nil
                    }
            )
            .help("Drag to resize the timer and Spotify areas")
    }
}

struct FocusMode: View {
    @ObservedObject var store: Store
    @Binding var minutes: Double
    let musicEnabled: Bool
    let windowActive: Bool
    let isDemo: Bool
    @AppStorage("spotifyPosition") private var spotifyPosition = "bottom"
    @AppStorage("spotifySplit") private var spotifySplit = 50.0
    @AppStorage("spotifyCenterLyrics") private var spotifyCenterLyrics = false

    private var activeSession: Session? {
        guard store.running else { return nil }
        return store.sessions.first { $0.actualEnd == nil }
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    if musicEnabled {
                        splitLayout(width: geometry.size.width, height: geometry.size.height)
                    } else {
                        timerSection(diameter: min(324, max(208, geometry.size.height * 0.46)))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .padding(.top, 8)
                    }
                }
                .padding(.horizontal, 22)
                .frame(maxWidth: .infinity)
                .frame(minHeight: geometry.size.height)
            }
        }
    }

    @ViewBuilder private func splitLayout(width: CGFloat, height: CGFloat) -> some View {
        // Horizontal padding is applied by the parent, so pane math must use the inset width.
        let available = max(0, width - 44)
        if spotifyPosition == "bottom" {
            VStack(spacing: 12) {
                Spacer(minLength: 4)
                timerSection(diameter: min(280, max(208, height * 0.34)))
                    .frame(maxWidth: .infinity)
                Spacer(minLength: 8)
                spotifyPanel(width: min(760, available), lyricsPlacement: .below)
                    .frame(maxWidth: min(760, available))
                    .frame(minHeight: 180)
            }
            .frame(maxWidth: .infinity)
            .frame(height: height - 16)
        } else if spotifyPosition == "center" {
            let sideLyrics = spotifyCenterLyrics
            let panelWidth = min(sideLyrics ? 920 : 660, max(280, available))
            VStack(spacing: 12) {
                Spacer(minLength: 4)
                timerSection(diameter: min(300, max(208, height * 0.38)))
                    .frame(maxWidth: .infinity)
                Spacer(minLength: 8)
                spotifyPanel(
                    width: panelWidth,
                    lyricsPlacement: sideLyrics ? .trailing : .below
                )
                .frame(maxWidth: panelWidth)
            }
            .frame(maxWidth: .infinity)
            .frame(height: height - 16)
        } else {
            let widths = Self.sidePaneWidths(total: available, split: spotifySplit)
            HStack(spacing: 0) {
                if spotifyPosition == "left" {
                    spotifyPanel(width: widths.spotify, lyricsPlacement: .below)
                    splitDivider(width: available, timerIsLeft: false)
                    timerSection(diameter: min(300, max(208, height * 0.42)))
                        .frame(width: widths.timer)
                } else {
                    timerSection(diameter: min(300, max(208, height * 0.42)))
                        .frame(width: widths.timer)
                    splitDivider(width: available, timerIsLeft: true)
                    spotifyPanel(width: widths.spotify, lyricsPlacement: .below)
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .frame(height: height - 16)
        }
    }

    private func spotifyPanel(width: CGFloat, lyricsPlacement: SpotifyLyricsPlacement) -> some View {
        SpotifyPanel(active: windowActive, isDemo: isDemo, lyricsPlacement: lyricsPlacement)
            .frame(width: max(0, width), alignment: .topLeading)
            .frame(maxHeight: heightLimit)
            .clipped()
    }

    /// Keeps timer + divider + Spotify inside `total` without overflowing when the window is narrow.
    static func sidePaneWidths(total: CGFloat, split: Double, divider: CGFloat = 12, minPane: CGFloat = 260) -> (timer: CGFloat, spotify: CGFloat) {
        let usable = max(0, total - divider)
        guard usable > 0 else { return (0, 0) }
        var timer = usable * split / 100
        if usable >= minPane * 2 {
            timer = min(max(minPane, timer), usable - minPane)
        }
        return (timer.rounded(.down), (usable - timer).rounded(.down))
    }

    private var heightLimit: CGFloat { 560 }

    private func splitDivider(width: CGFloat, timerIsLeft: Bool) -> some View {
        FocusSplitDivider(width: width, timerIsLeft: timerIsLeft, split: $spotifySplit)
    }

    private func timerSection(diameter: CGFloat) -> some View {
        VStack(spacing: 12) {
            if let session = activeSession {
                TimelineView(.animation(minimumInterval: 1, paused: !windowActive)) { context in
                    FocusDial(session: session, minutes: $minutes, now: context.date, diameter: diameter,
                              groupName: session.name, groupColor: store.displayColor(session.name))
                }
                SessionGroupButton(store: store, session: session)
                    .frame(maxWidth: 380)
            } else {
                FocusDial(session: nil, minutes: $minutes, now: .now, diameter: diameter,
                          groupName: nil, groupColor: .secondary)
                BlockStartControls(store: store, minutes: $minutes, disabled: isDemo || store.running)
            }
            if let error = store.readError {
                Text(error).foregroundStyle(.red).font(.callout).multilineTextAlignment(.center)
            }
        }
    }
}

struct FocusDial: View {
    let session: Session?
    @Binding var minutes: Double
    let now: Date
    let diameter: CGFloat
    let groupName: String?
    let groupColor: Color

    @State private var editing = false
    @State private var draft = ""
    @FocusState private var fieldFocused: Bool

    private var remaining: TimeInterval { session.map { max(0, $0.plannedEnd.timeIntervalSince(now)) } ?? minutes * 60 }
    private var fraction: Double {
        guard let session else { return 1 }
        return min(1, remaining / max(1, session.plannedEnd.timeIntervalSince(session.start)))
    }
    private var accent: Color {
        guard session != nil else { return .accentColor }
        if remaining <= 60 { return .red }
        if remaining <= 300 { return .orange }
        return .accentColor
    }
    private var time: String {
        let text = countdownText(remaining)
        return text.hasPrefix("00:") ? String(text.dropFirst(3)) : text
    }
    private var caption: String {
        guard session != nil else { return editing ? "Type minutes or mm:ss" : "Ready to focus" }
        let name = groupName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if name.isEmpty || name == "Focus session" { return "No group" }
        return name
    }

    var body: some View {
        ZStack {
            Circle().strokeBorder(Color.primary.opacity(0.10), lineWidth: 8)
            Circle().inset(by: 4)
                .trim(from: 0, to: fraction)
                .stroke(accent, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                .rotationEffect(.degrees(-90))
            VStack(spacing: 8) {
                if session == nil && editing {
                    TextField("35:00", text: $draft)
                        .font(.system(size: diameter * 0.245, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .multilineTextAlignment(.center)
                        .textFieldStyle(.plain)
                        .focused($fieldFocused)
                        .onSubmit { commitEdit(keepEditing: false) }
                        .onExitCommand { cancelEdit() }
                        .onChange(of: draft) { _ in applyDraftIfValid() }
                } else {
                    Text(time)
                        .font(.system(size: diameter * 0.245, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            guard session == nil else { return }
                            beginEdit()
                        }
                }
                HStack(spacing: 6) {
                    if session != nil {
                        Circle().fill(groupColor).frame(width: 7, height: 7)
                    }
                    Text(caption).font(.callout.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.horizontal, 28)
        }
        .frame(width: diameter, height: diameter)
        .onChange(of: fieldFocused) { focused in
            if editing && !focused { commitEdit(keepEditing: false) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(caption)
        .accessibilityValue(session == nil ? "\(Int(minutes)) minutes" : time + " remaining")
        .accessibilityAddTraits(session == nil ? .isButton : [])
        .accessibilityHint(session == nil ? "Double tap to edit duration" : "")
        .accessibilityAction {
            guard session == nil else { return }
            beginEdit()
        }
    }

    private func beginEdit() {
        draft = Self.editText(for: minutes)
        editing = true
        DispatchQueue.main.async { fieldFocused = true }
    }

    private func cancelEdit() {
        editing = false
        fieldFocused = false
        draft = ""
    }

    private func applyDraftIfValid() {
        guard let value = Self.parseMinutes(draft, allowPartial: true) else { return }
        if minutes != value { minutes = value }
    }

    private func commitEdit(keepEditing: Bool) {
        if let value = Self.parseMinutes(draft, allowPartial: false) {
            minutes = value
        }
        if !keepEditing { cancelEdit() }
    }

    static func editText(for minutes: Double) -> String {
        let total = max(0, Int(minutes.rounded()))
        let hours = total / 60
        let mins = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:00", hours, mins)
        }
        return String(format: "%d:00", mins)
    }

    static func parseMinutes(_ text: String, allowPartial: Bool = false) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        let compact = trimmed.replacingOccurrences(of: " ", with: "")

        // Support "90m", "1h", "1h30", "1h30m".
        let value: Double
        if compact.contains("h") {
            guard let hIndex = compact.firstIndex(of: "h"),
                  let hours = Double(compact[..<hIndex]) else { return nil }
            var rest = String(compact[compact.index(after: hIndex)...])
            if rest.hasSuffix("m") { rest.removeLast() }
            let mins = rest.isEmpty ? 0 : Double(rest)
            guard let mins else { return nil }
            value = hours * 60 + mins
        } else if compact.contains(":") {
            let parts = compact.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            let numbers = parts.compactMap(Double.init)
            guard numbers.count == parts.count, !numbers.isEmpty else { return nil }
            switch numbers.count {
            case 2:
                // mm:ss as shown on the dial for durations under an hour
                guard numbers[1] >= 0, numbers[1] < 60 else { return nil }
                value = numbers[0] + numbers[1] / 60
            case 3:
                // hh:mm:ss
                guard numbers[1] >= 0, numbers[1] < 60, numbers[2] >= 0, numbers[2] < 60 else { return nil }
                value = numbers[0] * 60 + numbers[1] + numbers[2] / 60
            default:
                return nil
            }
        } else {
            var numeric = compact
            if numeric.hasSuffix("m") { numeric.removeLast() }
            guard let parsed = Double(numeric) else { return nil }
            value = parsed
        }

        let rounded = value.rounded()
        if allowPartial {
            guard rounded >= Double(minBlockMinutes), rounded <= Double(maxBlockMinutes) else { return nil }
            return rounded
        }
        return BlockStartControls.clamp(value)
    }
}
