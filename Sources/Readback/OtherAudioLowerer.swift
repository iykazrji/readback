import AudioToolbox
import CoreAudio
import Foundation
import ReadbackCore
import Synchronization

/// Turns every other app's sound down while Readback reads ("Lower other sounds while
/// reading", off unless the person switches it on; chosen by the owner on 2026-11-25).
///
/// macOS has no public way to duck other apps, so this does what tapmix and AudioCap do: a
/// Core Audio process tap of everything except Readback, set to mute what it taps, played back
/// through a private aggregate device at a lower gain (`DuckingMix`). Readback's own voice
/// isn't in the tap, so it stays at full volume. The tap needs the System Audio Recording
/// permission, which macOS asks for the first time one starts; that's why the switch asks for
/// it as it's turned on. Nothing is recorded or kept: the audio only passes through.
///
/// (iOS's `AVAudioSession` `.duckOthers`, what Expo uses, is unavailable on macOS; checked
/// 2026-12-02. The only other ducking on the Mac is voice processing, which opens the mic.)
///
/// It fails open, in the safe direction: if anything is missing (Readback's own process, the
/// output device, a format it can read), or lowering could hurt (an app is using the mic, the
/// tap hands back only silence), nothing is lowered. `LoweringWatch` makes those calls. The
/// tap only mutes the other apps while Readback reads it, so if Readback dies the apps play
/// normally again.
///
/// This side keeps the timing (take over, lower, give back, let go). Setting up and taking
/// down happen in `LoweringRig`, off the main thread: every one of those calls waits on
/// coreaudiod, which can take seconds when it's busy, and on the main thread that was the
/// beach ball (the hang of 2026-11-27).
@MainActor
final class OtherAudioLowerer {
    private let gain = LoweringGain()
    private let rig: LoweringRig
    private var letGo: DispatchWorkItem?
    /// Started and not let go yet. The rig may still be setting up, and it says when it stops
    /// by itself (a failed start, or `LoweringWatch` giving up).
    private var up = false
    /// Which start the rig's "stopped by itself" is about, so a late one can't end a newer start.
    private var generation = 0

    init() {
        rig = LoweringRig(gain: gain)
        rig.stoppedByItself = { [weak self] generation in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.rigStopped(generation) } }
        }
    }

    /// After a reading the sound comes back up through the tap, and the tap stays this long
    /// before it goes. Taking over is the moment that clicks (macOS cuts the apps' own output),
    /// so replies close together take over once. While the tap is up, AirPods won't hand off to
    /// another device and the Mac won't idle-sleep, so it isn't kept long. Chosen by the owner:
    /// 60 s on 2026-11-25, shortened to 15 s on 2026-12-02 for those two.
    static let linger: TimeInterval = 15

    /// Starts the tap with the sound at full volume, so the cut happens now, under the cue
    /// sound while a reading prepares, and not when the voice starts.
    func takeOver() {
        letGo?.cancel()
        // Full, running or not: a reading that starts inside the last fade out (`scheduleLetGo`)
        // cancels the teardown, and the target would otherwise stay at silence while it prepares.
        gain.setTarget(1)
        if !up { start() }
    }

    /// Down to `DuckingMix.loweredGain`, easing there.
    func lower() {
        letGo?.cancel()
        if !up { start() }
        gain.setTarget(DuckingMix.loweredGain)
    }

    /// Back up to full, easing there. The tap goes after `linger`, unless another reading starts.
    func restore() {
        guard up else { return }
        gain.setTarget(1)
        scheduleLetGo(after: Self.linger)
    }

    /// The switch went off: other sound comes back and the tap goes now, after only the short
    /// fade that keeps it from clicking. The linger is for a run of replies, not for this.
    /// Back to full first, here: if the rig's queue is busy, the other apps are at full volume
    /// through the tap until it can take it down, not still lowered.
    func release() {
        guard up else { return }
        gain.setTarget(1)
        scheduleLetGo(after: 0)
    }

    /// Starts a tap at full volume and lets it go again, so macOS asks for the permission now,
    /// while the person is looking at the switch, not in the middle of a reply. While macOS
    /// shows that prompt the rig waits on it; the app doesn't.
    func askPermission() {
        guard !up else { return }
        gain.setTarget(1)
        start()
        scheduleLetGo(after: 1.5)
    }

    /// Quitting: no time for a fade. Waits a moment for the tap to go; if coreaudiod is stuck,
    /// quitting ends the tap anyway.
    func stopNow() {
        letGo?.cancel()
        up = false
        rig.stopAndWait(upTo: 1)
    }

    private func start() {
        generation += 1
        up = true
        rig.want(true, generation: generation)
    }

    private func rigStopped(_ generation: Int) {
        guard generation == self.generation, up else { return }
        up = false
        letGo?.cancel()
    }

    /// After `seconds`, the rig fades the playback out and takes the tap away, so the apps play
    /// by themselves again from silence rather than over a jump. The fade happens on the rig's
    /// queue right before the teardown: started from here, a rig queue that's busy (waiting on
    /// coreaudiod) would leave the tap muting every app with its playback already at silence.
    /// A reading that starts during the fade wants it again, and the rig keeps it.
    private func scheduleLetGo(after seconds: TimeInterval) {
        letGo?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.up else { return }
                self.up = false
                self.rig.want(false, generation: self.generation)
            }
        }
        letGo = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }
}

