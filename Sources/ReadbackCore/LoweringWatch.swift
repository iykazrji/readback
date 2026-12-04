import Foundation

/// Watches "Lower other sounds while reading" while it runs and says when to rebuild it on a
/// new output and when to give up and let other sound play normally. The app reads the facts
/// (the output device, who's using the mic, whether the tap hands back sound) and carries out
/// the `Step`, as with `ReplyQueue`.
///
/// Lowering puts every other app's sound through Readback, so when in doubt it lets go:
/// a sound that isn't lowered is a small miss, a sound that's broken or silent is not.
///
/// The output: macOS says "the default output changed" far more often than it does. Building
/// or taking down the lowering made coreaudiod pick the default again and send the notice
/// for the same device, and rebuilding on every notice fed itself: up to 28,783 rebuilds in
/// 19 minutes, each a blocking call into coreaudiod (the hangs of 2026-11-27 to 2026-12-02).
/// So only a different device or sample rate rebuilds, and one that keeps changing (a
/// Bluetooth headset grabbing and letting go of the output) gives up, because each rebuild
/// clicks as macOS cuts the apps' own sound.
public struct LoweringWatch: Equatable, Sendable {
    /// The output the lowering plays through. A different rate on the same device (a headset
    /// moving between music and call mode) needs a rebuild too: the private device can't follow
    /// it. So does the same device coming back as a new Core Audio object (a headset that
    /// reconnected): the private device was built on the old one.
    public struct Output: Equatable, Sendable {
        public var uid: String
        public var sampleRate: Double
        public var deviceID: UInt32
        public init(uid: String, sampleRate: Double, deviceID: UInt32 = 0) {
            self.uid = uid
            self.sampleRate = sampleRate
            self.deviceID = deviceID
        }
    }

    public enum Reason: Equatable, Sendable {
        /// More than `maxRebuilds` output changes in `window` seconds.
        case outputKeepsChanging
        /// No default output device.
        case noOutput
        /// This app (a bundle id, or a pid when it has none) is using the microphone.
        case micInUse(String)
        /// The tap handed back only silence for `silenceLimit` seconds while other apps played.
        case silentTap
    }

    public enum Step: Equatable, Sendable {
        /// Nothing to do.
        case stay
        /// A different output is the default now: take down and build on it.
        case rebuild
        /// Take down and let other sound play normally.
        case giveUp(Reason)
    }

    /// At most this many rebuilds in `window` seconds; the next change gives up. A headphone
    /// plug or a picked output is one rebuild; a flapping headset passes this in seconds.
    /// Chosen while fixing the rebuild loop on 2026-12-02, not yet tuned by the owner.
    public static let maxRebuilds = 3
    public static let window: TimeInterval = 30

    /// How long the tap may hand back only silence while other apps say they're playing. A tap
    /// is created even when the System Audio Recording permission is missing, and then mutes
    /// the other apps and hands back nothing; a tap can also go silent after long uptime or a
    /// Bluetooth sleep and wake. Either way the Mac would be silent while Readback reads.
    /// Long enough for a new tap to start. Chosen while hardening lowering on 2026-12-02.
    public static let silenceLimit: TimeInterval = 2

    /// After a silent tap it doesn't try again for this long. Without the permission every tap
    /// is silent (checked on the Studio, 2026-12-02: the tap mutes every app and hands back
    /// zeros), and trying on every reply would cut the other apps out for a couple of seconds
    /// each time. A tap that went silent for another reason gets another go after this.
    /// Chosen while hardening lowering on 2026-12-02.
    public static let silentBackoff: TimeInterval = 300

    /// The output it's built on, while it's running.
    public private(set) var output: Output?
    /// When the recent rebuilds happened (uptime seconds). Kept across readings, so a headset
    /// still flapping at the next reply doesn't get a fresh run of clicks.
    private var rebuilds: [TimeInterval] = []
    /// How long the tap has handed back only silence while other apps said they played, added
    /// up across gaps in their playing, since the tap last brought any sound.
    private var silentWhilePlaying: TimeInterval = 0
    /// When the last regular look was.
    private var lastLook: TimeInterval?
    /// When it last gave up on a silent tap.
    private var silentGaveUpAt: TimeInterval?

    public init() {}

    /// Whether lowering may start, nil when it may. An app using the mic is most often a call,
    /// and tapping it breaks its echo cancellation, so the other person hears an echo. Chosen
    /// by the owner on 2026-12-02: while any app uses the mic, Readback doesn't lower at all.
    /// `rebuilding`: the build of a rebuild `outputChanged` already approved, which has its slot.
    public func mayStart(micUser: String?, now: TimeInterval, rebuilding: Bool = false) -> Reason? {
        if let micUser { return .micInUse(micUser) }
        if let silentGaveUpAt, now - silentGaveUpAt < Self.silentBackoff { return .silentTap }
        // The cap used up: a fresh tap would only give up at the next change, after muting the
        // apps meanwhile.
        if !rebuilding, rebuilds.filter({ now - $0 < Self.window }).count >= Self.maxRebuilds { return .outputKeepsChanging }
        return nil
    }

    /// It's running on this output now.
    public mutating func built(on output: Output) {
        self.output = output
        silentWhilePlaying = 0
        lastLook = nil
    }

    /// It's taken down (let go, gave up, or a rebuild failed).
    public mutating func stopped() {
        output = nil
        silentWhilePlaying = 0
        lastLook = nil
    }

    /// The default output may have changed; `current` is what it is now, nil when there's none.
    public mutating func outputChanged(to current: Output?, now: TimeInterval) -> Step {
        guard let output else { return .stay }
        guard let current else { return .giveUp(.noOutput) }
        guard current != output else { return .stay }
        rebuilds.removeAll { now - $0 >= Self.window }
        guard rebuilds.count < Self.maxRebuilds else { return .giveUp(.outputKeepsChanging) }
        rebuilds.append(now)
        return .rebuild
    }

    /// The regular look while it runs: who's using the mic, whether any sound came through the
    /// tap since the last look, and whether any other app says it's playing.
    public mutating func checked(micUser: String?, tapHeardSound: Bool, othersPlaying: Bool, now: TimeInterval) -> Step {
        guard output != nil else { return .stay }
        if let micUser { return .giveUp(.micInUse(micUser)) }
        let sinceLastLook = lastLook.map { max(0, now - $0) } ?? 0
        lastLook = now
        if tapHeardSound {
            silentWhilePlaying = 0
            return .stay
        }
        guard othersPlaying else { return .stay }
        silentWhilePlaying += sinceLastLook
        guard silentWhilePlaying >= Self.silenceLimit else { return .stay }
        silentGaveUpAt = now
        return .giveUp(.silentTap)
    }
}
