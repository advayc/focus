import AppKit
import SwiftUI

let minBlockMinutes = 5
let maxBlockMinutes = 24 * 60

func durationText(_ seconds: TimeInterval) -> String {
    let mins = max(0, Int(seconds / 60)); let h = mins / 60; let m = mins % 60
    return h > 0 ? "\(h)h \(m)m" : "\(m)m"
}
func sessionTimeText(_ session: Session) -> String {
    let start = session.start.formatted(date: .abbreviated, time: .shortened)
    let prefix = session.estimatedStart ? "Approx. " : ""
    guard let end = session.actualEnd else { return prefix + start + " · In progress" }
    let endText = end.formatted(date: Calendar.current.isDate(session.start, inSameDayAs: end) ? .omitted : .abbreviated, time: .shortened)
    return prefix + start + " – " + endText
}

func promptExtendBlock(_ store: Store) {
    let alert = NSAlert()
    alert.messageText = "Add time to this block?"
    alert.informativeText = "The minutes are added to the time still left. A block cannot be shortened."
    alert.addButton(withTitle: "Extend")
    alert.addButton(withTitle: "Cancel")
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 80, height: 24))
    field.placeholderString = "Minutes"
    field.stringValue = "15"
    alert.accessoryView = field
    NSApp.activate(ignoringOtherApps: true)
    alert.window.makeFirstResponder(field)
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    let minutes = Int(text) ?? 0
    guard (1...240).contains(minutes) else {
        store.readError = "Enter between 1 and 240 minutes."
        return
    }
    store.extendBlock(by: minutes)
}

func countdownText(_ seconds: TimeInterval) -> String {
    let total = max(0, Int(ceil(seconds)))
    let hours = total / 3600, minutes = (total % 3600) / 60, remainder = total % 60
    return String(format: "%02d:%02d:%02d", hours, minutes, remainder)
}

/// Dial readout. Durations under an hour stay `mm:ss`; an hour or more is `hh:mm:ss`.
func clockFace(_ seconds: TimeInterval) -> String {
    let text = countdownText(seconds)
    return text.hasPrefix("00:") ? String(text.dropFirst(3)) : text
}

let focusActionTint = Color(nsColor: .systemBlue)

let focusControlTint = Color(nsColor: NSColor(name: nil) { appearance in
    let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    return NSColor(white: dark ? 0.68 : 0.34, alpha: 1)
})

private struct WeeklyWindowMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let material = NSVisualEffectView()
        material.material = .underWindowBackground
        material.blendingMode = .behindWindow
        material.state = .followsWindowActiveState
        return material
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// Page zoom steps, matching the sizes Chrome offers around 100%.
/// Zoom scales the content inside the current window. The window frame stays put.
enum WindowZoom {
    static let steps: [Double] = [0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3]

    static func nearestIndex(_ value: Double) -> Int {
        steps.indices.min { abs(steps[$0] - value) < abs(steps[$1] - value) } ?? steps.firstIndex(of: 1) ?? 0
    }

    /// `direction` is 1 to zoom in, -1 to zoom out, and 0 to return to 100%.
    static func step(_ value: Double, by direction: Int) -> Double {
        if direction == 0 { return 1 }
        let index = nearestIndex(value)
        return steps[min(max(0, index + direction), steps.count - 1)]
    }

    /// Size to lay out before `scaleEffect(zoom)`, so the scaled content fills `window`.
    static func layoutSize(fitting window: CGSize, zoom: Double) -> CGSize {
        let scale = max(zoom, steps[0])
        return CGSize(width: max(window.width / scale, 1), height: max(window.height / scale, 1))
    }

    /// Layout points that become `points` on screen after `scaleEffect(zoom)`.
    /// The window's side margin stays the same size while the panes reflow.
    static func screenInset(_ points: CGFloat, zoom: Double) -> CGFloat {
        let scale = max(zoom, steps[0])
        return points / scale
    }

    /// Inner geometry readers can report the scaled window. Cap them to the layout box.
    static func fitted(_ measured: CGSize, limit: CGSize) -> CGSize {
        guard limit.width > 1, limit.height > 1 else { return measured }
        return CGSize(width: min(max(measured.width, 1), limit.width), height: min(max(measured.height, 1), limit.height))
    }
}

