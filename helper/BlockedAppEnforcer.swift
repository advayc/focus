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

/// Keeps a transient cover immediately above each blocked window on screen.
@MainActor final class BlockedAppEnforcer {
    static let shared = BlockedAppEnforcer()
    weak var store: Store?
    private var identifiers = Set<String>()
    private var end: Date?
    private var panels: [CGWindowID: ShieldPanel] = [:]
    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?
    private let overview = OverviewWatch()
    private var overviewUntil: TimeInterval = 0
    private var placedFrames: [CGWindowID: NSRect] = [:]
    private var dockRegions: [NSRect] = []
    private var dockMonitor: Any?
    private var dockClickUntil: TimeInterval = 0
    private var dockCoversRaised = false

    func configure(identifiers: Set<String>, end: Date?) {
        let changed = self.identifiers != identifiers || self.end != end
        self.identifiers = identifiers
        self.end = end
        guard isActive else {
            stop()
            return
        }
        guard changed || timer == nil else { return }
        if timer == nil {
            let center = NSWorkspace.shared.notificationCenter
            for event in [NSWorkspace.didActivateApplicationNotification,
                          NSWorkspace.activeSpaceDidChangeNotification] {
                observers.append(center.addObserver(forName: event, object: nil, queue: .main) {
                    [weak self] notification in
                    let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                    MainActor.assumeIsolated {
                        if event == NSWorkspace.activeSpaceDidChangeNotification { self?.hideCovers() }
                        self?.refresh(activated: app?.processIdentifier)
                    }
                })
            }
            overview.onSignal = { [weak self] in self?.suspendForOverview() }
            overview.start()
        }
        refresh()
    }

    private var isActive: Bool { !identifiers.isEmpty && (end.map { $0 > .now } ?? true) }

    private func refresh(activated: pid_t? = nil) {
        guard isActive else {
            stop()
            return
        }
        defer { scheduleRefresh() }
        guard let store else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= overviewUntil else { return }
        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.bundleIdentifier.map { identifiers.contains($0.lowercased()) } == true && !$0.isHidden
        }
        guard !apps.isEmpty else {
            hideCovers()
            return
        }
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        if OverlayGeometry.overviewActive(windows) {
            suspendForOverview()
            return
        }
        let screenScales = NSScreen.screens.map { (frame: $0.frame, scale: $0.backingScaleFactor) }
        let screens = screenScales.map(\.frame)
        updateDockRegions()
        let protectDockClick = shouldRaiseForDock(at: NSEvent.mouseLocation)
        dockCoversRaised = protectDockClick
        let height = OverlayGeometry.primaryHeight(from: screens)
        let byPID = Dictionary(uniqueKeysWithValues: apps.map { (Int($0.processIdentifier), $0) })
        let orderedIDs = windows.compactMap { $0[kCGWindowNumber as String] as? Int }
        let indices = Dictionary(orderedIDs.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var keyboardCover: ShieldPanel?
        var present = Set<CGWindowID>()
        for window in windows {
            guard let pid = window[kCGWindowOwnerPID as String] as? Int, let app = byPID[pid],
                  (window[kCGWindowLayer as String] as? Int) == 0,
                  let id = window[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  rect.width >= 100, rect.height >= 80,
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0.05 else { continue }
            let raw = OverlayGeometry.cocoaFrame(fromQuartz: rect, primaryHeight: height)
            guard screens.contains(where: { $0.intersects(raw) }) else { continue }
            let frame = OverlayGeometry.aligned(raw, scale: OverlayGeometry.scale(for: raw, screens: screenScales))
            let radius = OverlayGeometry.cornerRadius(for: frame, screens: screens)
            present.insert(id)
            let panel: ShieldPanel
            if let existing = panels[id], existing.appPID == app.processIdentifier {
                panel = existing
                placedFrames[id] = frame
                panel.apply(frame: frame, radius: radius)
                if activated == app.processIdentifier { panel.deny() }
            } else {
                panels[id]?.orderOut(nil)
                panel = ShieldPanel.make(store: store)
                panel.onExternalFrameChange = { [weak self] moved in
                    guard let self, let placed = self.placedFrames[id],
                          OverlayGeometry.frameDrifted(moved, from: placed) else { return }
                    self.suspendForOverview()
                }
                panel.watchExternalFrames()
                placedFrames[id] = frame
                panels[id] = panel
                panel.show(app: app, frame: frame, radius: radius)
            }
            if keyboardCover == nil && app.processIdentifier == frontPID { keyboardCover = panel }
            let levelChanged = panel.setDockProtection(protectDockClick, over: id)
            if !protectDockClick && !levelChanged,
               let windowIndex = indices[Int(id)], indices[panel.windowNumber] != windowIndex - 1 {
                panel.order(.above, relativeTo: Int(id))
            }
        }
        for id in Array(panels.keys) where !present.contains(id) {
            panels.removeValue(forKey: id)?.orderOut(nil)
            placedFrames.removeValue(forKey: id)
        }
        updateDockMonitor()
        // A nonactivating panel can own keyboard focus without changing the frontmost app.
        if let keyboardCover {
            if !keyboardCover.isKeyWindow { keyboardCover.makeKey() }
        } else if let cover = NSApp.keyWindow as? ShieldPanel {
            cover.resignKey()
        }

    }

    private func updateDockRegions() {
        let preferences = UserDefaults.standard.persistentDomain(forName: "com.apple.dock") ?? [:]
        let position = preferences["orientation"] as? String ?? "bottom"
        let autoHide = preferences["autohide"] as? Bool ?? false
        let tileSize = preferences["tilesize"] as? Double ?? 64
        dockRegions = NSScreen.screens.compactMap { screen in
            let frame = screen.frame
            let visible = screen.visibleFrame
            let reserved: CGFloat
            switch position {
            case "left": reserved = visible.minX - frame.minX
            case "right": reserved = frame.maxX - visible.maxX
            default: reserved = visible.minY - frame.minY
            }
            guard reserved > 0 || autoHide else { return nil }
            let depth = reserved > 0 ? reserved : max(tileSize, 24) + 12
            switch position {
            case "left": return NSRect(x: frame.minX, y: frame.minY, width: depth, height: frame.height)
            case "right": return NSRect(x: frame.maxX - depth, y: frame.minY, width: depth, height: frame.height)
            default: return NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: depth)
            }
        }
    }

