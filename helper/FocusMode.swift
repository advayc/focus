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

struct FocusMode: View {
    @ObservedObject var store: Store
    @Binding var minutes: Double
    let musicEnabled: Bool
    let windowActive: Bool
    let isDemo: Bool

    private var activeSession: Session? {
        guard store.running else { return nil }
        return store.sessions.first { $0.actualEnd == nil }
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    timerSection(diameter: min(324, max(208, geometry.size.height * 0.46)))
                        .padding(.top, 8)
                    Spacer(minLength: max(56, geometry.size.height * 0.08))
                    if musicEnabled {
                        SpotifyPanel(active: windowActive, isDemo: isDemo)
                            .frame(maxWidth: 660)
                            .padding(.bottom, 28)
                    } else {
                        Spacer(minLength: 0)
                    }
                }
                .padding(.horizontal, 22)
                .frame(maxWidth: .infinity)
                .frame(minHeight: geometry.size.height)
            }
        }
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
