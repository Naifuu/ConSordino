import Accelerate
import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import Synchronization

/// mic -> [denoiser] -> ConSordino virtual device, entirely in-process.
///
/// Two AUHAL units with a lock-free ring buffer between them. Deliberately NOT
/// AVAudioEngine: when its input and output resolve to different devices it
/// silently builds a private aggregate device, which is the documented source
/// of channel-mismatch and clock-drift failures — exactly this topology.
///
/// The devices have independent clocks, so the ring is trimmed when it grows
/// past the target fill. That bounds latency instead of letting drift
/// accumulate into a growing delay.
final class AudioEngine {

    enum EngineError: LocalizedError {
        case deviceNotFound(String)
        case noInputDevices
        case osStatus(String, OSStatus)
        case microphoneNotAuthorized

        var errorDescription: String? {
            switch self {
            case .deviceNotFound(let name):
                return name == AudioEngine.outputDeviceName
                    ? """
                      The ConSordino audio device is not installed.

                      Build and install it with:
                          cd ~/prj/consordino/driver && ./build.sh
                          sudo ./install.sh
                      """
                    : "Could not find the input device \"\(name)\"."
            case .noInputDevices:
                return "No microphone found."
            case .osStatus(let what, let code):
                return "\(what) failed (CoreAudio error \(code))."
            case .microphoneNotAuthorized:
                return """
                ConSordino does not have microphone access.

                Open System Settings > Privacy & Security > Microphone and \
                enable ConSordino.
                """
            }
        }
    }

    /// An input the user can pick. Identified by UID, not name: names are not
    /// unique and change with the port a device is plugged into.
    struct InputDevice: Equatable {
        let id: AudioDeviceID
        let uid: String
        let name: String
    }

    /// Remembered across launches. If the device is gone at startup we fall back
    /// to the system default silently — a modal about a headset you unplugged
    /// yesterday is noise.
    private static let preferredInputKey = "preferredInputUID"
    static var preferredInputUID: String? {
        get { UserDefaults.standard.string(forKey: preferredInputKey) }
        set { UserDefaults.standard.set(newValue, forKey: preferredInputKey) }
    }

    /// Whichever input the engine actually opened.
    private(set) static var activeInput: InputDevice?

    /// All real inputs, minus our own virtual device — selecting that would
    /// feed the chain into itself.
    static func inputDevices() -> [InputDevice] {
        allDeviceIDs().compactMap { id in
            guard channelCount(id, input: true) > 0,
                  let name = deviceName(id), name != outputDeviceName,
                  let uid = deviceUID(id)
            else { return nil }
            return InputDevice(id: id, uid: uid, name: name)
        }
    }

