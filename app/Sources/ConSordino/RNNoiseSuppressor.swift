import CRNNoise
import Foundation

/// RNNoise, wrapped for use on a realtime render thread.
///
/// Fixed 480-sample (10 ms @ 48 kHz) quantum. CoreAudio hands us arbitrary
/// buffer sizes, so this accumulates whole frames and emits denoised audio one
/// frame behind the input. That delay is inherent to the algorithm, not
/// overhead we added.
///
/// THE gotcha: RNNoise expects floats in **int16 range (±32768)**, not ±1.0.
/// Its demo converts `short` to `float` with no division. `denoise.c` has an
/// absolute energy threshold (`E < 0.04` → treat as silence); feed it ±1.0 and
/// every frame is classified silent and the output is muted entirely.
final class RNNoiseSuppressor: NoiseSuppressor {

    static let displayName = "RNNoise"
    var isReady: Bool { state != nil }

    static let frameSize = 480
    private static let scale: Float = 32768.0

    private var state: OpaquePointer?

    // Preallocated. Nothing in the audio path allocates.
    private var accum = [Float](repeating: 0, count: frameSize)
    private var accumCount = 0
    private var processed = [Float](repeating: 0, count: frameSize)
    private var processedRead = RNNoiseSuppressor.frameSize   // start "drained" so priming emits silence

    init() {
        state = rnnoise_create(nil)   // nil = the model compiled into the library
    }

    deinit {
        if let state { rnnoise_destroy(state) }
    }

    func reset() {
        if let state { rnnoise_destroy(state) }
        state = rnnoise_create(nil)
        accumCount = 0
        processedRead = RNNoiseSuppressor.frameSize
    }

    /// Denoises in place. Safe on a render thread: no allocation, no locks,
    /// no logging.
    ///
    /// Output lags input by one 480-sample frame. The first frame emits silence
    /// while the pipeline fills — 10 ms once, at start.
    func process(_ samples: UnsafeMutablePointer<Float>, count: Int) {
        guard let state else { return }

        accum.withUnsafeMutableBufferPointer { accumBuf in
            processed.withUnsafeMutableBufferPointer { procBuf in
                let a = accumBuf.baseAddress!
                let p = procBuf.baseAddress!

                for i in 0..<count {
                    a[accumCount] = samples[i] * RNNoiseSuppressor.scale
                    accumCount += 1

                    if accumCount == RNNoiseSuppressor.frameSize {
                        _ = rnnoise_process_frame(state, p, a)
                        accumCount = 0
                        processedRead = 0
                    }

                    if processedRead < RNNoiseSuppressor.frameSize {
                        samples[i] = p[processedRead] / RNNoiseSuppressor.scale
                        processedRead += 1
                    } else {
                        // Only reachable during the first frame, before any
                        // output exists.
                        samples[i] = 0
                    }
                }
            }
        }
    }
}
