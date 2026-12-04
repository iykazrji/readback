import Foundation
import Testing
@testable import ReadbackCore

/// What "Lower other sounds" does while it runs: follow a real output change, ignore a repeat
/// of the same one, give up on an output that keeps changing, and let go whenever lowering
/// could hurt (a call on the mic, a tap that only hands back silence).
@Suite struct LoweringWatchTests {
    private let speaker = LoweringWatch.Output(uid: "speaker", sampleRate: 48_000)
    private let headphones = LoweringWatch.Output(uid: "headphones", sampleRate: 48_000)

    private func running(on output: LoweringWatch.Output? = nil) -> LoweringWatch {
        var watch = LoweringWatch()
        watch.built(on: output ?? speaker)
        return watch
    }

    // MARK: Following the output

    /// The loop from 2026-11-27 and 2026-12-02: building on a device makes coreaudiod pick the
    /// same default again and say so. That notice must not rebuild.
    @Test func theSameOutputAgainStays() {
        var watch = running()
        for second in 0..<100 {
            #expect(watch.outputChanged(to: speaker, now: TimeInterval(second)) == .stay)
        }
    }

    @Test func aRealChangeRebuildsAndIsFollowedFromThere() {
        var watch = running()
        #expect(watch.outputChanged(to: headphones, now: 0) == .rebuild)
        watch.built(on: headphones)
        #expect(watch.outputChanged(to: headphones, now: 1) == .stay)
        #expect(watch.outputChanged(to: speaker, now: 2) == .rebuild)
    }

    /// A Bluetooth headset going from music to call mode keeps its UID and changes its rate;
    /// the aggregate device can't follow that, so it's rebuilt.
    @Test func aSampleRateChangeOnTheSameDeviceRebuilds() {
        let music = LoweringWatch.Output(uid: "headset", sampleRate: 48_000)
        let call = LoweringWatch.Output(uid: "headset", sampleRate: 16_000)
        var watch = running(on: music)
        #expect(watch.outputChanged(to: call, now: 0) == .rebuild)
    }

    @Test func anOutputThatKeepsFlappingGivesUp() {
        var watch = running()
        var output = speaker
        for i in 0..<LoweringWatch.maxRebuilds {
            output = output == speaker ? headphones : speaker
            #expect(watch.outputChanged(to: output, now: TimeInterval(i)) == .rebuild)
            watch.built(on: output)
        }
        output = output == speaker ? headphones : speaker
        #expect(watch.outputChanged(to: output, now: TimeInterval(LoweringWatch.maxRebuilds)) == .giveUp(.outputKeepsChanging))
    }

    /// A rebuild that failed (taken down, never built again) still counts toward the limit
    /// at the next reading.
    @Test func aFailedRebuildCountsTowardTheLimit() {
        var watch = running()
        #expect(watch.outputChanged(to: headphones, now: 0) == .rebuild)
        watch.stopped()
        watch.built(on: headphones)
        var output = headphones
        for i in 1..<LoweringWatch.maxRebuilds {
            output = output == speaker ? headphones : speaker
            #expect(watch.outputChanged(to: output, now: TimeInterval(i)) == .rebuild)
            watch.built(on: output)
        }
        output = output == speaker ? headphones : speaker
        #expect(watch.outputChanged(to: output, now: TimeInterval(LoweringWatch.maxRebuilds)) == .giveUp(.outputKeepsChanging))
    }

    /// Rebuilds spread out past the window don't add up: plugging headphones in and out over
    /// an afternoon follows every time.
    @Test func rebuildsOutsideTheWindowDontCount() {
        var watch = running()
        var output = speaker
        for i in 0..<(LoweringWatch.maxRebuilds * 3) {
            output = output == speaker ? headphones : speaker
            let now = TimeInterval(i) * (LoweringWatch.window + 1)
            #expect(watch.outputChanged(to: output, now: now) == .rebuild)
            watch.built(on: output)
        }
    }

    /// The limit carries across readings, so a headset that's still flapping at the next reply
    /// doesn't get a fresh run of clicks.
    @Test func theLimitCarriesAcrossReadings() {
        var watch = running()
        var output = speaker
        for i in 0..<LoweringWatch.maxRebuilds {
            output = output == speaker ? headphones : speaker
            _ = watch.outputChanged(to: output, now: TimeInterval(i))
            watch.built(on: output)
        }
        watch.stopped()
        watch.built(on: output)
        let other = output == speaker ? headphones : speaker
        #expect(watch.outputChanged(to: other, now: TimeInterval(LoweringWatch.maxRebuilds)) == .giveUp(.outputKeepsChanging))
    }

