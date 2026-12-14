import AppKit
import Combine
import SwiftUI

/// Lengths for one Pomodoro cycle. Focus rounds are regular blocks, so they keep the block minimum.
struct PomodoroSettings: Equatable {
    var focusMinutes: Int
    var shortBreakMinutes: Int
    var longBreakMinutes: Int
    var roundsBeforeLongBreak: Int
    var autoStartFocus: Bool = false
    var autoStartBreaks: Bool = true

    static let standard = PomodoroSettings(focusMinutes: 25, shortBreakMinutes: 5, longBreakMinutes: 15, roundsBeforeLongBreak: 4)
    static let focusRange = minBlockMinutes...120
    static let shortBreakRange = 1...30
    static let longBreakRange = 5...60
    static let roundsRange = 2...8

    enum Key {
        static let focus = "pomodoroFocusMinutes"
        static let shortBreak = "pomodoroShortBreakMinutes"
        static let longBreak = "pomodoroLongBreakMinutes"
        static let rounds = "pomodoroRounds"
        static let autoStart = "pomodoroAutoStartFocus"
        static let autoStartBreaks = "pomodoroAutoStartBreaks"
        static let display = "pomodoroDisplay"
        static let alarm = "pomodoroAlarm"
        static let volume = "pomodoroAlarmVolume"
        static let repeats = "pomodoroAlarmRepeats"
        static let cycle = "pomodoroCycle"
    }

    var clamped: PomodoroSettings {
        PomodoroSettings(
            focusMinutes: Self.clamp(focusMinutes, Self.focusRange),
            shortBreakMinutes: Self.clamp(shortBreakMinutes, Self.shortBreakRange),
            longBreakMinutes: Self.clamp(longBreakMinutes, Self.longBreakRange),
            roundsBeforeLongBreak: Self.clamp(roundsBeforeLongBreak, Self.roundsRange),
            autoStartFocus: autoStartFocus,
            autoStartBreaks: autoStartBreaks
        )
    }

    static func load(_ defaults: UserDefaults = .standard) -> PomodoroSettings {
        func value(_ key: String, _ fallback: Int) -> Int { defaults.object(forKey: key) == nil ? fallback : defaults.integer(forKey: key) }
        return PomodoroSettings(
            focusMinutes: value(Key.focus, standard.focusMinutes),
            shortBreakMinutes: value(Key.shortBreak, standard.shortBreakMinutes),
            longBreakMinutes: value(Key.longBreak, standard.longBreakMinutes),
            roundsBeforeLongBreak: value(Key.rounds, standard.roundsBeforeLongBreak),
            autoStartFocus: defaults.bool(forKey: Key.autoStart),
            autoStartBreaks: defaults.object(forKey: Key.autoStartBreaks) as? Bool ?? true
        ).clamped
    }

    private static func clamp(_ value: Int, _ range: ClosedRange<Int>) -> Int { min(range.upperBound, max(range.lowerBound, value)) }

    /// Minutes typed into a phase clock. Empty or invalid text keeps the saved duration.
    static func minutes(from text: String, phase: PomodoroPhase) -> Int? {
        guard let value = FocusDial.rawMinutes(text) else { return nil }
        return clamp(Int(value.rounded()), durationRange(for: phase))
    }

    static func durationRange(for phase: PomodoroPhase) -> ClosedRange<Int> {
        switch phase {
        case .shortBreak: return shortBreakRange
        case .longBreak: return longBreakRange
        case .focus, .idle, .ready: return focusRange
        }
    }
}

enum PomodoroPhase: String, Codable, Hashable {
    /// No cycle is running.
    case idle
    /// Waiting for the next focus round to start.
    case ready
    /// A focus round (a regular block) is running.
    case focus
    case shortBreak
    case longBreak

    var isBreak: Bool { self == .shortBreak || self == .longBreak }
}

/// The state machine for a Pomodoro cycle. It has no side effects so the self-test can drive it.
struct PomodoroCycle: Codable, Equatable {
    var phase: PomodoroPhase = .idle
    /// Focus rounds finished in this cycle.
    var completed = 0
    var breakStart: Date?
    var standaloneBreak: Bool? = nil
    /// When the break ends, or when the cycle became ready for its next round.
    var breakEnd: Date?
    /// Seconds left on a break that was paused. The break clock does not move until resume.
    var pausedRemaining: TimeInterval? = nil
    /// Set after this break's block has started. Absent on older saved cycles.
    var breakBlocks: Bool? = nil

    var isActive: Bool { phase != .idle }
    var isBreakRunning: Bool { phase.isBreak && breakStart != nil && breakEnd != nil }
    var isBreakPaused: Bool { phase.isBreak && pausedRemaining != nil }
    /// A break owns the running block only after that block has started. A focus round is separate.
    var ownsBlock: Bool { phase.isBreak && breakBlocks == true }

    /// When a break should start blocking, or nil when the break is already over.
    func blockEnd(now: Date) -> Date? {
        guard isBreakRunning else { return nil }
        if isBreakPaused, let remaining = pausedRemaining, remaining > 1 {
            return now.addingTimeInterval(remaining)
        }
        guard let end = breakEnd, end.timeIntervalSince(now) > 1 else { return nil }
        return end
    }

    /// Within the current set: the round that is running, the one a break follows, or the next one to start.
    func round(of rounds: Int) -> Int {
        if phase.isBreak { return (max(1, completed) - 1) % rounds + 1 }
        return completed % rounds + 1
    }

    /// Rounds shown as finished in the current set.
    func finishedDots(of rounds: Int) -> Int {
        if phase == .longBreak { return rounds }
        return completed % rounds
    }

    mutating func begin(now: Date) {
        guard phase == .idle else { return }
        self = PomodoroCycle(phase: .ready, completed: 0, breakStart: nil, breakEnd: now)
    }

