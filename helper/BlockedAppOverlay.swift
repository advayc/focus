import AppKit
import Combine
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

    /// Mission Control and App Exposé put a Dock window one point above the screen.
    /// Window frames reported while that window is up are the overview tiles, not the app.
    static func overviewActive(_ windows: [[String: Any]]) -> Bool {
        windows.contains { window in
            guard (window[kCGWindowOwnerName as String] as? String) == "Dock" else { return false }
            if (window[kCGWindowName as String] as? String) == "Mission Control" { return true }
            guard let bounds = window[kCGWindowBounds as String] as? [String: Any] else { return false }
            return (bounds["Y"] as? NSNumber)?.doubleValue == -1
        }
    }

    /// A sudden shrink on both axes is an overview tile, not someone resizing the window.
    static func overviewFrame(_ frame: NSRect, comparedTo previous: NSRect) -> Bool {
        let previousArea = previous.width * previous.height
        guard previousArea > 10_000 else { return false }
        let area = frame.width * frame.height
        return area < previousArea * 0.62
            && frame.width < previous.width * 0.8
            && frame.height < previous.height * 0.8
    }

    static func frameDrifted(_ frame: NSRect, from good: NSRect) -> Bool {
        abs(frame.origin.x - good.origin.x) > 6 || abs(frame.origin.y - good.origin.y) > 6
            || abs(frame.width - good.width) > 6 || abs(frame.height - good.height) > 6
    }
}

