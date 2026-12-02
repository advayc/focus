import AppKit
import SwiftUI

/// A non-activating shield keeps the blocked app open while intercepting its input.
@MainActor final class BlockedAppOverlay {
    static let shared = BlockedAppOverlay()
    private var panels: [CGWindowID: NSPanel] = [:]
    private var displayedPID: pid_t?
    private var trackingTimer: Timer?
    weak var store: Store?

    func refresh() {
        guard let app = NSWorkspace.shared.frontmostApplication, FocusBlock.isBlocked(app) else {
            hide()
            return
        }
        if displayedPID != app.processIdentifier {
            hide()
            displayedPID = app.processIdentifier
        }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
        var visible = Set<CGWindowID>()
        for window in windows {
            guard let owner = window[kCGWindowOwnerPID as String] as? Int, owner == Int(app.processIdentifier),
                  let layer = window[kCGWindowLayer as String] as? Int, layer == 0,
                  let number = window[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary), rect.width >= 100, rect.height >= 80 else { continue }
            let frame = NSRect(x: rect.minX, y: primaryTop - rect.maxY, width: rect.width, height: rect.height)
            visible.insert(number)
            if let panel = panels[number] {
                if panel.frame != frame { panel.setFrame(frame, display: true) }
            } else {
                let panel = makePanel(frame: frame, app: app)
                panels[number] = panel
                panel.orderFrontRegardless()
                panel.makeKey()
            }
        }
        for id in Array(panels.keys) where !visible.contains(id) {
            panels.removeValue(forKey: id)?.orderOut(nil)
        }
        if trackingTimer == nil {
            let timer = Timer(timeInterval: 0.25, repeats: true) { _ in
                Task { @MainActor in BlockedAppOverlay.shared.refresh() }
            }
            RunLoop.main.add(timer, forMode: .common)
            trackingTimer = timer
        }
    }

    private func makePanel(frame: NSRect, app: NSRunningApplication) -> NSPanel {
        let panel = ShieldPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        let blur = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
        blur.blendingMode = .behindWindow
        blur.material = .fullScreenUI
        blur.state = .active
        let content = NSHostingView(rootView: BlockedAppMessage(name: app.localizedName ?? "This app", icon: app.icon, store: store))
        content.translatesAutoresizingMaskIntoConstraints = false
        blur.addSubview(content)
        NSLayoutConstraint.activate([content.leadingAnchor.constraint(equalTo: blur.leadingAnchor), content.trailingAnchor.constraint(equalTo: blur.trailingAnchor), content.topAnchor.constraint(equalTo: blur.topAnchor), content.bottomAnchor.constraint(equalTo: blur.bottomAnchor)])
        panel.contentView = blur
        return panel
    }

    private func hide() {
        trackingTimer?.invalidate()
        trackingTimer = nil
        panels.values.forEach { $0.orderOut(nil) }
        panels.removeAll()
        displayedPID = nil
    }
}

private struct BlockedAppMessage: View {
    let name: String
    let icon: NSImage?
    let store: Store?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let session = store?.sessions.first { $0.actualEnd == nil }
            VStack(spacing: 8) {
                if let icon { Image(nsImage: icon).resizable().interpolation(.high).frame(width: 64, height: 64) }
                Text("This app is blocked").font(.system(size: 21, weight: .semibold))
                if let session {
                    Text("\(countdownText(session.plannedEnd.timeIntervalSince(context.date))) remaining")
                        .font(.system(size: 15, weight: .medium, design: .rounded)).monospacedDigit()
                    Text(session.name == "Focus session" ? "No topic" : session.name)
                        .font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                }
                Text("Switch to another app to continue.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).padding(.top, 4)
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.opacity(0.20))
            .accessibilityElement(children: .combine)
        }
    }
}

private final class ShieldPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}
