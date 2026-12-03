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

    /// The largest window also wins when an app reports a smaller, nested content frame.
    static func primary(_ frames: [(CGWindowID, NSRect)]) -> (CGWindowID, NSRect)? {
        frames.max {
            $0.1.width * $0.1.height < $1.1.width * $1.1.height
        }
    }
}

struct BlockedShake: GeometryEffect {
    var amount: CGFloat = 10
    var shakesPerUnit = 4
    var animatableData: CGFloat

    var offsetX: CGFloat {
        amount * sin(animatableData * .pi * CGFloat(shakesPerUnit))
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: offsetX, y: 0))
    }
}

enum BlockedAppChrome {
    static func showsGroupColor(for name: String) -> Bool {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !title.isEmpty && !sameGroup(title, "Focus session")
    }
}

enum BlockedAppFeedback {
    static let resourceName = "Blocked"
    static let fallbackPath = "/System/Library/Sounds/Tink.aiff"
    static let cooldown: TimeInterval = 0.85

    static var soundPath: String {
        Bundle.main.url(forResource: resourceName, withExtension: "wav")?.path ?? fallbackPath
    }

    static func shouldPlay(now: TimeInterval, last: TimeInterval, cooldown: TimeInterval = cooldown) -> Bool {
        now - last >= cooldown
    }

    @MainActor static func play() {
        let now = ProcessInfo.processInfo.systemUptime
        guard shouldPlay(now: now, last: lastPlayed) else { return }
        lastPlayed = now
        if sound == nil {
            sound = NSSound(contentsOfFile: soundPath, byReference: true)
        }
        sound?.stop()
        sound?.currentTime = 0
        sound?.play()
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
    }

    @MainActor private static var lastPlayed: TimeInterval = 0
    @MainActor private static var sound: NSSound?
}

@MainActor final class BlockedAppPulse: ObservableObject {
    @Published var denyCount = 0

    func deny() {
        denyCount += 1
        BlockedAppFeedback.play()
    }
}

/// Matches the largest window of the frontmost blocked app.
@MainActor final class BlockedAppOverlay {
    static let shared = BlockedAppOverlay()
    private var shield: (id: CGWindowID, panel: ShieldPanel)?
    private var trackingTimer: Timer?
    private var activationObserver: NSObjectProtocol?
    private var dragMonitor: Any?
    private var spaceObserver: NSObjectProtocol?
    private var displayObserver: NSObjectProtocol?
    private var blockedIdentifiers = Set<String>()
    private var blockEnd: Date?
    private var trackedPID: pid_t?
    private var lastScan: TimeInterval = -.infinity
    private var followUntil: TimeInterval = 0
    private var waitForWindowUntil: TimeInterval = 0
    weak var store: Store?

