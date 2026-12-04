import SwiftUI

/// Cadence for work that can wait. Display-link `TimelineView.animation` is the expensive path;
/// these intervals keep countdowns and fallbacks on a slow periodic clock.
enum FocusIdle {
    static let countdownInterval: TimeInterval = 1
    static let historyInterval: TimeInterval = 30
    static let overlayFollowInterval: TimeInterval = 0.18
    static let overlayIdleInterval: TimeInterval = 3
    /// The idle check doubles while the covered window stays put, up to this.
    static let overlayIdleMaxInterval: TimeInterval = 12
    /// How far outside the covered window a press can still grab its resize edge.
    static let overlayEdgeMargin: CGFloat = 12
    static let statusRetryInterval: TimeInterval = 8
    static let playbackRefreshPlaying: TimeInterval = 20
    static let playbackRefreshPaused: TimeInterval = 45
    static let lyricsSleepTolerance: Duration = .milliseconds(120)
    static let artworkCacheLimit = 16
    static let lyricsCacheLimit = 24

    static func timerTolerance(until fire: Date, cap: TimeInterval = 2.5) -> TimeInterval {
        min(cap, max(0.5, fire.timeIntervalSinceNow * 0.02))
    }

    static func nextOverlayIdleInterval(after current: TimeInterval) -> TimeInterval {
        min(overlayIdleMaxInterval, max(overlayIdleInterval, current * 2))
    }

    static func selfTest() {
        precondition(nextOverlayIdleInterval(after: overlayIdleInterval) == 6)
        precondition(nextOverlayIdleInterval(after: 6) == 12)
        precondition(nextOverlayIdleInterval(after: 12) == 12)
        precondition(nextOverlayIdleInterval(after: 0) == overlayIdleInterval)
        precondition(overlayIdleMaxInterval > overlayIdleInterval && overlayIdleMaxInterval <= 15)
        precondition(countdownInterval >= 1)
        precondition(historyInterval >= 15)
        precondition(overlayIdleInterval >= 2)
        precondition(overlayFollowInterval >= 0.1)
        precondition(overlayIdleInterval > overlayFollowInterval)
        precondition(playbackRefreshPaused > playbackRefreshPlaying)
        precondition(playbackRefreshPlaying >= 15)
        precondition(statusRetryInterval >= 5)
        precondition(artworkCacheLimit <= 32)
        precondition(abs(timerTolerance(until: Date().addingTimeInterval(60 * 25), cap: 2.5) - 2.5) < 0.001)
        precondition(abs(timerTolerance(until: Date().addingTimeInterval(5), cap: 2.5) - 0.5) < 0.001)
    }
}

/// Updates once a second while the surface is on-screen. Hidden windows keep a frozen date.
struct FocusCountdown<Content: View>: View {
    var active: Bool
    var interval: TimeInterval = FocusIdle.countdownInterval
    @ViewBuilder var content: (Date) -> Content

    var body: some View {
        if active {
            TimelineView(.periodic(from: .now, by: interval)) { context in
                content(context.date)
            }
        } else {
            content(Date())
        }
    }
}
