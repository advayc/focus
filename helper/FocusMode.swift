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
                    set: { minutes = (max(Double(minBlockMinutes), min(Double(maxBlockMinutes), $0)) / 5).rounded() * 5 }
                ),
                in: Double(minBlockMinutes)...Double(maxBlockMinutes)
            )
            .accessibilityLabel("Block length")
            .accessibilityValue("\(Int(minutes)) minutes")
            Button(store.startingBlock ? "Starting…" : "Start Block") {
                store.startBlock(minutes: Int(minutes))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        }
        .frame(maxWidth: 340)
        .disabled(store.startingBlock || disabled)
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
        if spotifyPosition == "bottom" {
            VStack(spacing: 16) {
                timerSection(diameter: min(280, max(208, height * 0.34)))
                    .frame(maxWidth: .infinity)
                spotifyPanel(width: min(760, width - 44))
                    .frame(maxWidth: 760)
                    .frame(minHeight: 180)
            }
            .frame(height: height - 16)
        } else if spotifyPosition == "center" {
            VStack(spacing: max(28, height * 0.06)) {
                timerSection(diameter: min(324, max(208, height * 0.42)))
                    .frame(maxWidth: .infinity)
                spotifyPanel(width: min(660, width - 44))
                    .frame(maxWidth: 660)
            }
            .frame(height: height - 16)
        } else {
            let timerWidth = max(300, (width - 8) * spotifySplit / 100)
            let spotifyWidth = max(300, width - 8 - timerWidth)
            HStack(spacing: 0) {
                if spotifyPosition == "left" {
                    spotifyPanel(width: spotifyWidth)
                    splitDivider(width: width, timerIsLeft: false)
                    timerSection(diameter: min(300, max(208, height * 0.42)))
                        .frame(width: timerWidth)
                        .frame(maxWidth: .infinity)
                } else {
                    timerSection(diameter: min(300, max(208, height * 0.42)))
                        .frame(width: timerWidth)
                        .frame(maxWidth: .infinity)
                    splitDivider(width: width, timerIsLeft: true)
                    spotifyPanel(width: spotifyWidth)
                }
            }
            .frame(height: height - 16)
        }
    }

    private func spotifyPanel(width: CGFloat) -> some View {
        SpotifyPanel(active: windowActive, isDemo: isDemo)
            .frame(width: max(300, width))
            .frame(maxHeight: heightLimit)
    }

    private var heightLimit: CGFloat { 560 }

    private func splitDivider(width: CGFloat, timerIsLeft: Bool) -> some View {
        FocusSplitDivider(width: width, timerIsLeft: timerIsLeft, split: $spotifySplit)
    }

    private func timerSection(diameter: CGFloat) -> some View {
        VStack(spacing: 12) {
            if let session = activeSession {
                TimelineView(.animation(minimumInterval: 1, paused: !windowActive)) { context in
                    FocusDial(session: session, minutes: minutes, now: context.date, diameter: diameter,
                              groupName: session.name, groupColor: store.displayColor(session.name))
                }
                SessionGroupButton(store: store, session: session)
                    .frame(maxWidth: 380)
            } else {
                FocusDial(session: nil, minutes: minutes, now: .now, diameter: diameter,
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
    let minutes: Double
    let now: Date
    let diameter: CGFloat
    let groupName: String?
    let groupColor: Color

    private var remaining: TimeInterval { session.map { max(0, $0.plannedEnd.timeIntervalSince(now)) } ?? minutes * 60 }
    private var fraction: Double {
        guard let session else { return 0 }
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
        guard session != nil else { return "Ready to focus" }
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
                Text(time)
                    .font(.system(size: diameter * 0.245, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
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
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(caption)
        .accessibilityValue(session == nil ? "\(Int(minutes)) minutes" : time + " remaining")
    }
}