    static var defaultInputDevice: InputDevice? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                         &address, 0, nil, &size, &id) == noErr
        else { return nil }
        return inputDevices().first { $0.id == id }
    }

    /// Preference first, then the system default, then anything at all.
    static func resolveInput() -> InputDevice? {
        let devices = inputDevices()
        if let uid = preferredInputUID, let match = devices.first(where: { $0.uid == uid }) {
            return match
        }
        return defaultInputDevice ?? devices.first
    }
    /// Our own driver, and only ours. A fallback to BlackHole was removed: the
    /// menu text and the engine resolved it independently, so they could end up
    /// naming different devices — audio going somewhere Meet was not listening,
    /// with the status line insisting otherwise.
    static let outputDeviceName = "ConSordino"

    private let sampleRate: Double = 48_000
    private let targetFill = 480 * 3   // ~30 ms of slack

    private var inputUnit: AudioUnit?
    private var outputUnit: AudioUnit?

    /// Raw mic audio, written by the input render thread.
    private let inputRing = RingBuffer(capacity: 4_800)   // 100 ms
    /// Denoised audio, read by the output render thread.
    private let ring = RingBuffer(capacity: 48_000)

    /// Denoising runs here, never on a render thread: DeepFilterNet allocates
    /// and runs CoreML inference, neither of which is safe under a realtime
    /// deadline. RNNoise would be safe inline, but sharing one path keeps the
    /// two engines directly comparable.
    private var worker: Thread?
    private let workerRunning = Atomic<Bool>(false)
    /// Signalled by the worker as it exits, so stop() can join rather than
    /// abandon the thread and risk a second one starting alongside it.
    private var workerExited = DispatchSemaphore(value: 0)
    private var suppressor: NoiseSuppressor
    private let suppressorLock = NSLock()

    private(set) var kind: SuppressorKind

    /// Buffer list reused by the input callback. Allocated once.
    private var captureBuffer: UnsafeMutablePointer<Float>
    private let captureCapacity = 8192

    private(set) var isRunning = false

    // MARK: - Health
    //
    // Every downstream failure in this chain degrades to digital silence, and
    // silence is indistinguishable from a quiet room: the ring zero-fills on
    // underrun (deliberately — better than stale audio), so a dead mic, a
    // revoked permission, a sample-rate change or a stalled unit all produce a
    // perfectly healthy-looking device emitting nothing. Meet shows a present
    // mic with a flat meter and the user finds out when someone says
    // "you're on mute".
    //
    // Two counters catch all of it. Frames stopping catches the mic going away;
    // frames arriving that are bit-exactly zero catches permission revocation
    // and muted hardware. Exact zero, not a threshold — a real room is never
    // bit-exact, so there are no false positives and nothing to tune.

    enum Health: Equatable {
        case ok
        case noInput          // frames have stopped arriving
        case silentInput      // frames arriving, all bit-exactly zero
    }

    private let framesCaptured = Atomic<UInt64>(0)
    /// Value of `framesCaptured` when audio was last non-zero.
    private let framesAtLastSignal = Atomic<UInt64>(0)

    private var lastPollFrames: UInt64 = 0
    private var pollsWithoutFrames = 0

    /// Call about once a second from the main thread.
    func pollHealth() -> Health {
        guard isRunning else { return .ok }

        let frames = framesCaptured.load(ordering: .relaxed)
        if frames == lastPollFrames {
            pollsWithoutFrames += 1
        } else {
            pollsWithoutFrames = 0
            lastPollFrames = frames
        }
        if pollsWithoutFrames >= 2 { return .noInput }

        // 5 s of bit-exact silence at 48 kHz.
        let sinceSignal = frames &- framesAtLastSignal.load(ordering: .relaxed)
        if sinceSignal > 48_000 * 5 { return .silentInput }

        return .ok
    }

    private func resetHealth() {
        framesCaptured.store(0, ordering: .relaxed)
        framesAtLastSignal.store(0, ordering: .relaxed)
        lastPollFrames = 0
        pollsWithoutFrames = 0
    }

    /// Flipped live from the UI thread. `true` = denoise, `false` = pass the raw
    /// mic through. Bypass must never stop the engine: if it stopped, the
    /// virtual device would emit silence while Meet still showed a working mic.
    private let denoiseFlag = Atomic<Bool>(true)
    var denoiseEnabled: Bool {
        get { denoiseFlag.load(ordering: .relaxed) }
        set { denoiseFlag.store(newValue, ordering: .relaxed) }
    }


    init(kind: SuppressorKind = .rnnoise) {
        self.kind = kind
        self.suppressor = kind.makeSuppressor()
        captureBuffer = .allocate(capacity: captureCapacity)
        captureBuffer.initialize(repeating: 0, count: captureCapacity)
    }

    deinit {
        stop()
        captureBuffer.deinitialize(count: captureCapacity)
        captureBuffer.deallocate()
    }

    // MARK: - Device lookup

    static func allDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)

        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject),
                                             &address, 0, nil, &size) == noErr else { return [] }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                         &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    static func deviceUID(_ id: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &uid) == noErr,
              let uid else { return nil }
        return uid.takeRetainedValue() as String
    }

    static func deviceID(named target: String, input: Bool) -> AudioDeviceID? {
        for id in allDeviceIDs() {
            guard let name = deviceName(id), name == target else { continue }
            guard channelCount(id, input: input) > 0 else { continue }
            return id
        }
        return nil
    }

    private static func deviceName(_ id: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        // CoreAudio returns a +1 retained CFString here, so take ownership
        // rather than bridging a raw reference.
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &name) == noErr,
              let name
        else { return nil }
        return name.takeRetainedValue() as String
    }

    private static func channelCount(_ id: AudioDeviceID, input: Bool) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)

        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr else { return 0 }

        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size),
                                                   alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }

        let list = UnsafeMutableAudioBufferListPointer(
            raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    /// True when some other process currently has our virtual device open.
    ///
    /// This is what turns the app's one genuine footgun from silent into
    /// visible: if the chain is stopped while Meet still has the device
    /// selected, Meet is being handed digital silence and nothing else in the
    /// system says so.
    static var outputDeviceIsInUse: Bool {
        guard let id = deviceID(named: outputDeviceName, input: false) else { return false }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &running) == noErr
        else { return false }
        return running != 0
    }

    /// True when our virtual device is ALSO the system's default output, which
    /// loops the call back into the microphone. The local user hears nothing
    /// wrong; everyone else hears themselves echoed.
    static var outputDeviceIsAlsoSystemOutput: Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                         &address, 0, nil, &size, &id) == noErr,
              let ours = deviceID(named: outputDeviceName, input: false)
        else { return false }
        return id == ours
    }

    // MARK: - Lifecycle

    func start() throws {
        guard !isRunning else { return }
        // Any throw below leaves a spinning worker and a half-built unit
        // behind, and the UI offers "Start" again — which would then leak the
        // previous AudioUnit and add a second consumer.
        defer { if !isRunning { stop() } }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw EngineError.microphoneNotAuthorized
        }
        guard let input = Self.resolveInput() else {
            throw EngineError.noInputDevices
        }
        Self.activeInput = input
        guard let outID = Self.deviceID(named: Self.outputDeviceName, input: false) else {
            throw EngineError.deviceNotFound(Self.outputDeviceName)
        }

        inputRing.reset()
        ring.reset()
        resetHealth()
        suppressorLock.lock(); suppressor.reset(); suppressorLock.unlock()
        startWorker()

        try buildInputUnit(device: input.id)
        try buildOutputUnit(device: outID)

        try check(AudioOutputUnitStart(inputUnit!), "Starting microphone")
        try check(AudioOutputUnitStart(outputUnit!), "Starting output")
        isRunning = true
    }

    func stop() {
        // Units first: stopping the worker first left render callbacks firing
        // into a ring nobody was draining.
        if let u = inputUnit {
            AudioOutputUnitStop(u)
            AudioUnitUninitialize(u)
            AudioComponentInstanceDispose(u)
            inputUnit = nil
        }
        if let u = outputUnit {
            AudioOutputUnitStop(u)
            AudioUnitUninitialize(u)
            AudioComponentInstanceDispose(u)
            outputUnit = nil
        }
        stopWorker()
        isRunning = false
    }

    // MARK: - Unit construction

    private func newHALUnit() throws -> AudioUnit {
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &desc) else {
            throw EngineError.osStatus("Finding the audio component", -1)
        }
        var unit: AudioUnit?
        try check(AudioComponentInstanceNew(component, &unit), "Creating the audio unit")
        return unit!
    }

    private func monoFormat(channels: UInt32) -> AudioStreamBasicDescription {
        // Non-interleaved float32: one buffer per channel, which is what AUHAL
        // prefers and what lets us hand a plain Float* straight to RNNoise.
        AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
                        | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0)
    }

    private func buildInputUnit(device: AudioDeviceID) throws {
        let unit = try newHALUnit()
        inputUnit = unit

        var enable: UInt32 = 1
        var disable: UInt32 = 0
        // Element 1 is input, element 0 is output. AUHAL starts output-only.
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO,
                                       kAudioUnitScope_Input, 1, &enable, UInt32(MemoryLayout<UInt32>.size)),
                  "Enabling microphone input")
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO,
                                       kAudioUnitScope_Output, 0, &disable, UInt32(MemoryLayout<UInt32>.size)),
                  "Disabling unused output")

        var dev = device
        // Must be set BEFORE initialization, or it is ignored.
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                       kAudioUnitScope_Global, 0, &dev, UInt32(MemoryLayout<AudioDeviceID>.size)),
                  "Selecting the microphone")

        var format = monoFormat(channels: 1)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat,
                                       kAudioUnitScope_Output, 1, &format,
                                       UInt32(MemoryLayout<AudioStreamBasicDescription>.size)),
                  "Setting the microphone format")

        var callback = AURenderCallbackStruct(
            inputProc: inputRenderCallback,
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback,
                                       kAudioUnitScope_Global, 0, &callback,
                                       UInt32(MemoryLayout<AURenderCallbackStruct>.size)),
                  "Installing the microphone callback")

        try check(AudioUnitInitialize(unit), "Initializing the microphone unit")
    }

    private func buildOutputUnit(device: AudioDeviceID) throws {
        let unit = try newHALUnit()
        outputUnit = unit

        var dev = device
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                       kAudioUnitScope_Global, 0, &dev, UInt32(MemoryLayout<AudioDeviceID>.size)),
                  "Selecting BlackHole")

        // BlackHole is stereo; we duplicate the mono mic across both channels.
        var format = monoFormat(channels: 2)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat,
                                       kAudioUnitScope_Input, 0, &format,
                                       UInt32(MemoryLayout<AudioStreamBasicDescription>.size)),
                  "Setting the BlackHole format")

        var callback = AURenderCallbackStruct(
            inputProc: outputRenderCallback,
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback,
                                       kAudioUnitScope_Input, 0, &callback,
                                       UInt32(MemoryLayout<AURenderCallbackStruct>.size)),
                  "Installing the output callback")

        try check(AudioUnitInitialize(unit), "Initializing the output unit")
    }

    private func check(_ status: OSStatus, _ what: String) throws {
        guard status == noErr else { throw EngineError.osStatus(what, status) }
    }


    // MARK: - Worker

    /// Pulls raw audio, denoises it, and hands it to the output ring. Runs at
    /// high priority but is NOT a realtime thread, so it may allocate and call
    /// CoreML.
    private func startWorker() {
        guard worker == nil else { return }
        workerExited = DispatchSemaphore(value: 0)
        workerRunning.store(true, ordering: .releasing)
        let t = Thread { [weak self] in self?.workerLoop() }
        t.name = "com.naifuu.consordino.dsp"
        t.qualityOfService = .userInteractive
        t.stackSize = 512 * 1024
        worker = t
        t.start()
    }

    private func stopWorker() {
        guard worker != nil else { return }
        workerRunning.store(false, ordering: .releasing)
        // Wait for the loop to actually leave. Abandoning it here let a
        // following start() spawn a second worker while the first was still
        // draining the ring — two consumers on an SPSC buffer.
        // Wait indefinitely. The loop can only be ~2 ms from exiting, and a
        // timeout here would let the next start() spawn a second consumer —
        // exactly the bug this join exists to prevent.
        workerExited.wait()
        worker = nil
    }

    private func workerLoop() {
        // Captured locally: startWorker() reassigns the property, so a late
        // worker signalling `self.workerExited` would release the NEXT join.
        let exited = workerExited
        let hop = 480
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: hop)
        buffer.initialize(repeating: 0, count: hop)
        defer {
            buffer.deinitialize(count: hop)
            buffer.deallocate()
        }

        defer { exited.signal() }

        while workerRunning.load(ordering: .acquiring) {
            // Trim here, not in the input callback: this thread is inputRing's
            // consumer, and only the consumer may move readIndex.
            if inputRing.count > targetFill * 4 {
                inputRing.discard(inputRing.count - targetFill * 2)
            }

            guard inputRing.count >= hop else {
                // Nothing to do yet. 2 ms is well inside the 10 ms hop budget
                // and avoids spinning a core.
                usleep(2000)
                continue
            }

            inputRing.read(into: buffer, count: hop)

            // Cheap: one pass over 480 floats per 10 ms hop, on data already in
            // cache. Done BEFORE denoising, so a denoiser that outputs silence
            // is not mistaken for a dead microphone.
            var peak: Float = 0
            vDSP_maxmgv(buffer, 1, &peak, vDSP_Length(hop))
            if peak > 0 {
                framesAtLastSignal.store(framesCaptured.load(ordering: .relaxed),
                                         ordering: .relaxed)
            }

            if denoiseEnabled {
                suppressorLock.lock()
                let s = suppressor
                suppressorLock.unlock()
                if s.isReady { s.process(buffer, count: hop) }
            }

            // If the output side is not draining, drop this hop rather than
            // trimming: `ring`'s consumer is the output render thread.
            ring.write(buffer, count: hop)
        }
    }

    /// Swaps the denoiser live. The audio path keeps running throughout, so the
    /// mic never drops out mid-call.
    func setSuppressor(_ newKind: SuppressorKind) {
        guard newKind != kind else { return }
        let replacement = newKind.makeSuppressor()
        replacement.reset()
        suppressorLock.lock()
        suppressor = replacement
        suppressorLock.unlock()
        kind = newKind   // main-thread only; the worker never reads it
    }

    /// True when the selected engine is still loading (DeepFilterNet's CoreML
    /// model loads asynchronously).
    var isSuppressorReady: Bool {
        suppressorLock.lock()
        defer { suppressorLock.unlock() }
        return suppressor.isReady
    }

    // MARK: - Render thread

    /// Called on the input device's realtime thread.
    fileprivate func captureFrames(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                                   _ timestamp: UnsafePointer<AudioTimeStamp>,
                                   _ bus: UInt32,
                                   _ frames: UInt32) -> OSStatus {
        guard let unit = inputUnit, Int(frames) <= captureCapacity else { return noErr }

        var list = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(mNumberChannels: 1,
                                  mDataByteSize: frames * 4,
                                  mData: UnsafeMutableRawPointer(captureBuffer)))

        let status = AudioUnitRender(unit, flags, timestamp, bus, frames, &list)
        guard status == noErr else { return status }

        // Producer side only. Trimming happens on the worker, which owns
        // inputRing's read index.
        inputRing.write(captureBuffer, count: Int(frames))
        framesCaptured.store(framesCaptured.load(ordering: .relaxed) &+ UInt64(frames),
                             ordering: .relaxed)
        return noErr
    }

    /// Called on the output device's realtime thread.
    fileprivate func renderFrames(_ frames: UInt32,
                                  _ ioData: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let buffers = UnsafeMutableAudioBufferListPointer(ioData)
        guard let first = buffers.first, let mono = first.mData else { return noErr }

        let dst = mono.assumingMemoryBound(to: Float.self)

        // This thread is `ring`'s consumer, so bounding latency belongs here.
        if ring.count > targetFill * 2 {
            ring.discard(ring.count - targetFill)
        }
        ring.read(into: dst, count: Int(frames))

        // Duplicate mono across any remaining channels (BlackHole is stereo).
        for i in 1..<buffers.count {
            if let data = buffers[i].mData {
                memcpy(data, mono, Int(frames) * 4)
            }
        }
        return noErr
    }
}

// MARK: - C callbacks

private func inputRenderCallback(refCon: UnsafeMutableRawPointer,
                                 flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                                 timestamp: UnsafePointer<AudioTimeStamp>,
                                 bus: UInt32,
                                 frames: UInt32,
                                 ioData: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
    let engine = Unmanaged<AudioEngine>.fromOpaque(refCon).takeUnretainedValue()
    return engine.captureFrames(flags, timestamp, bus, frames)
}

private func outputRenderCallback(refCon: UnsafeMutableRawPointer,
                                  flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                                  timestamp: UnsafePointer<AudioTimeStamp>,
                                  bus: UInt32,
                                  frames: UInt32,
                                  ioData: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
    guard let ioData else { return noErr }
    let engine = Unmanaged<AudioEngine>.fromOpaque(refCon).takeUnretainedValue()
    return engine.renderFrames(frames, ioData)
}