/// The real-time side, shared with the audio thread without locks: the gain it's heading for,
/// where it is, whether the rig is fading out to let go (which overrides the target, so the
/// main actor's target stays as it set it), and a count of the buffers that brought any sound
/// through the tap.
private final class LoweringGain: Sendable {
    let target = Atomic<UInt32>(Float(1).bitPattern)
    let current = Atomic<UInt32>(Float(0).bitPattern)
    let leaving = Atomic<Bool>(false)
    let heard = Atomic<UInt64>(0)
    func setTarget(_ value: Float) { target.store(value.bitPattern, ordering: .relaxed) }
}

/// The tap, the aggregate device and its playback. Everything here runs on `queue` and nowhere
/// else, including the output notices and the regular look, so a slow coreaudiod holds up only
/// this queue.
private final class LoweringRig: @unchecked Sendable {
    /// Called on `queue` with the start's generation when the rig stops without being asked.
    var stoppedByItself: (@Sendable (Int) -> Void)?

    private let queue = DispatchQueue(label: "local.readback.other-audio.setup", qos: .userInitiated)
    private let playbackQueue = DispatchQueue(label: "local.readback.other-audio", qos: .userInteractive)
    private let gain: LoweringGain

    // Touched only on `queue`.
    private var me = AudioObjectID(kAudioObjectUnknown)
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var outputDevice = AudioDeviceID(kAudioObjectUnknown)
    private var defaultListener: AudioObjectPropertyListenerBlock?
    private var rateListener: AudioObjectPropertyListenerBlock?
    private var look: DispatchSourceTimer?
    private var heardAtLastLook: UInt64 = 0
    private var watch = LoweringWatch()
    private var checkPending = false
    private var generation = 0
    private var running: Bool { procID != nil }

    /// A change of output comes as a burst of notices (a Bluetooth headset sends several in a
    /// second), so it waits this long after the first and looks once. Chosen while fixing the
    /// rebuild loop on 2026-12-02.
    private static let settle: TimeInterval = 0.5
    /// How often it looks for an app on the mic and for a tap that only hands back silence.
    /// Each look asks coreaudiod about every audio app, so not more often than this.
    private static let lookEvery: TimeInterval = 1

    /// What the main actor wants, as one value it sets the moment it decides: the start's
    /// generation (> 0) while it wants the tap, its negative (or 0) when it doesn't. The rig
    /// reads it whenever it acts (before building, right before starting playback, after the
    /// fade, after a rebuild's teardown) instead of carrying out queued commands, so a command
    /// that waited behind coreaudiod can't act on a wish that has since changed.
    private let wish = Atomic<Int>(0)
    private var wanted: Bool { wish.load(ordering: .relaxed) > 0 }

    /// Looks in a row that couldn't tell who's using the mic.
    private var unknownLooks = 0

    init(gain: LoweringGain) { self.gain = gain }

    func want(_ on: Bool, generation: Int) {
        wish.store(on ? generation : -generation, ordering: .relaxed)
        queue.async { self.reconcile() }
    }

    /// Brings the rig to what's wished for now.
    private func reconcile() {
        let wish = self.wish.load(ordering: .relaxed)
        if wish > 0 {
            // Wanted again during a fade out: the fade stops and the tap stays.
            gain.leaving.store(false, ordering: .relaxed)
            generation = wish
            guard !running else { return }
            if !build() { reportStopped(wish) }
        } else {
            guard running || tapID != kAudioObjectUnknown else { return }
            gain.leaving.store(true, ordering: .relaxed)
            Thread.sleep(forTimeInterval: 0.08)
            // A reading that started during the fade wants it again: keep it, no cut.
            if wanted {
                gain.leaving.store(false, ordering: .relaxed)
                return
            }
            tearDown()
        }
    }