    func configure(identifiers: Set<String>, end: Date?) {
        blockedIdentifiers = identifiers
        blockEnd = end
        let workspace = NSWorkspace.shared.notificationCenter
        if identifiers.isEmpty {
            if let activationObserver { workspace.removeObserver(activationObserver) }
            activationObserver = nil
            hide()
        } else {
            if activationObserver == nil {
                activationObserver = workspace.addObserver(
                    forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refresh(activation: true) }
                }
            }
            refresh()
        }
    }

    private func refresh(activation: Bool = false) {
        guard let store, blockEnd.map({ $0 > .now }) ?? true,
              let app = NSWorkspace.shared.frontmostApplication,
              let identifier = app.bundleIdentifier?.lowercased(),
              blockedIdentifiers.contains(identifier) else {
            hide()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if trackedPID != app.processIdentifier {
            followUntil = 0
            waitForWindowUntil = now + 0.5
        }
        trackedPID = app.processIdentifier
        lastScan = now
        let pid = Int(app.processIdentifier)
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let screenScales = NSScreen.screens.map { (frame: $0.frame, scale: $0.backingScaleFactor) }
        let screenFrames = screenScales.map(\.frame)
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
        if let primary = OverlayGeometry.primary(candidates) {
            let radius = OverlayGeometry.cornerRadius(for: primary.1, screens: screenFrames)
            if let shield, shield.id == primary.0 {
                shield.panel.apply(frame: primary.1, radius: radius)
                if activation { shield.panel.pulse.deny() }
            } else {
                let panel = ShieldPanel.make(frame: primary.1, radius: radius, app: app, store: store)
                panel.orderFrontRegardless()
                shield?.panel.orderOut(nil)
                shield = (primary.0, panel)
            }
        } else {
            removeShield()
        }
        startTracking()
    }

    private func startTracking() {
        trackingTimer?.invalidate()
        // Follow a move or an app with a window still opening. Otherwise a sparse check
        // catches keyboard-driven and programmatic changes without Accessibility access.
        let now = ProcessInfo.processInfo.systemUptime
        let following = now < followUntil || (shield == nil && now < waitForWindowUntil)
        let interval = following ? FocusIdle.overlayFollowInterval : FocusIdle.overlayIdleInterval
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        timer.tolerance = min(0.6, interval * 0.25)
        RunLoop.main.add(timer, forMode: .common)
        trackingTimer = timer
        if dragMonitor == nil {
            dragMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseDown, .leftMouseUp]) { [weak self] event in
                let dragged = event.type == .leftMouseDragged
                MainActor.assumeIsolated { self?.windowInteraction(coalesce: dragged) }
            }
        }
        if spaceObserver == nil {
            spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.windowInteraction() }
            }
        }
        if displayObserver == nil {
            displayObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.windowInteraction() }
            }
        }
    }

    private func windowInteraction(coalesce: Bool = false) {
        guard trackedPID != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        followUntil = now + 0.5
        guard !coalesce || now - lastScan >= FocusIdle.overlayFollowInterval else { return }
        refresh()
    }

    private func hide() {
        trackedPID = nil
        trackingTimer?.invalidate()
        trackingTimer = nil
        if let dragMonitor {
            NSEvent.removeMonitor(dragMonitor)
            self.dragMonitor = nil
        }
        if let spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver)
            self.spaceObserver = nil
        }
        if let displayObserver {
            NotificationCenter.default.removeObserver(displayObserver)
            self.displayObserver = nil
        }
        removeShield()
    }

    private func removeShield() {
        shield?.panel.orderOut(nil)
        shield = nil
    }
}

private final class ShieldPanel: NSPanel {
    private let backdrop = ShieldBackdrop()
    let pulse = BlockedAppPulse()