    /// Returns true when the block counts as a Pomodoro round.
    @discardableResult mutating func blockStarted() -> Bool {
        guard phase == .ready || phase.isBreak else { return false }
        phase = .focus
        breakStart = nil
        breakEnd = nil
        pausedRemaining = nil
        breakBlocks = nil
        return true
    }

    /// Returns true when a break began.
    @discardableResult mutating func blockEnded(at end: Date, settings: PomodoroSettings) -> Bool {
        guard phase == .focus else { return false }
        completed += 1
        let long = completed % settings.roundsBeforeLongBreak == 0
        phase = long ? .longBreak : .shortBreak
        breakStart = nil
        breakEnd = nil
        if settings.autoStartBreaks { startBreak(phase, now: end, settings: settings) }
        return true
    }

    mutating func startBreak(_ kind: PomodoroPhase, now: Date, settings: PomodoroSettings) {
        guard kind.isBreak, !isBreakRunning,
              phase == .idle || phase == .ready || phase == kind else { return }
        if phase == .idle { standaloneBreak = true }
        phase = kind
        breakStart = now
        let minutes = kind == .longBreak ? settings.longBreakMinutes : settings.shortBreakMinutes
        breakEnd = now.addingTimeInterval(TimeInterval(minutes * 60))
    }

    /// Freezes a running break. Focus rounds pause through the block service instead.
    mutating func pauseBreak(now: Date) {
        guard isBreakRunning, pausedRemaining == nil, let end = breakEnd, end > now else { return }
        pausedRemaining = end.timeIntervalSince(now)
    }

    /// Continues a paused break with the same time remaining.
    mutating func resumeBreak(now: Date) {
        guard let remaining = pausedRemaining, let end = breakEnd, let start = breakStart else { return }
        let shift = now.addingTimeInterval(remaining).timeIntervalSince(end)
        breakStart = start.addingTimeInterval(shift)
        breakEnd = end.addingTimeInterval(shift)
        pausedRemaining = nil
    }

    /// Returns true when a break finished.
    @discardableResult mutating func tick(now: Date) -> Bool {
        guard isBreakRunning, pausedRemaining == nil, let end = breakEnd, now >= end else { return false }
        skipBreak(now: end)
        return true
    }

    mutating func skipBreak(now: Date) {
        guard phase.isBreak else { return }
        pausedRemaining = nil
        breakBlocks = nil
        if standaloneBreak == true { stop(); return }
        phase = .ready
        breakStart = nil
        breakEnd = now
    }

    mutating func stop() { self = PomodoroCycle() }
}

final class PomodoroController: ObservableObject {
    @Published private(set) var cycle: PomodoroCycle
    /// Shows the Focus window when a phase changes.
    var onAlert: (() -> Void)?

    private let store: Store
    private let defaults: UserDefaults
    private let persists: Bool
    private var runningObserver: AnyCancellable?
    private var ticker: Timer?
    private var startingRound = false
    /// The break finished on time while its block was still shutting down. Start the next round after that block ends.
    private var pendingFocusAfterBreak = false
    private let alarm = PomodoroAlarm()
    /// Ready states older than this are dropped when the app starts again.
    static let staleAfter: TimeInterval = 60 * 60

    init(store: Store, defaults: UserDefaults = .standard, persists: Bool = true) {
        self.store = store
        self.defaults = defaults
        self.persists = persists
        if persists, let data = defaults.data(forKey: PomodoroSettings.Key.cycle),
           let saved = try? JSONDecoder().decode(PomodoroCycle.self, from: data) {
            cycle = saved
        } else {
            cycle = PomodoroCycle()
        }
    }

    var settings: PomodoroSettings { PomodoroSettings.load(defaults) }

    /// Starts following the block status. Call after the store has polled once.
    func activate(now: Date = Date()) {
        restore(now: now)
        runningObserver = store.$running.removeDuplicates().dropFirst().sink { [weak self] running in
            self?.runningChanged(running, now: Date(), alert: true)
        }
        scheduleBreakEnd()
    }

    func start() {
        guard !store.running, !store.startingBlock, cycle.phase == .idle else { return }
        update { $0.begin(now: Date()) }
        startRound(resetOnFailure: true)
    }

    func startRound(resetOnFailure: Bool = false) {
        guard cycle.phase == .ready, !store.running, !store.startingBlock else { return }
        startingRound = true
        store.startBlock(minutes: settings.focusMinutes) { [weak self] started in
            guard let self else { return }
            // A cancelled password prompt on the first round leaves no cycle behind.
            if !started && resetOnFailure && self.cycle.phase == .ready && self.cycle.completed == 0 {
                self.update { $0.stop() }
            }
            self.startingRound = false
        }
    }

    func startBreak(_ kind: PomodoroPhase) {
        guard !store.running, !store.startingBlock, !store.clearingBlock else { return }
        let wasRunning = cycle.isBreakRunning
        update { $0.startBreak(kind, now: Date(), settings: settings) }
        guard cycle.isBreakRunning, !wasRunning else { return }
    }

    func skipBreak() {
        guard cycle.phase.isBreak, !store.startingBlock, !store.clearingBlock else { return }
        let owned = cycle.ownsBlock && store.running
        update { $0.skipBreak(now: Date()) }
        if owned {
            store.clearOwnedBlock { [weak self] cleared in
                guard let self, cleared, self.settings.autoStartFocus, self.cycle.phase == .ready else { return }
                self.startRound()
            }
        } else if settings.autoStartFocus {
            startRound()
        }
    }

    var isPaused: Bool {
        if cycle.phase == .focus { return store.blockPaused }
        return cycle.isBreakPaused
    }