    /// The same headset reconnecting keeps its UID and rate but is a new Core Audio object;
    /// the private device built on the old one is gone, so it's rebuilt.
    @Test func theSameDeviceAsANewObjectRebuilds() {
        let before = LoweringWatch.Output(uid: "headset", sampleRate: 48_000, deviceID: 101)
        let after = LoweringWatch.Output(uid: "headset", sampleRate: 48_000, deviceID: 140)
        var watch = running(on: before)
        #expect(watch.outputChanged(to: before, now: 0) == .stay)
        #expect(watch.outputChanged(to: after, now: 1) == .rebuild)
    }

    /// While the cap is used up, a new reading doesn't start a fresh tap only to give up at the
    /// next change (found by the Codex review: each fresh start muted the apps for a couple of
    /// seconds while the permission was missing and the output flapped).
    @Test func itDoesntStartWhileTheCapIsUsedUp() {
        var watch = running()
        var output = speaker
        for i in 0..<LoweringWatch.maxRebuilds {
            output = output == speaker ? headphones : speaker
            _ = watch.outputChanged(to: output, now: TimeInterval(i))
            watch.built(on: output)
        }
        watch.stopped()
        #expect(watch.mayStart(micUser: nil, now: 5) == .outputKeepsChanging)
        // Once the oldest rebuild is out of the window, there's room again.
        #expect(watch.mayStart(micUser: nil, now: LoweringWatch.window) == nil)
    }

    /// The cap is for fresh starts. A rebuild the watch already approved (the third) isn't then
    /// refused when the rig builds it (found by the Codex review, round 3).
    @Test func anApprovedRebuildIsntRefusedByTheCap() {
        var watch = running()
        var output = speaker
        for i in 0..<LoweringWatch.maxRebuilds {
            output = output == speaker ? headphones : speaker
            #expect(watch.outputChanged(to: output, now: TimeInterval(i)) == .rebuild)
            watch.stopped()
            #expect(watch.mayStart(micUser: nil, now: TimeInterval(i), rebuilding: true) == nil)
            watch.built(on: output)
        }
        #expect(watch.mayStart(micUser: nil, now: 5) == .outputKeepsChanging)
        #expect(watch.mayStart(micUser: "us.zoom.xos", now: 5, rebuilding: true) == .micInUse("us.zoom.xos"))
    }

    /// No output to read: let the sound go back to normal rather than hold it through a tap
    /// that may have nowhere to play.
    @Test func noOutputGivesUp() {
        var watch = running()
        #expect(watch.outputChanged(to: nil, now: 0) == .giveUp(.noOutput))
    }

    /// A notice that arrives after the tap went (it was already queued) does nothing.
    @Test func aNoticeAfterStoppingStays() {
        var watch = running()
        watch.stopped()
        #expect(watch.outputChanged(to: headphones, now: 0) == .stay)
        #expect(watch.outputChanged(to: nil, now: 0) == .stay)
        #expect(watch.checked(micUser: "us.zoom.xos", tapHeardSound: false, othersPlaying: true, now: 9) == .stay)
    }

    // MARK: Calls and dictation

    /// Tapping an app that's also using the mic breaks its echo cancellation, so the other
    /// person on a call hears an echo. Chosen by the owner on 2026-12-02: don't lower at all.
    @Test func itDoesntStartWhileAnAppUsesTheMic() {
        let watch = LoweringWatch()
        #expect(watch.mayStart(micUser: "com.apple.FaceTime", now: 0) == .micInUse("com.apple.FaceTime"))
        #expect(watch.mayStart(micUser: nil, now: 0) == nil)
    }

    @Test func aCallStartingMidReadingLetsGo() {
        var watch = running()
        #expect(watch.checked(micUser: nil, tapHeardSound: true, othersPlaying: true, now: 0) == .stay)
        #expect(watch.checked(micUser: "us.zoom.xos", tapHeardSound: true, othersPlaying: true, now: 1) == .giveUp(.micInUse("us.zoom.xos")))
    }

    // MARK: A tap that only hands back silence

    /// The tap is created even when the permission is missing, then mutes the other apps and
    /// hands back nothing. Let go rather than leave everything silent.
    @Test func silenceWhileOthersPlayGivesUpAfterTheLimit() {
        var watch = running()
        #expect(watch.checked(micUser: nil, tapHeardSound: false, othersPlaying: true, now: 10) == .stay)
        #expect(watch.checked(micUser: nil, tapHeardSound: false, othersPlaying: true, now: 10 + LoweringWatch.silenceLimit / 2) == .stay)
        #expect(watch.checked(micUser: nil, tapHeardSound: false, othersPlaying: true, now: 10 + LoweringWatch.silenceLimit) == .giveUp(.silentTap))
    }

