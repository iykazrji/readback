import Foundation

/// Decides what "Lower other sounds while reading" does when macOS says the default output
/// device changed: rebuild on the new device, stay, or give up and let other sound play
/// normally. The app reads the current device's UID and carries out the `Step`.
///
/// macOS says "the default output changed" far more often than it does. Building or taking
/// down the lowering's own private device makes coreaudiod pick the default again, and it
/// sends the notice even when it picks the same device. Rebuilding on every notice fed itself:
/// up to 28,783 rebuilds in 19 minutes, each one a blocking call into coreaudiod (the hangs of
/// 2026-11-27 to 2026-12-02). So only a different device rebuilds, and a device that keeps
/// changing (a Bluetooth headset grabbing and letting go of the output) gives up, because
/// each rebuild clicks as macOS cuts the apps' own sound.
public struct OutputFollower: Equatable, Sendable {
    public enum Step: Equatable, Sendable {
        /// The device it's built on is still the default, or nothing is running: do nothing.
        case stay
        /// A different device is the default now: take down and build on it.
        case rebuild
        /// No output, or too many changes in a row: take down and let other sound play normally.
        case giveUp
    }

    /// At most this many rebuilds in `window` seconds; the next change gives up. A headphone
    /// plug or a picked output is one rebuild; a flapping headset passes this in seconds.
    /// Chosen while fixing the rebuild loop on 2026-12-02, not yet tuned by the owner.
    public static let maxRebuilds = 3
    public static let window: TimeInterval = 30

    /// The UID of the device it's built on, while it's running.
    public private(set) var device: String?
    /// When the recent rebuilds happened (uptime seconds). Kept across readings, so a headset
    /// still flapping at the next reply doesn't get a fresh run of clicks.
    private var rebuilds: [TimeInterval] = []

    public init() {}

    /// It's running on this device now.
    public mutating func built(on device: String) { self.device = device }

    /// It's taken down (let go, gave up, or a rebuild failed).
    public mutating func stopped() { device = nil }

    /// The default output may have changed; `current` is its UID now, nil when there's none.
    public mutating func outputChanged(to current: String?, now: TimeInterval) -> Step {
        guard let device else { return .stay }
        guard let current else { return .giveUp }
        guard current != device else { return .stay }
        rebuilds.removeAll { now - $0 >= Self.window }
        guard rebuilds.count < Self.maxRebuilds else { return .giveUp }
        rebuilds.append(now)
        return .rebuild
    }
}