private struct DashboardZoomKey: EnvironmentKey {
    static let defaultValue = 1.0
}

private struct DashboardLayoutSizeKey: EnvironmentKey {
    static let defaultValue = CGSize.zero
}

extension EnvironmentValues {
    var dashboardZoom: Double {
        get { self[DashboardZoomKey.self] }
        set { self[DashboardZoomKey.self] = newValue }
    }

    var dashboardLayoutSize: CGSize {
        get { self[DashboardLayoutSizeKey.self] }
        set { self[DashboardLayoutSizeKey.self] = newValue }
    }
}

/// Measures the layout box, not the scaled window, and clips to it.
struct MeasuredPage<Content: View>: View {
    @Environment(\.dashboardLayoutSize) private var layoutSize
    @ViewBuilder var content: (CGSize) -> Content

    var body: some View {
        GeometryReader { geometry in
            let size = WindowZoom.fitted(geometry.size, limit: layoutSize)
            content(size)
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .clipped()
        }
    }
}

final class DashboardWindowState: ObservableObject {
    let shortcuts = FocusShortcuts()
    @Published var visible = false
    @Published var zoom: Double
    @Published var zoomHUD = false
    var resize: ((Bool, Bool, String, Bool) -> Void)?
    var updateChrome: ((Bool, Bool) -> Void)?
    private var hideZoomHUD: DispatchWorkItem?

    init() {
        let stored = UserDefaults.standard.double(forKey: "windowZoom")
        zoom = stored == 0 ? 1 : WindowZoom.steps[WindowZoom.nearestIndex(stored)]
    }

    func changeZoom(by direction: Int) {
        let next = WindowZoom.step(zoom, by: direction)
        if next != zoom {
            zoom = next
            UserDefaults.standard.set(next, forKey: "windowZoom")
        }
        zoomHUD = true
        hideZoomHUD?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.zoomHUD = false }
        hideZoomHUD = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: work)
    }
    var wantsLargeWindow = false
    var wantsSpotifyWindow = false
    var spotifyPosition = "bottom"
    var spotifyCenterLyrics = false

    func requestSize(large: Bool, showsSpotify: Bool, spotifyPosition: String, centerLyrics: Bool = false) {
        wantsLargeWindow = large
        wantsSpotifyWindow = showsSpotify && !large
        self.spotifyPosition = spotifyPosition
        self.spotifyCenterLyrics = centerLyrics && spotifyPosition == "center"
        resize?(large, wantsSpotifyWindow, spotifyPosition, self.spotifyCenterLyrics)
    }
}

private struct HoverNavButton: View {
    let title: String
    let icon: String
    let selected: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.callout.weight(selected ? .semibold : .regular))
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(selected ? Color.primary.opacity(0.09) : Color.primary.opacity(hovered ? 0.07 : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.12), value: hovered)
        .onHover { hovered = $0 }
    }
}

struct Dashboard: View {
    @ObservedObject var store: Store
    @ObservedObject var pomodoro: PomodoroController
    @ObservedObject var windowState: DashboardWindowState
    let isDemo: Bool
    let previewTimer: Bool
    var snapshot = false
    @AppStorage("expandedFocusMode") private var expanded = true
    @AppStorage("showSpotify") private var showSpotify = true
    @AppStorage("musicSource") private var musicSource = "auto"
    @AppStorage("spotifyPosition") private var spotifyPosition = "bottom"
    @AppStorage("spotifySplit") private var spotifySplit = 50.0
    @AppStorage("spotifyAlbumTint") private var spotifyAlbumTint = true
    @AppStorage("spotifyLargeArtwork") private var spotifyLargeArtwork = false
    @AppStorage("spotifyCenterLyrics") private var spotifyCenterLyrics = false
    @AppStorage("focusTimerPosition") private var focusTimerPosition = 50.0
    @AppStorage("focusSpotifyGap") private var focusSpotifyGap = 8.0
    @AppStorage("focusBottomSpotifyGap") private var focusBottomSpotifyGap = 16.0
    @AppStorage("focusDialScale") private var focusDialScale = 100.0
    @AppStorage("focusSpotifyWidth") private var focusSpotifyWidth = 100.0
    @State private var page: Page
    @State private var range: StatisticsRange
    @State private var selectedPeriod: Date?
    @State private var groupFilter: String?
    @State private var groupEditor: GroupEditorRequest?
    @State private var scheduleBlock = false
    @State private var exportSessions = false
    @AppStorage(FocusThemeCatalog.dialColorKey) private var dialColor = "007AFF"
    @AppStorage("timerMode") private var timerMode = "block"
    @AppStorage(PomodoroSettings.Key.display) private var pomodoroDisplay = PomodoroDisplay.digits
    @AppStorage("showBlockTimer") private var showBlockTimer = true
    @AppStorage("settingsStyle") private var settingsStyle = "popup"
    @State private var showSettings = false
    @State private var showLayoutControls = false
    @State private var showBlocklist = false
    @State private var blockMinutes: Double = 35

