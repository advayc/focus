import AppKit
import SwiftUI

struct BlockStartControls: View {
    @ObservedObject var store: Store
    @Binding var minutes: Double
    var disabled = false
    var dialEditingAvailable = false
    @State private var editing = false
    @State private var draft = ""
    @FocusState private var durationFocused: Bool

    private struct ScalePoint {
        let position: Double
        let minutes: Double
    }

    private static let durationScale = [
        ScalePoint(position: 0, minutes: Double(minBlockMinutes)),
        ScalePoint(position: 0.12, minutes: 60),
        ScalePoint(position: 0.85, minutes: 600),
        ScalePoint(position: 1, minutes: Double(maxBlockMinutes))
    ]

    private var sliderPosition: Binding<Double> {
        Binding(
            get: { Self.interpolate(minutes, from: \.minutes, to: \.position) },
            set: { position in
                let value = Self.interpolate(position, from: \.position, to: \.minutes)
                minutes = Self.clamp(value > 600 ? (value / 15).rounded() * 15 : value)
            }
        )
    }

    var body: some View {
        VStack(spacing: 10) {
            if !dialEditingAvailable {
                BlockGroupPicker(store: store)
            }
            Stepper(value: $minutes, in: Double(minBlockMinutes)...Double(maxBlockMinutes), step: 1) {
                HStack {
                    Text("Block length").foregroundStyle(.secondary)
                    Spacer()
                    if editing {
                        TextField("Minutes or h:mm:ss", text: $draft)
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .frame(width: 100)
                            .focused($durationFocused)
                            .onSubmit { finishEdit(save: true) }
                            .onExitCommand { finishEdit(save: false) }
                            .monospacedDigit()
                    } else {
                        Text(durationText(minutes * 60)).monospacedDigit()
                    }
                }
            }
            .font(.callout)
            .accessibilityLabel("Block length, one-minute adjustment")
            .accessibilityValue("\(Int(minutes)) minutes")
            Slider(value: sliderPosition, in: 0...1)
                .tint(focusActionTint)
                .accessibilityLabel("Block length")
                .accessibilityValue("\(Int(minutes)) minutes")
            Button(store.startingBlock ? "Starting…" : "Start Block", action: startBlock)
            .buttonStyle(.borderedProminent)
            .tint(focusActionTint)
            .controlSize(.large)
            .keyboardShortcut(dialEditingAvailable || editing ? nil : .defaultAction)
        }
        .frame(maxWidth: dialEditingAvailable ? 560 : 340)
        .onFocusTimerShortcut(performShortcut)
        .onChange(of: durationFocused) { focused in
            if editing && !focused { finishEdit(save: true) }
        }
        .disabled(store.startingBlock || disabled)
    }

    private func startBlock() {
        if editing { finishEdit(save: true) }
        store.startBlock(minutes: Int(minutes.rounded()))
    }

    private func finishEdit(save: Bool) {
        if save, let value = FocusDial.parseMinutes(draft) { minutes = value }
        editing = false
        durationFocused = false
    }

    private func performShortcut(_ action: FocusShortcutAction) -> Bool {
        guard !disabled, !store.startingBlock, !store.clearingBlock, !editing else { return false }
        switch action {
        case .startTimer:
            startBlock()
        case .durationUp, .durationDown:
            minutes = Self.clamp(minutes + (action == .durationUp ? 1 : -1))
        case .editDuration where !dialEditingAvailable:
            draft = FocusDial.editText(for: minutes)
            editing = true
            DispatchQueue.main.async { durationFocused = true }
        default:
            return false
        }
        return true
    }

    private static func interpolate(
        _ value: Double,
        from input: KeyPath<ScalePoint, Double>,
        to output: KeyPath<ScalePoint, Double>
    ) -> Double {
        for (lower, upper) in zip(durationScale, durationScale.dropFirst()) {
            guard value <= upper[keyPath: input] else { continue }
            let fraction = (value - lower[keyPath: input]) / (upper[keyPath: input] - lower[keyPath: input])
            return lower[keyPath: output] + fraction * (upper[keyPath: output] - lower[keyPath: output])
        }
        return durationScale[durationScale.count - 1][keyPath: output]
    }

    static func clamp(_ value: Double) -> Double {
        min(Double(maxBlockMinutes), max(Double(minBlockMinutes), value.rounded()))
    }
}