enum BlockedAppChrome {
    /// The horizontal offset of the deny shake at `progress` (0...1).
    static func shakeOffset(amount: CGFloat = 10, shakes: Int = 4, progress: CGFloat) -> CGFloat {
        amount * sin(progress * .pi * CGFloat(shakes))
    }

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
    private var fullScanAfter: TimeInterval = 0
    private var idleInterval = FocusIdle.overlayIdleInterval
    private var lastCovered: (id: CGWindowID, frame: NSRect)?
    private var dragging = false
    /// Ignore window frames until this time. Mission Control rewrites them while it is open.
    private var overviewUntil: TimeInterval = 0
    private var suspending = false
    /// The last frame we chose. A system move away from it means the overview grabbed the panel.
    private var placedFrame: NSRect?
    private let overviewWatch = OverviewWatch()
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
        let pidChanged = trackedPID != app.processIdentifier
        trackedPID = app.processIdentifier
        lastScan = now
        let pid = Int(app.processIdentifier)
        // Dragging and the idle check only need the window already covered. A full
        // on-screen list is the expensive call, so it runs when the front app changes
        // or every few seconds to notice a newly opened window.
        let windows: [[String: Any]]
        // The overview check has to see the Dock window, so a single-window lookup is not enough.
        // Desktop elements stay in the list: excluding them also hides the Mission Control window.
        let scannedAll: Bool
        if !activation && !pidChanged, now >= overviewUntil, now < fullScanAfter, let shield,
           let listed = CGWindowListCreateDescriptionFromArray([shield.id] as CFArray) as? [[String: Any]],
           (listed.first?[kCGWindowOwnerPID as String] as? Int) == pid {
            scannedAll = false
            windows = listed
        } else {
            scannedAll = true
            fullScanAfter = now + 12
            windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        }
        if OverlayGeometry.overviewActive(windows) || now < overviewUntil {
            suspendForOverview(now: now, active: OverlayGeometry.overviewActive(windows))
            return
        }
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
            if let placedFrame, OverlayGeometry.overviewFrame(primary.1, comparedTo: placedFrame),
               !scannedAll || OverlayGeometry.overviewActive(windows) {
                // A fast lookup cannot tell a real resize from an overview tile.
                suspendForOverview(now: now, active: true)
                return
            }
            if let shield, shield.id == primary.0 {
                shield.panel.apply(frame: primary.1, radius: radius)
                placedFrame = primary.1
                if !shield.panel.isVisible { shield.panel.orderFrontRegardless() }
                if activation { shield.panel.deny() }
            } else if let shield, shield.panel.appPID == app.processIdentifier {
                // Another window of the same app. Move the shield instead of rebuilding it.
                shield.panel.apply(frame: primary.1, radius: radius)
                placedFrame = primary.1
                shield.panel.appear()
                if !shield.panel.isVisible { shield.panel.orderFrontRegardless() }
                self.shield = (primary.0, shield.panel)
            } else {
                let panel = shield?.panel ?? ShieldPanel.make(store: store)
                watchPanel(panel)
                panel.show(app: app, frame: primary.1, radius: radius)
                placedFrame = primary.1
                panel.orderFrontRegardless()
                shield = (primary.0, panel)
            }
        } else {
            removeShield()
        }
        // Back off while the covered window stays put. Any change, activation or
        // interaction returns to the base interval.
        let covered = shield.map { (id: $0.id, frame: $0.panel.frame) }
        let unchanged = covered?.id == lastCovered?.id && covered?.frame == lastCovered?.frame
        if activation || pidChanged || !unchanged || now < followUntil {
            idleInterval = FocusIdle.overlayIdleInterval
        } else {
            idleInterval = FocusIdle.nextOverlayIdleInterval(after: idleInterval)
        }
        lastCovered = covered
        startTracking()
    }

    private func startTracking() {
        trackingTimer?.invalidate()
        // Follow a move or an app with a window still opening. Otherwise a sparse check
        // catches keyboard-driven and programmatic changes without Accessibility access.
        let now = ProcessInfo.processInfo.systemUptime
        let following = now < followUntil || (shield == nil && now < waitForWindowUntil)
        let interval = following ? FocusIdle.overlayFollowInterval : idleInterval
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        timer.tolerance = min(1.5, interval * 0.25)
        RunLoop.main.add(timer, forMode: .common)
        trackingTimer = timer
        if overviewWatch.onSignal == nil {
            overviewWatch.onSignal = { [weak self] in self?.suspendForOverview(now: ProcessInfo.processInfo.systemUptime, active: true) }
            overviewWatch.start()
        }
        if dragMonitor == nil {
            dragMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseDown, .leftMouseUp]) { [weak self] event in
                let type = event.type
                MainActor.assumeIsolated { self?.mouseEvent(type) }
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

    /// Clicks on the shield itself go to the panel, so global events here are clicks
    /// elsewhere. Only a press on the covered window's edge, where its resize handles sit,
    /// can move it. Presses anywhere else are ignored.
    private func mouseEvent(_ type: NSEvent.EventType) {
        switch type {
        case .leftMouseDown:
            let edge = shield.map { $0.panel.frame.insetBy(dx: -FocusIdle.overlayEdgeMargin, dy: -FocusIdle.overlayEdgeMargin) }
            dragging = edge?.contains(NSEvent.mouseLocation) ?? (shield == nil && trackedPID != nil)
            if dragging { windowInteraction() }
        case .leftMouseDragged:
            if dragging { windowInteraction(coalesce: true) }
        case .leftMouseUp:
            if dragging {
                dragging = false
                windowInteraction()
            }
        default:
            break
        }
    }

    /// Hide the shield for the overview, then keep checking until the real frames are back.
    private func suspendForOverview(now: TimeInterval, active: Bool) {
        guard !suspending else { return }
        suspending = true
        defer { suspending = false }
        if active { overviewUntil = max(overviewUntil, now + 0.5) }
        shield?.panel.orderOut(nil)
        followUntil = max(followUntil, now + 0.45)
        idleInterval = FocusIdle.overlayFollowInterval
        fullScanAfter = now
        startTracking()
    }

    private func watchPanel(_ panel: ShieldPanel) {
        guard panel.onExternalFrameChange == nil else { return }
        panel.watchExternalFrames()
        panel.onExternalFrameChange = { [weak self] frame in
            guard let self, let placed = self.placedFrame, OverlayGeometry.frameDrifted(frame, from: placed) else { return }
            self.suspendForOverview(now: ProcessInfo.processInfo.systemUptime, active: true)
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
        dragging = false
        lastCovered = nil
        placedFrame = nil
        overviewUntil = 0
        idleInterval = FocusIdle.overlayIdleInterval
        trackingTimer?.invalidate()
        trackingTimer = nil
        if let dragMonitor {
            NSEvent.removeMonitor(dragMonitor)
            self.dragMonitor = nil
        }
        overviewWatch.onSignal = nil
        overviewWatch.stop()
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

/// Mission Control posts these before it scales windows. Deliver immediately: Focus is a menu-bar app.
private final class OverviewWatch: NSObject {
    var onSignal: (@MainActor () -> Void)?
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        let center = DistributedNotificationCenter.default()
        for name in ["com.apple.expose.awake", "com.apple.expose.front.awake"] {
            center.addObserver(self, selector: #selector(signal), name: Notification.Name(name), object: nil, suspensionBehavior: .deliverImmediately)
        }
    }

    func stop() {
        guard started else { return }
        started = false
        DistributedNotificationCenter.default().removeObserver(self)
    }

    @objc private func signal() {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.onSignal?() }
        }
    }
}

private final class ShieldPanel: NSPanel {
    private let backdrop = ShieldBackdrop()
    private var message: ShieldMessageView!
    private(set) var appPID: pid_t = 0
    private var applyingFrame = false
    var onExternalFrameChange: ((NSRect) -> Void)?

    static func make(store: Store) -> ShieldPanel {
        let frame = NSRect(x: 0, y: 0, width: 400, height: 300)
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
        // Above normal windows so Mission Control does not take the shield as one of its tiles.
        panel.level = .statusBar
        panel.collectionBehavior = [.fullScreenAuxiliary, .transient, .ignoresCycle, .stationary]
        panel.backdrop.frame = NSRect(origin: .zero, size: frame.size)
        panel.backdrop.autoresizingMask = [.width, .height]
        let message = ShieldMessageView(store: store)
        message.frame = panel.backdrop.bounds
        message.autoresizingMask = [.width, .height]
        message.onClick = { [weak panel] in panel?.deny() }
        panel.backdrop.addSubview(message)
        panel.message = message
        panel.contentView = panel.backdrop
        return panel
    }

    /// Points the shield at `app` and plays the entrance.
    func show(app: NSRunningApplication, frame: NSRect, radius: CGFloat) {
        appPID = app.processIdentifier
        message.configure(name: app.localizedName ?? "This app", icon: app.icon)
        apply(frame: frame, radius: radius)
        appear()
    }

    func appear() {
        message.appear()
    }

    func deny() {
        BlockedAppFeedback.play()
        message.deny()
    }

    func apply(frame: NSRect, radius: CGFloat) {
        if backdrop.cornerRadius != radius { backdrop.cornerRadius = radius }
        guard self.frame != frame else { return }
        applyingFrame = true
        setFrame(frame, display: true, animate: false)
        // didMove can be delivered on the next turn. Hold the flag until that has run.
        DispatchQueue.main.async { [weak self] in self?.applyingFrame = false }
    }

    func watchExternalFrames() {
        let center = NotificationCenter.default
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            center.addObserver(forName: name, object: self, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.applyingFrame else { return }
                    self.onExternalFrameChange?(self.frame)
                }
            }
        }
    }

    override func orderOut(_ sender: Any?) {
        message.stop()
        super.orderOut(sender)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// The shield's message, drawn with plain AppKit views and Core Animation. It avoids a
/// SwiftUI hosting view, which costs several megabytes for a mostly static label.
private final class ShieldMessageView: NSView {
    var onClick: (() -> Void)?
    private weak var store: Store?
    private var storeObserver: AnyCancellable?
    private let glow = CAGradientLayer()
    private let flash = CALayer()
    private let content = NSView()
    private let stack = NSStackView()
    private let iconView = NSImageView()
    private let badge = NSImageView()
    private let badgeBackground = NSView()
    private let titleLabel = NSTextField(labelWithString: "This app is blocked")
    private let countdown = ShieldCountdownField(labelWithString: "")
    private let groupDot = NSView()
    private let groupLabel = NSTextField(labelWithString: "")
    private let groupRow = NSStackView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "Switch to another app to continue")
    private var iconSize: [NSLayoutConstraint] = []
    private var compact: Bool?
    private var accent: NSColor?
    /// False while the panel is ordered out, so the countdown doesn't tick unseen.
    private var active = false

    init(store: Store) {
        self.store = store
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        glow.type = .radial
        glow.startPoint = CGPoint(x: 0.5, y: 0.5)
        glow.endPoint = CGPoint(x: 1, y: 1)
        glow.isHidden = true
        layer?.addSublayer(glow)

        content.wantsLayer = true
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)

        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)

        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.wantsLayer = true
        iconView.layer?.cornerCurve = .continuous
        iconView.layer?.masksToBounds = true
        iconView.translatesAutoresizingMaskIntoConstraints = false
        badgeBackground.wantsLayer = true
        badgeBackground.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.78).cgColor
        badgeBackground.translatesAutoresizingMaskIntoConstraints = false
        badge.contentTintColor = .white
        badge.translatesAutoresizingMaskIntoConstraints = false
        badgeBackground.addSubview(badge)
        let iconHolder = NSView()
        iconHolder.translatesAutoresizingMaskIntoConstraints = false
        iconHolder.addSubview(iconView)
        iconHolder.addSubview(badgeBackground)
        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: iconHolder.leadingAnchor),
            iconView.trailingAnchor.constraint(equalTo: iconHolder.trailingAnchor),
            iconView.topAnchor.constraint(equalTo: iconHolder.topAnchor),
            iconView.bottomAnchor.constraint(equalTo: iconHolder.bottomAnchor),
            badge.centerXAnchor.constraint(equalTo: badgeBackground.centerXAnchor),
            badge.centerYAnchor.constraint(equalTo: badgeBackground.centerYAnchor),
            badgeBackground.centerXAnchor.constraint(equalTo: iconView.trailingAnchor, constant: -2),
            badgeBackground.centerYAnchor.constraint(equalTo: iconView.bottomAnchor, constant: -2),
        ])

        for label in [titleLabel, groupLabel, nameLabel, hintLabel] {
            label.alignment = .center
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        titleLabel.textColor = .white
        nameLabel.textColor = NSColor.white.withAlphaComponent(0.5)
        nameLabel.font = .systemFont(ofSize: 13, weight: .medium)
        hintLabel.textColor = NSColor.white.withAlphaComponent(0.38)
        hintLabel.font = .systemFont(ofSize: 12)
        groupLabel.font = .systemFont(ofSize: 12, weight: .medium)
        groupDot.wantsLayer = true
        groupDot.layer?.cornerRadius = 3.5
        groupDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            groupDot.widthAnchor.constraint(equalToConstant: 7),
            groupDot.heightAnchor.constraint(equalToConstant: 7),
        ])
        groupRow.orientation = .horizontal
        groupRow.spacing = 6
        groupRow.alignment = .centerY
        groupRow.addArrangedSubview(groupDot)
        groupRow.addArrangedSubview(groupLabel)

        for view in [iconHolder, titleLabel, countdown, groupRow, nameLabel, hintLabel] as [NSView] {
            stack.addArrangedSubview(view)
        }
        flash.backgroundColor = NSColor(srgbRed: 1, green: 0.27, blue: 0.22, alpha: 1).cgColor
        flash.opacity = 0
        layer?.addSublayer(flash)

        NSLayoutConstraint.activate([
            content.centerXAnchor.constraint(equalTo: centerXAnchor),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
            content.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor),
            content.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        storeObserver = store.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.updateSession() } }
        updateLayout()
        updateSession()
    }

    required init?(coder: NSCoder) { nil }

    override var isOpaque: Bool { false }
    override var isFlipped: Bool { true }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    func configure(name: String, icon: NSImage?) {
        nameLabel.stringValue = name
        iconView.image = icon
        iconView.superview?.isHidden = icon == nil
        updateSession()
    }

    func stop() {
        active = false
        countdown.configure(end: nil, compact: compact ?? false)
    }

    override func layout() {
        super.layout()
        updateLayout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let radius: CGFloat = compact == true ? 150 : 230
        glow.frame = CGRect(x: bounds.midX - radius, y: bounds.midY - radius, width: radius * 2, height: radius * 2)
        flash.frame = bounds
        CATransaction.commit()
    }

    /// Matches the SwiftUI layout it replaced: compact below 340 × 260.
    private func updateLayout() {
        let next = bounds.width < 340 || bounds.height < 260
        guard next != compact else { return }
        compact = next
        let padding: CGFloat = next ? 16 : 24
        constraints.filter { $0.identifier == "padding" }.forEach { $0.isActive = false }
        let inset = [
            content.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: padding),
            content.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: padding),
        ]
        inset.forEach { $0.identifier = "padding" }
        NSLayoutConstraint.activate(inset)
        stack.spacing = next ? 8 : 12
        // The SwiftUI layout padded the countdown and the hint by 2 points.
        stack.setCustomSpacing(stack.spacing + 2, after: titleLabel)
        stack.setCustomSpacing(stack.spacing + 2, after: nameLabel)
        titleLabel.font = .systemFont(ofSize: next ? 16 : 20, weight: .semibold)
        let size: CGFloat = next ? 44 : 56
        NSLayoutConstraint.deactivate(iconSize)
        let badgeSize: CGFloat = next ? 17 : 21
        iconSize = [
            iconView.widthAnchor.constraint(equalToConstant: size),
            iconView.heightAnchor.constraint(equalToConstant: size),
            badgeBackground.widthAnchor.constraint(equalToConstant: badgeSize),
            badgeBackground.heightAnchor.constraint(equalToConstant: badgeSize),
        ]
        NSLayoutConstraint.activate(iconSize)
        iconView.layer?.cornerRadius = next ? 10 : 14
        badgeBackground.layer?.cornerRadius = badgeSize / 2
        let symbol = NSImage.SymbolConfiguration(pointSize: next ? 9 : 11, weight: .bold)
        badge.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)?.withSymbolConfiguration(symbol)
        hintLabel.isHidden = next
        updateSession()
    }

    private func updateSession() {
        guard let store else { return }
        let session = store.sessions.first { $0.actualEnd == nil }
        groupRow.isHidden = session == nil
        countdown.isHidden = session == nil
        let frozen = active && store.blockPaused ? store.blockPausedRemaining : nil
        countdown.configure(end: frozen == nil && active ? session?.plannedEnd : nil, frozen: frozen, compact: compact ?? false)
        guard let session else {
            setAccent(nil)
            return
        }
        let color = BlockedAppChrome.showsGroupColor(for: session.name) ? NSColor(store.displayColor(session.name)) : nil
        setAccent(color)
        let title = sameGroup(session.name, "Focus session") ? "Session in progress" : session.name
        if groupLabel.stringValue != title { groupLabel.stringValue = title }
        groupLabel.textColor = color ?? NSColor.white.withAlphaComponent(0.5)
        groupDot.layer?.backgroundColor = (color ?? NSColor.white.withAlphaComponent(0.35)).cgColor
    }

    private func setAccent(_ color: NSColor?) {
        guard color != accent else { return }
        accent = color
        glow.isHidden = color == nil
        if let color {
            glow.colors = [color.withAlphaComponent(0.34).cgColor, color.withAlphaComponent(0.1).cgColor, NSColor.clear.cgColor]
            glow.locations = [0.035, 0.5, 1]
        }
    }

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// Scale and fade in with a light spring, then play the blocked sound.
    func appear() {
        BlockedAppFeedback.play()
        if !active {
            active = true
            updateSession()
        }
        guard let layer = content.layer else { return }
        layer.removeAnimation(forKey: "appear")
        guard !reduceMotion else { return }
        layoutSubtreeIfNeeded()
        let center = CGPoint(x: layer.bounds.midX, y: layer.bounds.midY)
        var start = CATransform3DMakeTranslation(center.x, center.y, 0)
        start = CATransform3DScale(start, 0.88, 0.88, 1)
        start = CATransform3DTranslate(start, -center.x, -center.y, 0)
        let scale = CASpringAnimation(keyPath: "transform")
        scale.fromValue = NSValue(caTransform3D: start)
        scale.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        scale.damping = 14
        scale.stiffness = 250
        scale.duration = scale.settlingDuration
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.25
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = scale.duration
        layer.add(group, forKey: "appear")
    }

    /// A short shake and a red flash when the user tries to use the blocked app.
    func deny() {
        if !reduceMotion, let layer = content.layer {
            let shake = CAKeyframeAnimation(keyPath: "transform.translation.x")
            let steps = 24
            shake.values = (0...steps).map { BlockedAppChrome.shakeOffset(progress: CGFloat($0) / CGFloat(steps)) }
            shake.duration = 0.4
            shake.calculationMode = .linear
            layer.add(shake, forKey: "shake")
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.26
        fade.toValue = 0
        fade.duration = 0.32
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        flash.add(fade, forKey: "flash")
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

// Update a single native label each second. A nil end stops the clock.
private final class ShieldCountdownField: NSTextField {
    private var deadline: Date?
    private var frozen: TimeInterval?
    private var compact = false
    private var timer: Timer?
    private var digits = ""
    private var digitsStyle: [NSAttributedString.Key: Any] = [:]
    private var suffix = NSAttributedString(string: "")

    func configure(end: Date?, frozen: TimeInterval? = nil, compact: Bool) {
        guard end != deadline || frozen != self.frozen || compact != self.compact || (end != nil && frozen == nil && timer == nil) else { return }
        deadline = end
        self.frozen = frozen
        self.compact = compact
        digitsStyle = [.font: NSFont.monospacedDigitSystemFont(ofSize: compact ? 18 : 22, weight: .medium),
                       .foregroundColor: NSColor.white]
        suffix = NSAttributedString(string: frozen == nil ? "  remaining" : "  paused",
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
        guard window != nil, frozen == nil, let deadline else { return }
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
        let remaining: TimeInterval
        if let frozen {
            remaining = frozen
        } else if let deadline {
            remaining = deadline.timeIntervalSinceNow
        } else {
            return
        }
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
