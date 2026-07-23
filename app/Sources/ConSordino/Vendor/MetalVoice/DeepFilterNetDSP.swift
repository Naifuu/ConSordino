import Foundation
import Accelerate
import CoreML

class DeepFilterNetDSP {
    // Constants
    let sampleRate: Float = 48000.0
    let frameSize: Int = 960
    let hopSize: Int = 480
    let fftSize: Int = 960
    let binCount: Int = 481 // 960/2 + 1
    
    // FFT Setup
    private var fftSetup: vDSP_DFT_Setup?
    private var fftSetupInv: vDSP_DFT_Setup?
    
    // Buffers for STFT
    private var inputBuffer: [Float] = [] // Accumulate input
    private var outputBuffer: [Float] = [] // Accumulate output (Overlap-Add)
    
    // Processing Buffers
    private var window: [Float]
    private var realIn: [Float]
    private var imaginaryIn: [Float]
    private var realOut: [Float]
    private var imaginaryOut: [Float]
    
    // AI Model
    private var model: DeepFilterNet3_Streaming?
    private(set) var isModelLoaded = false   // ConSordino patch: was private

    // Reusable CoreML I/O buffers — allocated once, refilled each hop (avoids per-hop MLMultiArray alloc)
    private var specMulti: MLMultiArray!
    private var erbMulti: MLMultiArray!
    private var featMulti: MLMultiArray!
    private var hEncMulti: MLMultiArray!
    private var hErbMulti: MLMultiArray!
    private var hDfMulti: MLMultiArray!
    
    // Normalizers
    private var erbNorm: MeanSubNormalizer?
    private var specNorm: UnitMagNormalizer?
    private var featSpecNorm: UnitMagNormalizer?
    
    // ConSordino: rewritten to match libDF `band_mean_norm_erb` (lib.rs:244-251).
    // Was missing the /40 divisor, so ERB features had 4x the dynamic range the
    // encoder was trained on, and initialised the state to 0 instead of the
    // calibrated linspace(-60,-90).
    class MeanSubNormalizer {
        var mean: [Float]
        let alpha: Float
        let count: Int

        init(count: Int, alpha: Float = 0.99) {
            self.count = count
            self.alpha = alpha
            // libDF MEAN_NORM_INIT = linspace(-60, -90) over the 32 bands.
            self.mean = (0..<count).map { i in
                -60 + (-90 - -60) * Float(i) / Float(max(count - 1, 1))
            }
        }

        func normalize(_ input: inout [Float], update: Bool) {
            for i in 0..<count {
                let x = input[i]
                if update {
                    mean[i] = alpha * mean[i] + (1 - alpha) * x
                }
                input[i] = (x - mean[i]) / 40
            }
        }
    }
    
    // ConSordino: rewritten to match libDF `band_unit_norm` (lib.rs:253-259).
    // Was dividing by the running mean instead of its SQUARE ROOT, and
    // initialising to 1.0 rather than linspace(0.001, 0.0001) — three to four
    // orders of magnitude off, so the first ~1 s of features was far out of
    // distribution. The minMean clamp has no counterpart upstream.
    class UnitMagNormalizer {
        var magMean: [Float]
        let alpha: Float
        let count: Int

        init(count: Int, alpha: Float = 0.99) {
            self.count = count
            self.alpha = alpha
            // libDF UNIT_NORM_INIT = linspace(0.001, 0.0001) over the 96 df bins.
            self.magMean = (0..<count).map { i in
                0.001 + (0.0001 - 0.001) * Float(i) / Float(max(count - 1, 1))
            }
        }

        // Input: [Real0, Imag0, Real1, Imag1...]
        func normalize(_ input: inout [Float], update: Bool) {
            for i in 0..<count {
                let r = input[i*2]
                let im = input[i*2+1]
                let mag = sqrt(r*r + im*im)

                if update {
                    magMean[i] = alpha * magMean[i] + (1 - alpha) * mag
                }

                let scale = 1.0 / sqrt(max(magMean[i], 1e-12))
                input[i*2] *= scale
                input[i*2+1] *= scale
            }
        }
    }
    
