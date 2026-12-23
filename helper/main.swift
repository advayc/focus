import SwiftUI
import AppKit
import ImageIO
import Darwin

func menuBarIcon() -> NSImage {
    let image = NSImage(size: NSSize(width: 24, height: 24), flipped: false) { _ in
        NSColor.black.setStroke()
        let spade = NSBezierPath()
        spade.move(to: NSPoint(x: 12, y: 23))
        spade.curve(to: NSPoint(x: 2, y: 9), controlPoint1: NSPoint(x: 9, y: 19), controlPoint2: NSPoint(x: 2, y: 15))
        spade.curve(to: NSPoint(x: 10, y: 6), controlPoint1: NSPoint(x: 2, y: 4), controlPoint2: NSPoint(x: 7, y: 4))
        spade.line(to: NSPoint(x: 8, y: 1.5)); spade.line(to: NSPoint(x: 16, y: 1.5)); spade.line(to: NSPoint(x: 14, y: 6))
        spade.curve(to: NSPoint(x: 22, y: 9), controlPoint1: NSPoint(x: 17, y: 4), controlPoint2: NSPoint(x: 22, y: 4))
        spade.curve(to: NSPoint(x: 12, y: 23), controlPoint1: NSPoint(x: 22, y: 15), controlPoint2: NSPoint(x: 15, y: 19))
        spade.close(); spade.lineWidth = 1.5; spade.lineJoinStyle = .round; spade.stroke()
        let skull = NSBezierPath(roundedRect: NSRect(x: 7, y: 9, width: 10, height: 9), xRadius: 4, yRadius: 4)
        skull.lineWidth = 1.3; skull.stroke()
        NSColor.black.setFill()
        NSBezierPath(ovalIn: NSRect(x: 8.5, y: 12, width: 2.3, height: 2.8)).fill()
        NSBezierPath(ovalIn: NSRect(x: 13.2, y: 12, width: 2.3, height: 2.8)).fill()
        let jaw = NSBezierPath(); jaw.move(to: NSPoint(x: 9, y: 10)); jaw.line(to: NSPoint(x: 9, y: 7)); jaw.line(to: NSPoint(x: 15, y: 7)); jaw.line(to: NSPoint(x: 15, y: 10)); jaw.lineWidth = 1.3; jaw.stroke()
        return true
    }
    if let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 48, pixelsHigh: 48, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0), let context = NSGraphicsContext(bitmapImageRep: bitmap) {
        bitmap.size = NSSize(width: 24, height: 24)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: 2, y: 2)
        image.draw(in: NSRect(x: 0, y: 0, width: 24, height: 24), from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        let rendered = NSImage(size: NSSize(width: 18, height: 18))
        rendered.addRepresentation(bitmap)
        rendered.isTemplate = true
        return rendered
    }
    image.size = NSSize(width: 18, height: 18)
    image.isTemplate = true
    return image
}

