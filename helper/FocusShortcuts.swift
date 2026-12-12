import AppKit
import Combine
import SwiftUI

enum FocusShortcutAction: String, CaseIterable {
    case playPause, previousTrack, nextTrack, stopMusic, lyrics, queue, volumeUp, volumeDown
    case startTimer, pauseTimer, durationUp, durationDown, editDuration, extend15, extend30, extendCustom
    case timerMode, pomodoroPhase, timerDisplay, dialLarger, dialSmaller
    case timerPage, statistics, blocklist, settings, focusMode, zoomIn, zoomOut, actualSize

    var repeats: Bool {
        switch self {
        case .durationUp, .durationDown, .volumeUp, .volumeDown, .dialLarger, .dialSmaller, .zoomIn, .zoomOut:
            return true
        default:
            return false
        }
    }
}

struct FocusKeyChord: Codable, Hashable {
    private enum Modifier: Int, CaseIterable {
        case control = 1, option = 2, shift = 4, command = 8

        var flag: NSEvent.ModifierFlags {
            switch self {
            case .control: return .control
            case .option: return .option
            case .shift: return .shift
            case .command: return .command
            }
        }

        var symbol: String {
            switch self {
            case .control: return "⌃"
            case .option: return "⌥"
            case .shift: return "⇧"
            case .command: return "⌘"
            }
        }

        var label: String {
            switch self {
            case .control: return "Control"
            case .option: return "Option"
            case .shift: return "Shift"
            case .command: return "Command"
            }
        }
    }

    let key: String
    private let modifiers: Int

    init(_ key: String, _ flags: NSEvent.ModifierFlags = []) {
        self.key = key
        modifiers = Modifier.allCases.reduce(0) { $0 | (flags.contains($1.flag) ? $1.rawValue : 0) }
    }

    init?(event: NSEvent) {
        let key: String
        switch event.keyCode {
        case 36, 76: key = "return"
        case 49: key = "space"
        case 69: key = "="
        case 78: key = "-"
        case 82: key = "0"
        case 123: key = "left"
        case 124: key = "right"
        case 125: key = "down"
        case 126: key = "up"
        default:
            guard let value = event.characters(byApplyingModifiers: []) ?? event.charactersIgnoringModifiers,
                  value.count == 1, value.unicodeScalars.allSatisfy({
                      !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .privateUse
                  }) else { return nil }
            key = value.lowercased()
        }
        self.init(key, event.modifierFlags)
    }

    private var activeModifiers: [Modifier] { Modifier.allCases.filter { modifiers & $0.rawValue != 0 } }

    var keycaps: [String] {
        let face: String
        switch key {
        case "space": face = "Space"
        case "return": face = "↩"
        case "left": face = "←"
        case "right": face = "→"
        case "up": face = "↑"
        case "down": face = "↓"
        default: face = key.uppercased()
        }
        return activeModifiers.map(\.symbol) + [face]
    }

    var spoken: String {
        let names = ["return": "Return", "space": "Space", "left": "Left Arrow", "right": "Right Arrow",
                     "up": "Up Arrow", "down": "Down Arrow", "=": "Equals", "-": "Minus", ",": "Comma"]
        return (activeModifiers.map(\.label) + [names[key] ?? key.uppercased()]).joined(separator: " + ")
    }

    var isReserved: Bool {
        let flags = activeModifiers
        if (flags.isEmpty && key == "return") || (flags.contains(.control) && flags.contains(.option)) { return true }
        if flags == [.control, .command] && key == "f" { return true }
        if flags == [.command] || flags == [.shift, .command] {
            return ["a", "c", "h", "m", "q", "v", "w", "x", "z"].contains(key)
        }
        return false
    }

