import AppKit
import SwiftUI

/// Raycast-style confirmation HUD shown when a block or Pomodoro phase ends.
enum SessionFinish {
    private static let alarm = PomodoroAlarm()
    private static let state = FinishState()
    private static var panel: FinishPanel?
    private static var hideWork: DispatchWorkItem?

    static func hudTitle(sessionName: String) -> String {
        let name = sessionName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty || sameGroup(name, "Focus session") { return "Session finished" }
        return "\(name) finished"
    }

    static func hudFrame(in visible: NSRect, size: NSSize, lift: CGFloat = 72) -> NSRect {
        NSRect(
            x: visible.midX - size.width / 2,
            y: visible.minY + lift,
            width: size.width,
            height: size.height
        )
    }

    static func playSound() {
        alarm.play()
    }

    static func announce(title: String, playSound: Bool) {
        if playSound { alarm.play() }
        showHUD(title: title)
    }

    static func showHUD(title: String) {
        hideWork?.cancel()
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screen else { return }
        state.title = title
        state.appeared = false
        let panel = panel ?? FinishPanel(state: state)
        self.panel = panel
        panel.layoutHUD()
        panel.setFrame(hudFrame(in: screen.visibleFrame, size: panel.hudSize), display: true)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        DispatchQueue.main.async {
            panel.layoutHUD()
            panel.setFrame(hudFrame(in: screen.visibleFrame, size: panel.hudSize), display: true)
            withAnimation(.spring(response: 0.32, dampingFraction: 0.72)) {
                state.appeared = true
            }
        }
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
        let work = DispatchWorkItem {
            withAnimation(.easeIn(duration: 0.22)) { state.appeared = false }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) {
                guard !state.appeared else { return }
                panel.orderOut(nil)
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.1, execute: work)
    }
}

private final class FinishState: ObservableObject {
    @Published var title = "Session finished"
    @Published var appeared = false
}

private struct SessionFinishHUDView: View {
    @ObservedObject var state: FinishState

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(Color(red: 0.32, green: 0.86, blue: 0.48))
                .shadow(color: Color(red: 0.32, green: 0.86, blue: 0.48).opacity(0.7), radius: 8)
            Text(state.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(.ultraThinMaterial)
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.black.opacity(0.48))
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color(red: 0.32, green: 0.86, blue: 0.48).opacity(0.42), lineWidth: 1)
            }
        )
        .shadow(color: Color(red: 0.18, green: 0.72, blue: 0.36).opacity(0.4), radius: 18, y: 4)
        .padding(20)
        .scaleEffect(state.appeared ? 1 : 0.86)
        .opacity(state.appeared ? 1 : 0)
        .fixedSize()
    }
}

private final class FinishPanel: NSPanel {
    private let hosting: NSHostingView<SessionFinishHUDView>

    init(state: FinishState) {
        hosting = NSHostingView(rootView: SessionFinishHUDView(state: state))
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 180, height: 44),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isMovable = false
        ignoresMouseEvents = true
        animationBehavior = .none
        becomesKeyOnlyIfNeeded = true
        appearance = NSAppearance(named: .darkAqua)
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle, .stationary]
        hosting.sizingOptions = [.intrinsicContentSize]
        contentView = hosting
    }

    var hudSize: NSSize {
        let size = hosting.fittingSize
        return NSSize(width: max(1, size.width), height: max(1, size.height))
    }

    func layoutHUD() {
        hosting.invalidateIntrinsicContentSize()
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