    /// Quitting: no fade. The main thread waits up to `seconds` here, the one place it waits on
    /// the rig at all.
    func stopAndWait(upTo seconds: TimeInterval) {
        wish.store(0, ordering: .relaxed)
        let done = DispatchSemaphore(value: 0)
        queue.async {
            self.tearDown()
            done.signal()
        }
        if done.wait(timeout: .now() + seconds) == .timedOut {
            Log.error("lower other sounds: taking the tap down didn't finish in \(Int(seconds)) s; quitting anyway")
        }
    }

    // MARK: Setting up and taking down

    private func build(rebuilding: Bool = false) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let me = HAL.processObject(pid: getpid()) else {
            Log.error("lower other sounds: Readback's own audio process wasn't found, so nothing is lowered")
            return false
        }
        self.me = me
        // Not knowing who's using the mic is treated like someone is: a call may be on.
        guard let others = HAL.otherApps(excluding: me) else {
            Log.error("lower other sounds: couldn't tell which apps use the microphone, so other sounds are left alone")
            return false
        }
        if let reason = watch.mayStart(micUser: others.micUser, now: ProcessInfo.processInfo.systemUptime, rebuilding: rebuilding) {
            Log.info("lower other sounds: \(Self.describe(reason)), so other sounds are left alone")
            return false
        }
        // The rate is read with the device, before building on it: one that changes during the
        // build is then a change the watch sees.
        guard let output = HAL.defaultOutputDevice(), let outputUID = HAL.uid(of: output) else {
            Log.error("lower other sounds: no output device")
            return false
        }
        let outputRate = HAL.sampleRate(of: output)

        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [me])
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        description.name = "Readback lowers other sounds"
        var newTap = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &newTap)
        guard status == noErr, newTap != kAudioObjectUnknown else {
            Log.error("lower other sounds: couldn't create the tap (\(status))")
            return false
        }
        guard let format = HAL.tapFormat(newTap), format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0,
              format.mBitsPerChannel == 32, (1...2).contains(format.mChannelsPerFrame) else {
            AudioHardwareDestroyProcessTap(newTap)
            Log.error("lower other sounds: the tap's format isn't one it can play back")
            return false
        }

        // Drift compensation resamples the tap against the output's clock. On a Bluetooth or
        // virtual output it adds or drops a sample about every 0.7 s, a rhythmic crackle
        // (found by FineTune, commit 638175d), so it's off there.
        let transport = HAL.transportType(of: output)
        let compensateDrift = ![kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE,
                                kAudioDeviceTransportTypeVirtual].contains(transport)
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Readback lowers other sounds",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceClockDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString,
                                               kAudioSubTapDriftCompensationKey: compensateDrift]],
        ]
        var newAggregate = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &newAggregate)
        guard status == noErr, newAggregate != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(newTap)
            Log.error("lower other sounds: couldn't create the playback device (\(status))")
            return false
        }

        let rate = HAL.sampleRate(of: newAggregate)
        // From silence: macOS cuts the other apps' own output the moment the tap starts, and
        // this fades in under that cut instead of jumping in at full level.
        gain.current.store(Float(0).bitPattern, ordering: .relaxed)
        gain.leaving.store(false, ordering: .relaxed)
        var newProc: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(&newProc, newAggregate, playbackQueue,
                                                    Self.playback(gain: gain, coefficient: DuckingMix.rampCoefficient(sampleRate: rate),
                                                                  edgeCoefficient: DuckingMix.edgeCoefficient(sampleRate: rate)))
        guard status == noErr, let newProc else {
            AudioHardwareDestroyAggregateDevice(newAggregate)
            AudioHardwareDestroyProcessTap(newTap)
            Log.error("lower other sounds: couldn't set up playback (\(status))")
            return false
        }
        HAL.ignoreHardwareInputs(of: newAggregate, proc: newProc)

        // The other apps are muted from the moment playback starts, so look once more right
        // before it: still wanted, and still nobody on the mic (a call may have started while
        // this was setting up).
        let micNow = HAL.otherApps(excluding: me)
        if !wanted || micNow == nil || micNow?.micUser != nil {
            AudioDeviceDestroyIOProcID(newAggregate, newProc)
            AudioHardwareDestroyAggregateDevice(newAggregate)
            AudioHardwareDestroyProcessTap(newTap)
            if !wanted {
                Log.info("lower other sounds: let go while setting up")
            } else if let app = micNow?.micUser {
                Log.info("lower other sounds: \(Self.describe(.micInUse(app))), so other sounds are left alone")
            } else {
                Log.error("lower other sounds: couldn't tell which apps use the microphone, so other sounds are left alone")
            }
            return false
        }

        status = AudioDeviceStart(newAggregate, newProc)
        guard status == noErr else {
            AudioDeviceDestroyIOProcID(newAggregate, newProc)
            AudioHardwareDestroyAggregateDevice(newAggregate)
            AudioHardwareDestroyProcessTap(newTap)
            Log.error("lower other sounds: couldn't start playback (\(status))")
            return false
        }
        tapID = newTap
        aggregateID = newAggregate
        procID = newProc
        outputDevice = output
        watch.built(on: LoweringWatch.Output(uid: outputUID, sampleRate: outputRate, deviceID: output))
        unknownLooks = 0
        watchOutput()
        // A change between reading the output above and subscribing just now sent no notice
        // this rig heard, so look once more.
        outputMayHaveChanged()
        startLooking()
        Log.info("lowering other sounds")
        return true
    }

    /// Stop, then the IO proc, the aggregate device and the tap, in that order, and the
    /// listeners after: the other apps are unmuted as early as possible.
    private func tearDown() {
        dispatchPrecondition(condition: .onQueue(queue))
        watch.stopped()
        guard running || tapID != kAudioObjectUnknown else { return }
        stopLooking()
        if let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
        unwatchOutput()
        outputDevice = AudioDeviceID(kAudioObjectUnknown)
        gain.current.store(Float(0).bitPattern, ordering: .relaxed)
        gain.leaving.store(false, ordering: .relaxed)
        Log.info("other sounds back to normal")
    }

    private func giveUp(_ reason: LoweringWatch.Reason) {
        Log.error("lower other sounds: \(Self.describe(reason)), so other sounds go back to normal for now")
        tearDown()
        reportStopped(generation)
    }

    /// The rig stopped by itself (a failed build, or a give-up). The wish for that generation is
    /// turned off first, atomically, so a reconcile still queued for it can't build it again
    /// after the main actor has marked it stopped (found by the Codex review, round 3). A newer
    /// wish is left alone, and then there's nothing to report: the newer start is in charge.
    private func reportStopped(_ generation: Int) {
        guard generation > 0,
              wish.compareExchange(expected: generation, desired: -generation, ordering: .relaxed).exchanged else { return }
        stoppedByItself?(generation)
    }

    private static func describe(_ reason: LoweringWatch.Reason) -> String {
        switch reason {
        case .outputKeepsChanging:
            return "the output keeps changing (more than \(LoweringWatch.maxRebuilds) times in \(Int(LoweringWatch.window)) s)"
        case .noOutput: return "there's no output device"
        case .micInUse(let app): return "\(app) is using the microphone"
        case .silentTap: return "the tap brought no sound for \(Int(LoweringWatch.silenceLimit)) s while other apps played (is the System Audio Recording permission on?)"
        }
    }

    // MARK: Following the output

    /// Headphones plugged in, a different output picked, or the output changing its rate (a
    /// headset moving between music and call mode): rebuild on it, heading for the same level,
    /// or the lowered sound would keep going to the old one. Only a real change rebuilds
    /// (`LoweringWatch`): building and taking down the private device makes macOS send the
    /// default-output notice too, for the same device, and rebuilding on that fed itself.
    private func watchOutput() {
        let system = AudioObjectID(kAudioObjectSystemObject)
        if defaultListener == nil {
            var address = HAL.address(kAudioHardwarePropertyDefaultOutputDevice)
            let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.outputMayHaveChanged() }
            if AudioObjectAddPropertyListenerBlock(system, &address, queue, listener) == noErr { defaultListener = listener }
        }
        if rateListener == nil {
            var address = HAL.address(kAudioDevicePropertyNominalSampleRate)
            let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.outputMayHaveChanged() }
            if AudioObjectAddPropertyListenerBlock(outputDevice, &address, queue, listener) == noErr { rateListener = listener }
        }
    }

    private func unwatchOutput() {
        if let defaultListener {
            var address = HAL.address(kAudioHardwarePropertyDefaultOutputDevice)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, defaultListener)
            self.defaultListener = nil
        }
        if let rateListener {
            var address = HAL.address(kAudioDevicePropertyNominalSampleRate)
            AudioObjectRemovePropertyListenerBlock(outputDevice, &address, queue, rateListener)
            self.rateListener = nil
        }
    }

    private func outputMayHaveChanged() {
        guard running, !checkPending else { return }
        checkPending = true
        queue.asyncAfter(deadline: .now() + Self.settle) { [weak self] in self?.checkOutput() }
    }

    private func checkOutput() {
        checkPending = false
        guard running else { return }
        let current = HAL.defaultOutputDevice().flatMap { device in
            HAL.uid(of: device).map { LoweringWatch.Output(uid: $0, sampleRate: HAL.sampleRate(of: device), deviceID: device) }
        }
        switch watch.outputChanged(to: current, now: ProcessInfo.processInfo.systemUptime) {
        case .stay:
            return
        case .rebuild:
            Log.info("lower other sounds: the output changed; moving to it")
            tearDown()
            // Let go while this waited on the queue: don't start a new tap.
            guard wanted else { return }
            if !build(rebuilding: true) { reportStopped(generation) }
        case .giveUp(let reason):
            giveUp(reason)
        }
    }

    // MARK: The regular look

    private func startLooking() {
        stopLooking()
        heardAtLastLook = gain.heard.load(ordering: .relaxed)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.lookEvery, repeating: Self.lookEvery)
        timer.setEventHandler { [weak self] in self?.lookAround() }
        timer.resume()
        look = timer
    }

    private func stopLooking() {
        look?.cancel()
        look = nil
    }

    /// An app on the mic (a call starting mid-reading), or a tap handing back only silence
    /// while other apps play: let go.
    private func lookAround() {
        guard running else { return }
        // The scan first, then the sound count and the time: a scan that takes a while (a busy
        // coreaudiod) mustn't count sound that arrived during it as silence.
        guard let others = HAL.otherApps(excluding: me) else {
            // Two looks in a row that can't tell who's on the mic: treat it as a call.
            unknownLooks += 1
            if unknownLooks >= 2 { giveUp(.micInUse("an app (couldn't tell which)")) }
            return
        }
        unknownLooks = 0
        let heard = gain.heard.load(ordering: .relaxed)
        let tapHeardSound = heard != heardAtLastLook
        heardAtLastLook = heard
        switch watch.checked(micUser: others.micUser, tapHeardSound: tapHeardSound, othersPlaying: others.playing,
                             now: ProcessInfo.processInfo.systemUptime) {
        case .stay, .rebuild: return
        case .giveUp(let reason): giveUp(reason)
        }
    }

    /// The audio callback. Core Audio calls it on its own real-time thread. It eases from the
    /// shared gain toward the target, quickly below the lowered level (fading in from silence
    /// or out to it) and slowly above it, and counts the buffers that brought any sound.
    private static func playback(gain: LoweringGain, coefficient: Float, edgeCoefficient: Float) -> AudioDeviceIOBlock {
        { _, input, _, output, _ in
            let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            let outputs = UnsafeMutableAudioBufferListPointer(output)
            // The tap's stream comes after any of the output device's own inputs.
            guard let tapBuffer = inputs.last, let data = tapBuffer.mData else {
                for buffer in outputs { if let d = buffer.mData { memset(d, 0, Int(buffer.mDataByteSize)) } }
                return
            }
            let channels = max(1, Int(tapBuffer.mNumberChannels))
            let frames = Int(tapBuffer.mDataByteSize) / (channels * MemoryLayout<Float>.size)
            let samples = data.assumingMemoryBound(to: Float.self)
            for i in 0..<(frames * channels) where samples[i] != 0 {
                gain.heard.add(1, ordering: .relaxed)
                break
            }
            var current = Float(bitPattern: gain.current.load(ordering: .relaxed))
            DuckingMix.render(tap: samples, tapChannels: channels, tapFrames: frames,
                              into: outputs,
                              target: gain.leaving.load(ordering: .relaxed) ? 0 : Float(bitPattern: gain.target.load(ordering: .relaxed)),
                              current: &current, coefficient: coefficient, edgeCoefficient: edgeCoefficient)
            gain.current.store(current.bitPattern, ordering: .relaxed)
        }
    }
}