    /// Pauses a focus round or a break so the countdown waits while you step away.
    func togglePause() {
        if cycle.phase == .focus {
            store.toggleBlockPause()
            return
        }
        guard cycle.phase.isBreak else { return }
        let pause = !cycle.isBreakPaused
        let wasPaused = cycle.isBreakPaused
        update {
            if pause { $0.pauseBreak(now: Date()) }
            else { $0.resumeBreak(now: Date()) }
        }
        guard cycle.isBreakPaused != wasPaused, cycle.ownsBlock, store.running, store.blockPaused != pause else { return }
        store.toggleBlockPause()
    }

    /// Ends the cycle. A break that owns the block asks to lift it. A focus round's block keeps running.
    func stop(releaseBlock: Bool = true) {
        guard !store.startingBlock, !store.clearingBlock else { return }
        let owned = releaseBlock && cycle.ownsBlock && store.running
        alarm.stop()
        update { $0.stop() }
        if owned { store.clearOwnedBlock() }
    }

    private func restore(now: Date) {
        // Older versions created a block for the break itself. Release that block on upgrade.
        if cycle.ownsBlock && store.running {
            store.clearOwnedBlock()
        }
        if !store.running {
            runningChanged(false, now: now, alert: false)
        }
        update { $0.tick(now: now) }
        if cycle.phase == .ready, let readySince = cycle.breakEnd, now.timeIntervalSince(readySince) > Self.staleAfter {
            update { $0.stop() }
        }
    }

    private func runningChanged(_ running: Bool, now: Date, alert: Bool) {
        if running {
            if startingRound { update { $0.blockStarted() } }
            return
        }
        // @Published fires before the store closes the session, so use its planned end.
        if pendingFocusAfterBreak {
            pendingFocusAfterBreak = false
            if cycle.phase == .ready { startRound() }
            return
        }
        let end = store.sessions.first.map { $0.actualEnd ?? min(now, $0.plannedEnd) } ?? now
        let current = settings
        var began = false
        update { began = $0.blockEnded(at: min(now, end), settings: current) }
        if began {
            if alert { announce() }
            // Restore the cycle immediately if the break already ended while Focus was closed.
            if !alert { update { $0.tick(now: now) } }
        }
    }