    static func make(frame: NSRect, radius: CGFloat, app: NSRunningApplication, store: Store) -> ShieldPanel {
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
        let pulse = panel.pulse
        let content = ShieldHostingView(rootView: BlockedAppMessage(name: app.localizedName ?? "This app", icon: app.icon, store: store, pulse: pulse))
        content.onClick = { pulse.deny() }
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

private final class ShieldHostingView<Content: View>: NSHostingView<Content> {
    var onClick: (() -> Void)?

    required init(rootView: Content) {
        super.init(rootView: rootView)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) { nil }

    override var isOpaque: Bool { false }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }
}

private final class ShieldBackdrop: NSView {
    var cornerRadius: CGFloat = 10 {
        didSet { applyChrome() }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        // A static backing avoids continuously sampling and blurring the covered app.
        layer?.backgroundColor = NSColor(srgbRed: 0.13, green: 0.13, blue: 0.15, alpha: 1).cgColor
        applyChrome()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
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

private struct ShieldCountdown: NSViewRepresentable {
    let end: Date
    let compact: Bool

    func makeNSView(context: Context) -> ShieldCountdownField {
        ShieldCountdownField(labelWithString: "")
    }

    func updateNSView(_ field: ShieldCountdownField, context: Context) {
        field.configure(end: end, compact: compact)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ShieldCountdownField, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }
}

// Update a single native label each second without invalidating the shield's SwiftUI tree.
private final class ShieldCountdownField: NSTextField {
    private var deadline: Date?
    private var compact = false
    private var timer: Timer?
    private var digits = ""
    private var digitsStyle: [NSAttributedString.Key: Any] = [:]
    private var suffix = NSAttributedString(string: "")

    func configure(end: Date, compact: Bool) {
        guard end != deadline || compact != self.compact else { return }
        deadline = end
        self.compact = compact
        digitsStyle = [.font: NSFont.monospacedDigitSystemFont(ofSize: compact ? 18 : 22, weight: .medium),
                       .foregroundColor: NSColor.white]
        suffix = NSAttributedString(string: "  remaining",
                                    attributes: [.font: NSFont.systemFont(ofSize: compact ? 11 : 12, weight: .medium),
                                                 .foregroundColor: NSColor.white.withAlphaComponent(0.46)])
        digits = ""
        restartClock()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        restartClock()
    }

    private func restartClock() {
        timer?.invalidate()
        timer = nil
        updateTime()
        guard window != nil, let deadline else { return }
        let now = Date()
        let remaining = deadline.timeIntervalSince(now)
        guard remaining > 0 else { return }
        let delay = max(0.01, remaining - ceil(remaining) + 1)
        let timer = Timer(fire: now.addingTimeInterval(delay), interval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateTime() }
        }
        timer.tolerance = 0.12
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func updateTime() {
        guard let deadline else { return }
        let remaining = deadline.timeIntervalSinceNow
        let text = countdownText(remaining)
        if text != digits {
            digits = text
            let value = NSMutableAttributedString(string: text, attributes: digitsStyle)
            value.append(suffix)
            attributedStringValue = value
        }
        if remaining <= 0 {
            timer?.invalidate()
            timer = nil
        }
    }

    deinit { timer?.invalidate() }
}

private struct BlockedAppMessage: View {
    let name: String
    let icon: NSImage?
    @ObservedObject var store: Store
    @ObservedObject var pulse: BlockedAppPulse
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false
    @State private var shakes = 0
    @State private var flash = 0.0

    var body: some View {
        let session = store.sessions.first { $0.actualEnd == nil }
        let accent = groupAccent(for: session)
        GeometryReader { geo in
            let compact = geo.size.width < 340 || geo.size.height < 260
            ZStack {
                if let accent {
                    RadialGradient(
                        colors: [accent.opacity(0.34), accent.opacity(0.1), .clear],
                        center: .center,
                        startRadius: 8,
                        endRadius: compact ? 150 : 230
                    )
                }
                content(session: session, compact: compact, accent: accent)
                    .scaleEffect(shown ? 1 : 0.88)
                    .opacity(shown ? 1 : 0)
                    .modifier(BlockedShake(animatableData: CGFloat(shakes)))
                Color(red: 1, green: 0.27, blue: 0.22).opacity(flash)
            }
        }
        .foregroundStyle(.white)
        .background(Color.clear)
        .accessibilityElement(children: .combine)
        .onAppear {
            withAnimation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.68)) { shown = true }
            BlockedAppFeedback.play()
        }
        .onChange(of: pulse.denyCount) { _ in
            if !reduceMotion { withAnimation(.linear(duration: 0.4)) { shakes += 1 } }
            var snap = Transaction()
            snap.disablesAnimations = true
            withTransaction(snap) { flash = 0.26 }
            withAnimation(.easeOut(duration: 0.32)) { flash = 0 }
        }
    }

    private func groupAccent(for session: Session?) -> Color? {
        guard let session, BlockedAppChrome.showsGroupColor(for: session.name) else { return nil }
        return store.displayColor(session.name)
    }

    private func content(session: Session?, compact: Bool, accent: Color?) -> some View {
        VStack(spacing: compact ? 8 : 12) {
            if let icon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: compact ? 44 : 56, height: compact ? 44 : 56)
                    .clipShape(RoundedRectangle(cornerRadius: compact ? 10 : 14, style: .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: compact ? 9 : 11, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(compact ? 3 : 4)
                            .background(Circle().fill(Color.black.opacity(0.78)))
                            .offset(x: 5, y: 5)
                    }
            }
            Text("This app is blocked")
                .font(.system(size: compact ? 16 : 20, weight: .semibold))
            if let session {
                ShieldCountdown(end: session.plannedEnd, compact: compact)
                    .fixedSize()
                    .padding(.top, 2)
                HStack(spacing: 6) {
                    Circle()
                        .fill(accent ?? Color.white.opacity(0.35))
                        .frame(width: 7, height: 7)
                    Text(sameGroup(session.name, "Focus session") ? "Session in progress" : session.name)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(accent ?? Color.white.opacity(0.5))
                        .lineLimit(1)
                }
            }
            Text(name)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.5))
                .lineLimit(1)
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
