import AppKit
import Combine
import SwiftUI

enum OverlayGeometry {
    private static let windowRadius: CGFloat = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 ? 16 : 10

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
        return fullscreen ? 0 : windowRadius
    }

    static func scale(for frame: NSRect, screens: [(frame: NSRect, scale: CGFloat)]) -> CGFloat {
        screens.max { lhs, rhs in
            lhs.frame.intersection(frame).width * lhs.frame.intersection(frame).height
                < rhs.frame.intersection(frame).width * rhs.frame.intersection(frame).height
        }?.scale ?? 2
    }

    /// Mission Control and App Exposé put a Dock window one point above the screen.
    /// Window frames reported while that window is up are the overview tiles, not the app.
    static func overviewActive(_ windows: [NSDictionary]) -> Bool {
        windows.contains { window in
            guard (window.object(forKey: kCGWindowOwnerName) as? String) == "Dock" else { return false }
            if (window.object(forKey: kCGWindowName) as? String) == "Mission Control" { return true }
            guard let bounds = window.object(forKey: kCGWindowBounds) as? NSDictionary else { return false }
            return (bounds["Y"] as? NSNumber)?.doubleValue == -1
        }
    }

    static func coverableWindow(_ window: NSDictionary) -> (CGWindowID, CGRect)? {
        guard (window.object(forKey: kCGWindowLayer) as? NSNumber)?.intValue == 0,
              let id = (window.object(forKey: kCGWindowNumber) as? NSNumber)?.uint32Value,
              let bounds = window.object(forKey: kCGWindowBounds) as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
              rect.width >= 100, rect.height >= 80,
              (window.object(forKey: kCGWindowAlpha) as? NSNumber)?.doubleValue ?? 1 > 0.05 else { return nil }
        return (id, rect)
    }

    static func frameDrifted(_ frame: NSRect, from good: NSRect) -> Bool {
        abs(frame.origin.x - good.origin.x) > 6 || abs(frame.origin.y - good.origin.y) > 6
            || abs(frame.width - good.width) > 6 || abs(frame.height - good.height) > 6
    }
}

/// Window IDs are stable for the life of a window. Keep only IDs between checks,
/// never window titles or bounds. Even tiny or transparent target windows can
/// become coverable without changing their ID.
private struct WindowOrder {
    let ids: [CGWindowID]
    let tracked: [CGWindowID]
    let above: [CGWindowID: Int]

    init?(_ windows: [NSDictionary], isTarget: (pid_t) -> Bool) {
        var order: [CGWindowID] = []
        var selected: [CGWindowID] = []
        var above: [CGWindowID: Int] = [:]
        var hasTarget = false
        for window in windows {
            guard let id = window[kCGWindowNumber] as? CGWindowID,
                  let pid = window[kCGWindowOwnerPID] as? pid_t else { return nil }
            let target = isTarget(pid)
            if target || window[kCGWindowOwnerName] as? String == "Dock" {
                selected.append(id)
                if let previous = order.last { above[id] = Int(previous) }
                hasTarget = hasTarget || target
            }
            order.append(id)
        }
        ids = order
        // Without a target there is no cover to suspend for Mission Control.
        tracked = hasTarget ? selected : []
        self.above = above
    }

