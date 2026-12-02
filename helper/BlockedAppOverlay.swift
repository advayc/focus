import AppKit
import SwiftUI

enum OverlayGeometry {
    static func cocoaFrame(fromQuartz rect: CGRect, primaryHeight: CGFloat) -> NSRect {
        NSRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    static func primaryHeight(from screens: [NSRect]) -> CGFloat {
        screens.first { $0.origin == .zero }?.maxY ?? screens.first?.maxY ?? 0
    }

    static func aligned(_ rect: NSRect, scale: CGFloat) -> NSRect {
        let scale = max(scale, 1)
        return NSRect(
            x: (rect.origin.x * scale).rounded() / scale,
            y: (rect.origin.y * scale).rounded() / scale,
            width: (rect.width * scale).rounded() / scale,
            height: (rect.height * scale).rounded() / scale
        )
    }

    static func cornerRadius(for frame: NSRect, screens: [NSRect]) -> CGFloat {
        let fullscreen = screens.contains {
            abs($0.minX - frame.minX) < 1.5 && abs($0.minY - frame.minY) < 1.5
                && abs($0.width - frame.width) < 1.5 && abs($0.height - frame.height) < 1.5
        }
        if fullscreen { return 0 }
        return ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 ? 16 : 10
    }

    static func scale(for frame: NSRect, screens: [(frame: NSRect, scale: CGFloat)]) -> CGFloat {
        screens.max { lhs, rhs in
            lhs.frame.intersection(frame).width * lhs.frame.intersection(frame).height
                < rhs.frame.intersection(frame).width * rhs.frame.intersection(frame).height
        }?.scale ?? 2
    }

    /// Keep the outer window when a process also reports an inner content frame.
    static func outermost(_ frames: [(CGWindowID, NSRect)]) -> Set<CGWindowID> {
        Set(frames.compactMap { candidate in
            let nested = frames.contains { other in
                other.0 != candidate.0
                    && other.1.insetBy(dx: -1, dy: -1).contains(candidate.1)
                    && other.1.width * other.1.height > candidate.1.width * candidate.1.height + 4
            }
            return nested ? nil : candidate.0
        })
    }

    /// One overlay: the largest remaining window of the frontmost blocked app.
    static func primary(_ frames: [(CGWindowID, NSRect)]) -> (CGWindowID, NSRect)? {
        let ids = outermost(frames)
        return frames.filter { ids.contains($0.0) }.max {
            $0.1.width * $0.1.height < $1.1.width * $1.1.height
        }
    }
}

/// A Raycast-style glass shield that matches the frontmost blocked window 1:1.
@MainActor final class BlockedAppOverlay {
    static let shared = BlockedAppOverlay()
    private var panels: [CGWindowID: ShieldPanel] = [:]
    private var trackingTimer: Timer?
    private var dragMonitor: Any?
    weak var store: Store?

    func refresh() {
        guard let app = NSWorkspace.shared.frontmostApplication, FocusBlock.isBlocked(app) else {
            hide()
            return
        }
        let pid = Int(app.processIdentifier)
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let screenFrames = NSScreen.screens.map(\.frame)
        let screenScales = NSScreen.screens.map { (frame: $0.frame, scale: $0.backingScaleFactor) }
        let primaryHeight = OverlayGeometry.primaryHeight(from: screenFrames)
        var candidates: [(id: CGWindowID, frame: NSRect)] = []
        for window in windows {
            guard let owner = window[kCGWindowOwnerPID as String] as? Int, owner == pid,
                  let layer = window[kCGWindowLayer as String] as? Int, layer == 0,
                  let number = window[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  rect.width >= 100, rect.height >= 80 else { continue }
            if let alpha = window[kCGWindowAlpha as String] as? CGFloat, alpha < 0.05 { continue }
            let raw = OverlayGeometry.cocoaFrame(fromQuartz: rect, primaryHeight: primaryHeight)
            let scale = OverlayGeometry.scale(for: raw, screens: screenScales)
            candidates.append((number, OverlayGeometry.aligned(raw, scale: scale)))
        }
        guard let primary = OverlayGeometry.primary(candidates) else {
            for id in Array(panels.keys) {
                panels.removeValue(forKey: id)?.orderOut(nil)
            }
            startTracking()
            return
        }
        let radius = OverlayGeometry.cornerRadius(for: primary.1, screens: screenFrames)
        if let panel = panels[primary.0] {
            panel.apply(frame: primary.1, radius: radius)
        } else {
            let panel = ShieldPanel.make(frame: primary.1, radius: radius, app: app, store: store)
            panels[primary.0] = panel
            panel.orderFrontRegardless()
        }
        for id in Array(panels.keys) where id != primary.0 {
            panels.removeValue(forKey: id)?.orderOut(nil)
        }
        startTracking()
    }

    private func startTracking() {
        if trackingTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { _ in
                Task { @MainActor in BlockedAppOverlay.shared.refresh() }
            }
            RunLoop.main.add(timer, forMode: .common)
            trackingTimer = timer
        }
        if dragMonitor == nil {
            dragMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseDown, .leftMouseUp]) { _ in
                Task { @MainActor in BlockedAppOverlay.shared.refresh() }
            }
        }
    }

    private func hide() {
        trackingTimer?.invalidate()
        trackingTimer = nil
        if let dragMonitor {
            NSEvent.removeMonitor(dragMonitor)
            self.dragMonitor = nil
        }
        panels.values.forEach { $0.orderOut(nil) }
        panels.removeAll()
    }
}

