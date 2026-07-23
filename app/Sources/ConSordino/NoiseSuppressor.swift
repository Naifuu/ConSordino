import Foundation

/// A denoiser that transforms 48 kHz mono float audio in place.
///
/// Implementations are used from a single dedicated worker thread, never from a
/// CoreAudio render callback — DeepFilterNet runs CoreML inference and
/// allocates, neither of which is safe under a realtime deadline.
protocol NoiseSuppressor: AnyObject {
    static var displayName: String { get }

    /// True once the suppressor can actually process audio. DeepFilterNet loads
    /// its model asynchronously, so there is a window after construction where
    /// it must not be used.
    var isReady: Bool { get }

    /// Denoises `count` samples in place.
    func process(_ samples: UnsafeMutablePointer<Float>, count: Int)

    /// Clears whatever internal state can be cleared. Note this is a no-op for
    /// DeepFilterNet — its state lives inside the vendored DSP object and is
    /// not reachable.
    func reset()
}

enum SuppressorKind: String, CaseIterable {
    case rnnoise
    case deepFilterNet

    var displayName: String {
        switch self {
        case .rnnoise:       return RNNoiseSuppressor.displayName
        case .deepFilterNet: return DeepFilterNetSuppressor.displayName
        }
    }

    func makeSuppressor() -> NoiseSuppressor {
        switch self {
        case .rnnoise:       return RNNoiseSuppressor()
        case .deepFilterNet: return DeepFilterNetSuppressor()
        }
    }
}