    private func scheduleBreakEnd() {
        let end = cycle.isBreakRunning && !cycle.isBreakPaused ? cycle.breakEnd : nil
        if ticker?.fireDate == end { return }
        ticker?.invalidate()
        ticker = nil
        guard let end else { return }
        let timer = Timer(fire: end, interval: 0, repeats: false) { [weak self] _ in
            self?.ticker = nil
            self?.tick(now: Date())
            self?.scheduleBreakEnd()
        }
        timer.tolerance = FocusIdle.timerTolerance(until: end)
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    deinit { ticker?.invalidate() }

    private func tick(now: Date) {
        let owned = cycle.ownsBlock && store.running
        var finished = false
        update { finished = $0.tick(now: now) }
        guard finished else { return }
        announce()
        guard settings.autoStartFocus else { return }
        if owned {
            pendingFocusAfterBreak = true
        } else {
            startRound()
        }
    }

    private func announce() {
        alarm.play(defaults: defaults)
        SessionFinish.showHUD(title: finishHUDTitle)
        onAlert?()
    }

    private var finishHUDTitle: String {
        cycle.phase.isBreak ? "Focus complete" : "Break complete"
    }

    private func update(_ change: (inout PomodoroCycle) -> Void) {
        var next = cycle
        change(&next)
        guard next != cycle else { return }
        cycle = next
        if runningObserver != nil { scheduleBreakEnd() }
        store.onActivity?()
        guard persists else { return }
        if next.phase == .idle {
            defaults.removeObject(forKey: PomodoroSettings.Key.cycle)
        } else if let data = try? JSONEncoder().encode(next) {
            defaults.set(data, forKey: PomodoroSettings.Key.cycle)
        }
    }

    static func selfTest() {
        let settings = PomodoroSettings.standard
        let start = Date(timeIntervalSince1970: 1_000_000)
        var cycle = PomodoroCycle()
        precondition(!cycle.blockStarted() && cycle.phase == .idle)
        cycle.begin(now: start)
        precondition(cycle.phase == .ready && cycle.round(of: 4) == 1)
        precondition(cycle.blockStarted() && cycle.phase == .focus && cycle.round(of: 4) == 1)
        let focusEnd = start.addingTimeInterval(25 * 60)
        precondition(cycle.blockEnded(at: focusEnd, settings: settings))
        precondition(cycle.phase == .shortBreak && cycle.completed == 1 && cycle.breakEnd == focusEnd.addingTimeInterval(5 * 60))
        precondition(cycle.round(of: 4) == 1 && cycle.finishedDots(of: 4) == 1)
        precondition(!cycle.tick(now: focusEnd.addingTimeInterval(60)) && cycle.phase == .shortBreak)
        precondition(cycle.tick(now: focusEnd.addingTimeInterval(5 * 60)) && cycle.phase == .ready && cycle.round(of: 4) == 2)
        for _ in 2...3 {
            cycle.blockStarted()
            cycle.blockEnded(at: focusEnd, settings: settings)
            precondition(cycle.phase == .shortBreak)
            cycle.skipBreak(now: focusEnd)
            precondition(cycle.phase == .ready && cycle.breakEnd == focusEnd)
        }
        cycle.blockStarted()
        precondition(cycle.round(of: 4) == 4)
        cycle.blockEnded(at: focusEnd, settings: settings)
        precondition(cycle.phase == .longBreak && cycle.completed == 4 && cycle.finishedDots(of: 4) == 4 && cycle.round(of: 4) == 4)
        precondition(cycle.breakEnd == focusEnd.addingTimeInterval(15 * 60))
        precondition(!cycle.blockEnded(at: focusEnd, settings: settings))
        cycle.tick(now: focusEnd.addingTimeInterval(15 * 60))
        precondition(cycle.phase == .ready && cycle.round(of: 4) == 1 && cycle.finishedDots(of: 4) == 0)
        cycle.stop()
        precondition(cycle == PomodoroCycle())
        var manual = settings
        manual.autoStartBreaks = false
        cycle.begin(now: start)
        cycle.blockStarted()
        cycle.blockEnded(at: focusEnd, settings: manual)
        precondition(cycle.phase == .shortBreak && !cycle.isBreakRunning)
        precondition(!cycle.tick(now: focusEnd.addingTimeInterval(3600)))
        cycle.startBreak(.shortBreak, now: focusEnd, settings: manual)
        precondition(cycle.isBreakRunning && cycle.completed == 1)
        cycle.startBreak(.shortBreak, now: focusEnd.addingTimeInterval(60), settings: manual)
        precondition(cycle.breakEnd == focusEnd.addingTimeInterval(5 * 60))
        cycle.skipBreak(now: focusEnd)
        precondition(cycle.phase == .ready && cycle.completed == 1)
        cycle.stop()
        cycle.startBreak(.longBreak, now: start, settings: manual)
        precondition(cycle.standaloneBreak == true && cycle.completed == 0)
        precondition(cycle.tick(now: start.addingTimeInterval(15 * 60)) && cycle.phase == .idle)
        cycle.startBreak(.shortBreak, now: start, settings: settings)
        cycle.pauseBreak(now: start.addingTimeInterval(60))
        precondition(cycle.isBreakPaused && cycle.pausedRemaining == 4 * 60)
        precondition(!cycle.tick(now: start.addingTimeInterval(10 * 60)) && cycle.phase == .shortBreak)
        cycle.resumeBreak(now: start.addingTimeInterval(10 * 60))
        precondition(!cycle.isBreakPaused && cycle.breakEnd == start.addingTimeInterval(14 * 60))
        precondition(!cycle.tick(now: start.addingTimeInterval(13 * 60)))
        precondition(cycle.tick(now: start.addingTimeInterval(14 * 60)) && cycle.phase == .idle)
        let legacy = Data(#"{"phase":"shortBreak","completed":1,"breakStart":0,"breakEnd":300}"#.utf8)
        let restored = try! JSONDecoder().decode(PomodoroCycle.self, from: legacy)
        precondition(restored.isBreakRunning && restored.standaloneBreak == nil && restored.breakBlocks == nil && !restored.ownsBlock)
        var blocking = PomodoroCycle()
        blocking.startBreak(.longBreak, now: start, settings: settings)
        precondition(!blocking.ownsBlock && blocking.blockEnd(now: start) == start.addingTimeInterval(15 * 60))
        precondition(blocking.blockEnd(now: start.addingTimeInterval(15 * 60 - 0.5)) == nil)
        blocking.pauseBreak(now: start.addingTimeInterval(60))
        precondition(blocking.blockEnd(now: start.addingTimeInterval(120)) == start.addingTimeInterval(120 + 14 * 60))
        blocking.breakBlocks = true
        precondition(blocking.ownsBlock)
        precondition(blocking.blockStarted() && blocking.phase == .focus && blocking.breakBlocks == nil && !blocking.ownsBlock)
        precondition(!PomodoroCycle(phase: .focus, breakBlocks: true).ownsBlock)
        let wild = PomodoroSettings(focusMinutes: 1, shortBreakMinutes: 0, longBreakMinutes: 500, roundsBeforeLongBreak: 1).clamped
        precondition(wild.focusMinutes == minBlockMinutes && wild.shortBreakMinutes == 1 && wild.longBreakMinutes == 60 && wild.roundsBeforeLongBreak == 2)
        let suite = "local.focus.pomodoro.selftest.\(UUID().uuidString)"
        if let defaults = UserDefaults(suiteName: suite) {
            precondition(PomodoroSettings.load(defaults) == .standard)
            defaults.set(50, forKey: PomodoroSettings.Key.focus)
            defaults.set(true, forKey: PomodoroSettings.Key.autoStart)
            precondition(PomodoroSettings.load(defaults).focusMinutes == 50 && PomodoroSettings.load(defaults).autoStartFocus)
            defaults.removePersistentDomain(forName: suite)
        }
        precondition(PomodoroSettings.minutes(from: "15:00", phase: .longBreak) == 15)
        precondition(PomodoroSettings.minutes(from: "90", phase: .longBreak) == 60)
        precondition(PomodoroSettings.minutes(from: "3", phase: .shortBreak) == 3)
        precondition(PomodoroSettings.minutes(from: "1", phase: .focus) == minBlockMinutes)
        precondition(PomodoroSettings.minutes(from: "40:00", phase: .focus) == 40)
        precondition(PomodoroSettings.minutes(from: "90", phase: .focus) == 90)
        precondition(PomodoroSettings.minutes(from: "1:30:00", phase: .focus) == 90)
        precondition(PomodoroSettings.minutes(from: "90:00", phase: .focus) == 90)
        precondition(FocusDial.editText(for: 90) == "1:30:00")
        precondition(PomodoroSettings.minutes(from: "", phase: .shortBreak) == nil)
        precondition(FocusDial.parseMinutes("15:00") == 15)
    }
}

/// Owns its sound instance so overlapping end chimes do not share volume or repeat state.
final class PomodoroAlarm: NSObject, NSSoundDelegate {
    static let groups: [(title: String, names: [String])] = [
        ("Quiet", ["Purr", "Pop", "Tink", "Bottle"]),
        ("Bright", ["Glass", "Ping", "Hero", "Funk", "Blow"]),
        ("Classic", ["Sosumi", "Submarine", "Morse", "Frog", "Basso"])
    ]
    static var choices: [String] { ["None"] + groups.flatMap(\.names) }
    static let defaultSound = "Glass"
    private var sound: NSSound?
    private var remaining = 0

    static func soundPath(for name: String) -> String? {
        guard name != "None", choices.contains(name) else { return nil }
        let path = "/System/Library/Sounds/\(name).aiff"
        return FileManager.default.isReadableFile(atPath: path) ? path : nil
    }

    static func selfTest() {
        precondition(choices.contains("None") && choices.contains(defaultSound))
        precondition(choices.contains("Submarine") && choices.contains("Bottle") && choices.contains("Funk"))
        precondition(Set(choices).count == choices.count)
        for name in choices where name != "None" {
            precondition(soundPath(for: name) != nil, "Missing system sound \(name)")
        }
        precondition(soundPath(for: "None") == nil)
        precondition(soundPath(for: "Nope") == nil)
    }

    func play(defaults: UserDefaults = .standard) {
        stop()
        let key = PomodoroSettings.Key.self
        let name = defaults.string(forKey: key.alarm) ?? Self.defaultSound
        guard let path = Self.soundPath(for: name),
              let next = NSSound(contentsOfFile: path, byReference: true) else { return }
        let volume = defaults.object(forKey: key.volume) as? Double ?? 0.75
        next.volume = Float(min(1, max(0, volume)))
        remaining = min(5, max(1, defaults.object(forKey: key.repeats) as? Int ?? 1)) - 1
        next.delegate = self
        sound = next
        if !next.play() { stop() }
    }

    func stop() {
        sound?.delegate = nil
        sound?.stop()
        sound = nil
        remaining = 0
    }

    func sound(_ sound: NSSound, didFinishPlaying finished: Bool) {
        guard self.sound === sound else { return }
        if finished && remaining > 0 {
            remaining -= 1
            if sound.play() { return }
        }
        stop()
    }
}

enum PomodoroDisplay: String, CaseIterable {
    case digits = "Digits"
    case dial = "Dial"
}

// MARK: - Views

struct TimerModePicker: View {
    @Binding var mode: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            choices
                .pickerStyle(.segmented)
                .frame(width: 154)
            choices
                .pickerStyle(.menu)
                .fixedSize()
        }
        .tint(focusActionTint)
        .help("Run one block, or alternate focus blocks with breaks.")
    }