    /// Keep the shifted punctuation variants of the built-in plus and minus shortcuts.
    var unshiftedPunctuation: FocusKeyChord? {
        guard modifiers & Modifier.shift.rawValue != 0, key == "=" || key == "-" else { return nil }
        let flags = activeModifiers.filter { $0 != .shift }.reduce(into: NSEvent.ModifierFlags()) { $0.insert($1.flag) }
        return FocusKeyChord(key, flags)
    }
}

enum FocusShortcutGroup: String, CaseIterable, Identifiable {
    case music = "Music", timer = "Timer", window = "Window"

    var id: Self { self }

    var rows: [FocusShortcutDefinition] {
        switch self {
        case .music: return [
            .init(.playPause, "Play or pause", "Spotify or Apple Music", "playpause", .init("space")),
            .init(.previousTrack, "Previous track", nil, "backward.end", .init("left", .option)),
            .init(.nextTrack, "Next track", nil, "forward.end", .init("right", .option)),
            .init(.stopMusic, "Stop and rewind", nil, "stop", nil),
            .init(.lyrics, "Toggle lyrics", "When a track is loaded", "text.quote", .init("l")),
            .init(.queue, "Open queue", "Spotify only", "list.bullet", .init("q")),
            .init(.volumeUp, "Raise volume", "5% per step", "speaker.plus", .init("up", .option)),
            .init(.volumeDown, "Lower volume", "5% per step", "speaker.minus", .init("down", .option)),
        ]
        case .timer: return [
            .init(.startTimer, "Start timer", "Starts the selected Block or Pomodoro phase", "play.circle", .init("return", .command)),
            .init(.pauseTimer, "Pause or resume timer", "Block, focus round, or break", "pause.circle", .init("p")),
            .init(.durationUp, "Increase planned time", "Adds 1 minute before starting", "arrow.up", .init("up")),
            .init(.durationDown, "Decrease planned time", "Subtracts 1 minute before starting", "arrow.down", .init("down")),
            .init(.editDuration, "Enter a duration", "Before starting", "pencil", .init("e")),
            .init(.extend15, "Add 15 minutes", "During a Block or focus round", "plus.circle", .init("=")),
            .init(.extend30, "Add 30 minutes", "During a Block or focus round", "plus.circle", .init("up", .shift)),
            .init(.extendCustom, "Add a custom duration", "During a Block or focus round", "goforward.plus", .init("e", .shift)),
            .init(.timerMode, "Switch timer mode", "Block or Pomodoro, between sessions", "arrow.left.arrow.right", .init("m")),
            .init(.pomodoroPhase, "Choose next Pomodoro phase", "Focus, short break, or long break", "arrow.clockwise", .init("c")),
            .init(.timerDisplay, "Switch between dial and digits", "Pomodoro", "timer", .init("d")),
            .init(.dialLarger, "Make the dial larger", "Expanded timer or Pomodoro dial", "plus.magnifyingglass", .init("=", .option)),
            .init(.dialSmaller, "Make the dial smaller", "Expanded timer or Pomodoro dial", "minus.magnifyingglass", .init("-", .option)),
        ]
        case .window: return [
            .init(.timerPage, "Open Timer", nil, "timer", .init("t")),
            .init(.statistics, "Open Statistics", nil, "chart.bar", .init("s")),
            .init(.blocklist, "Edit blocklist", "From Timer", "list.bullet.rectangle", .init("b")),
            .init(.settings, "Open Settings", nil, "gearshape", .init(",", .command)),
            .init(.focusMode, "Toggle expanded Focus Mode", "From Timer", "arrow.up.left.and.arrow.down.right", .init("f", [.command, .shift])),
            .init(.zoomIn, "Zoom in", nil, "plus.magnifyingglass", .init("=", .command)),
            .init(.zoomOut, "Zoom out", nil, "minus.magnifyingglass", .init("-", .command)),
            .init(.actualSize, "Reset window zoom", nil, "magnifyingglass", .init("0", .command)),
        ]
        }
    }
}

struct FocusShortcutDefinition: Identifiable {
    let id: FocusShortcutAction
    let title: String
    let detail: String?
    let icon: String
    let defaultChord: FocusKeyChord?