    // Hidden State STORAGE (Flat Float Buffers)
    private var h_enc_buf: [Float]
    private var h_erb_buf: [Float]
    private var h_df_buf: [Float]
    
    // Debug Counter
    private var frameCount: Int = 0
    
    // Feature Buffers (History 10)
    // We use flat arrays for simplicity in handling shifts
    // shape: [10, 481, 2] -> 10 * 481 * 2 = 9620
    private var specHistory: [Float] = [Float](repeating: 0, count: 9620)
    
    // shape: [10, 32] -> 320
    private var erbHistory: [Float] = [Float](repeating: 0, count: 320)
    
    // shape: [10, 96, 2] -> 1920
    private var featSpecHistory: [Float] = [Float](repeating: 0, count: 1920)
    
    // ERB Matrix [32, 481]
    private var erbFilterbank: [Float] = []
    
    // Parameters
    public var outputGain: Float = 1.0 // User adjustable gain
    
    // OLA Accumulator (Strict Alignment)
    private var olaBuffer: [Float] = []
    private var tmpAdd = [Float](repeating: 0, count: 960)

    /// Hops to delay the enhanced frame by before overlap-add. 0 = original
    /// behaviour. Settable for measurement; see the comment at the OLA site.
    static var outputFrameOffset = 0
    