    private var choices: some View {
        Picker("Timer mode", selection: $mode) {
            Text("Block").tag("block")
            Text("Pomodoro").tag("pomodoro")
        }
        .labelsHidden()
    }
}

struct SessionEndSoundControls: View {
    var showsHeading = true
    @AppStorage(PomodoroSettings.Key.alarm) private var alarm = PomodoroAlarm.defaultSound
    @AppStorage(PomodoroSettings.Key.volume) private var volume = 0.75
    @AppStorage(PomodoroSettings.Key.repeats) private var repeats = 1
    @State private var preview = PomodoroAlarm()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showsHeading {
                Text("End sound").font(.subheadline.weight(.semibold))
            }
            Picker("Sound", selection: $alarm) {
                Text("None").tag("None")
                ForEach(PomodoroAlarm.groups, id: \.title) { group in
                    Section(group.title) {
                        ForEach(group.names, id: \.self) { Text($0).tag($0) }
                    }
                }
            }
            Group {
                Slider(value: $volume, in: 0...1) { Text("Volume") }
                    .tint(focusActionTint)
                    .accessibilityValue("\(Int(volume * 100)) percent")
                Stepper(value: $repeats, in: 1...5, step: 1) {
                    HStack {
                        Text("Play sound").foregroundStyle(.secondary)
                        Spacer()
                        Text("\(repeats) ×").monospacedDigit()
                    }
                }
                .accessibilityLabel("Play sound")
                .accessibilityValue("\(repeats) times")
                Button("Preview sound") { preview.play() }
            }
            .disabled(alarm == "None")
        }
        .onDisappear { preview.stop() }
    }
}

struct PomodoroSettingsEditor: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(PomodoroSettings.Key.focus) private var focus = PomodoroSettings.standard.focusMinutes
    @AppStorage(PomodoroSettings.Key.shortBreak) private var shortBreak = PomodoroSettings.standard.shortBreakMinutes
    @AppStorage(PomodoroSettings.Key.longBreak) private var longBreak = PomodoroSettings.standard.longBreakMinutes
    @AppStorage(PomodoroSettings.Key.rounds) private var rounds = PomodoroSettings.standard.roundsBeforeLongBreak
    @AppStorage(PomodoroSettings.Key.autoStart) private var autoStart = false

    @AppStorage(PomodoroSettings.Key.autoStartBreaks) private var autoStartBreaks = true
    @AppStorage(PomodoroSettings.Key.display) private var display = PomodoroDisplay.digits

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Pomodoro settings").font(.headline).padding(16)
            Divider()
            ScrollView {
                settings.padding(16)
            }
            Divider()
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(12)
        }
        .frame(width: 380, height: 520)
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Timer display", selection: $display) {
                ForEach(PomodoroDisplay.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            TimerSizeSlider()
            Divider()
            Text("Timer lengths").font(.subheadline.weight(.semibold))
            row("Focus", value: $focus, range: PomodoroSettings.focusRange, step: 5, unit: "min")
            row("Short break", value: $shortBreak, range: PomodoroSettings.shortBreakRange, step: 1, unit: "min")
            row("Long break", value: $longBreak, range: PomodoroSettings.longBreakRange, step: 5, unit: "min")
            row("Long break after", value: $rounds, range: PomodoroSettings.roundsRange, step: 1, unit: "rounds")
            Toggle("Auto-start breaks", isOn: $autoStartBreaks)
            Toggle("Auto-start focus rounds", isOn: $autoStart)
                .help("Each focus round may ask for your administrator password.")
            Divider()
            SessionEndSoundControls()
        }
    }

    private func row(_ title: String, value: Binding<Int>, range: ClosedRange<Int>, step: Int, unit: String) -> some View {
        Stepper(value: value, in: range, step: step) {
            HStack {
                Text(title).foregroundStyle(.secondary)
                Spacer()
                Text("\(value.wrappedValue) \(unit)").monospacedDigit()
            }
        }
        .accessibilityLabel(title)
        .accessibilityValue("\(value.wrappedValue) \(unit)")
    }
}