    /// Silence with nobody playing is just a quiet Mac.
    @Test func silenceWithNobodyPlayingStays() {
        var watch = running()
        for second in 0..<20 {
            #expect(watch.checked(micUser: nil, tapHeardSound: false, othersPlaying: false, now: TimeInterval(second)) == .stay)
        }
    }

    /// Any sound through the tap starts the count again: a quiet gap in a song isn't a dead tap.
    @Test func soundThroughTheTapResetsTheCount() {
        var watch = running()
        _ = watch.checked(micUser: nil, tapHeardSound: false, othersPlaying: true, now: 0)
        #expect(watch.checked(micUser: nil, tapHeardSound: false, othersPlaying: true, now: 1) == .stay)
        #expect(watch.checked(micUser: nil, tapHeardSound: true, othersPlaying: true, now: 1.5) == .stay)
        #expect(watch.checked(micUser: nil, tapHeardSound: false, othersPlaying: true, now: 2.5) == .stay)
        #expect(watch.checked(micUser: nil, tapHeardSound: false, othersPlaying: true, now: 3) == .stay)
        #expect(watch.checked(micUser: nil, tapHeardSound: false, othersPlaying: true, now: 3.6) == .giveUp(.silentTap))
    }

    /// Short sounds with gaps between them (on the Studio, a sound played over and over took
    /// 7 s to give up when every gap started the count again): the silent time adds up across
    /// the gaps, and the gaps themselves don't count.
    @Test func silenceAddsUpAcrossGapsInThePlaying() {
        var watch = running()
        _ = watch.checked(micUser: nil, tapHeardSound: false, othersPlaying: true, now: 0)
        #expect(watch.checked(micUser: nil, tapHeardSound: false, othersPlaying: true, now: 1) == .stay)
        for second in 2...4 {
            #expect(watch.checked(micUser: nil, tapHeardSound: false, othersPlaying: false, now: TimeInterval(second)) == .stay)
        }
        #expect(watch.checked(micUser: nil, tapHeardSound: false, othersPlaying: true, now: 5) == .giveUp(.silentTap))
    }

    /// Without the permission every tap is silent (checked on the Studio, 2026-12-02: the tap
    /// mutes every app and hands back zeros). So after a silent tap it waits before trying
    /// again, or every reply would cut the other apps out for a couple of seconds.
    @Test func afterASilentTapItWaitsBeforeTryingAgain() {
        var watch = running()
        _ = watch.checked(micUser: nil, tapHeardSound: false, othersPlaying: true, now: 100)
        #expect(watch.checked(micUser: nil, tapHeardSound: false, othersPlaying: true, now: 100 + LoweringWatch.silenceLimit) == .giveUp(.silentTap))
        watch.stopped()
        let gaveUp = 100 + LoweringWatch.silenceLimit
        #expect(watch.mayStart(micUser: nil, now: gaveUp + 1) == .silentTap)
        #expect(watch.mayStart(micUser: nil, now: gaveUp + LoweringWatch.silentBackoff - 1) == .silentTap)
        #expect(watch.mayStart(micUser: nil, now: gaveUp + LoweringWatch.silentBackoff) == nil)
    }

    /// Other reasons to let go don't hold the next reading back.
    @Test func otherGiveUpsDontWait() {
        var watch = running()
        #expect(watch.checked(micUser: "us.zoom.xos", tapHeardSound: true, othersPlaying: true, now: 0) == .giveUp(.micInUse("us.zoom.xos")))
        watch.stopped()
        #expect(watch.mayStart(micUser: nil, now: 1) == nil)
    }

    /// A rebuild starts the silence count fresh: the new tap gets its own moment to start.
    @Test func aRebuildStartsTheSilenceCountAgain() {
        var watch = running()
        _ = watch.checked(micUser: nil, tapHeardSound: false, othersPlaying: true, now: 0)
        #expect(watch.checked(micUser: nil, tapHeardSound: false, othersPlaying: true, now: 1.5) == .stay)
        watch.built(on: headphones)
        // Without the reset, 1.5 s carried over plus 1 s here would give up.
        #expect(watch.checked(micUser: nil, tapHeardSound: false, othersPlaying: true, now: 2) == .stay)
        #expect(watch.checked(micUser: nil, tapHeardSound: false, othersPlaying: true, now: 3) == .stay)
    }
}