    func refresh() -> [NSDictionary]? {
        guard !ids.isEmpty, FocusWindowOrderMatches(ids, ids.count) else { return nil }
        if tracked.isEmpty { return [] }
        guard let windows = FocusCopyWindowDetails(tracked, tracked.count) as? [NSDictionary],
              windows.count == tracked.count else { return nil }
        for (window, id) in zip(windows, tracked) {
            guard window[kCGWindowNumber] as? CGWindowID == id,
                  window[kCGWindowIsOnscreen] as? Bool == true else { return nil }
        }
        return windows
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
    private var applicationObservation: NSKeyValueObservation?
    private var targets: [pid_t: NSRunningApplication] = [:]
    private var screensAsleep = false
    private var timer: Timer?
    private let overview = OverviewWatch()
    private var overviewUntil: TimeInterval = 0
    private var windowOrder: WindowOrder?
    private var placedFrames: [CGWindowID: NSRect] = [:]

    func configure(identifiers: Set<String>, end: Date?) {
        let changed = self.identifiers != identifiers || self.end != end
        self.identifiers = identifiers
        self.end = end
        guard isActive else {
            stop()
            return
        }
        guard changed || applicationObservation == nil else { return }
        if applicationObservation == nil {
            // AppKit updates this list on the main run loop, including accessory apps.
            // There is no reason to enumerate it on every window geometry check.
            applicationObservation = NSWorkspace.shared.observe(\.runningApplications) { [weak self] _, _ in
                DispatchQueue.main.async { [weak self] in self?.updateTargets() }
            }
            let center = NSWorkspace.shared.notificationCenter
            for event in [NSWorkspace.didActivateApplicationNotification,
                          NSWorkspace.didHideApplicationNotification,
                          NSWorkspace.didUnhideApplicationNotification,
                          NSWorkspace.screensDidSleepNotification,
                          NSWorkspace.screensDidWakeNotification,
                          NSWorkspace.didWakeNotification,
                          NSWorkspace.activeSpaceDidChangeNotification] {
                observers.append(center.addObserver(forName: event, object: nil, queue: .main) {
                    [weak self] notification in
                    let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                    MainActor.assumeIsolated { self?.workspaceChanged(event, app: app) }
                })
            }
            overview.onSignal = { [weak self] in self?.suspendForOverview() }
            overview.start()
        }
        updateTargets(force: true)
    }

    private var isActive: Bool { !identifiers.isEmpty && (end.map { $0 > .now } ?? true) }

    private func workspaceChanged(_ event: Notification.Name, app: NSRunningApplication?) {
        if event == NSWorkspace.screensDidSleepNotification {
            screensAsleep = true
            for panel in panels.values { panel.setScreenAwake(false) }
            scheduleRefresh()
            return
        }
        if event == NSWorkspace.screensDidWakeNotification {
            screensAsleep = false
            for panel in panels.values { panel.setScreenAwake(true) }
        }
        if event == NSWorkspace.activeSpaceDidChangeNotification { hideCovers() }
        let activation = event == NSWorkspace.didActivateApplicationNotification
        if let app, !matches(app) {
            // Switching away from a covered app must release keyboard focus immediately.
            if activation && !targets.isEmpty { refresh() }
            return
        }
        updateTargets(force: true, activated: activation ? app?.processIdentifier : nil)
    }

    private func matches(_ app: NSRunningApplication) -> Bool {
        guard let identifier = app.bundleIdentifier else { return false }
        return identifiers.contains(identifier.lowercased())
    }

    private func updateTargets(force: Bool = false, activated: pid_t? = nil) {
        guard isActive else { stop(); return }
        var next: [pid_t: NSRunningApplication] = [:]
        for app in NSWorkspace.shared.runningApplications where matches(app) && !app.isHidden && !app.isTerminated {
            if app.processIdentifier > 0 { next[app.processIdentifier] = app }
        }
        guard force || next != targets else { return }
        windowOrder = nil
        targets = next
        refresh(activated: activated)
    }

    private func refresh(activated: pid_t? = nil) {
        guard isActive else {
            stop()
            return
        }
        guard let store else { stop(); return }
        if targets.isEmpty { hideCovers() }
        guard !targets.isEmpty, !screensAsleep, ProcessInfo.processInfo.systemUptime >= overviewUntil else {
            scheduleRefresh()
            return
        }
        let windows: [NSDictionary]
        if let details = windowOrder?.refresh() {
            windows = details
        } else {
            guard let all = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [NSDictionary] else {
                scheduleRefresh()
                return
            }
            windows = all
            windowOrder = WindowOrder(all) { targets[$0] != nil }
        }
        if windows.isEmpty && panels.isEmpty {
            scheduleRefresh()
            return
        }
        if OverlayGeometry.overviewActive(windows) {
            suspendForOverview()
            return
        }
        let screenScales = NSScreen.screens.map { (frame: $0.frame, scale: $0.backingScaleFactor) }
        let screens = screenScales.map(\.frame)
        let height = OverlayGeometry.primaryHeight(from: screens)
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var keyboardCover: ShieldPanel?
        var present = Set<CGWindowID>()
        for (index, window) in windows.enumerated() {
            guard let pid = (window.object(forKey: kCGWindowOwnerPID) as? NSNumber)?.int32Value,
                  let app = targets[pid], let (id, rect) = OverlayGeometry.coverableWindow(window) else { continue }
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
            // Stay directly above this window. Raising the cover for a Dock click paints it
            // over the taskbar even when the blocked app is in the background.
            if panel.level != .normal { panel.level = .normal }
            // The filtered list omits unrelated windows between covers.
            let above: Int?
            if let windowOrder {
                above = windowOrder.above[id]
            } else {
                above = index > 0 ? windows[index - 1][kCGWindowNumber] as? Int : nil
            }
            if above != panel.windowNumber {
                panel.order(.above, relativeTo: Int(id))
                panel.updateVisibility()
            }
        }
        for id in Array(panels.keys) where !present.contains(id) {
            panels.removeValue(forKey: id)?.orderOut(nil)
            placedFrames.removeValue(forKey: id)
        }
        // A nonactivating panel can own keyboard focus without changing the frontmost app.
        if let keyboardCover {
            if !keyboardCover.isKeyWindow { keyboardCover.makeKey() }
        } else if let cover = NSApp.keyWindow as? ShieldPanel {
            cover.resignKey()
        }
        scheduleRefresh()
    }

    private static func refreshInterval(hasTargets: Bool, screensAsleep: Bool, overviewDelay: TimeInterval,
                                        foreground: Bool, visibleCover: Bool) -> TimeInterval? {
        guard hasTargets, !screensAsleep else { return nil }
        if overviewDelay > 0 { return overviewDelay }
        // Geometry changes in other processes have no reliable notification without
        // Accessibility permission. Keep the fast check for any visible or active target.
        return foreground || visibleCover ? 0.18 : 1
    }

    private func scheduleRefresh() {
        let interval = Self.refreshInterval(
            hasTargets: !targets.isEmpty, screensAsleep: screensAsleep,
            overviewDelay: overviewUntil - ProcessInfo.processInfo.systemUptime,
            foreground: !panels.isEmpty && targets.values.contains(where: \.isActive),
            visibleCover: panels.values.contains { $0.occlusionState.contains(.visible) }
        )
        guard timer?.timeInterval != interval else { return }
        timer?.invalidate()
        timer = nil
        guard let interval else { return }
        let next = Timer(timeInterval: interval, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated { self.refresh() }
        }
        next.tolerance = interval * 0.15
        RunLoop.main.add(next, forMode: .common)
        timer = next
    }

    private func suspendForOverview() {
        guard isActive, !targets.isEmpty, !screensAsleep else { return }
        overviewUntil = ProcessInfo.processInfo.systemUptime + 0.45
        hideCovers()
        scheduleRefresh()
    }

    private func hideCovers() {
        let oldPanels = panels
        panels.removeAll()
        placedFrames.removeAll()
        for panel in oldPanels.values { panel.orderOut(nil) }
    }

    private func stop() {
        applicationObservation = nil
        windowOrder = nil
        targets.removeAll()
        screensAsleep = false
        overviewUntil = 0
        let center = NSWorkspace.shared.notificationCenter
        observers.forEach { center.removeObserver($0) }
        observers.removeAll()
        overview.stop()
        timer?.invalidate()
        timer = nil
        hideCovers()
    }

    static func selfTest() {
        let paused = BlockedAppEnforcer()
        paused.identifiers = ["com.example.blocked"]
        precondition(paused.isActive)
        paused.end = .distantPast
        precondition(!paused.isActive)
        precondition(refreshInterval(hasTargets: false, screensAsleep: false, overviewDelay: 0, foreground: false, visibleCover: false) == nil)
        precondition(refreshInterval(hasTargets: true, screensAsleep: true, overviewDelay: 0, foreground: true, visibleCover: true) == nil)
        precondition(refreshInterval(hasTargets: true, screensAsleep: false, overviewDelay: 0.45, foreground: true, visibleCover: true) == 0.45)
        precondition(refreshInterval(hasTargets: true, screensAsleep: false, overviewDelay: 0, foreground: true, visibleCover: false) == 0.18)
        precondition(refreshInterval(hasTargets: true, screensAsleep: false, overviewDelay: 0, foreground: false, visibleCover: true) == 0.18)
        precondition(refreshInterval(hasTargets: true, screensAsleep: false, overviewDelay: 0, foreground: false, visibleCover: false) == 1)
        let windows: [NSDictionary] = [
            [kCGWindowNumber: 7, kCGWindowOwnerPID: 10, kCGWindowOwnerName: "Dock"],
            [kCGWindowNumber: 8, kCGWindowOwnerPID: 11],
            [kCGWindowNumber: 9, kCGWindowOwnerPID: 12, kCGWindowAlpha: 0],
        ]
        let order = WindowOrder(windows) { $0 == 12 }!
        precondition(order.ids == [7, 8, 9] && order.tracked == [7, 9])
        precondition(order.above[7] == nil && order.above[9] == 8)
        precondition(WindowOrder(windows) { _ in false }!.tracked.isEmpty)
        precondition(WindowOrder([[:]]) { _ in true } == nil)
        precondition(!OverlayGeometry.overviewActive(windows))
        precondition(OverlayGeometry.overviewActive([[kCGWindowOwnerName: "Dock", kCGWindowBounds: ["Y": -1]]]))
        let bounds = CGRect(x: 100, y: 150, width: 300, height: 200)
        let window: NSMutableDictionary = [kCGWindowNumber: 42, kCGWindowLayer: 0, kCGWindowBounds: bounds.dictionaryRepresentation]
        let (id, rect) = OverlayGeometry.coverableWindow(window)!
        precondition(id == 42 && rect == bounds)
        window[kCGWindowAlpha] = 0.01
        precondition(OverlayGeometry.coverableWindow(window) == nil)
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
    private var screenAwake = true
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

    func setScreenAwake(_ awake: Bool) {
        screenAwake = awake
        updateVisibility()
    }

    func updateVisibility() {
        message.setActive(screenAwake && occlusionState.contains(.visible))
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
        let visibility = center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: self, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateVisibility() }
        }
        frameObservers.append(visibility)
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
        message.setActive(false)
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
    /// Stop the clock when ordered out, fully occluded, or the display is asleep.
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

    func setActive(_ visible: Bool) {
        guard active != visible else { return }
        active = visible
        if visible {
            storeObserver = store?.objectWillChange
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.updateSession() } }
            updateSession()
        } else {
            storeObserver = nil
            countdown.configure(end: nil, compact: compact ?? false)
        }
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
