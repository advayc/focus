import AppKit
import SwiftUI

/// Screen-edge glow and confirmation HUD shown when a block or Pomodoro phase ends.
enum SessionFinish {
    private static let alarm = PomodoroAlarm()
    private static let state = FinishState()
    private static var panel: FinishPanel?
    private static var glowPanel: FinishGlowPanel?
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
        showGlow(on: screen)
        state.title = title
        state.appeared = true
        let panel = panel ?? FinishPanel(state: state)
        self.panel = panel
        panel.layoutHUD()
        panel.setFrame(hudFrame(in: screen.visibleFrame, size: panel.hudSize), display: true)
        state.appeared = false
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        DispatchQueue.main.async {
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

    private static func showGlow(on screen: NSScreen) {
        glowPanel?.orderOut(nil)
        let glow = FinishGlowPanel(frame: screen.frame)
        glowPanel = glow
        let reducedMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        glow.alphaValue = reducedMotion ? 0.45 : 0
        glow.orderFrontRegardless()
        if !reducedMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                glow.animator().alphaValue = 1
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak glow] in
            guard let glow, glowPanel === glow else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = reducedMotion ? 0 : 0.8
                glow.animator().alphaValue = 0
            } completionHandler: {
                glow.orderOut(nil)
                if glowPanel === glow { glowPanel = nil }
            }
        }
    }
}

private final class FinishGlowPanel: NSPanel {
    init(frame: NSRect) {
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        animationBehavior = .none
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        contentView = FinishGlowView(frame: NSRect(origin: .zero, size: frame.size))
        setFrame(frame, display: true)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class FinishGlowView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let green = NSColor(srgbRed: 0.18, green: 0.91, blue: 0.56, alpha: 1)
        guard let gradient = NSGradient(
            colors: [green.withAlphaComponent(0.62), green.withAlphaComponent(0.46),
                     green.withAlphaComponent(0.13), green.withAlphaComponent(0)],
            atLocations: [0, 0.28, 0.68, 1],
            colorSpace: .sRGB
        ) else { return }

        let glowWidth = min(bounds.width, bounds.height) * 0.12
        let oppositeX = bounds.maxX - glowWidth
        let oppositeY = bounds.maxY - glowWidth
        gradient.draw(in: NSRect(x: 0, y: 0, width: glowWidth, height: bounds.height), angle: 0)
        gradient.draw(in: NSRect(x: oppositeX, y: 0, width: glowWidth, height: bounds.height), angle: 180)
        gradient.draw(in: NSRect(x: 0, y: 0, width: bounds.width, height: glowWidth), angle: 90)
        gradient.draw(in: NSRect(x: 0, y: oppositeY, width: bounds.width, height: glowWidth), angle: 270)

        green.withAlphaComponent(0.34).setStroke()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 10, yRadius: 10).stroke()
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
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        hosting.sizingOptions = [.intrinsicContentSize]
        contentView = hosting
    }

    var hudSize: NSSize {
        let size = hosting.fittingSize
        return NSSize(width: max(180, size.width), height: max(52, size.height))
    }

    func layoutHUD() {
        hosting.invalidateIntrinsicContentSize()
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