/// Chooses the group for the next block. `.caption` sits under the dial; `.row` is the compact control.
struct BlockGroupPicker: View {
    enum Style {
        case caption
        case row
    }

    @ObservedObject var store: Store
    var style: Style = .row
    @State private var editor: GroupEditorRequest?

    private var groupChoices: [String] {
        let current = store.rememberedGroup()
        var names = store.groups()
        if !current.isEmpty && !names.contains(where: { $0 == current }) {
            names.insert(current, at: 0)
        }
        return names
    }

    private var current: String { store.rememberedGroup() }
    private var currentTitle: String { current.isEmpty ? "Choose Group" : current }

    var body: some View {
        Group {
            if groupChoices.isEmpty {
                Button {
                    editor = GroupEditorRequest(original: nil)
                } label: {
                    Label("New Group", systemImage: "plus")
                }
                .controlSize(.small)
            } else {
                picker
            }
        }
        .sheet(item: $editor) { GroupEditor(store: store, original: $0.original) }
        .fixedSize(horizontal: style == .caption, vertical: true)
        .frame(maxWidth: style == .row ? .infinity : nil)
    }

    private var picker: some View {
        HStack(spacing: 5) {
            if !current.isEmpty {
                Circle()
                    .fill(store.displayColor(current))
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
            }
            Menu {
                Button("New Group…") { editor = GroupEditorRequest(original: nil) }
                if groupChoices.contains(current) {
                    Button("Edit Selected Group…") { editor = GroupEditorRequest(original: current) }
                }
                Divider()
                item("No group", selected: current.isEmpty) { store.rememberGroup("") }
                ForEach(groupChoices, id: \.self) { name in
                    item(name, selected: sameGroup(name, current)) { store.rememberGroup(name) }
                }
            } label: {
                Text(currentTitle)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .frame(maxWidth: 150, alignment: .leading)
            }
            .menuStyle(.borderlessButton)
            .tint(focusControlTint)
            .menuIndicator(.visible)
            .help(current.isEmpty ? "Choose a group" : current)
            .accessibilityLabel("Group")
            .accessibilityValue(current.isEmpty ? "No group" : current)
        }
    }

    private func item(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if selected {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }
}

struct BlockTimeControls<AdditionalActions: View>: View {
    var disabled: Bool
    let extend: (Int) -> Void
    let custom: () -> Void
    var approvalID: String?
    var paused = false
    var pause: (() -> Void)?
    let additionalActions: () -> AdditionalActions

    init(disabled: Bool = false, extend: @escaping (Int) -> Void, custom: @escaping () -> Void,
         approvalID: String? = nil, paused: Bool = false, pause: (() -> Void)? = nil,
         @ViewBuilder additionalActions: @escaping () -> AdditionalActions = { EmptyView() }) {
        self.disabled = disabled
        self.extend = extend
        self.custom = custom
        self.approvalID = approvalID
        self.paused = paused
        self.pause = pause
        self.additionalActions = additionalActions
    }

    var body: some View {
        VStack(spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    extensionButtons
                    additionalActions()
                }
                VStack(spacing: 8) {
                    extensionButtons
                    additionalActions()
                }
            }
            if let approvalID {
                FocusApprovalButton(id: approvalID)
                    .disabled(disabled)
            }
        }
    }

    private var extensionButtons: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                pauseButton
                extendButton(15)
                extendButton(30)
                customButton
            }
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    pauseButton
                    extendButton(15)
                }
                HStack(spacing: 8) {
                    extendButton(30)
                    customButton
                }
            }
        }
    }

    @ViewBuilder private var pauseButton: some View {
        if let pause {
            Button(paused ? "Resume" : "Pause", action: pause)
                .controlSize(.small)
                .disabled(disabled)
                .help(paused
                      ? "Continue the countdown."
                      : "Freeze the countdown while you step away. The block stays on.")
                .buttonHover()
        }
    }

    private var customButton: some View {
        Button("Custom…", action: custom)
            .controlSize(.small)
            .disabled(disabled)
            .help("Add a different number of minutes to this block.")
            .buttonHover()
    }

    private func extendButton(_ minutes: Int) -> some View {
        Button("+\(minutes) min") { extend(minutes) }
            .controlSize(.small)
            .disabled(disabled)
            .help("Add \(minutes) minutes to this block.")
            .accessibilityLabel("Add \(minutes) minutes")
            .buttonHover()
    }
}