    private enum Page { case timer, history, groups, settings, blocklist }
    private var previewPomodoro: Bool {
        CommandLine.arguments.contains("--preview-pomodoro") || CommandLine.arguments.contains("--export-pomodoro")
    }
    private var previewSettings: Bool {
        CommandLine.arguments.contains("--preview-settings") || CommandLine.arguments.contains("--export-settings")
    }
    private var selectedTimerMode: String {
        if isDemo && previewPomodoro { return "pomodoro" }
        return showBlockTimer || store.running || store.startingBlock ? timerMode : "pomodoro"
    }
    private var largeTimer: Bool { isDemo ? previewTimer : expanded }
    private var settingsAsOverlay: Bool { settingsStyle == "overlay" || (isDemo && previewSettings) }
    private var useLargeWindow: Bool {
        page == .history || page == .blocklist || (page == .settings && settingsAsOverlay) || (page == .timer && largeTimer)
    }
    private var showsWeeklyCalendar: Bool { page == .history }

    private var useRegularSpotifyWindow: Bool { page == .timer && !largeTimer && showSpotify && !isDemo }

    init(store: Store, pomodoro: PomodoroController, windowState: DashboardWindowState, isDemo: Bool, previewTimer: Bool, snapshot: Bool = false) {
        self.store = store
        self.pomodoro = pomodoro
        self.windowState = windowState
        self.isDemo = isDemo
        self.previewTimer = previewTimer
        self.snapshot = snapshot
        let arguments = CommandLine.arguments
        let settingsPreview = arguments.contains("--preview-settings") || arguments.contains("--export-settings")
        let blocklistPreview = arguments.contains("--preview-blocklist") || arguments.contains("--export-blocklist")
        _page = State(initialValue: settingsPreview ? .settings : blocklistPreview ? .blocklist : (isDemo && !previewTimer ? .history : .timer))
        _range = State(initialValue: isDemo && arguments.contains("--preview-month") ? .month : .week)
    }