/// Dots for the rounds in the current set, plus the round label.
struct PomodoroProgress: View {
    let cycle: PomodoroCycle
    let rounds: Int
    var color: Color = .accentColor

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                ForEach(0..<rounds, id: \.self) { index in
                    let done = index < cycle.finishedDots(of: rounds)
                    let current = cycle.phase == .focus && index == cycle.finishedDots(of: rounds)
                    Circle()
                        .fill(done ? color : (current ? color.opacity(0.45) : Color.primary.opacity(0.14)))
                        .frame(width: 8, height: 8)
                }
            }
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Pomodoro, \(label)")
    }

    private var label: String {
        switch cycle.phase {
        case .focus: return "Round \(cycle.round(of: rounds)) of \(rounds)"
        case .shortBreak: return "Short break · round \(cycle.round(of: rounds)) of \(rounds) done"
        case .longBreak: return "Long break · set complete"
        case .ready: return "Round \(cycle.round(of: rounds)) of \(rounds) next"
        case .idle: return "\(rounds) rounds per set"
        }
    }
}

/// Shared Pomodoro surface for the compact window and expanded Focus Mode.
struct PomodoroPanel: View {
    @ObservedObject var store: Store
    @ObservedObject var pomodoro: PomodoroController
    var disabled = false
    var large = false
    var diameter: CGFloat = 260
    var windowActive = true
    @AppStorage(PomodoroSettings.Key.focus) private var focusMinutes = PomodoroSettings.standard.focusMinutes
    @AppStorage(PomodoroSettings.Key.shortBreak) private var shortBreak = PomodoroSettings.standard.shortBreakMinutes
    @AppStorage(PomodoroSettings.Key.longBreak) private var longBreak = PomodoroSettings.standard.longBreakMinutes
    @AppStorage(PomodoroSettings.Key.rounds) private var rounds = PomodoroSettings.standard.roundsBeforeLongBreak
    @AppStorage(PomodoroSettings.Key.display) private var display = PomodoroDisplay.digits
    @State private var selection: PomodoroPhase = .focus
    @AppStorage("focusDialScale") private var timerScale = 100.0
    @AppStorage(FocusThemeCatalog.dialColorKey) private var dialColor = "007AFF"
    @State private var editing = false
    @State private var editingDuration = false
    @State private var durationDraft = ""
    @State private var editedPhase: PomodoroPhase?
    @FocusState private var durationFocused: Bool

    private var cycle: PomodoroCycle { pomodoro.cycle }
    private var phase: PomodoroPhase {
        if cycle.phase.isBreak { return cycle.phase }
        return (cycle.phase == .focus || store.startingBlock) ? .focus : selection
    }
    private var focusSession: Session? {
        guard cycle.phase == .focus, store.running else { return nil }
        return store.sessions.first { $0.actualEnd == nil }
    }
    private var canChoosePhase: Bool { (cycle.phase == .idle || cycle.phase == .ready) && !store.running && !store.startingBlock && !store.clearingBlock }
    private var phaseSelection: Binding<PomodoroPhase> {
        Binding(get: { phase }, set: { next in
            if editingDuration { commitDuration() }
            selection = next
        })
    }
    private var dialAccent: Color {
        switch phase {
        case .shortBreak: return Color(nsColor: .systemTeal)
        case .longBreak: return Color(nsColor: .systemIndigo)
        default: return FocusThemeColor.color(dialColor)
        }
    }
    private var length: TimeInterval {
        let value: Int
        switch phase {
        case .shortBreak: value = shortBreak
        case .longBreak: value = longBreak
        default: value = focusMinutes
        }
        let range = PomodoroSettings.durationRange(for: phase)
        let minutes = min(range.upperBound, max(range.lowerBound, value))
        return TimeInterval(minutes * 60)
    }
    private var end: Date? { focusSession?.plannedEnd ?? (cycle.isBreakRunning ? cycle.breakEnd : nil) }
    private var start: Date? { focusSession?.start ?? cycle.breakStart }

    var body: some View {
        VStack(spacing: large ? 24 : 16) {
            VStack(spacing: large ? 20 : 14) {
                if canChoosePhase {
                    PomodoroPhaseChooser(selection: phaseSelection, accent: dialAccent, compact: !large)
                } else {
                    HStack(spacing: 6) {
                        Circle().fill(dialAccent).frame(width: 6, height: 6)
                        Text(phaseTitle)
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.06)))
                    .overlay(Capsule(style: .continuous).strokeBorder(Color.primary.opacity(0.1), lineWidth: 1))
                }

                Group {
                    if phase == .focus, store.blockPaused, let end {
                        let remaining = store.blockPausedRemaining
                        let duration = start.map { end.timeIntervalSince($0) } ?? length
                        clock(remaining: remaining, progress: min(1, remaining / max(1, duration)), editable: false)
                    } else if let remaining = cycle.pausedRemaining, phase.isBreak {
                        clock(remaining: remaining, progress: min(1, remaining / max(1, length)), editable: false)
                    } else if let end {
                        FocusCountdown(active: windowActive) { date in
                            let remaining = max(0, end.timeIntervalSince(date))
                            let duration = start.map { end.timeIntervalSince($0) } ?? length
                            clock(remaining: remaining, progress: min(1, remaining / max(1, duration)), editable: false)
                        }
                    } else {
                        clock(remaining: length, progress: 1, editable: canEditDuration)
                    }
                }

                PomodoroProgress(cycle: cycle, rounds: roundCount, color: FocusThemeColor.color(dialColor))
                    .padding(.top, large ? 2 : 0)
            }
            .padding(.horizontal, large ? 24 : 16)
            .padding(.vertical, large ? 10 : 4)
            .frame(maxWidth: 480)