struct FocusSplitDivider: View {
    let width: CGFloat
    let timerIsLeft: Bool
    @Binding var split: Double
    @State private var hovered = false
    @State private var dragging = false
    @State private var dragStartSplit: Double?

    var body: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: 12)
            .overlay(alignment: .center) {
                if hovered || dragging {
                    HStack(spacing: 1) {
                        Image(systemName: "chevron.left")
                        Image(systemName: "chevron.right")
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 7)
                    .frame(height: 36)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
                }
            }
            .contentShape(Rectangle())
            .onHover { hovering in
                hovered = hovering
                if hovering {
                    NSCursor.resizeLeftRight.push()
                } else {
                    NSCursor.pop()
                }
            }
            .animation(.easeOut(duration: 0.12), value: hovered)
            .animation(.easeOut(duration: 0.12), value: dragging)
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        if dragStartSplit == nil { dragStartSplit = split }
                        dragging = true
                        let movement = timerIsLeft ? value.translation.width : -value.translation.width
                        let timerWidth = max(300, width * ((dragStartSplit ?? split) / 100)) + movement
                        split = min(70, max(30, Double(timerWidth / width * 100))).rounded()
                    }
                    .onEnded { _ in
                        dragging = false
                        dragStartSplit = nil
                    }
            )
            .help("Drag to resize the timer and music areas")
    }
}

struct FocusMode: View {
    @ObservedObject var store: Store
    @ObservedObject var pomodoro: PomodoroController
    @Binding var minutes: Double
    let timerMode: String
    let musicEnabled: Bool
    let windowActive: Bool
    let isDemo: Bool
    @AppStorage("spotifyPosition") private var spotifyPosition = "bottom"
    @AppStorage("spotifySplit") private var spotifySplit = 50.0
    @AppStorage("spotifyCenterLyrics") private var spotifyCenterLyrics = false
    @AppStorage("focusTimerPosition") private var timerPosition = 50.0
    @AppStorage("focusSpotifyGap") private var spotifyGap = 8.0
    @AppStorage("focusBottomSpotifyGap") private var bottomSpotifyGap = 16.0
    @AppStorage("focusDialScale") private var dialScale = 100.0
    @AppStorage("focusSpotifyWidth") private var spotifyWidth = 100.0
    @Environment(\.dashboardZoom) private var dashboardZoom

    private var activeSession: Session? {
        guard store.running else { return nil }
        return store.sessions.first { $0.actualEnd == nil }
    }

