import Foundation

/// DeepFilterNet3, running on the Neural Engine via CoreML.
///
/// The DSP front/back end (STFT, 32-band ERB features, exponential
/// normalization, ISTFT overlap-add) and the generated CoreML wrapper are
/// vendored from MetalVoice (MIT) — see Vendor/MetalVoice/. The shipped
/// `.mlmodelc` exposes only the bare network: it consumes spectra and recurrent
/// state, not audio, so that DSP layer is not optional.
///
/// Heavier than RNNoise and NOT realtime-safe: it allocates per hop and runs
/// CoreML inference. It must only be driven from the engine's worker thread.
final class DeepFilterNetSuppressor: NoiseSuppressor {

    static let displayName = "DeepFilterNet 3"

    private let dsp = DeepFilterNetDSP()

    /// The model loads asynchronously inside the DSP object. Until it finishes,
    /// processing must be skipped rather than producing garbage or silence.
    var isReady: Bool { dsp.isModelLoaded }

    /// Attenuation limit in dB — the canonical DeepFilterNet knob. It caps how
    /// far the noise floor may be pushed down, by blending a floor of dry
    /// signal back in. `.infinity` means unlimited (raw model output).
    ///
    /// The dry path must be delay-matched or the mix combs. 1440 samples was
    /// measured, not guessed: `--bench --ref` cross-correlates this engine's
    /// output against a clean reference and reports the delay.
    var attenLimitDB: Float = .infinity

    private static let algorithmicDelay = 1440

    private var delayLine = [Float](repeating: 0, count: algorithmicDelay)
    private var delayWrite = 0

    private var scratch: UnsafeMutablePointer<Float>
    private let scratchCapacity = 8192

    init() {
        scratch = .allocate(capacity: scratchCapacity)
        scratch.initialize(repeating: 0, count: scratchCapacity)
    }

    deinit {
        scratch.deinitialize(count: scratchCapacity)
        scratch.deallocate()
    }

    func process(_ samples: UnsafeMutablePointer<Float>, count: Int) {
        // Before the model is up, pass audio through untouched. Emitting
        // silence here would make the mic appear dead for the first moment
        // after switching engines.
        guard isReady, count <= scratchCapacity else { return }

        guard attenLimitDB.isFinite else {
            dsp.process(input: samples, count: count, output: scratch)
            memcpy(samples, scratch, count * MemoryLayout<Float>.size)
            return
        }

        // Dry floor: a residual at -attenLimitDB caps total suppression there.
        let dry = pow(10, -attenLimitDB / 20)
        let wet = 1 - dry

        // Stash the dry input before the DSP overwrites anything, delayed to
        // line up with the enhanced output.
        var delayed = [Float](repeating: 0, count: count)
        for i in 0..<count {
            delayed[i] = delayLine[delayWrite]
            delayLine[delayWrite] = samples[i]
            delayWrite = (delayWrite + 1) % Self.algorithmicDelay
        }

        dsp.process(input: samples, count: count, output: scratch)
        for i in 0..<count {
            samples[i] = wet * scratch[i] + dry * delayed[i]
        }
    }

    /// No-op, honestly. The vendored `initHiddenStates()` is itself empty, and
    /// the STFT and recurrent buffers are private to the DSP object. Rebuilding
    /// `dsp` would clear them but re-triggers the async CoreML load, leaving the
    /// mic passing through raw audio for ~a second — worse than carrying stale
    /// state that decays within a few hops anyway.
    func reset() {
        for i in delayLine.indices { delayLine[i] = 0 }
        delayWrite = 0
    }
}