            if let session = focusSession {
                HStack(spacing: 10) {
                    if !sameGroup(session.name, "Focus session") {
                        Circle().fill(store.displayColor(session.name)).frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                        Text(session.name).font(.callout).lineLimit(1)
                    }
                    SessionGroupButton(store: store, session: session)
                }
                .padding(.top, 2)
                BlockTimeControls(disabled: disabled, extend: { store.extendBlock(by: $0) },
                                  custom: { promptExtendBlock(store) }, approvalID: store.activeApprovalID,
                                  paused: store.blockPaused, pause: disabled ? nil : { store.toggleBlockPause() }) {
                    timerTools
                }
            } else {
                BlockGroupPicker(store: store, style: .caption)
                    .disabled(store.startingBlock)
                HStack(spacing: 8) {
                    breakOrStartControls
                    if cycle.isBreakRunning {
                        Button { pomodoro.togglePause() } label: {
                            Image(systemName: pomodoro.isPaused ? "play.fill" : "pause.fill")
                                .frame(width: 16)
                        }
                        .accessibilityLabel(pomodoro.isPaused ? "Resume" : "Pause")
                        .help(pomodoro.isPaused ? "Continue this break. The block stays on until the break ends." : "Freeze this break while you step away. The block stays on and the countdown waits until you resume.")
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .buttonHover()
                    }
                    timerTools
                }
                .padding(.top, large ? 2 : 0)
            }
            if cycle.isActive && cycle.standaloneBreak != true {
                Button("End Cycle") { pomodoro.stop() }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .foregroundStyle(.secondary)
                    .disabled(store.startingBlock || store.clearingBlock)
                    .help(cycle.ownsBlock ? "End the cycle. Focus asks to lift this break's block." : (focusSession == nil ? "End the Pomodoro cycle." : "End the cycle. The current focus block runs until its timer ends."))
                    .padding(.top, 2)
            }
        }
        .sheet(isPresented: $editing) { PomodoroSettingsEditor() }
        .onChange(of: cycle.phase) { next in
            if next == .idle { selection = .focus }
        }
        .onChange(of: phase) { _ in
            if editingDuration { commitDuration() }
        }
        .onChange(of: durationFocused) { focused in
            if editingDuration && !focused { commitDuration() }
        }
        .onFocusTimerShortcut(performShortcut)
        .disabled(disabled)
    }

    private var canEditDuration: Bool {
        end == nil && !store.startingBlock && !store.running
    }

    private func beginDurationEdit() {
        let minutes = Int(length / 60)
        durationDraft = FocusDial.editText(for: Double(minutes))
        editedPhase = phase
        editingDuration = true
        DispatchQueue.main.async { durationFocused = true }
    }

    private func cancelDurationEdit() {
        editingDuration = false
        editedPhase = nil
        durationDraft = ""
        durationFocused = false
    }

    /// Writes the draft onto the phase that was open when editing started, and leaves the others alone.
    private func commitDuration() {
        guard editingDuration else { return }
        let target = editedPhase ?? phase
        let draft = durationDraft
        editingDuration = false
        editedPhase = nil
        durationDraft = ""
        durationFocused = false
        guard let minutes = PomodoroSettings.minutes(from: draft, phase: target) else { return }
        setDuration(minutes, for: target)
    }

    private func setDuration(_ minutes: Int, for target: PomodoroPhase) {
        switch target {
        case .shortBreak: shortBreak = minutes
        case .longBreak: longBreak = minutes
        default: focusMinutes = minutes
        }
    }

    private func performShortcut(_ action: FocusShortcutAction) -> Bool {
        guard !disabled, !editing, !editingDuration else { return false }
        switch action {
        case .startTimer where canChoosePhase:
            startPhase()
        case .extend15 where store.running && !store.startingBlock && !pomodoro.cycle.phase.isBreak:
            store.extendBlock(by: 15)
        case .extend30 where store.running && !store.startingBlock && !pomodoro.cycle.phase.isBreak:
            store.extendBlock(by: 30)
        case .extendCustom where store.running && !store.startingBlock && !pomodoro.cycle.phase.isBreak:
            promptExtendBlock(store)
        case .editDuration where canEditDuration:
            beginDurationEdit()
        case .durationUp where canEditDuration, .durationDown where canEditDuration:
            let range = PomodoroSettings.durationRange(for: phase)
            let minutes = Int(length / 60) + (action == .durationUp ? 1 : -1)
            setDuration(min(range.upperBound, max(range.lowerBound, minutes)), for: phase)
        case .pomodoroPhase where canChoosePhase:
            switch phase {
            case .shortBreak: phaseSelection.wrappedValue = .longBreak
            case .longBreak: phaseSelection.wrappedValue = .focus
            default: phaseSelection.wrappedValue = .shortBreak
            }
        case .timerDisplay:
            toggleDisplay()
        default:
            return false
        }
        return true
    }

    private func toggleDisplay() {
        display = display == .digits ? .dial : .digits
    }

    private func startPhase() {
        if phase.isBreak {
            pomodoro.startBreak(phase)
            selection = .focus
        } else if cycle.phase == .ready {
            pomodoro.startRound()
        } else {
            pomodoro.start()
        }
    }

    private var roundCount: Int { min(max(rounds, 2), 8) }

    private var phaseTitle: String {
        if pomodoro.isPaused {
            return phase.isBreak ? "Break paused" : "Focus paused"
        }
        switch phase {
        case .longBreak: return "Long Break"
        case .shortBreak: return "Short Break"
        default: return "Focus"
        }
    }

    private var timerTools: some View {
        HStack(spacing: 8) {
            Button(action: toggleDisplay) {
                Image(systemName: display == .digits ? "timer" : "number")
                    .frame(width: 16)
            }
            .accessibilityLabel(display == .digits ? "Switch to dial" : "Switch to digits")
            .help(display == .digits ? "Switch to dial" : "Switch to digits")
            .buttonHover()
            Button { editing.toggle() } label: {
                Image(systemName: "slider.horizontal.3")
                    .frame(width: 16)
            }
            .accessibilityLabel("Pomodoro settings")
            .help("Pomodoro settings")
            .buttonHover()
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
    }

    @ViewBuilder private var breakOrStartControls: some View {
        if cycle.isBreakRunning {
            Button(cycle.standaloneBreak == true ? "End Break" : "Skip Break") { pomodoro.skipBreak() }
                .buttonStyle(.borderless)
                .padding(.vertical, 6)
                .disabled(store.startingBlock || store.clearingBlock)
                .help(cycle.ownsBlock ? "End this break. Focus asks to lift the block." : "End this break.")
        } else {
            Button(action: startPhase) {
                Text(startTitle)
                    .font(.callout.weight(.semibold))
                    .frame(minWidth: large ? 168 : 132)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(large ? .large : .regular)
            .keyboardShortcut(editingDuration ? nil : .defaultAction)
            .disabled(store.startingBlock || store.running)
        }
    }

    private var startTitle: String {
        if store.startingBlock { return "Starting…" }
        switch phase {
        case .shortBreak: return "Start Short Break"
        case .longBreak: return "Start Long Break"
        default:
            return cycle.phase == .ready && cycle.completed > 0 ? "Start Round \(cycle.round(of: roundCount))" : "Start Focus"
        }
    }

    @ViewBuilder private func clock(remaining: TimeInterval, progress: Double, editable: Bool) -> some View {
        let seconds = max(0, Int(ceil(remaining)))
        let time = clockFace(TimeInterval(seconds))
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        let spoken = hours > 0
            ? "\(hours) \(hours == 1 ? "hour" : "hours"), \(minutes) minutes, \(seconds % 60) seconds"
            : "\(minutes) minutes, \(seconds % 60) seconds"
        let scale = min(140, max(60, timerScale)) / 100
        let size: CGFloat = large ? diameter : 92 * scale
        let ring = large ? 8.0 : 5.0
        let fontSize = display == .dial ? size * 0.245 : (large ? 84 : 54) * scale
        let dialTextWidth = size - 56
        let editingThis = editable && editingDuration
        let face = ZStack {
            if display == .dial {
                Circle().strokeBorder(Color.primary.opacity(0.10), lineWidth: ring)
                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(dialAccent, style: StrokeStyle(lineWidth: ring, lineCap: .round))
                    .padding(ring / 2)
                    .rotationEffect(.degrees(-90))
            }
            if editingThis {
                TextField("15:00", text: $durationDraft)
                    .font(.system(size: fontSize, weight: display == .dial ? .medium : .semibold, design: .rounded))
                    .monospacedDigit()
                    .multilineTextAlignment(.center)
                    .textFieldStyle(.plain)
                    .focused($durationFocused)
                    .minimumScaleFactor(0.75)
                    .frame(maxWidth: display == .dial ? dialTextWidth : 240)
                    .onSubmit { commitDuration() }
                    .onExitCommand { cancelDurationEdit() }
                    .onAppear {
                        DispatchQueue.main.async {
                            durationFocused = true
                            DispatchQueue.main.async {
                                NSApp.keyWindow?.fieldEditor(true, for: nil)?.selectAll(nil)
                            }
                        }
                    }
            } else {
                Text(time)
                    .font(.system(size: fontSize, weight: display == .dial ? .medium : .semibold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .frame(maxWidth: display == .dial ? dialTextWidth : nil)
            }
        }
        .frame(width: display == .dial ? size : nil, height: display == .dial ? size : (large ? 118 : 66) * scale)
        .accessibilityLabel(editingThis ? "Duration" : "Time remaining")
        .accessibilityValue(editingThis ? durationDraft : spoken)

        if editable && !editingDuration {
            face
                .contentShape(display == .dial ? AnyShape(Circle()) : AnyShape(Rectangle()))
                .onTapGesture { beginDurationEdit() }
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Click to change this duration")
                .help("Click to change this duration")
        } else {
            face
        }
    }
}

private struct PomodoroPhaseChooser: View {
    @Binding var selection: PomodoroPhase
    var accent: Color
    var compact: Bool

    var body: some View {
        HStack(spacing: 2) {
            chip("Focus", .focus)
            chip(compact ? "Short" : "Short Break", .shortBreak)
            chip(compact ? "Long" : "Long Break", .longBreak)
        }
        .padding(3)
        .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.06)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Pomodoro phase")
    }

    private func chip(_ title: String, _ phase: PomodoroPhase) -> some View {
        let selected = selection == phase
        return Button {
            selection = phase
        } label: {
            Text(title)
                .font(.callout.weight(selected ? .semibold : .medium))
                .foregroundStyle(selected ? contrast(on: accent) : Color.secondary)
                .padding(.horizontal, compact ? 11 : 14)
                .padding(.vertical, compact ? 6 : 8)
                .frame(minWidth: compact ? 58 : 86)
                .background {
                    if selected {
                        Capsule(style: .continuous).fill(accent)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityLabel(title)
    }

    private func contrast(on color: Color) -> Color {
        let rgb = NSColor(color).usingColorSpace(.sRGB)
        let luminance = (rgb?.redComponent ?? 0) * 0.2126 + (rgb?.greenComponent ?? 0) * 0.7152 + (rgb?.blueComponent ?? 0) * 0.0722
        return luminance > 0.62 ? .black : .white
    }
}