    init(_ id: FocusShortcutAction, _ title: String, _ detail: String?, _ icon: String, _ defaultChord: FocusKeyChord?) {
        self.id = id
        self.title = title
        self.detail = detail
        self.icon = icon
        self.defaultChord = defaultChord
    }
}

final class FocusShortcutInvocation {
    let action: FocusShortcutAction
    var handled = false

    init(_ action: FocusShortcutAction) { self.action = action }
}

final class FocusShortcuts: ObservableObject {
    private struct Override: Codable {
        let chord: FocusKeyChord?
    }

    private static let definitions = FocusShortcutGroup.allCases.flatMap(\.rows)
    private static let defaultChords = Dictionary(uniqueKeysWithValues: definitions.compactMap { row in
        row.defaultChord.map { (row.id, $0) }
    })
    private static let punctuationAliases: Set<FocusShortcutAction> = [.extend15, .dialLarger, .dialSmaller, .zoomIn, .zoomOut]
    private static let preferencesKey = "focusKeyboardShortcuts"
    private static let enabledKey = "focusKeyboardShortcutsEnabled"

    private let defaults: UserDefaults
    @Published private var overrides: [String: Override]
    @Published private(set) var recording: FocusShortcutAction?
    @Published private(set) var recordingError: String?
    @Published var enabled: Bool {
        didSet { defaults.set(enabled, forKey: Self.enabledKey) }
    }
    private weak var recordingWindow: NSWindow?
    let dashboardCommands = PassthroughSubject<FocusShortcutInvocation, Never>()
    let timerCommands = PassthroughSubject<FocusShortcutInvocation, Never>()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        overrides = defaults.data(forKey: Self.preferencesKey).flatMap { try? JSONDecoder().decode([String: Override].self, from: $0) } ?? [:]
        enabled = defaults.object(forKey: Self.enabledKey) == nil || defaults.bool(forKey: Self.enabledKey)
    }

    var hasChanges: Bool { !overrides.isEmpty || !enabled }

    func chord(for action: FocusShortcutAction) -> FocusKeyChord? {
        if let override = overrides[action.rawValue] { return override.chord }
        return Self.defaultChords[action]
    }

    private func action(for chord: FocusKeyChord) -> FocusShortcutAction? {
        Self.definitions.first { self.chord(for: $0.id) == chord }?.id
    }

    private func resolvedAction(for chord: FocusKeyChord) -> FocusShortcutAction? {
        if let exact = action(for: chord) { return exact }
        guard let unshifted = chord.unshiftedPunctuation, let alias = action(for: unshifted),
              Self.punctuationAliases.contains(alias), Self.defaultChords[alias] == unshifted else { return nil }
        return alias
    }

    func beginRecording(_ action: FocusShortcutAction, in window: NSWindow?) {
        recordingError = nil
        recordingWindow = window
        recording = action
    }

    func cancelRecording() {
        recording = nil
        recordingWindow = nil
        recordingError = nil
    }

    func clearRecording() {
        if let recording { save(nil, for: recording) }
        cancelRecording()
    }

    func restoreDefaults() {
        cancelRecording()
        overrides = [:]
        defaults.removeObject(forKey: Self.preferencesKey)
        enabled = true
    }

    private func save(_ chord: FocusKeyChord?, for action: FocusShortcutAction) {
        overrides[action.rawValue] = chord == Self.defaultChords[action] ? nil : Override(chord: chord)
        defaults.set(try? JSONEncoder().encode(overrides), forKey: Self.preferencesKey)
    }

    private func record(_ chord: FocusKeyChord) {
        guard let target = recording else { return }
        guard !chord.isReserved else {
            recordingError = "That key is reserved by macOS or Focus."
            return
        }
        if let conflict = action(for: chord), conflict != target,
           let definition = Self.definitions.first(where: { $0.id == conflict }) {
            recordingError = "Already assigned to \(definition.title)."
            return
        }
        save(chord, for: target)
        cancelRecording()
    }

    /// The local AppKit monitor calls this before dispatch to the SwiftUI controls.
    func handle(_ event: NSEvent, dashboardWindow: NSWindow) -> Bool {
        if recording != nil {
            guard let recordingWindow, event.window === recordingWindow else {
                cancelRecording()
                return false
            }
            if event.isARepeat { return true }
            switch event.keyCode {
            case 53: cancelRecording()
            case 51, 117: clearRecording()
            case 48:
                cancelRecording()
                return false
            default:
                if let chord = FocusKeyChord(event: event) { record(chord) }
                else { recordingError = "Choose a letter, number, arrow, or symbol." }
            }
            return true
        }
        guard enabled, event.window === dashboardWindow, dashboardWindow.isKeyWindow,
              dashboardWindow.attachedSheet == nil, NSApp.modalWindow == nil,
              !(dashboardWindow.firstResponder is NSTextView),
              !(dashboardWindow.firstResponder is NSTextField),
              let chord = FocusKeyChord(event: event), let action = resolvedAction(for: chord) else { return false }
        if event.isARepeat && !action.repeats { return true }
        let invocation = FocusShortcutInvocation(action)
        dashboardCommands.send(invocation)
        return invocation.handled
    }

    static func selfTest() {
        precondition(Set(definitions.map(\.id)).count == FocusShortcutAction.allCases.count)
        precondition(definitions.count == FocusShortcutAction.allCases.count)
        precondition(Set(defaultChords.values).count == defaultChords.count)
        precondition(defaultChords.values.allSatisfy { !$0.isReserved })
        let suite = "focus.shortcuts.self-test.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let shortcuts = FocusShortcuts(defaults: defaults)
        let keyDown = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.option],
                                       timestamp: 0, windowNumber: 0, context: nil, characters: "\u{F700}",
                                       charactersIgnoringModifiers: "\u{F700}", isARepeat: false, keyCode: 126)!
        precondition(FocusKeyChord(event: keyDown) == .init("up", .option))
        precondition(shortcuts.resolvedAction(for: .init("space", .capsLock)) == .playPause)
        precondition(shortcuts.resolvedAction(for: .init("=", [.command, .shift])) == .zoomIn)

        shortcuts.beginRecording(.lyrics, in: nil)
        shortcuts.record(.init("q"))
        precondition(shortcuts.recording == .lyrics && shortcuts.recordingError != nil)
        shortcuts.record(.init("w", .command))
        precondition(shortcuts.recording == .lyrics)
        shortcuts.record(.init("y", [.control, .shift]))
        precondition(shortcuts.recording == nil)
        shortcuts.beginRecording(.queue, in: nil)
        shortcuts.clearRecording()
        shortcuts.enabled = false

        let restored = FocusShortcuts(defaults: defaults)
        precondition(restored.chord(for: .lyrics) == .init("y", [.control, .shift]))
        precondition(restored.chord(for: .queue) == nil && !restored.enabled)
        restored.restoreDefaults()
        precondition(restored.chord(for: .lyrics) == .init("l"))
        precondition(restored.chord(for: .queue) == .init("q") && restored.enabled && !restored.hasChanges)
    }
}

private struct FocusTimerShortcutHandler: ViewModifier {
    @EnvironmentObject private var shortcuts: FocusShortcuts
    let perform: (FocusShortcutAction) -> Bool

    func body(content: Content) -> some View {
        content.onReceive(shortcuts.timerCommands) { invocation in
            if !invocation.handled { invocation.handled = perform(invocation.action) }
        }
    }
}

extension View {
    func onFocusTimerShortcut(_ perform: @escaping (FocusShortcutAction) -> Bool) -> some View {
        modifier(FocusTimerShortcutHandler(perform: perform))
    }
}
