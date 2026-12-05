import AppKit
import Combine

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

/// Hides the application itself, including windows on inactive displays and Spaces.
@MainActor final class BlockedAppEnforcer {
    static let shared = BlockedAppEnforcer()
    weak var store: Store?
    private var identifiers = Set<String>()
    private var end: Date?
    private var observers: [NSObjectProtocol] = []
    private var retry: Timer?
    private var dismissNotice: DispatchWorkItem?
    private var notice: NSPanel?
    private var message: ShieldMessageView?

    func configure(identifiers: Set<String>, end: Date?) {
        let changed = self.identifiers != identifiers || self.end != end
        self.identifiers = identifiers
        self.end = end
        guard isActive else {
            stop()
            return
        }
        guard changed || observers.isEmpty else { return }

        let workspace = NSWorkspace.shared
        if observers.isEmpty {
            for event in [NSWorkspace.didActivateApplicationNotification,
                          NSWorkspace.didUnhideApplicationNotification,
                          NSWorkspace.didLaunchApplicationNotification,
                          NSWorkspace.activeSpaceDidChangeNotification] {
                let observer = workspace.notificationCenter.addObserver(forName: event, object: nil, queue: .main) {
                    [weak self] notification in
                    let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        if let app {
                            self.enforce(app, feedback: event == NSWorkspace.didActivateApplicationNotification)
                        } else {
                            self.sweep()
                        }
                    }
                }
                observers.append(observer)
            }
            let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.sweep() }
            }
            timer.tolerance = 0.3
            RunLoop.main.add(timer, forMode: .common)
            retry = timer
        }
        if let front = workspace.frontmostApplication { enforce(front, feedback: true) }
        sweep()
    }

    private var isActive: Bool { !identifiers.isEmpty && (end.map { $0 > .now } ?? true) }

    private func sweep() {
        guard isActive else {
            stop()
            return
        }
        for app in NSWorkspace.shared.runningApplications { enforce(app) }
    }

    private func enforce(_ app: NSRunningApplication, feedback: Bool = false) {
        guard isActive, let id = app.bundleIdentifier?.lowercased(), identifiers.contains(id) else { return }
        if !app.isHidden { _ = app.hide() }
        if feedback { showNotice(for: app) }
    }

    private func showNotice(for app: NSRunningApplication) {
        guard let store, let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main else { return }
        BlockedAppFeedback.play()
        let frame = SessionFinish.hudFrame(in: screen.visibleFrame, size: NSSize(width: 300, height: 178))
        let panel: NSPanel
        let view: ShieldMessageView
        if let notice, let message {
            panel = notice
            view = message
        } else {
            panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.isMovable = false
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            panel.level = .statusBar
            panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
            view = ShieldMessageView(store: store)
            view.layer?.backgroundColor = NSColor(srgbRed: 0.09, green: 0.10, blue: 0.12, alpha: 1).cgColor
            view.layer?.cornerRadius = 16
            view.layer?.cornerCurve = .continuous
            view.layer?.borderColor = NSColor.white.withAlphaComponent(0.15).cgColor
            view.layer?.borderWidth = 1
            panel.contentView = view
            notice = panel
            message = view
        }
        panel.setFrame(frame, display: true)
        view.configure(name: app.localizedName ?? "This app", icon: app.icon)
        view.appear()
        panel.orderFrontRegardless()
        dismissNotice?.cancel()
        let dismiss = DispatchWorkItem { [weak self] in self?.hideNotice() }
        dismissNotice = dismiss
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: dismiss)
    }

    private func hideNotice() {
        dismissNotice?.cancel()
        dismissNotice = nil
        message?.stop()
        notice?.orderOut(nil)
    }

    private func stop() {
        let center = NSWorkspace.shared.notificationCenter
        observers.forEach { center.removeObserver($0) }
        observers.removeAll()
        retry?.invalidate()
        retry = nil
        hideNotice()
    }
}

/// The shield's message, drawn with plain AppKit views and Core Animation. It avoids a
/// SwiftUI hosting view, which costs several megabytes for a mostly static label.
private final class ShieldMessageView: NSView {
    private weak var store: Store?
    private var storeObserver: AnyCancellable?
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
    private var iconSize: [NSLayoutConstraint] = []
    private var compact: Bool?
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

        for label in [titleLabel, groupLabel, nameLabel] {
            label.alignment = .center
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        titleLabel.textColor = .white
        nameLabel.textColor = NSColor.white.withAlphaComponent(0.5)
        nameLabel.font = .systemFont(ofSize: 13, weight: .medium)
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

        for view in [iconHolder, titleLabel, countdown, groupRow, nameLabel] as [NSView] {
            stack.addArrangedSubview(view)
        }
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
        stack.setCustomSpacing(stack.spacing + 2, after: titleLabel)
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

    func appear() {
        active = true
        updateSession()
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