private final class ShieldPanel: NSPanel {
    private let backdrop = ShieldBackdrop()

    static func make(frame: NSRect, radius: CGFloat, app: NSRunningApplication, store: Store?) -> ShieldPanel {
        let panel = ShieldPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.isMovableByWindowBackground = false
        panel.ignoresMouseEvents = false
        panel.animationBehavior = .none
        panel.becomesKeyOnlyIfNeeded = true
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.level = .floating
        panel.collectionBehavior = [.fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.backdrop.frame = NSRect(origin: .zero, size: frame.size)
        panel.backdrop.autoresizingMask = [.width, .height]
        panel.backdrop.cornerRadius = radius
        let content = GlassHostingView(rootView: BlockedAppMessage(name: app.localizedName ?? "This app", icon: app.icon, store: store))
        content.translatesAutoresizingMaskIntoConstraints = false
        panel.backdrop.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: panel.backdrop.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: panel.backdrop.trailingAnchor),
            content.topAnchor.constraint(equalTo: panel.backdrop.topAnchor),
            content.bottomAnchor.constraint(equalTo: panel.backdrop.bottomAnchor),
        ])
        panel.contentView = panel.backdrop
        panel.setFrame(frame, display: true)
        return panel
    }

    func apply(frame: NSRect, radius: CGFloat) {
        if backdrop.cornerRadius != radius { backdrop.cornerRadius = radius }
        if self.frame != frame {
            setFrame(frame, display: true, animate: false)
        }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

private final class GlassHostingView<Content: View>: NSHostingView<Content> {
    required init(rootView: Content) {
        super.init(rootView: rootView)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) { nil }

    override var isOpaque: Bool { false }
}

private final class ShieldBackdrop: NSVisualEffectView {
    var cornerRadius: CGFloat = 10 {
        didSet { applyChrome() }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        blendingMode = .behindWindow
        material = .hudWindow
        state = .active
        wantsLayer = true
        applyChrome()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyChrome()
    }

    override func updateLayer() {
        super.updateLayer()
        applyChrome()
    }

    private func applyChrome() {
        guard let layer else { return }
        layer.cornerRadius = cornerRadius
        layer.cornerCurve = .continuous
        layer.masksToBounds = true
        layer.borderWidth = cornerRadius == 0 ? 0 : 1
        layer.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
    }
}

private struct BlockedAppMessage: View {
    let name: String
    let icon: NSImage?
    let store: Store?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let session = store?.sessions.first { $0.actualEnd == nil }
            GeometryReader { geo in
                let compact = geo.size.width < 340 || geo.size.height < 260
                ZStack {
                    Color.black.opacity(0.18)
                    content(session: session, now: context.date, compact: compact)
                }
            }
            .foregroundStyle(.white)
            .background(Color.clear)
            .accessibilityElement(children: .combine)
        }
    }

    private func content(session: Session?, now: Date, compact: Bool) -> some View {
        VStack(spacing: compact ? 8 : 12) {
            if let icon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: compact ? 44 : 56, height: compact ? 44 : 56)
                    .clipShape(RoundedRectangle(cornerRadius: compact ? 10 : 14, style: .continuous))
            }
            Text("This app is blocked")
                .font(.system(size: compact ? 16 : 20, weight: .semibold))
            Text(name)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.58))
                .lineLimit(1)
            if let session {
                Text(countdownText(session.plannedEnd.timeIntervalSince(now)))
                    .font(.system(size: compact ? 18 : 22, weight: .medium).monospacedDigit())
                    .padding(.top, 2)
                Text(session.name == "Focus session" ? "Session in progress" : session.name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.5))
                    .lineLimit(1)
            }
            if !compact {
                Text("Switch to another app to continue")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.white.opacity(0.38))
                    .padding(.top, 2)
            }
        }
        .multilineTextAlignment(.center)
        .padding(compact ? 16 : 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