    var body: some View {
        let zoom = windowState.zoom
        GeometryReader { proxy in
            let viewport = proxy.size
            let layout = WindowZoom.layoutSize(fitting: viewport, zoom: zoom)
            ZStack(alignment: .topTrailing) {
                dashboardBody
                    .environment(\.dashboardZoom, zoom)
                    .environment(\.dashboardLayoutSize, layout)
                    .frame(width: layout.width, height: layout.height, alignment: .topLeading)
                    .clipped()
                    .scaleEffect(zoom, anchor: .center)
                    .frame(width: viewport.width, height: viewport.height)
                if windowState.zoomHUD {
                    Text("\(Int((zoom * 100).rounded()))%")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                        )
                        .padding(12)
                        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .topTrailing)))
                        .accessibilityLabel("Zoom \(Int((zoom * 100).rounded())) percent")
                }
            }
            .frame(width: viewport.width, height: viewport.height)
            .clipped()
        }
        .animation(.easeOut(duration: 0.16), value: windowState.zoomHUD)
        .animation(.easeOut(duration: 0.12), value: zoom)
        .onReceive(windowState.shortcuts.dashboardCommands) { invocation in
            invocation.handled = performShortcut(invocation)
        }
        .sheet(item: $groupEditor) { GroupEditor(store: store, original: $0.original) }
        .sheet(isPresented: $scheduleBlock) {
            CalendarPlanSheet(start: Calendar.current.date(byAdding: .hour, value: 1, to: .now) ?? .now,
                              minutes: Int(blockMinutes))
        }
        .sheet(isPresented: $exportSessions) {
            CalendarExportSheet(store: store, initialGroup: groupFilter)
        }
        .sheet(isPresented: $showBlocklist) {
            BlocklistEditor(isDemo: isDemo)
        }
        .environmentObject(windowState.shortcuts)
    }

    private var dashboardBody: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            switch page {
            case .timer:
                if largeTimer {
                    FocusMode(store: store, pomodoro: pomodoro, minutes: $blockMinutes, timerMode: selectedTimerMode,
                              musicEnabled: (showSpotify || isDemo) && !previewPomodoro,
                              windowActive: windowState.visible, isDemo: isDemo)
                } else { compactTimer }
            case .history:
                FocusCountdown(active: store.running && !store.blockPaused && windowState.visible, interval: FocusIdle.historyInterval) { date in
                    FocusHistory(store: store, isDemo: isDemo, now: max(date, Date()), editGroup: editGroup,
                                 deleteGroup: deleteGroup, range: $range, selected: $selectedPeriod, groupFilter: $groupFilter)
                }
            case .groups:
                groupManagement
            case .settings:
                settingsOverlay
            case .blocklist:
                BlocklistEditor(isDemo: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if showsWeeklyCalendar {
                WeeklyWindowMaterial()
                    .overlay(Color(nsColor: dashboardBackground).opacity(0.35))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            } else {
                Color(nsColor: dashboardBackground)
            }
        }
        .onAppear {
            if !snapshot {
                updateWindowSize()
                updateWindowChrome()
            }
        }
        .onChange(of: page) { _ in if !snapshot { updateWindowChrome() } }
        .onChange(of: range) { _ in if !snapshot { updateWindowChrome() } }
        .onChange(of: useLargeWindow) { _ in updateWindowSize() }
        .onChange(of: useRegularSpotifyWindow) { _ in updateWindowSize() }
        .onChange(of: spotifyPosition) { _ in updateWindowSize() }
        .onChange(of: settingsStyle) { style in
            if style == "overlay" {
                showSettings = false
                page = .settings
            } else if page == .settings {
                page = .timer
                showSettings = true
            }
            updateWindowSize()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("SelfControlTrackerSessionStarted"))) { _ in
            page = .timer
        }
    }

    private var toolbar: some View {
        HStack(spacing: useLargeWindow ? 12 : 7) {
            HStack(spacing: 4) {
                navButton("Timer", icon: "timer", destination: .timer)
                navButton("Statistics", icon: "chart.bar", destination: .history)
            }
            .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 0)
            if page == .history {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Button { exportSessions = true } label: { Label("Export", systemImage: "square.and.arrow.up") }
                            .help("Export study blocks to Apple Calendar, Google Calendar, Notion Calendar, or an ICS file.")
                            .fixedSize()
                            .buttonHover()
                        Button { scheduleBlock = true } label: { Label("Schedule", systemImage: "calendar.badge.plus") }
                            .fixedSize()
                            .buttonHover()
                    }
                    HStack(spacing: 6) {
                        Button { exportSessions = true } label: { Image(systemName: "square.and.arrow.up") }
                            .accessibilityLabel("Export sessions to Calendar")
                            .buttonHover()
                        Button { scheduleBlock = true } label: { Image(systemName: "calendar.badge.plus") }
                            .accessibilityLabel("Schedule Block")
                            .buttonHover()
                    }
                }
                .disabled(isDemo)
            }
            if page == .timer {
                if showBlockTimer {
                    TimerModePicker(mode: Binding(get: { selectedTimerMode }, set: { timerMode = $0 }))
                        .disabled(isDemo || store.running || store.startingBlock || pomodoro.cycle.isActive)
                }
                Button { showBlocklist = true } label: {
                    Image(systemName: "list.bullet.rectangle").frame(width: 20)
                }
                .buttonStyle(.borderless)
                .tint(focusControlTint)
                .accessibilityLabel("Edit blocklist")
                .help("Edit the apps and websites blocked by both timers")
                .disabled(isDemo)
                .buttonHover()

                let showsMusic = showSpotify || isDemo
                let stacksMusic = showsMusic && (spotifyPosition == "bottom" || spotifyPosition == "center")
                if largeTimer {
                    Button { showLayoutControls.toggle() } label: {
                        Label("Layout", systemImage: "slider.horizontal.3")
                    }
                    .tint(focusControlTint)
                    .help("Adjust the timer and music layout")
                    .buttonHover()
                    .popover(isPresented: $showLayoutControls) {
                        VStack(alignment: .leading, spacing: 12) {
                            if stacksMusic {
                                Slider(value: $focusTimerPosition, in: 20...80) {
                                    Text("Timer position")
                                } minimumValueLabel: {
                                    Text("Higher")
                                } maximumValueLabel: {
                                    Text("Lower")
                                }
                                .tint(focusActionTint)
                            }
                            TimerSizeSlider()
                            if stacksMusic {
                                Slider(value: spotifyPosition == "bottom" ? $focusBottomSpotifyGap : $focusSpotifyGap,
                                       in: 0...120) {
                                    Text("Spotify gap")
                                }
                                .tint(focusActionTint)
                                Slider(value: $focusSpotifyWidth, in: 60...140, step: 5) {
                                    Text("Spotify width")
                                }
                                .tint(focusActionTint)
                                .accessibilityValue("\(Int(focusSpotifyWidth)) percent")
                            } else if showsMusic {
                                Slider(value: $spotifySplit, in: 30...70) {
                                    Text("Timer width")
                                }
                                .tint(focusActionTint)
                                .accessibilityValue("\(Int(spotifySplit)) percent")
                            }
                            Button("Reset Layout") {
                                focusDialScale = 100
                                if stacksMusic {
                                    focusTimerPosition = 50
                                    focusSpotifyWidth = 100
                                    if spotifyPosition == "bottom" {
                                        focusBottomSpotifyGap = 16
                                    } else {
                                        focusSpotifyGap = 8
                                    }
                                } else if showsMusic {
                                    spotifySplit = 50
                                }
                            }
                        }
                        .padding(16)
                        .frame(width: 320)
                    }
                }
                Button {
                    expanded.toggle()
                } label: {
                    Image(systemName: largeTimer ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .frame(width: 20)
                }
                .buttonStyle(.borderless)
                .tint(focusControlTint)
                .accessibilityLabel(largeTimer ? "Compact" : "Focus Mode")
                .help(largeTimer ? "Compact" : "Focus Mode")
                .disabled(isDemo)
                .buttonHover()
            }
            Button(action: toggleSettings) {
                Image(systemName: page == .settings || showSettings ? "gearshape.fill" : "gearshape").frame(width: 20)
            }
            .buttonStyle(.borderless)
            .tint(focusControlTint)
            .accessibilityLabel("Settings")
            .help(settingsAsOverlay ? "Open settings overlay" : "Open settings popup")
            .buttonHover()
            .popover(isPresented: Binding(
                get: { showSettings && !settingsAsOverlay },
                set: { showSettings = $0 }
            ), arrowEdge: .bottom) {
                ScrollView {
                    settingsForm
                }
                .frame(width: 440)
                .frame(maxHeight: 560)
            }

        }
        .padding(.horizontal, WindowZoom.screenInset(useLargeWindow ? 22 : 10, zoom: windowState.zoom))
        .padding(.vertical, useLargeWindow ? 12 : 7)
    }

    private var settingsOverlay: some View {
        VStack(spacing: 0) {
            ScrollView {
                settingsForm
                    .frame(maxWidth: 620, alignment: .leading)
                    .frame(maxWidth: .infinity)
            }
            Divider()
            HStack {
                Text("Settings stay over this window until you close them.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done") { page = .timer }
                    .keyboardShortcut(.cancelAction)
                    .buttonHover()
            }
            .padding(.horizontal, WindowZoom.screenInset(22, zoom: windowState.zoom))
            .padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var settingsForm: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Settings").font(.headline)

            settingsSection("Window") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Open settings as")
                    Picker("Open settings as", selection: $settingsStyle) {
                        Text("Popup").tag("popup")
                        Text("Overlay").tag("overlay")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .help("Popup opens next to the gear. Overlay fills this window.")
                }
            }

            settingsSection("Theme") {
                FocusThemeSettings()
            }

            settingsSection("Focus") {
                Toggle("Expanded Focus Mode", isOn: $expanded)
                    .onChange(of: expanded) { _ in page = .timer }
                Toggle("Show music panel", isOn: $showSpotify)
                if showSpotify {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Music source")
                        Picker("Music source", selection: $musicSource) {
                            Text("Automatic").tag("auto")
                            Text("Spotify").tag("spotify")
                            Text("Apple Music").tag("music")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .help("Automatic uses whichever player is playing, or the one that is open.")
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Panel position")
                        Picker("Panel position", selection: $spotifyPosition) {
                            Text("Bottom").tag("bottom")
                            Text("Left").tag("left")
                            Text("Center").tag("center")
                            Text("Right").tag("right")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                    Toggle("Tint panel from album art", isOn: $spotifyAlbumTint)
                    Toggle("Use large album artwork", isOn: $spotifyLargeArtwork)
                    if spotifyPosition == "center" {
                        Toggle("Show lyrics on the right", isOn: $spotifyCenterLyrics)
                            .onChange(of: spotifyCenterLyrics) { _ in updateWindowSize() }
                    }

                    if spotifyPosition != "center" && spotifyPosition != "bottom" {
                        HStack {
                            Text("Timer").font(.caption)
                            Spacer()
                            Text("\(Int(spotifySplit)) / \(Int(100 - spotifySplit))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("Music").font(.caption)
                        }
                        Slider(value: $spotifySplit, in: 30...70, step: 5)
                            .tint(focusActionTint)
                            .accessibilityLabel("Timer and music split")
                            .accessibilityValue("\(Int(spotifySplit)) percent timer")
                        HStack(spacing: 6) {
                            splitPreset("1:1", 50)
                            splitPreset("60/40", 60)
                            splitPreset("70/30", 70)
                        }
                    }
                }
            }

            settingsSection("Block") {
                Toggle("Show Block timer", isOn: $showBlockTimer)
                    .disabled(isDemo || store.running || store.startingBlock || pomodoro.cycle.isActive)
                Text("Turn this off to show only Pomodoro. Pomodoro focus rounds still use your blocklist.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !isDemo {
                    if FocusBlock.touchIDConfigured {
                        FocusTouchIDSettings(disabled: store.running || store.startingBlock)
                    } else {
                        Text("Touch ID for sudo is not configured on this Mac, so Focus will ask for your administrator password. To enable it, add `auth sufficient pam_tid.so` to `/etc/pam.d/sudo_local`.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Button {
                    showSettings = false
                    showBlocklist = true
                } label: {
                    Label("Edit blocklist…", systemImage: "list.bullet.rectangle")
                }
                .help("Choose the websites and apps this block closes.")
                .buttonHover()
                Button {
                    showSettings = false
                    promptExtend()
                } label: {
                    Label("Extend block…", systemImage: "goforward.plus")
                }
                .disabled(isDemo || !store.running)
                .help(store.running
                      ? "Add minutes to the block that is already running."
                      : "Start a block first, then add more time here.")
                .buttonHover()
                Text(store.running
                     ? "Pause freezes the countdown while you step away. The block stays on, and it still cannot be ended early."
                     : "You can add time once a block starts. Pause freezes the countdown without ending the block.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            FocusShortcutSettings()
            Divider()

            settingsSection("End sound") {
                SessionEndSoundControls(showsHeading: false)
                Text("Plays with the green finish HUD when a block or Pomodoro phase ends.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            settingsSection("Spotify") {
                if showSpotify {
                    Button("Queue account…") {
                        page = .timer
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NotificationCenter.default.post(name: Notification.Name("SelfControlTrackerSpotifyAccount"), object: nil) }
                    }
                    .help("Sign in with Spotify Web API to show the upcoming queue.")
                    .buttonHover()
                } else {
                    Text("Turn on the music panel and use Spotify to connect queue access.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            settingsSection("Organization") {
                Button("Manage groups") { page = .groups; showSettings = false }
                    .buttonHover()
                Button {
                    showSettings = false
                    page = .history
                    exportSessions = true
                } label: {
                    Label("Export sessions…", systemImage: "square.and.arrow.up")
                }
                .help("Export study blocks to Apple Calendar, Google Calendar, Notion Calendar, or an ICS file.")
                .disabled(isDemo)
                .buttonHover()
            }

            settingsSection("About", showsDivider: false) {
                FocusAboutSettings(isDemo: isDemo)
            }
        }
        .toggleStyle(.checkbox)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func settingsSection<Content: View>(_ title: String, showsDivider: Bool = true, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
            if showsDivider { Divider().padding(.top, 4) }
        }
    }

    private func splitPreset(_ title: String, _ value: Double) -> some View {
        Button(title) { spotifySplit = value }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .help("Set layout to \(title)")
            .buttonHover()
    }

    private func navButton(_ title: String, icon: String, destination: Page) -> some View {
        HoverNavButton(title: title, icon: icon, selected: page == destination) {
            page = destination
        }
        .accessibilityAddTraits(page == destination ? .isSelected : [])
    }

    private var showsPomodoro: Bool {
        if pomodoro.cycle.phase == .focus || pomodoro.cycle.phase.isBreak { return true }
        return !store.running && (selectedTimerMode == "pomodoro" || pomodoro.cycle.isActive)
    }

    @ViewBuilder private var compactTimer: some View {
        if showSpotify && !isDemo {
            MeasuredPage { size in
                let inset = WindowZoom.screenInset(22, zoom: windowState.zoom)
                let contentWidth = max(0, size.width - inset * 2)
                ScrollView(.vertical) {
                    Group {
                        if spotifyPosition == "bottom" {
                            VStack(spacing: 16) {
                                compactTimerContent
                                    .frame(maxWidth: .infinity)
                                SpotifyPanel(active: windowState.visible, isDemo: false)
                                    .frame(maxWidth: min(760, contentWidth))
                                    .frame(minHeight: 180)
                            }
                        } else if spotifyPosition == "center" {
                            VStack(spacing: 12) {
                                Spacer(minLength: 4)
                                compactTimerContent
                                    .frame(maxWidth: .infinity)
                                Spacer(minLength: 8)
                                SpotifyPanel(
                                    active: windowState.visible,
                                    isDemo: false,
                                    lyricsPlacement: spotifyCenterLyrics ? .trailing : .below
                                )
                                .frame(maxWidth: min(spotifyCenterLyrics ? 920 : 660, contentWidth))
                            }
                            .frame(minHeight: size.height)
                        } else {
                            let widths = FocusMode.sidePaneWidths(total: contentWidth, split: spotifySplit)
                            HStack(spacing: 0) {
                                if spotifyPosition == "left" {
                                    SpotifyPanel(active: windowState.visible, isDemo: false)
                                        .frame(width: widths.spotify, alignment: .topLeading)
                                        .clipped()
                                    FocusSplitDivider(width: contentWidth, timerIsLeft: false, split: $spotifySplit)
                                    compactTimerContent.frame(width: widths.timer).clipped()
                                } else {
                                    compactTimerContent.frame(width: widths.timer).clipped()
                                    FocusSplitDivider(width: contentWidth, timerIsLeft: true, split: $spotifySplit)
                                    SpotifyPanel(active: windowState.visible, isDemo: false)
                                        .frame(width: widths.spotify, alignment: .topLeading)
                                        .clipped()
                                }
                            }
                            .frame(minHeight: size.height)
                        }
                    }
                    .frame(width: contentWidth, alignment: .center)
                    .clipped()
                    .padding(.horizontal, inset)
                    .frame(width: size.width, alignment: .top)
                }
            }
        } else if showsPomodoro {
            GeometryReader { geometry in
                ScrollView {
                    compactTimerContent.frame(minHeight: geometry.size.height)
                }
            }
        } else {
            compactTimerContent
        }
    }

    private var compactTimerContent: some View {
        VStack(spacing: 16) {
            if showsPomodoro {
                PomodoroPanel(store: store, pomodoro: pomodoro, disabled: isDemo, windowActive: windowState.visible)
            } else if store.running, let session = store.sessions.first(where: { $0.actualEnd == nil }) {
                HStack(spacing: 6) {
                    Circle().fill(store.displayColor(session.name)).frame(width: 8, height: 8)
                    Text(session.name == "Focus session" ? "No group" : session.name).lineLimit(1)
                    SessionGroupButton(store: store, session: session)
                }
                .font(.callout).foregroundStyle(.secondary)
                FocusCountdown(active: windowState.visible && !store.blockPaused) { date in
                    let seconds = store.blockPaused ? store.blockPausedRemaining : session.plannedEnd.timeIntervalSince(date)
                    VStack(spacing: 4) {
                        Text(countdownText(seconds))
                            .font(.system(size: 42)).monospacedDigit().lineLimit(1)
                        if store.blockPaused {
                            Text("Paused").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                BlockTimeControls(disabled: isDemo, extend: { store.extendBlock(by: $0) }, custom: { promptExtendBlock(store) },
                                  paused: store.blockPaused, pause: isDemo ? nil : { store.toggleBlockPause() })
            } else {
                Text(store.status).font(.headline)
                BlockStartControls(store: store, minutes: $blockMinutes, disabled: isDemo || store.running)
            }
            if let error = store.readError {
                Text(error).font(.caption).foregroundStyle(.red).multilineTextAlignment(.center)
            }
            Button("Groups") { page = .groups }
                .buttonHover()
                .padding(.top, 4)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func updateWindowChrome() {
        windowState.updateChrome?(page == .settings, showsWeeklyCalendar)
    }

    private func toggleSettings() {
        if settingsAsOverlay {
            showSettings = false
            page = page == .settings ? .timer : .settings
        } else {
            if page == .settings { page = .timer }
            showSettings.toggle()
        }
    }

    private func performShortcut(_ invocation: FocusShortcutInvocation) -> Bool {
        let action = invocation.action
        switch action {
        case .settings:
            toggleSettings()
            return true
        case .zoomIn, .zoomOut, .actualSize:
            let step = action == .zoomIn ? 1 : action == .zoomOut ? -1 : 0
            windowState.changeZoom(by: step)
            return true
        default: break
        }
        guard !showSettings, !showLayoutControls, page != .settings else { return false }
        switch action {
        case .timerPage:
            page = .timer
            return true
        case .statistics:
            page = .history
            return true
        default: break
        }
        guard page == .timer, !isDemo else { return false }
        switch action {
        case .blocklist:
            showBlocklist = true
        case .focusMode:
            expanded.toggle()
        case .timerMode:
            guard showBlockTimer, !store.running, !store.startingBlock, !pomodoro.cycle.isActive else { return false }
            timerMode = selectedTimerMode == "pomodoro" ? "block" : "pomodoro"
        case .pauseTimer:
            if pomodoro.cycle.isBreakRunning { pomodoro.togglePause() }
            else if store.running { store.toggleBlockPause() }
            else { return false }
        case .extend15, .extend30, .extendCustom:
            guard store.running, !store.startingBlock, !pomodoro.cycle.phase.isBreak else { return false }
            if action == .extendCustom { promptExtendBlock(store) }
            else { store.extendBlock(by: action == .extend15 ? 15 : 30) }
        case .dialLarger, .dialSmaller:
            let hasDial = showsPomodoro ? pomodoroDisplay == .dial : largeTimer
            guard hasDial else { return false }
            let range = TimerSizeSlider.range
            focusDialScale = min(range.upperBound, max(range.lowerBound, focusDialScale + (action == .dialLarger ? 5 : -5)))
        default:
            windowState.shortcuts.timerCommands.send(invocation)
            return invocation.handled
        }
        return true
    }

    private func updateWindowSize() {
        windowState.requestSize(
            large: useLargeWindow,
            showsSpotify: useRegularSpotifyWindow,
            spotifyPosition: spotifyPosition,
            centerLyrics: spotifyCenterLyrics
        )
    }

    private var groupManagement: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Groups").font(.title2.weight(.semibold))
                Spacer()
                Button("New Group") { groupEditor = GroupEditorRequest(original: nil) }
                    .buttonHover()
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(store.groups(), id: \.self) { name in
                        GroupActions(name: name, duration: nil, color: store.displayColor(name),
                                     rename: { editGroup(name) }, remove: { deleteGroup(name) })
                        Divider()
                    }
                    if store.groups().isEmpty {
                        Text("Create a group to track focus time by subject.")
                            .foregroundStyle(.secondary).padding(.vertical, 20)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: 670)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func promptExtend() {
        promptExtendBlock(store)
    }

    private func editGroup(_ name: String) { groupEditor = GroupEditorRequest(original: name) }

    private func deleteGroup(_ name: String) {
        let alert = NSAlert()
        alert.messageText = "Delete this group?"
        alert.informativeText = "Its sessions will stay in your history without a subject."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            do {
                try store.deleteGroup(name)
                if groupFilter == name { groupFilter = nil }
            } catch { NSAlert(error: error).runModal() }
        }
    }
}