    var body: some View {
        MeasuredPage { size in
            let inset = WindowZoom.screenInset(22, zoom: dashboardZoom)
            let contentWidth = max(0, size.width - inset * 2)
            Group {
                if musicEnabled {
                    splitLayout(width: contentWidth, height: size.height)
                } else {
                    timerSection(diameter: scaledDial(min(324, max(208, size.height * 0.46)), width: contentWidth))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(width: contentWidth, height: size.height, alignment: .topLeading)
            .clipped()
            .padding(.horizontal, inset)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
        }
    }

    @ViewBuilder private func splitLayout(width: CGFloat, height: CGFloat) -> some View {
        // `width` is already inside the side margin. Panes have to stay inside it.
        let available = max(0, width)
        if spotifyPosition == "bottom" {
            verticalTimerAndSpotify(
                height: height,
                diameter: scaledDial(min(280, max(208, height * 0.34)), width: available),
                panelWidth: scaledPanelWidth(760, available: available),
                lyricsPlacement: .below,
                timerPosition: timerPosition,
                spacing: bottomSpotifyGap
            )
        } else if spotifyPosition == "center" {
            let sideLyrics = spotifyCenterLyrics
            let panelWidth = scaledPanelWidth(sideLyrics ? 920 : 660, available: available)
            let diameter = scaledDial(min(300, max(208, height * 0.38)), width: available)
            verticalTimerAndSpotify(
                height: height,
                diameter: diameter,
                panelWidth: panelWidth,
                lyricsPlacement: sideLyrics ? .trailing : .below,
                timerPosition: timerPosition,
                spacing: spotifyGap
            )
        } else {
            let widths = Self.sidePaneWidths(total: available, split: spotifySplit)
            let diameter = scaledDial(min(300, max(208, height * 0.42)), width: widths.timer)
            HStack(spacing: 0) {
                if spotifyPosition == "left" {
                    spotifyPanel(width: widths.spotify, lyricsPlacement: .below)
                    splitDivider(width: available, timerIsLeft: false)
                    timerSection(diameter: diameter)
                        .frame(width: widths.timer)
                        .frame(maxHeight: .infinity)
                        .clipped()
                } else {
                    timerSection(diameter: diameter)
                        .frame(width: widths.timer)
                        .frame(maxHeight: .infinity)
                        .clipped()
                    splitDivider(width: available, timerIsLeft: true)
                    spotifyPanel(width: widths.spotify, lyricsPlacement: .below)
                }
            }
            .frame(width: available, height: height, alignment: .center)
            .clipped()
        }
    }

    private func scaledDial(_ diameter: CGFloat, width: CGFloat) -> CGFloat {
        min(max(0, width), diameter * dialScale / 100)
    }

    private func scaledPanelWidth(_ width: CGFloat, available: CGFloat) -> CGFloat {
        min(available, max(min(360, width), width * spotifyWidth / 100))
    }

    private func verticalTimerAndSpotify(height: CGFloat, diameter: CGFloat, panelWidth: CGFloat,
                                         lyricsPlacement: SpotifyLyricsPlacement,
                                         timerPosition: Double, spacing: CGFloat) -> some View {
        ScrollView {
            CenteredFocusLayout(viewportHeight: height, dialDiameter: diameter,
                                timerPosition: timerPosition, spacing: spacing) {
                timerSection(diameter: diameter)
                    .fixedSize(horizontal: false, vertical: true)
                spotifyPanel(width: panelWidth, lyricsPlacement: lyricsPlacement)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func spotifyPanel(width: CGFloat, lyricsPlacement: SpotifyLyricsPlacement) -> some View {
        // Top pin: a centered clip hid the Queue / Lyrics bar once lyrics opened.
        CappedTopHeight(fallbackMaxHeight: heightLimit) {
            SpotifyPanel(active: windowActive, isDemo: isDemo, lyricsPlacement: lyricsPlacement)
        }
        .frame(width: max(0, width), alignment: .topLeading)
        .clipped()
    }

    /// Keeps timer + divider + Spotify inside `total` without overflowing when the window is narrow.
    static func sidePaneWidths(total: CGFloat, split: Double, divider: CGFloat = 12, minPane: CGFloat = 260) -> (timer: CGFloat, spotify: CGFloat) {
        let usable = max(0, total - divider)
        guard usable > 0 else { return (0, 0) }
        var timer = usable * split / 100
        if usable >= minPane * 2 {
            timer = min(max(minPane, timer), usable - minPane)
        }
        return (timer.rounded(.down), (usable - timer).rounded(.down))
    }

    private var heightLimit: CGFloat { 560 }

    private func splitDivider(width: CGFloat, timerIsLeft: Bool) -> some View {
        FocusSplitDivider(width: width, timerIsLeft: timerIsLeft, split: $spotifySplit)
    }

    private func timerSection(diameter: CGFloat) -> some View {
        VStack(spacing: 16) {
            if pomodoro.cycle.phase == .focus || pomodoro.cycle.phase.isBreak || (!store.running && (timerMode == "pomodoro" || pomodoro.cycle.isActive)) {
                PomodoroPanel(store: store, pomodoro: pomodoro, disabled: isDemo,
                              large: true, diameter: diameter, windowActive: windowActive)
            } else if let session = activeSession {
                FocusCountdown(active: windowActive) { date in
                    FocusDial(store: store, session: session, minutes: $minutes, now: date, diameter: diameter,
                              groupName: session.name, groupColor: store.displayColor(session.name))
                }
                SessionGroupButton(store: store, session: session)
                    .frame(maxWidth: 380)
                BlockTimeControls(disabled: isDemo, extend: { store.extendBlock(by: $0) }, custom: { promptExtendBlock(store) }, approvalID: store.activeApprovalID,
                                  paused: store.blockPaused, pause: isDemo ? nil : { store.toggleBlockPause() })
            } else {
                let group = store.rememberedGroup()
                FocusDial(store: store, session: nil, minutes: $minutes, now: .now, diameter: diameter,
                          groupName: group.isEmpty ? nil : group,
                          groupColor: group.isEmpty ? .secondary : store.displayColor(group),
                          picksGroup: true)
                BlockStartControls(store: store, minutes: $minutes, disabled: isDemo || store.running, dialEditingAvailable: true)
            }
            if let error = store.readError {
                Text(error).foregroundStyle(.red).font(.callout).multilineTextAlignment(.center)
            }
        }
    }
}

/// Keeps the music card's header in view. A bounded parent height is the cap;
/// an unbounded proposal falls back so stacked Focus Mode does not grow without limit.
private struct CappedTopHeight: Layout {
    var fallbackMaxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let ideal = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        let cap: CGFloat
        if let height = proposal.height, height.isFinite, height > 1 {
            cap = height
        } else {
            cap = fallbackMaxHeight
        }
        return CGSize(width: proposal.width ?? ideal.width, height: min(max(0, ideal.height), cap))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

private struct CenteredFocusLayout: Layout {
    let viewportHeight: CGFloat
    let dialDiameter: CGFloat
    let timerPosition: Double
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let childProposal = ProposedViewSize(width: proposal.width, height: nil)
        let timer = subviews[0].sizeThatFits(childProposal)
        let spotify = subviews[1].sizeThatFits(childProposal)
        return CGSize(width: proposal.width ?? max(timer.width, spotify.width),
                      height: max(viewportHeight, timer.height + spacing + spotify.height + 24))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let childProposal = ProposedViewSize(width: bounds.width, height: nil)
        let timerHeight = subviews[0].sizeThatFits(childProposal).height
        let spotifyHeight = subviews[1].sizeThatFits(childProposal).height
        let preferredTop = bounds.minY + viewportHeight * timerPosition / 100 - dialDiameter / 2
        let lastFittingTop = bounds.maxY - timerHeight - spacing - spotifyHeight - 12
        let top = max(bounds.minY + 12, min(preferredTop, lastFittingTop))

        subviews[0].place(at: CGPoint(x: bounds.midX, y: top), anchor: .top, proposal: childProposal)
        subviews[1].place(at: CGPoint(x: bounds.midX, y: top + timerHeight + spacing),
                          anchor: .top, proposal: childProposal)
    }
}

struct TimerSizeSlider: View {
    static let range = 60.0...140.0
    @AppStorage("focusDialScale") private var scale = 100.0

    var body: some View {
        HStack(spacing: 10) {
            Text("Timer size").accessibilityHidden(true)
            Slider(value: $scale, in: Self.range, step: 5) {
                Text("Timer size")
            }
            .tint(focusActionTint)
            .labelsHidden()
            .accessibilityValue("\(Int(scale)) percent")
            Text("\(Int(scale))%")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 40, alignment: .trailing)
                .accessibilityHidden(true)
        }
    }
}

struct FocusDial: View {
    @ObservedObject var store: Store
    let session: Session?
    @Binding var minutes: Double
    let now: Date
    let diameter: CGFloat
    let groupName: String?
    let groupColor: Color
    var picksGroup = false

    @AppStorage(FocusThemeCatalog.dialColorKey) private var dialColor = "007AFF"
    @State private var showDialSettings = false
    @State private var editing = false
    @State private var draft = ""
    @FocusState private var fieldFocused: Bool

    private var remaining: TimeInterval {
        if session != nil && store.blockPaused { return store.blockPausedRemaining }
        return session.map { max(0, $0.plannedEnd.timeIntervalSince(now)) } ?? minutes * 60
    }
    private var fraction: Double {
        guard let session else { return 1 }
        return min(1, remaining / max(1, session.plannedEnd.timeIntervalSince(session.start)))
    }
    private var accent: Color { FocusThemeColor.color(dialColor) }
    private var time: String { clockFace(remaining) }
    private var groupLabel: String? {
        let name = groupName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if name.isEmpty || sameGroup(name, "Focus session") { return nil }
        return name
    }
    private var caption: String {
        if session == nil {
            if editing { return "Minutes, 1h30m, or h:mm:ss" }
            return groupLabel ?? "Ready to focus"
        }
        if store.blockPaused { return "Paused" }
        return groupLabel ?? "No group"
    }

    var body: some View {
        ZStack {
            Circle().strokeBorder(Color.primary.opacity(0.10), lineWidth: 8)
            Circle().inset(by: 4)
                .trim(from: 0, to: fraction)
                .stroke(accent, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                .rotationEffect(.degrees(-90))
            VStack(spacing: 8) {
                if session == nil && editing {
                    TextField("35:00", text: $draft)
                        .font(.system(size: diameter * 0.245, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .multilineTextAlignment(.center)
                        .textFieldStyle(.plain)
                        .focused($fieldFocused)
                        .onSubmit { commitEdit() }
                        .onExitCommand { cancelEdit() }
                } else {
                    Text(time)
                        .font(.system(size: diameter * 0.245, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            guard session == nil else { return }
                            beginEdit()
                        }
                        .accessibilityLabel(session == nil ? "Block length" : caption)
                        .accessibilityValue(session == nil ? "\(Int(minutes)) minutes" : time + " remaining")
                        .accessibilityAddTraits(session == nil ? .isButton : [])
                        .accessibilityHint(session == nil ? "Double tap to edit duration" : "")
                        .accessibilityAction {
                            guard session == nil else { return }
                            beginEdit()
                        }
                }
                if showsGroupPicker {
                    BlockGroupPicker(store: store, style: .caption)
                        .disabled(store.startingBlock)
                } else {
                    HStack(spacing: 6) {
                        if session != nil || groupLabel != nil {
                            Circle().fill(groupColor).frame(width: 7, height: 7)
                        }
                        Text(caption).font(.callout.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 28)
        }
        .frame(width: diameter, height: diameter)
        .overlay(alignment: .bottom) {
            if !editing {
                Button { showDialSettings.toggle() } label: {
                    Image(systemName: "slider.horizontal.3")
                        .frame(width: 24, height: 22)
                }
                .buttonStyle(.borderless)
                .tint(focusControlTint)
                .accessibilityLabel("Dial settings")
                .help("Dial settings")
                .padding(.bottom, diameter * 0.10)
            }
        }
        .sheet(isPresented: $showDialSettings) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Dial settings").font(.headline)
                TimerSizeSlider()
                Button("Done") { showDialSettings = false }
                    .keyboardShortcut(.defaultAction)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(16)
            .frame(width: 310)
        }
        .onChange(of: fieldFocused) { focused in
            if editing && !focused { commitEdit() }
        }
        .onFocusTimerShortcut { action in
            guard action == .editDuration, session == nil, !editing, !store.startingBlock, !store.clearingBlock else { return false }
            beginEdit()
            return true
        }
    }

    private var showsGroupPicker: Bool {
        picksGroup && session == nil && !editing
    }

    private func beginEdit() {
        draft = Self.editText(for: minutes)
        editing = true
        DispatchQueue.main.async { fieldFocused = true }
    }

    private func cancelEdit() {
        editing = false
        fieldFocused = false
        draft = ""
    }

    private func commitEdit() {
        if let value = Self.parseMinutes(draft) {
            minutes = value
        }
        cancelEdit()
    }

    static func editText(for minutes: Double) -> String {
        let total = max(0, Int(minutes.rounded()))
        let hours = total / 60
        let mins = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:00", hours, mins)
        }
        return String(format: "%d:00", mins)
    }

    static func parseMinutes(_ text: String) -> Double? {
        guard let value = rawMinutes(text) else { return nil }
        return BlockStartControls.clamp(value)
    }

    /// Minutes from a duration field, before a block or Pomodoro range clamp.
    static func rawMinutes(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        let compact = trimmed.replacingOccurrences(of: " ", with: "")

        // Support "90m", "1h", "1h30", "1h30m".
        let value: Double
        if compact.contains("h") {
            guard let hIndex = compact.firstIndex(of: "h"),
                  let hours = Double(compact[..<hIndex]) else { return nil }
            var rest = String(compact[compact.index(after: hIndex)...])
            if rest.hasSuffix("m") { rest.removeLast() }
            let mins = rest.isEmpty ? 0 : Double(rest)
            guard let mins else { return nil }
            value = hours * 60 + mins
        } else if compact.contains(":") {
            let parts = compact.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            let numbers = parts.compactMap(Double.init)
            guard numbers.count == parts.count, !numbers.isEmpty else { return nil }
            switch numbers.count {
            case 2:
                // mm:ss as shown on the dial for durations under an hour
                guard numbers[1] >= 0, numbers[1] < 60 else { return nil }
                value = numbers[0] + numbers[1] / 60
            case 3:
                // hh:mm:ss
                guard numbers[1] >= 0, numbers[1] < 60, numbers[2] >= 0, numbers[2] < 60 else { return nil }
                value = numbers[0] * 60 + numbers[1] + numbers[2] / 60
            default:
                return nil
            }
        } else {
            var numeric = compact
            if numeric.hasSuffix("m") { numeric.removeLast() }
            guard let parsed = Double(numeric) else { return nil }
            value = parsed
        }

        guard value.isFinite else { return nil }
        return value
    }
}