/// Core Audio lookups, callable from any thread.
private enum HAL {
    static func address(_ selector: AudioObjectPropertySelector,
                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func processObject(pid: pid_t) -> AudioObjectID? {
        var address = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    /// Every other app that uses audio: the first one using the microphone (its bundle id, or
    /// its pid when it has none), and whether any of them is playing. Nil when it can't tell:
    /// the list of apps, or one app's mic flag, can't be read. Callers treat that as "someone
    /// may be on a call". (An unreadable playing flag only counts as not playing.)
    static func otherApps(excluding me: AudioObjectID) -> (micUser: String?, playing: Bool)? {
        var address = address(kAudioHardwarePropertyProcessObjectList)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
        guard size > 0 else { return (nil, false) }
        var objects = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return nil }
        var micUser: String?
        var micUnknown = false
        var playing = false
        for object in objects.prefix(Int(size) / MemoryLayout<AudioObjectID>.size) where object != me {
            if micUser == nil {
                switch flag(object, kAudioProcessPropertyIsRunningInput) {
                case true?: micUser = bundleID(of: object) ?? "pid \(pid(of: object))"
                case false?: break
                case nil: micUnknown = true
                }
            }
            if !playing, flag(object, kAudioProcessPropertyIsRunningOutput) == true { playing = true }
            if micUser != nil, playing { break }
        }
        // An app known to be on the mic beats one that couldn't be read.
        if micUser == nil, micUnknown { return nil }
        return (micUser, playing)
    }

    private static func flag(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Bool? {
        var address = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value != 0
    }

    private static func bundleID(of object: AudioObjectID) -> String? {
        var address = address(kAudioProcessPropertyBundleID)
        var id: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &id) == noErr, let id else { return nil }
        let value = id.takeRetainedValue() as String
        return value.isEmpty ? nil : value
    }

    private static func pid(of object: AudioObjectID) -> pid_t {
        var address = address(kAudioProcessPropertyPID)
        var pid: pid_t = -1
        var size = UInt32(MemoryLayout<pid_t>.size)
        _ = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &pid)
        return pid
    }

