import Foundation
import Testing
@testable import ReadbackCore

/// When macOS says the default output changed while other sound is lowered: follow a real
/// change, ignore a repeat of the same device, and give up on a device that keeps flapping.
@Suite struct OutputFollowerTests {
    /// The loop from 2026-11-27 and 2026-12-02: building on a device makes coreaudiod pick the
    /// same default again and say so. That notice must not rebuild.
    @Test func theSameDeviceAgainStays() {
        var follower = OutputFollower()
        follower.built(on: "speaker")
        for second in 0..<100 {
            #expect(follower.outputChanged(to: "speaker", now: TimeInterval(second)) == .stay)
        }
    }

    @Test func aRealChangeRebuildsAndIsFollowedFromThere() {
        var follower = OutputFollower()
        follower.built(on: "speaker")
        #expect(follower.outputChanged(to: "headphones", now: 0) == .rebuild)
        follower.built(on: "headphones")
        #expect(follower.outputChanged(to: "headphones", now: 1) == .stay)
        #expect(follower.outputChanged(to: "speaker", now: 2) == .rebuild)
    }

    /// A rebuild that hasn't been recorded yet (it failed) still counts toward the limit.
    @Test func aDeviceThatKeepsFlappingGivesUp() {
        var follower = OutputFollower()
        follower.built(on: "speaker")
        var device = "speaker"
        for i in 0..<OutputFollower.maxRebuilds {
            device = device == "speaker" ? "headset" : "speaker"
            #expect(follower.outputChanged(to: device, now: TimeInterval(i)) == .rebuild)
            follower.built(on: device)
        }
        device = device == "speaker" ? "headset" : "speaker"
        #expect(follower.outputChanged(to: device, now: TimeInterval(OutputFollower.maxRebuilds)) == .giveUp)
    }

    /// Rebuilds spread out past the window don't add up: plugging headphones in and out over
    /// an afternoon follows every time.
    @Test func rebuildsOutsideTheWindowDontCount() {
        var follower = OutputFollower()
        follower.built(on: "speaker")
        var device = "speaker"
        for i in 0..<(OutputFollower.maxRebuilds * 3) {
            device = device == "speaker" ? "headphones" : "speaker"
            let now = TimeInterval(i) * (OutputFollower.window + 1)
            #expect(follower.outputChanged(to: device, now: now) == .rebuild)
            follower.built(on: device)
        }
    }

    /// The limit carries across readings, so a headset that's still flapping at the next reply
    /// doesn't get a fresh run of clicks.
    @Test func theLimitCarriesAcrossReadings() {
        var follower = OutputFollower()
        follower.built(on: "speaker")
        var device = "speaker"
        for i in 0..<OutputFollower.maxRebuilds {
            device = device == "speaker" ? "headset" : "speaker"
            _ = follower.outputChanged(to: device, now: TimeInterval(i))
            follower.built(on: device)
        }
        follower.stopped()
        follower.built(on: device)
        let other = device == "speaker" ? "headset" : "speaker"
        #expect(follower.outputChanged(to: other, now: TimeInterval(OutputFollower.maxRebuilds)) == .giveUp)
    }

    /// No output to read: let the sound go back to normal rather than hold it through a tap
    /// that may have nowhere to play.
    @Test func noOutputGivesUp() {
        var follower = OutputFollower()
        follower.built(on: "speaker")
        #expect(follower.outputChanged(to: nil, now: 0) == .giveUp)
    }

    /// A notice that arrives after the tap went (it was already queued) does nothing.
    @Test func aNoticeAfterStoppingStays() {
        var follower = OutputFollower()
        follower.built(on: "speaker")
        follower.stopped()
        #expect(follower.outputChanged(to: "headphones", now: 0) == .stay)
        #expect(follower.outputChanged(to: nil, now: 0) == .stay)
    }
}