final class Delegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let store: Store
    let pomodoro: PomodoroController
    let isDemo: Bool
    let previewTimer: Bool
    private lazy var windowState = DashboardWindowState()
    var window: NSWindow!
    private var largeWindow = false
    private var spotifyWindow = false
    private var spotifyWindowPosition = "right"
    private var spotifySideLyrics = false
    private var compactFrame: NSRect?
    private var closedFrame: NSRect?
    private var shortcutMonitor: Any?
    var statusItem: NSStatusItem?
    static let reopenNotification = Notification.Name("local.controltrack.tracker.reopen")
    private var showWindowObserver: NSObjectProtocol?
    private var reopenObserver: NSObjectProtocol?
    private var screensAsleep = false
    private var subjectPromptOpen = false
    override init() {
        let arguments = CommandLine.arguments
        let timerDemo = arguments.contains("--preview-timer") || arguments.contains("--export-timer")
        let pomodoroDemo = arguments.contains("--preview-pomodoro") || arguments.contains("--export-pomodoro")
        let settingsDemo = arguments.contains("--preview-settings") || arguments.contains("--export-settings")
        let blocklistDemo = arguments.contains("--preview-blocklist") || arguments.contains("--export-blocklist")
        let demo = timerDemo || pomodoroDemo || settingsDemo || blocklistDemo
            || arguments.contains("--demo") || arguments.contains("--export-demo")
        isDemo = demo
        previewTimer = timerDemo || pomodoroDemo
        if demo {
            let archive = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("sessions.json")
            let exampleStore = Store(archiveURL: archive, startTimer: false)
            let calendar = Calendar.current
            let startOfToday = calendar.startOfDay(for: Date())
            let minutes = [65, 120, 90, 0, 150, 110, 0]
            let subjects = ["Mathematics", "Biology", "Literature", "", "Mathematics", "Biology", ""]
            for index in minutes.indices where minutes[index] > 0 {
                let day = calendar.date(byAdding: .day, value: index - 6, to: startOfToday)!
                let start = calendar.date(byAdding: .hour, value: 9, to: day)!
                let end = start.addingTimeInterval(TimeInterval(minutes[index] * 60))
                exampleStore.sessions.insert(Session(name: subjects[index], start: start, plannedEnd: end, actualEnd: end), at: 0)
            }
            if timerDemo {
                let now = Date()
                exampleStore.sessions = [Session(name: "Example", start: now.addingTimeInterval(-510), plannedEnd: now.addingTimeInterval(1590))]
                exampleStore.running = true
            }
            store = exampleStore
        } else {
            store = Store(startTimer: false)
        }
        pomodoro = PomodoroController(store: store, persists: !demo)
        super.init()
    }
    private func createDashboard() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: isDemo && !previewTimer ? 440 : 330), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Focus"; window.center(); window.delegate = self; window.isReleasedWhenClosed = false
        window.backgroundColor = dashboardBackground
        window.isOpaque = true
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.titlebarAppearsTransparent = true
        if isDemo { window.appearance = NSAppearance(named: .darkAqua) }
        if let closedFrame {
            if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(closedFrame) }) {
                window.setFrame(closedFrame, display: false)
            } else {
                largeWindow = false
                spotifyWindow = false
                spotifySideLyrics = false
                compactFrame = nil
            }
        }
        if CommandLine.arguments.contains("--retina"),
           let screen = NSScreen.screens.max(by: { $0.backingScaleFactor < $1.backingScaleFactor }) {
            window.setFrame(screen.visibleFrame.insetBy(dx: 44, dy: 44), display: false)
        }
        attachDashboard()
        window.contentMinSize = NSSize(width: 360, height: 220)
    }

    private func attachDashboard() {
        let hostingView = NSHostingView(rootView: Dashboard(store: store, pomodoro: pomodoro, windowState: windowState, isDemo: isDemo, previewTimer: previewTimer))
        hostingView.sizingOptions = []
        windowState.resize = { [weak self] large, showsSpotify, position, centerLyrics in
            self?.resizeWindow(large: large, showsSpotify: showsSpotify, position: position, centerLyrics: centerLyrics)
        }
        windowState.updateChrome = { [weak window] settings, weekly in
            guard let window else { return }
            window.title = settings ? "Focus Settings" : "Focus"
            window.titlebarAppearsTransparent = !(settings || weekly)
            window.isOpaque = true
            window.backgroundColor = dashboardBackground
        }
        window.contentView = hostingView
        installShortcutMonitor()
    }

    /// Puts the window on screen at `frame`. Zoom does not change this rectangle.
    private func placeDesignedFrame(_ frame: NSRect) {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        var placed = frame
        if let screen = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame {
            placed.size.width = min(placed.width, screen.width)
            placed.size.height = min(placed.height, screen.height)
            placed.origin.x = min(max(placed.minX, screen.minX), screen.maxX - placed.width)
            placed.origin.y = min(max(placed.minY, screen.minY), screen.maxY - placed.height)
        }
        window.setFrame(placed, display: window.isVisible, animate: false)
    }

    private func installShortcutMonitor() {
        guard shortcutMonitor == nil else { return }
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.window else { return event }
            return self.windowState.shortcuts.handle(event, dashboardWindow: window) ? nil : event
        }
    }

    private func installMainMenu() {
        let bar = NSMenu()
        func menu(_ title: String) -> NSMenu {
            let submenu = NSMenu(title: title)
            bar.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = submenu
            return submenu
        }
        let app = menu("Focus")
        app.addItem(withTitle: "About Focus", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Focus", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h").keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit Focus", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let edit = menu("Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let windows = menu("Window")
        windows.addItem(withTitle: "Show Focus", action: #selector(showWindow), keyEquivalent: "").target = self
        windows.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        NSApp.mainMenu = bar
        NSApp.windowsMenu = windows
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !isDemo {
            NSApp.setActivationPolicy(.regular)
            installMainMenu()
            BlockedAppEnforcer.shared.store = store
            store.onBlockedAppsChanged = { identifiers, end in
                MainActor.assumeIsolated { BlockedAppEnforcer.shared.configure(identifiers: identifiers, end: end) }
            }
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            item.autosaveName = NSStatusItem.AutosaveName("SelfControlTracker")
            item.isVisible = true
            item.button?.image = menuBarIcon()
            item.button?.imagePosition = .imageOnly
            item.button?.toolTip = "Focus"
            item.button?.setAccessibilityLabel("Open Focus")
            item.button?.target = self
            item.button?.action = #selector(toggleWindow)
            statusItem = item
            showWindowObserver = NotificationCenter.default.addObserver(forName: Notification.Name("FocusShowWindow"), object: nil, queue: .main) { [weak self] _ in
                self?.showWindow()
            }
            reopenObserver = DistributedNotificationCenter.default().addObserver(
                forName: Self.reopenNotification, object: nil, queue: .main
            ) { [weak self] _ in
                self?.showWindow()
            }
            let workspace = NSWorkspace.shared.notificationCenter
            for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification] {
                workspace.addObserver(self, selector: #selector(screenStateChanged(_:)), name: name, object: nil)
            }
            store.startMonitoring()
            // A block restored at login should keep Focus in the menu bar.
            store.onSessionStarted = { [weak self] _ in
                NotificationCenter.default.post(name: Notification.Name("SelfControlTrackerSessionStarted"), object: nil)
                self?.showWindow()
            }
            store.onSessionEnded = { [weak self] session in
                guard let self, !self.pomodoro.cycle.isActive else { return }
                SessionFinish.announce(title: SessionFinish.hudTitle(sessionName: session.name), playSound: true)
            }
            pomodoro.onAlert = { [weak self] in self?.showWindow() }
            pomodoro.activate()
            FocusUpdate.scheduleAutomaticCheck { [weak self] in
                guard let self, !self.store.running, !self.store.startingBlock,
                      !self.pomodoro.cycle.isBreakRunning else { return false }
                do { return try FocusBlock.readStatus()?.isActive(at: .now) != true }
                catch { return false }
            }
        }
        if CommandLine.arguments.contains("--preview-prompt") { DispatchQueue.main.async { self.askForSubject(UUID()) } }
        if CommandLine.arguments.contains("--preview-finish") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                SessionFinish.announce(title: "Session finished", playSound: true)
            }
        }
        if !CommandLine.arguments.contains("--background") { showWindow() }
        if let index = CommandLine.arguments.firstIndex(of: "--write-frames"), index + 3 < CommandLine.arguments.count {
            if window == nil { createDashboard() }
            let directory = CommandLine.arguments[index + 1]
            let count = Int(CommandLine.arguments[index + 2]) ?? 8
            let interval = Double(CommandLine.arguments[index + 3]) ?? 0.3
            writeDemoFrames(directory: directory, count: count, interval: interval)
        }
        if let argument = CommandLine.arguments.firstIndex(where: {
            $0 == "--export-demo" || $0 == "--export-timer" || $0 == "--export-pomodoro" || $0 == "--export-settings"
        }), argument + 1 < CommandLine.arguments.count {
            if window == nil { createDashboard() }
            let destination = URL(fileURLWithPath: CommandLine.arguments[argument + 1])
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                guard let view = self.window.contentView, let representation = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(1) }
                view.cacheDisplay(in: view.bounds, to: representation)
                guard let composited = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: representation.pixelsWide, pixelsHigh: representation.pixelsHigh, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { exit(1) }
                composited.size = view.bounds.size
                view.effectiveAppearance.performAsCurrentDrawingAppearance {
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: composited)
                    NSColor(calibratedWhite: 0.14, alpha: 1).setFill()
                    view.bounds.fill()
                    let captured = NSImage(size: view.bounds.size)
                    captured.addRepresentation(representation)
                    captured.draw(in: view.bounds, from: .zero, operation: .sourceOver, fraction: 1)
                    NSGraphicsContext.restoreGraphicsState()
                }
                guard let png = composited.representation(using: .png, properties: [:]) else { exit(1) }
                do { try png.write(to: destination, options: .atomic); NSApp.terminate(nil) }
                catch { NSLog("Could not export demo: %@", error.localizedDescription); exit(1) }
            }
        }
    }
    func askForSubject(_ id: UUID) {
        guard !subjectPromptOpen else { return }
        subjectPromptOpen = true
        defer { subjectPromptOpen = false }
        let alert = NSAlert(); alert.messageText = "What are you focusing on?"; alert.informativeText = "Enter a subject or group for this block."
        alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Skip")
        let box = NSComboBox(frame: NSRect(x: 0, y: 0, width: 260, height: 26))
        box.placeholderString = "Subject or group"
        let names = store.groups()
        box.addItems(withObjectValues: names); alert.accessoryView = box
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            let name = box.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                do { try store.setSessionGroup(id, to: name) }
                catch { NSAlert(error: error).runModal() }
            }
        }
    }
    @objc func showWindow() {
        if window == nil { createDashboard() }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        setWindowVisible(true)
    }
    @objc func toggleWindow() {
        if let window, window.isVisible && window.isKeyWindow { window.close() } else { showWindow() }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // App blocking depends on this process, even with the dashboard closed.
        guard !isDemo, store.running || store.startingBlock || store.clearingBlock || pomodoro.cycle.isBreakRunning else {
            return .terminateNow
        }
        // Never hold up logout, restart or shutdown.
        if let reason = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.typeCodeValue,
           [kAEShutDown, kAERestart, kAEReallyLogOut].contains(reason) {
            return .terminateNow
        }
        let alert = NSAlert()
        alert.messageText = "A session is in progress"
        alert.informativeText = "Focus needs to stay open to manage your timer and blocking. You can close the window and return from the Dock."
        alert.addButton(withTitle: "OK")
        alert.runModal()
        return .terminateCancel
    }
    func applicationWillTerminate(_ notification: Notification) {
        if !isDemo { FocusInstall.finishLegacyUpgradeOnQuit() }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { showWindow(); return true }
    private func resizeWindow(large: Bool, showsSpotify: Bool, position: String, centerLyrics: Bool) {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        let showsSpotify = showsSpotify && !large
        let sideLyrics = showsSpotify && position == "center" && centerLyrics
        let targetCentered = showsSpotify && position == "center"
        let targetStacked = showsSpotify && (position == "center" || position == "bottom")
        let currentlyCentered = spotifyWindow && spotifyWindowPosition == "center"
        let currentlyStacked = spotifyWindow && (spotifyWindowPosition == "center" || spotifyWindowPosition == "bottom")
        guard large != largeWindow || showsSpotify != spotifyWindow
                || targetCentered != currentlyCentered || targetStacked != currentlyStacked
                || sideLyrics != spotifySideLyrics else { return }
        if large {
            if !largeWindow && !spotifyWindow { compactFrame = window.frame }
            largeWindow = true
            spotifyWindow = false
            spotifySideLyrics = false
            let available = (window.screen ?? NSScreen.main)?.visibleFrame ?? window.frame
            let margin: CGFloat = isDemo ? 44 : 28
            placeDesignedFrame(available.insetBy(dx: margin, dy: margin))
        } else if showsSpotify {
            if !largeWindow && !spotifyWindow { compactFrame = window.frame }
            largeWindow = false
            spotifyWindow = true
            spotifyWindowPosition = position
            spotifySideLyrics = sideLyrics
            let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? window.frame
            let stackedWidth: CGFloat = sideLyrics ? 1100 : 760
            let size = targetStacked
                ? NSSize(width: min(stackedWidth, screen.width - 40), height: min(660, screen.height - 40))
                : NSSize(width: min(1000, screen.width - 40), height: min(480, screen.height - 40))
            placeDesignedFrame(NSRect(
                x: screen.midX - size.width / 2,
                y: screen.midY - size.height / 2,
                width: size.width,
                height: size.height
            ))
        } else {
            largeWindow = false
            spotifyWindow = false
            spotifyWindowPosition = "right"
            spotifySideLyrics = false
            if let compactFrame { placeDesignedFrame(compactFrame) }
        }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window else { return }
        let visible = window.occlusionState.contains(.visible) && !window.isMiniaturized
        setWindowVisible(visible)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        resizeWindow(
            large: windowState.wantsLargeWindow,
            showsSpotify: windowState.wantsSpotifyWindow,
            position: windowState.spotifyPosition,
            centerLyrics: windowState.spotifyCenterLyrics
        )
    }

    func windowDidBecomeKey(_ notification: Notification) { setWindowVisible(true) }
    func windowDidMiniaturize(_ notification: Notification) { setWindowVisible(false) }
    func windowDidDeminiaturize(_ notification: Notification) { setWindowVisible(true) }

    private func writeDemoFrames(directory: String, count: Int, interval: TimeInterval) {
        let dir = URL(fileURLWithPath: directory, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let scale: CGFloat = 3
        func tick(_ index: Int) {
            MainActor.assumeIsolated {
                guard let view = window.contentView else {
                    print("FRAME_FAIL no-view")
                    fflush(stdout)
                    NSApp.terminate(nil)
                    return
                }
                let bounds = view.bounds.size
                guard index < count, bounds.width > 100, bounds.height > 100 else {
                    print("WROTE \(min(index, count)) \(Int(bounds.width))x\(Int(bounds.height)) scale \(Int(scale))")
                    fflush(stdout)
                    NSApp.terminate(nil)
                    return
                }
                guard let cg = rasterize(view, scale: scale), let framed = frameWindow(cg, scale: scale) else {
                    print("FRAME_FAIL \(index)")
                    fflush(stdout)
                    NSApp.terminate(nil)
                    return
                }
                let rep = NSBitmapImageRep(cgImage: framed)
                if let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.93]) {
                    try? data.write(to: dir.appendingPathComponent(String(format: "%05d.jpg", index + 1)))
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + interval) { tick(index + 1) }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { tick(0) }
    }

    private func rasterize(_ view: NSView, scale: CGFloat) -> CGImage? {
        let bounds = view.bounds
        let pixelsWide = Int((bounds.width * scale).rounded())
        let pixelsHigh = Int((bounds.height * scale).rounded())
        guard pixelsWide > 0, pixelsHigh > 0,
              let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pixelsWide,
                pixelsHigh: pixelsHigh,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
              ) else { return nil }
        rep.size = bounds.size
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSGraphicsContext.current?.imageInterpolation = .high
            NSColor(calibratedWhite: 0.14, alpha: 1).setFill()
            bounds.fill()
            view.cacheDisplay(in: bounds, to: rep)
            NSGraphicsContext.restoreGraphicsState()
        }
        return rep.cgImage
    }

    private func frameWindow(_ content: CGImage, scale: CGFloat) -> CGImage? {
        let bar = Int((28 * scale).rounded())
        let width = content.width
        let height = content.height + bar
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.setFillColor(CGColor(gray: 0.14, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.draw(content, in: CGRect(x: 0, y: 0, width: content.width, height: content.height))
        let titleY = CGFloat(content.height)
        ctx.setFillColor(CGColor(gray: 0.14, alpha: 1))
        ctx.fill(CGRect(x: 0, y: titleY, width: CGFloat(width), height: CGFloat(bar)))
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.08))
        ctx.setLineWidth(1)
        ctx.move(to: CGPoint(x: 0, y: titleY))
        ctx.addLine(to: CGPoint(x: CGFloat(width), y: titleY))
        ctx.strokePath()
        let lights: [(CGFloat, CGFloat, CGFloat)] = [(1, 0.373, 0.341), (0.996, 0.737, 0.180), (0.157, 0.784, 0.251)]
        let radius = 6 * scale
        var centerX = 20 * scale
        let centerY = titleY + CGFloat(bar) / 2
        for light in lights {
            ctx.setFillColor(CGColor(red: light.0, green: light.1, blue: light.2, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: centerX - radius, y: centerY - radius, width: radius * 2, height: radius * 2))
            centerX += 20 * scale
        }
        let title = "Focus" as NSString
        let font = NSFont.systemFont(ofSize: 13 * scale, weight: .medium)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor(calibratedWhite: 0.93, alpha: 1),
        ]
        let titleSize = title.size(withAttributes: attributes)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        title.draw(
            in: CGRect(x: (CGFloat(width) - titleSize.width) / 2, y: centerY - titleSize.height / 2, width: titleSize.width, height: titleSize.height),
            withAttributes: attributes
        )
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }

    @objc private func screenStateChanged(_ notification: Notification) {
        screensAsleep = notification.name == NSWorkspace.screensDidSleepNotification
        guard let window else { return }
        setWindowVisible(window.occlusionState.contains(.visible) && !window.isMiniaturized)
    }

    private func setWindowVisible(_ onScreen: Bool) {
        let visible = onScreen && !screensAsleep
        if windowState.visible != visible { windowState.visible = visible }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window else { return }
        windowState.shortcuts.cancelRecording()
        setWindowVisible(false)
        if !isDemo {
            if window.styleMask.contains(.fullScreen) {
                closedFrame = compactFrame
                largeWindow = false
                spotifyWindow = false
                spotifySideLyrics = false
            } else {
                closedFrame = window.frame
            }
            if let shortcutMonitor { NSEvent.removeMonitor(shortcutMonitor) }
            shortcutMonitor = nil
            windowState.resize = nil
            windowState.updateChrome = nil
            window.contentView = nil
            self.window = nil
            store.releaseHistoryCaches()
        }
    }
}

if CommandLine.arguments.contains("--self-test") {
    try runSelfTests()
} else {
    FocusInstall.adoptPersistentInstall()
    let arguments = CommandLine.arguments
    let isPreview = arguments.contains { $0 == "--demo" || $0.hasPrefix("--preview-") || $0.hasPrefix("--export-") }
    var instanceLock: Int32 = -1
    if !isPreview {
        let support = FocusBlock.supportURL
        do {
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            instanceLock = open(support.appendingPathComponent("helper.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            guard instanceLock >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            if flock(instanceLock, LOCK_EX | LOCK_NB) != 0 {
                let code = errno
                close(instanceLock)
                guard code == EWOULDBLOCK else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
                if !arguments.contains("--background") {
                    DistributedNotificationCenter.default().postNotificationName(
                        Delegate.reopenNotification, object: nil, userInfo: nil, deliverImmediately: true
                    )
                }
                exit(0)
            }
        } catch {
            NSLog("Could not start Focus: %@", error.localizedDescription)
            exit(1)
        }
    }
    let app = NSApplication.shared
    if isPreview { app.setActivationPolicy(.accessory) }
    let delegate = Delegate()
    app.delegate = delegate
    app.run()
    if instanceLock >= 0 { close(instanceLock) }
}