    init() {
        // Init State Buffers (Zero)
        h_enc_buf = [Float](repeating: 0, count: 256)
        h_erb_buf = [Float](repeating: 0, count: 2 * 256)
        h_df_buf = [Float](repeating: 0, count: 2 * 256)
        
        // Setup FFT (DFT for simplicity with sizes, though FFT is faster, DFT is 960 compatible easily)
        fftSetup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(frameSize), vDSP_DFT_Direction.FORWARD)
        fftSetupInv = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(frameSize), vDSP_DFT_Direction.INVERSE)
        
        // ConSordino: vorbis window, per libDF lib.rs:127-131. Was sqrt-Hann.
        // Both satisfy Princen-Bradley so reconstruction was never the issue —
        // but the shapes differ by up to 16% of peak, which shifts the spectral
        // leakage every feature is derived from away from training conditions.
        // Local constants: `self` is not fully initialised yet, so the closure
        // cannot capture frameSize/hopSize.
        let n = 960, h = 480
        window = (0..<n).map { i in
            let s = sin(0.5 * Double.pi * (Double(i) + 0.5) / Double(h))
            return Float(sin(0.5 * Double.pi * s * s))
        }
        
        // Allocate Scratch (Must be before method calls)
        realIn = [Float](repeating: 0, count: frameSize)
        imaginaryIn = [Float](repeating: 0, count: frameSize)
        realOut = [Float](repeating: 0, count: frameSize)
        imaginaryOut = [Float](repeating: 0, count: frameSize)
        
        // Init ERB Filters
        initFilterbank()
        
        // Init OLA Buffer
        olaBuffer = [Float](repeating: 0, count: frameSize + 2 * 480)
        
        // Init Normalizers
        erbNorm = MeanSubNormalizer(count: 32)
        // specNorm is gone: DeepFilterNet feeds the network the RAW spectrum.
        featSpecNorm = UnitMagNormalizer(count: 96)

        // Preallocate reusable CoreML buffers (refilled each hop, never reallocated)
        specMulti = try! MLMultiArray(shape: [1, 1, 10, 481, 2], dataType: .float32)
        erbMulti = try! MLMultiArray(shape: [1, 1, 10, 32], dataType: .float32)
        featMulti = try! MLMultiArray(shape: [1, 1, 10, 96, 2], dataType: .float32)
        hEncMulti = try! MLMultiArray(shape: [1, 1, 256], dataType: .float16)
        hErbMulti = try! MLMultiArray(shape: [1, 2, 256], dataType: .float16)
        hDfMulti = try! MLMultiArray(shape: [1, 2, 256], dataType: .float16)

        // Load Model
        Task {
            do {
                let config = MLModelConfiguration()
                config.computeUnits = .all // Use Neural Engine
                self.model = try await DeepFilterNet3_Streaming.load(configuration: config)
                self.initHiddenStates()
                self.isModelLoaded = true
                // ConSordino patch: silenced (was print("DSP: DFN3 Model Loaded"))
            } catch {
                print("DSP: Model Load Error: \(error)")
            }
        }
    }
    
    deinit {
        if let setup = fftSetup { vDSP_DFT_DestroySetup(setup) }
        if let setupInv = fftSetupInv { vDSP_DFT_DestroySetup(setupInv) }
    }
    
    /// ConSordino: replaced wholesale.
    ///
    /// The original built 32 OVERLAPPING TRIANGULAR filters, log-spaced on the
    /// Glasberg-Moore ERB scale from 100 Hz to 18.4 kHz, and took a weighted
    /// SUM. DeepFilterNet uses 32 NON-OVERLAPPING RECTANGULAR bands covering
    /// all 481 bins from 0 Hz to Nyquist, and takes the MEAN power per band
    /// (libDF lib.rs:68-99, compute_band_corr at lib.rs:279-292).
    ///
    /// This mattered more than it looks: the inverse filterbank that expands
    /// the model's mask back to 481 bins is a constant baked INTO the CoreML
    /// model, and it uses the reference layout. So gains estimated from
    /// triangular-layout features were applied over rectangular-layout bands —
    /// a genuine frequency-axis warp, which is what "the voice sounds shifted"
    /// actually was.
    func initFilterbank() {
        // Band widths in bins for 48 kHz / 960 / nb_erb=32 / min_nb_freqs=2.
        // First 13 bands are exactly 100 Hz wide and linear, starting at 0 Hz.
        let widths = [2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 5, 5, 7, 7, 8,
                      10, 12, 13, 15, 18, 20, 24, 28, 31, 37, 42, 50, 56, 67]
        precondition(widths.count == 32 && widths.reduce(0, +) == 481)

        erbFilterbank = [Float](repeating: 0, count: 32 * 481)
        var bin = 0
        for (band, w) in widths.enumerated() {
            let weight = 1.0 / Float(w)      // mean, not sum
            for k in bin..<(bin + w) {
                erbFilterbank[band * 481 + k] = weight
            }
            bin += w
        }
    }

    func initHiddenStates() {
        // No-op (handled in init)
    }
    
    // Main Process Block (called by Audio Thread)
    // Needs to be fast.
    func process(input: UnsafePointer<Float>, count: Int, output: UnsafeMutablePointer<Float>) {
        let newSamples = Array(UnsafeBufferPointer(start: input, count: count))
        inputBuffer.append(contentsOf: newSamples)
        
        // 2. Ensure Output Buffer has enough space (pad with silence if needed, though usually we produce as much as we consume)
        // We will pull from `outputBuffer`.
        
        while inputBuffer.count >= frameSize {
            let frameSlice = Array(inputBuffer[0..<frameSize])
            inputBuffer.removeFirst(hopSize)
            processHop(frame: frameSlice)
        }
        
        // 4. Fill Output
        if outputBuffer.count >= count {
            for i in 0..<count {
                output[i] = outputBuffer[i]
            }
            outputBuffer.removeFirst(count)
        } else {
            // Underrun (should not happen if latency logic works, but pad silence)
            let avail = outputBuffer.count
            for i in 0..<avail {
                output[i] = outputBuffer[i]
            }
            for i in avail..<count {
                output[i] = 0
            }
            outputBuffer.removeAll()
        }
    }
    
    private func processHop(frame: [Float]) {
        frameCount += 1
        
        // Analysis Window
        var windowedInput = frame
        vDSP_vmul(frame, 1, window, 1, &windowedInput, 1, vDSP_Length(frameSize))
        
        // FFT
        realIn = windowedInput 
        vDSP_vclr(&imaginaryIn, 1, vDSP_Length(frameSize))
        
        if let setup = fftSetup {
            vDSP_DFT_Execute(setup, &realIn, &imaginaryIn, &realOut, &imaginaryOut)
        }

        // ConSordino: wnorm = 1/(N^2 / (2*hop)) = 1/960, applied to the FORWARD
        // transform (libDF lib.rs:133, 389-393); synthesis is unscaled. The
        // original applied 1/N on the inverse instead. Reconstruction gain is
        // identical either way, so this was never the level bug — but it meant
        // the spectrum the features come from was 960x hotter than the
        // reference, and neither normaliser is scale-invariant.
        var wnorm = Float(1.0) / Float(frameSize)
        vDSP_vsmul(realOut, 1, &wnorm, &realOut, 1, vDSP_Length(frameSize))
        vDSP_vsmul(imaginaryOut, 1, &wnorm, &imaginaryOut, 1, vDSP_Length(frameSize))
        
        // 3. Feature Extraction
        
        // 3a. Magnitude Squared (Power Spec)
        var magSq = [Float](repeating: 0, count: 481)
        var mag = [Float](repeating: 0, count: 481)
        
        for i in 0..<481 {
            let r = realOut[i]
            let im = imaginaryOut[i]
            magSq[i] = (r * r) + (im * im)
            mag[i] = sqrt(magSq[i])
        }
        
        // Check Signal Presence (Gated Normalization to prevent Silence Adaptation)
        var energy: Float = 0
        vDSP_sve(magSq, 1, &energy, vDSP_Length(481))
        // ConSordino: upstream updates the normaliser state unconditionally
        // (libDF band_*_norm). Gating on energy desynchronises the state from
        // training conditions during quiet passages. Kept the variable so the
        // call sites read the same, but it is now always true.
        _ = energy
        let shouldUpdateNorm = true
        
        // 3b. ERB Feature Extraction (Standard: Log10 -> Mean Sub)
        var erbFeat = [Float](repeating: 0, count: 32)
        cblas_sgemv(CblasRowMajor, CblasNoTrans, Int32(32), Int32(481), 1.0, erbFilterbank, Int32(481), magSq, 1, 0.0, &erbFeat, 1)
        
        for i in 0..<32 {
            // ConSordino: 10*log10, not log10 (libDF lib.rs:207-212). Combined
            // with the /40 now applied in MeanSubNormalizer, this restores the
            // 0.25x scaling the encoder was trained on; the original produced
            // features with 4x the intended dynamic range.
            erbFeat[i] = 10 * log10(erbFeat[i] + 1e-10)
        }
        // Adaptive Norm
        erbNorm?.normalize(&erbFeat, update: shouldUpdateNorm)
        
        // Update erbHistory (Shift)
        let erbChunk = 32
        if erbHistory.count >= erbChunk { erbHistory.removeFirst(erbChunk) }
        erbHistory.append(contentsOf: erbFeat)
        while erbHistory.count < 320 { erbHistory.insert(0, at: 0) }
        while erbHistory.count > 320 { erbHistory.removeFirst() }
        
        
        // 3c. Spec buffer.
        //
        // ConSordino: this previously applied a magnitude compression of
        // mag^0.6 and a per-bin unit normalisation before handing the spectrum
        // to the model, then undid both afterwards. DeepFilterNet does NEITHER
        // — df_features (enhance.py:190-198) passes `spec` through untouched;
        // only feat_erb and feat_spec are normalised.
        //
        // The damage was severe and exactly matched the symptoms. The model
        // computes enhanced = g * spec_buf, so decompressing afterwards yielded
        // g^(1/0.6) = g^1.667: every attenuation applied 1.67x in dB. A 3 dB
        // duck became 5 dB, a 12 dB duck became 20 dB. It also broke the deep
        // filter stage, which coherently sums five consecutive frames — each of
        // those had been divided by a different time-varying mean and passed
        // through a non-linearity, so they no longer summed in phase.
        var specFrame = [Float](repeating: 0, count: 481 * 2)
        for i in 0..<481 {
            specFrame[i*2]     = realOut[i]
            specFrame[i*2 + 1] = imaginaryOut[i]
        }

        let specChunk = 481 * 2
        if specHistory.count >= specChunk { specHistory.removeFirst(specChunk) }
        specHistory.append(contentsOf: specFrame)
        while specHistory.count < (10 * 481 * 2) { specHistory.insert(0, at: 0) }
        while specHistory.count > (10 * 481 * 2) { specHistory.removeFirst() }

        // feat_spec IS normalised — but only over the 96 df bins, with its own
        // state (libDF band_unit_norm).
        var featSlice = Array(specFrame[0..<(96 * 2)])
        featSpecNorm?.normalize(&featSlice, update: shouldUpdateNorm)

        let featChunk = 96 * 2
        if featSpecHistory.count >= featChunk { featSpecHistory.removeFirst(featChunk) }
        featSpecHistory.append(contentsOf: featSlice)
        while featSpecHistory.count < (10 * 96 * 2) { featSpecHistory.insert(0, at: 0) }
        while featSpecHistory.count > (10 * 96 * 2) { featSpecHistory.removeFirst() }


        // 4. Inference
        if isModelLoaded, let model = model {
            do {
                // Reuse preallocated instance buffers (specMulti/erbMulti/... ) — no per-hop alloc.
                // Copy History
                specMulti.withUnsafeMutableBufferPointer(ofType: Float.self) { ptr, _ in
                    let c = min(ptr.count, specHistory.count)
                    for i in 0..<c { ptr[i] = specHistory[i] }
                }
                erbMulti.withUnsafeMutableBufferPointer(ofType: Float.self) { ptr, _ in
                    let c = min(ptr.count, erbHistory.count)
                    for i in 0..<c { ptr[i] = erbHistory[i] }
                }
                featMulti.withUnsafeMutableBufferPointer(ofType: Float.self) { ptr, _ in
                    let c = min(ptr.count, featSpecHistory.count)
                    for i in 0..<c { ptr[i] = featSpecHistory[i] }
                }
                
                // Copy hidden states (Float -> Float16). Direct buffer on macOS 15+; NSNumber fallback on 13-14.
                if #available(macOS 15.0, *) {
                    hEncMulti.withUnsafeMutableBufferPointer(ofType: Float16.self) { ptr, _ in
                        let c = min(ptr.count, h_enc_buf.count)
                        for i in 0..<c { ptr[i] = Float16(h_enc_buf[i]) }
                    }
                    hErbMulti.withUnsafeMutableBufferPointer(ofType: Float16.self) { ptr, _ in
                        let c = min(ptr.count, h_erb_buf.count)
                        for i in 0..<c { ptr[i] = Float16(h_erb_buf[i]) }
                    }
                    hDfMulti.withUnsafeMutableBufferPointer(ofType: Float16.self) { ptr, _ in
                        let c = min(ptr.count, h_df_buf.count)
                        for i in 0..<c { ptr[i] = Float16(h_df_buf[i]) }
                    }
                } else {
                    for i in 0..<h_enc_buf.count { hEncMulti[i] = NSNumber(value: h_enc_buf[i]) }
                    for i in 0..<h_erb_buf.count { hErbMulti[i] = NSNumber(value: h_erb_buf[i]) }
                    for i in 0..<h_df_buf.count { hDfMulti[i] = NSNumber(value: h_df_buf[i]) }
                }
                
                let input = DeepFilterNet3_StreamingInput(spec_buf: specMulti, feat_erb_buf: erbMulti, feat_spec_buf: featMulti, h_enc_in: hEncMulti, h_erb_in: hErbMulti, h_df_in: hDfMulti)
                
                let output = try model.prediction(input: input)
                
                // Copy back hidden states via stride-safe subscript (output MLMultiArrays from
                // Neural Engine may use non-row-major strides, so flat buffer access is unsafe).
                let oEnc = output.h_enc_out
                let oErb = output.h_erb_out
                let oDf = output.h_df_out
                if oEnc.count == h_enc_buf.count {
                    for i in 0..<h_enc_buf.count { h_enc_buf[i] = oEnc[i].floatValue }
                }
                if oErb.count == h_erb_buf.count {
                    for i in 0..<h_erb_buf.count { h_erb_buf[i] = oErb[i].floatValue }
                }
                if oDf.count == h_df_buf.count {
                    for i in 0..<h_df_buf.count { h_df_buf[i] = oDf[i].floatValue }
                }

                // Process Output Spec.
                //
                // ConSordino: was un-normalising by the running mean and
                // raising the magnitude to 1/0.6. With the compression removed
                // upstream, enhanced_spec IS the output spectrum.
                let enhanced = output.enhanced_spec
                let zero = NSNumber(value: 0)
                let one = NSNumber(value: 1)

                for i in 0..<481 {
                    let iNum = NSNumber(value: i)
                    realOut[i]      = enhanced[[zero, zero, zero, iNum, zero] as [NSNumber]].floatValue
                    imaginaryOut[i] = enhanced[[zero, zero, zero, iNum, one]  as [NSNumber]].floatValue
                }

                // Mirror for IFFT
                 for i in 1..<480 {
                     realOut[frameSize - i] = realOut[i]
                     imaginaryOut[frameSize - i] = -imaginaryOut[i]
                }
                
            } catch {
                print("DSP: Inference Error: \(error)")
            }
        }
        
        // 5. ISTFT
        var recoveredReal = [Float](repeating: 0, count: frameSize)
        var recoveredImag = [Float](repeating: 0, count: frameSize)
        
        if let invSetup = fftSetupInv {
             vDSP_DFT_Execute(invSetup, &realOut, &imaginaryOut, &recoveredReal, &recoveredImag)
        }
        
        // APPLY SYNTHESIS WINDOW (Smooths discontinuities causing Static/Robotic artifacts)
        vDSP_vmul(recoveredReal, 1, window, 1, &recoveredReal, 1, vDSP_Length(frameSize))
        
        // ConSordino: was 1/frameSize; wnorm now lives on the forward
        // transform, so synthesis carries only the user gain.
        var scale = outputGain
        vDSP_vsmul(recoveredReal, 1, &scale, &recoveredReal, 1, vDSP_Length(frameSize))
        
        // 6. Overlap Add.
        //
        // ConSordino: the enhanced frame is added at `outputFrameOffset` hops
        // into the accumulator. The exported model's mask branch reads
        // spec_buf[-1] (frame 9) while its DF branch reads spec_buf[5:10]
        // (target frame 7), which would mean the two halves of enhanced_spec
        // come from different times. Rather than argue that from the MIL, this
        // makes it measurable: sweep the offset and see which scores best.
        let off = DeepFilterNetDSP.outputFrameOffset * hopSize
        vDSP_vadd(recoveredReal, 1,
                  Array(olaBuffer[off..<(off + frameSize)]), 1,
                  &tmpAdd, 1, vDSP_Length(frameSize))
        for i in 0..<frameSize { olaBuffer[off + i] = tmpAdd[i] }
        
        // Extract valid hop (Head) to Output Queue
        let readySamples = Array(olaBuffer[0..<hopSize])
        outputBuffer.append(contentsOf: readySamples)
        
        // Shift OLA state
        olaBuffer.removeFirst(hopSize)
        olaBuffer.append(contentsOf: [Float](repeating: 0, count: hopSize))
    }
}
