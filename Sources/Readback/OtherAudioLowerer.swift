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
/// It fails quiet in the safe direction: if anything is missing (Readback's own process, the
/// output device, a format it can read), nothing is lowered. If Readback dies while lowered,
/// the tap stops being read and `.mutedWhenTapped` lets every app play normally again.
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
    /// by itself (a failed start, or an output that keeps changing).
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
    /// so a run of replies takes over once, not once per reply. Chosen by the owner on 2026-11-25.
    static let linger: TimeInterval = 60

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
    func release() {
        guard up else { return }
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
        rig.start(generation: generation)
    }

    private func stop() {
        up = false
        rig.stop()
    }

    private func rigStopped(_ generation: Int) {
        guard generation == self.generation, up else { return }
        up = false
        letGo?.cancel()
    }

    /// Fades the playback out (`DuckingMix.edgeSeconds`), then takes the tap away, and the apps
    /// play by themselves again from silence rather than over a jump.
    private func scheduleLetGo(after seconds: TimeInterval) {
        letGo?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.up else { return }
                self.gain.setTarget(0)
                let stop = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.stop() } }
                self.letGo = stop
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: stop)
            }
        }
        letGo = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }
}

/// The real-time side: the gain it's heading for and where it is, shared with the audio
/// thread without locks.
private final class LoweringGain: Sendable {
    let target = Atomic<UInt32>(Float(1).bitPattern)
    let current = Atomic<UInt32>(Float(0).bitPattern)
    func setTarget(_ value: Float) { target.store(value.bitPattern, ordering: .relaxed) }
}

/// The tap, the aggregate device and its playback. Everything here runs on `queue` and nowhere
/// else, including the "default output changed" notices, so a slow coreaudiod holds up only
/// this queue.
private final class LoweringRig: @unchecked Sendable {
    /// Called on `queue` with the start's generation when the rig stops without being asked.
    var stoppedByItself: (@Sendable (Int) -> Void)?

    private let queue = DispatchQueue(label: "local.readback.other-audio.setup", qos: .userInitiated)
    private let playbackQueue = DispatchQueue(label: "local.readback.other-audio", qos: .userInteractive)
    private let gain: LoweringGain

    // Touched only on `queue`.
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var outputListener: AudioObjectPropertyListenerBlock?
    private var follower = OutputFollower()
    private var checkPending = false
    private var generation = 0
    private var running: Bool { procID != nil }

    /// A change of output comes as a burst of notices (a Bluetooth headset sends several in a
    /// second), so it waits this long after the first and looks once. Chosen while fixing the
    /// rebuild loop on 2026-12-02.
    private static let settle: TimeInterval = 0.5

    init(gain: LoweringGain) { self.gain = gain }

    func start(generation: Int) {
        queue.async {
            self.generation = generation
            guard !self.running else { return }
            if !self.build() { self.stoppedByItself?(generation) }
        }
    }

    func stop() {
        queue.async { self.tearDown() }
    }

    func stopAndWait(upTo seconds: TimeInterval) {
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

    private func build() -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let me = HAL.processObject(pid: getpid()) else {
            Log.error("lower other sounds: Readback's own audio process wasn't found, so nothing is lowered")
            return false
        }
        guard let output = HAL.defaultOutputDevice(), let outputUID = HAL.uid(of: output) else {
            Log.error("lower other sounds: no output device")
            return false
        }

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
                                               kAudioSubTapDriftCompensationKey: true]],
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
        follower.built(on: outputUID)
        watchOutputDevice()
        Log.info("lowering other sounds")
        return true
    }

    private func tearDown() {
        dispatchPrecondition(condition: .onQueue(queue))
        follower.stopped()
        guard running || tapID != kAudioObjectUnknown else { return }
        unwatchOutputDevice()
        if let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
        gain.current.store(Float(0).bitPattern, ordering: .relaxed)
        Log.info("other sounds back to normal")
    }

    // MARK: Following the output

    /// Headphones plugged in, or a different output picked: rebuild on the new device, heading
    /// for the same level, or the lowered sound would keep going to the old one. Only a real
    /// change rebuilds (`OutputFollower`): building and taking down the private device makes
    /// macOS send this notice too, for the same device, and rebuilding on that fed itself.
    private func watchOutputDevice() {
        guard outputListener == nil else { return }
        var address = HAL.address(kAudioHardwarePropertyDefaultOutputDevice)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.outputMayHaveChanged() }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener) == noErr {
            outputListener = listener
        }
    }

    private func unwatchOutputDevice() {
        guard let outputListener else { return }
        var address = HAL.address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, outputListener)
        self.outputListener = nil
    }

    private func outputMayHaveChanged() {
        guard running, !checkPending else { return }
        checkPending = true
        queue.asyncAfter(deadline: .now() + Self.settle) { [weak self] in self?.checkOutput() }
    }

    private func checkOutput() {
        checkPending = false
        guard running else { return }
        let current = HAL.defaultOutputDevice().flatMap(HAL.uid(of:))
        switch follower.outputChanged(to: current, now: ProcessInfo.processInfo.systemUptime) {
        case .stay:
            return
        case .rebuild:
            Log.info("lower other sounds: the output changed; moving to it")
            tearDown()
            if !build() { stoppedByItself?(generation) }
        case .giveUp:
            if current == nil {
                Log.error("lower other sounds: no output device now, so other sounds go back to normal")
            } else {
                Log.error("lower other sounds: the output keeps changing (more than \(OutputFollower.maxRebuilds) times in \(Int(OutputFollower.window)) s), so other sounds go back to normal for this reading")
            }
            tearDown()
            stoppedByItself?(generation)
        }
    }

    /// The audio callback. Core Audio calls it on its own real-time thread. It eases from the
    /// shared gain toward the target, quickly below the lowered level (fading in from silence
    /// or out to it) and slowly above it.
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
            var current = Float(bitPattern: gain.current.load(ordering: .relaxed))
            DuckingMix.render(tap: data.assumingMemoryBound(to: Float.self), tapChannels: channels, tapFrames: frames,
                              into: outputs, target: Float(bitPattern: gain.target.load(ordering: .relaxed)),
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