    private func shouldRaiseForDock(at location: NSPoint) -> Bool {
        ProcessInfo.processInfo.systemUptime < dockClickUntil || dockRegions.contains { $0.contains(location) }
    }

    private func updateDockMonitor() {
        guard !panels.isEmpty else {
            if let dockMonitor { NSEvent.removeMonitor(dockMonitor) }
            dockMonitor = nil
            dockClickUntil = 0
            dockCoversRaised = false
            return
        }
        guard dockMonitor == nil else { return }
        dockMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDown, .leftMouseUp]
        ) { [weak self] event in
            let type = event.type
            MainActor.assumeIsolated { self?.handleDockPointer(type) }
        }
    }

    private func handleDockPointer(_ type: NSEvent.EventType) {
        let location = NSEvent.mouseLocation
        if (type == .leftMouseDown || type == .leftMouseUp),
           dockRegions.contains(where: { $0.contains(location) }) {
            dockClickUntil = ProcessInfo.processInfo.systemUptime + 0.35
        }
        let raised = shouldRaiseForDock(at: location)
        guard raised != dockCoversRaised else { return }
        dockCoversRaised = raised
        for (id, panel) in panels { panel.setDockProtection(raised, over: id) }
    }

    private func scheduleRefresh() {
        timer?.invalidate()
        let interval: TimeInterval = panels.isEmpty && ProcessInfo.processInfo.systemUptime >= overviewUntil ? 1 : 0.18
        let next = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        next.tolerance = interval * 0.15
        RunLoop.main.add(next, forMode: .common)
        timer = next
    }

    private func suspendForOverview() {
        overviewUntil = ProcessInfo.processInfo.systemUptime + 0.45
        hideCovers()
        scheduleRefresh()
    }

    private func hideCovers() {
        let oldPanels = panels
        panels.removeAll()
        placedFrames.removeAll()
        for panel in oldPanels.values { panel.orderOut(nil) }
        updateDockMonitor()
    }

    private func stop() {
        let center = NSWorkspace.shared.notificationCenter
        observers.forEach { center.removeObserver($0) }
        observers.removeAll()
        overview.stop()
        timer?.invalidate()
        timer = nil
        hideCovers()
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
    private var frameObservers: [NSObjectProtocol] = []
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
        panel.becomesKeyOnlyIfNeeded = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.level = .normal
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

    /// Dock activation can raise its target before the workspace notification arrives.
    /// An already covered window stays behind this layer throughout that reorder.
    @discardableResult
    func setDockProtection(_ raised: Bool, over windowID: CGWindowID) -> Bool {
        let desired = raised ? NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue + 1) : .normal
        guard level != desired else { return false }
        level = desired
        if raised {
            orderFrontRegardless()
        } else {
            order(.above, relativeTo: Int(windowID))
        }
        return true
    }

    func watchExternalFrames() {
        let center = NotificationCenter.default
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            let observer = center.addObserver(forName: name, object: self, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.applyingFrame else { return }
                    self.onExternalFrameChange?(self.frame)
                }
            }
            frameObservers.append(observer)
        }
    }

    override func orderOut(_ sender: Any?) {
        let center = NotificationCenter.default
        frameObservers.forEach { center.removeObserver($0) }
        frameObservers.removeAll()
        message.stop()
        super.orderOut(sender)
    }

    override var canBecomeKey: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if !event.isARepeat { deny() }
        return true
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .keyDown:
            if !event.isARepeat { deny() }
        case .keyUp, .flagsChanged:
            break
        default:
            super.sendEvent(event)
        }
    }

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
    private var short = false
    /// False while the panel is ordered out, so the countdown doesn't tick unseen.
    private var active = false

    init(store: Store) {
        self.store = store
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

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

        let centerX = content.centerXAnchor.constraint(equalTo: centerXAnchor)
        let centerY = content.centerYAnchor.constraint(equalTo: centerYAnchor)
        centerX.priority = .defaultHigh
        centerY.priority = .defaultHigh
        NSLayoutConstraint.activate([
            centerX, centerY,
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
        iconView.superview?.isHidden = short || icon == nil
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
        flash.frame = bounds
        CATransaction.commit()
    }

    /// Matches the SwiftUI layout it replaced: compact below 340 × 260.
    private func updateLayout() {
        let next = bounds.width < 340 || bounds.height < 260
        let short = bounds.height < 150
        guard next != compact || short != self.short else { return }
        compact = next
        self.short = short
        iconView.superview?.isHidden = short || iconView.image == nil
        nameLabel.isHidden = short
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
        guard let session else { return }
        let color = BlockedAppChrome.showsGroupColor(for: session.name) ? NSColor(store.displayColor(session.name)) : nil
        let title = sameGroup(session.name, "Focus session") ? "Session in progress" : session.name
        if groupLabel.stringValue != title { groupLabel.stringValue = title }
        groupLabel.textColor = color ?? NSColor.white.withAlphaComponent(0.5)
        groupDot.layer?.backgroundColor = (color ?? NSColor.white.withAlphaComponent(0.35)).cgColor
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
        layer?.backgroundColor = NSColor(white: 0.12, alpha: 1).cgColor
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