    static func defaultOutputDevice() -> AudioDeviceID? {
        var address = address(kAudioHardwarePropertyDefaultOutputDevice)
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    static func uid(of device: AudioDeviceID) -> String? {
        var address = address(kAudioDevicePropertyDeviceUID)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid) == noErr, let uid else { return nil }
        return uid.takeRetainedValue() as String
    }

    static func transportType(of device: AudioDeviceID) -> UInt32 {
        var address = address(kAudioDevicePropertyTransportType)
        var type: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &type) == noErr ? type : 0
    }

    static func tapFormat(_ tap: AudioObjectID) -> AudioStreamBasicDescription? {
        var address = address(kAudioTapPropertyFormat)
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        return AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format) == noErr ? format : nil
    }

    static func sampleRate(of device: AudioObjectID) -> Double {
        var address = address(kAudioDevicePropertyNominalSampleRate)
        var rate: Float64 = 48_000
        var size = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr && rate > 0 ? rate : 48_000
    }

    static func streamCount(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var address = address(kAudioDevicePropertyStreams, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr else { return 0 }
        return Int(size) / MemoryLayout<AudioStreamID>.size
    }

    /// An output device with a microphone (a USB headset) brings its input into the aggregate
    /// device; marking those streams unused keeps macOS from treating this as recording from
    /// the microphone, with its own prompt. Only the tap's streams are read. (After tapmix.)
    static func ignoreHardwareInputs(of aggregate: AudioObjectID, proc: AudioDeviceIOProcID) {
        let inputs = streamCount(aggregate, scope: kAudioObjectPropertyScopeInput)
        let outputs = streamCount(aggregate, scope: kAudioObjectPropertyScopeOutput)
        guard inputs > 0, outputs > 0, inputs > outputs else { return }
        let header = MemoryLayout<UnsafeMutableRawPointer>.size + MemoryLayout<UInt32>.size
        let total = header + inputs * MemoryLayout<UInt32>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: total, alignment: MemoryLayout<UnsafeMutableRawPointer>.alignment)
        defer { raw.deallocate() }
        raw.storeBytes(of: unsafeBitCast(proc, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        raw.storeBytes(of: UInt32(inputs), toByteOffset: MemoryLayout<UnsafeMutableRawPointer>.size, as: UInt32.self)
        for i in 0..<inputs {
            let used: UInt32 = i >= inputs - outputs ? 1 : 0
            raw.storeBytes(of: used, toByteOffset: header + i * MemoryLayout<UInt32>.size, as: UInt32.self)
        }
        var address = address(kAudioDevicePropertyIOProcStreamUsage, scope: kAudioObjectPropertyScopeInput)
        AudioObjectSetPropertyData(aggregate, &address, 0, nil, UInt32(total), raw)
    }
}
