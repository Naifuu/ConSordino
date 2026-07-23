import AVFoundation
import Darwin
import Foundation

/// Headless benchmark: `ConSordino --bench <file.wav> [more.wav ...]`
///
/// Runs each engine over the same audio through the same `NoiseSuppressor`
/// implementations the app uses, and reports cost. Offline rather than live so
/// the numbers are deterministic and comparable — a realtime run would just
/// report the wall clock of the audio.
enum Benchmark {

    /// Optional clean reference, passed as `--ref clean.wav`. When present, each
    /// engine's output is compared against it to separate "aggressive" from
    /// "broken": a denoiser that is merely strong keeps speech correlated with
    /// the reference, one that is broken does not.
    static var reference: [Float]?

    static var sweep = false

    static func run(paths: [String]) -> Int32 {
        var paths = paths
        if let i = paths.firstIndex(of: "--sweep") {
            sweep = true
            paths.remove(at: i)
        }
        if let i = paths.firstIndex(of: "--ref"), i + 1 < paths.count {
            reference = loadMono48k(paths[i + 1])
            paths.removeSubrange(i...(i + 1))
            print(reference == nil ? "could not load reference\n" : "reference loaded\n")
        }
        guard !paths.isEmpty else {
            FileHandle.standardError.write(Data("usage: ConSordino --bench <file.wav> ...\n".utf8))
            return 2
        }

        print("ConSordino engine benchmark")
        print("Apple Silicon, 48 kHz mono. RSS is the process-wide resident set,")
        print("sampled before and after the engine runs.\n")

        for path in paths {
            guard let samples = loadMono48k(path) else {
                print("skipped \(path): could not decode as audio")
                continue
            }
            let seconds = Double(samples.count) / 48_000.0
            print(String(format: "%@  (%.1f s, %d samples)",
                         (path as NSString).lastPathComponent, seconds, samples.count))
            print(String(repeating: "-", count: 64))
            if !sweep {
                print(reference == nil
                      ? row("engine", "cpu %", "xRT", "RSS MB", "out dB")
                      : row("engine", "out dB", "delay", "gain", "SNR vs ref"))
            }

            if sweep, let ref = reference {
                sweepAtten(samples: samples, ref: ref)
                continue
            }
            let stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
            for kind in SuppressorKind.allCases {
                let out = dir.appendingPathComponent("\(stem).\(kind.rawValue).wav")
                try? FileManager.default.removeItem(at: out)
                measure(kind: kind, samples: samples, seconds: seconds, outputURL: out)
            }
            print("")
        }
        return 0
    }

    // MARK: - Measurement

    private static func row(_ a: String, _ b: String, _ c: String,
                            _ d: String, _ e: String) -> String {
        String(format: "%-18s%9s%9s%10s%10s",
               (a as NSString).utf8String!, (b as NSString).utf8String!,
               (c as NSString).utf8String!, (d as NSString).utf8String!,
               (e as NSString).utf8String!)
    }

    private static func write(_ samples: [Float], to url: URL) {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: 48_000, channels: 1,
                                         interleaved: false),
              let file = try? AVAudioFile(forWriting: url,
                                          settings: format.settings,
                                          commonFormat: .pcmFormatFloat32,
                                          interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                            frameCapacity: AVAudioFrameCount(samples.count))
        else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            buffer.floatChannelData![0].update(from: src.baseAddress!, count: samples.count)
        }
        try? file.write(from: buffer)
    }

    private static func measure(kind: SuppressorKind, samples: [Float], seconds: Double,
                                outputURL: URL) {
        let suppressor = kind.makeSuppressor()

        // DeepFilterNet loads its CoreML model asynchronously. Waiting here
        // keeps model load out of the measured window — we are measuring
        // steady-state processing cost, not startup.
        let deadline = Date().addingTimeInterval(20)
        while !suppressor.isReady && Date() < deadline {
            usleep(20_000)
        }
        guard suppressor.isReady else {
            print(row(kind.displayName, "model never became ready", "", "", ""))
            return
        }

        let hop = 480
        var work = samples
        let rssBefore = residentBytes()
        let cpuBefore = cpuSeconds()
        let wallBefore = Date()

        work.withUnsafeMutableBufferPointer { buf in
            let base = buf.baseAddress!
            var offset = 0
            while offset + hop <= buf.count {
                suppressor.process(base + offset, count: hop)
                offset += hop
            }
        }

        let wall = Date().timeIntervalSince(wallBefore)
        let cpu = cpuSeconds() - cpuBefore
        let rss = Double(residentBytes() &- rssBefore) / 1_048_576.0

        // Percent of ONE core needed to keep up in realtime.
        let cpuPercent = (cpu / seconds) * 100.0
        let realtimeFactor = seconds / max(wall, .leastNonzeroMagnitude)

        if let ref = reference {
            let (delay, gain, snr) = compare(work, to: ref)
            print(row(kind.displayName,
                      String(format: "%.1f", meanDBFS(work)),
                      String(format: "%d", delay),
                      String(format: "%.2f", gain),
                      String(format: "%.1f dB", snr)))
        } else {
            print(row(kind.displayName,
                      String(format: "%.2f%%", cpuPercent),
                      String(format: "%.0fx", realtimeFactor),
                      String(format: "%.1f", rss),
                      String(format: "%.1f", meanDBFS(work))))
        }

        // Write the processed audio so quality can be judged by ear, not just
        // by the cost columns.
        write(work, to: outputURL)
        print("    -> \(outputURL.lastPathComponent)")
    }

    /// Sweeps DeepFilterNet's attenuation limit and scores each setting against
    /// the clean reference, so the value is chosen from data rather than taste.
    private static func sweepAtten(samples: [Float], ref: [Float]) {
        print(row("atten limit", "out dB", "delay", "gain", "SNR vs ref"))

        // RNNoise as the baseline to beat.
        let rn = RNNoiseSuppressor()
        var rnWork = samples
        runEngine(rn, &rnWork)
        let (_, rg, rs) = compare(rnWork, to: ref)
        print(row("RNNoise", String(format: "%.1f", meanDBFS(rnWork)), "n/a",
                  String(format: "%.2f", rg), String(format: "%.1f dB", rs)))

        for offset in [0, 1, 2] {
            DeepFilterNetDSP.outputFrameOffset = offset
            let dfn = DeepFilterNetSuppressor()
            let dl = Date().addingTimeInterval(20)
            while !dfn.isReady && Date() < dl { usleep(20_000) }
            var w = samples
            runEngine(dfn, &w)
            let (d, g, snr) = compare(w, to: ref)
            print(row("DFN offset \(offset)", String(format: "%.1f", meanDBFS(w)),
                      String(d), String(format: "%.2f", g), String(format: "%.1f dB", snr)))
        }
        DeepFilterNetDSP.outputFrameOffset = 0

        for limit in [Float(6), 9, 12, 15, 20, 30, .infinity] {
            let dfn = DeepFilterNetSuppressor()
            let deadline = Date().addingTimeInterval(20)
            while !dfn.isReady && Date() < deadline { usleep(20_000) }
            guard dfn.isReady else { print("  model never ready"); return }

            dfn.attenLimitDB = limit
            var work = samples
            runEngine(dfn, &work)
            let (d, g, snr) = compare(work, to: ref)
            let name = limit.isFinite ? String(format: "%.0f dB", limit) : "unlimited"
            print(row(name, String(format: "%.1f", meanDBFS(work)), String(d),
                      String(format: "%.2f", g), String(format: "%.1f dB", snr)))
        }
        print("")
    }

    private static func runEngine(_ s: NoiseSuppressor, _ work: inout [Float]) {
        work.withUnsafeMutableBufferPointer { buf in
            let base = buf.baseAddress!
            var off = 0
            while off + 480 <= buf.count { s.process(base + off, count: 480); off += 480 }
        }
    }

    /// Aligns `out` against `ref`, then reports the algorithmic delay in
    /// samples, the best-fit gain (how much the voice was turned down — 1.0 is
    /// untouched), and the resulting SNR. A broken denoiser shows a low SNR at
    /// every delay; a merely aggressive one shows good SNR with gain < 1.
    private static func compare(_ out: [Float], to ref: [Float]) -> (Int, Double, Double) {
        let n = min(out.count, ref.count)
        guard n > 96_000 else { return (0, 0, -.infinity) }

        // Search a window wider than any plausible algorithmic latency
        // (DeepFilterNet is ~40 ms = 1920 samples at 48 kHz).
        var bestDelay = 0, bestCorr = -Double.infinity
        for d in stride(from: 0, through: 4096, by: 16) {
            var dot = 0.0
            var i = 48_000                       // skip start-up transients
            while i + d < n {
                dot += Double(ref[i]) * Double(out[i + d])
                i += 7                           // sparse: correlation peak is broad
            }
            if dot > bestCorr { bestCorr = dot; bestDelay = d }
        }

        // Least-squares gain that best maps the output onto the reference.
        var num = 0.0, den = 0.0
        var i = 48_000
        while i + bestDelay < n {
            let o = Double(out[i + bestDelay]), r = Double(ref[i])
            num += o * r
            den += o * o
            i += 1
        }
        let gain = den > 0 ? num / den : 0

        var sig = 0.0, err = 0.0
        i = 48_000
        while i + bestDelay < n {
            let r = Double(ref[i])
            let e = r - gain * Double(out[i + bestDelay])
            sig += r * r
            err += e * e
            i += 1
        }
        let snr = err > 0 ? 10 * log10(sig / err) : .infinity
        return (bestDelay, gain, snr)
    }

    /// CPU time consumed by this process, user + system.
    private static func cpuSeconds() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        let u = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6
        let s = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
        return u + s
    }

    private static func residentBytes() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.resident_size : 0
    }

    private static func meanDBFS(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return -.infinity }
        let rms = (samples.reduce(0.0) { $0 + Double($1) * Double($1) }
                   / Double(samples.count)).squareRoot()
        return rms > 0 ? 20 * log10(rms) : -.infinity
    }

    // MARK: - Loading

    /// Decodes any format AVFoundation understands and converts to 48 kHz mono
    /// float, so downloaded samples do not all have to be prepared by hand.
    private static func loadMono48k(_ path: String) -> [Float]? {
        let url = URL(fileURLWithPath: path)
        guard let file = try? AVAudioFile(forReading: url) else { return nil }

        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: 48_000, channels: 1,
                                         interleaved: false),
              let converter = AVAudioConverter(from: file.processingFormat, to: target)
        else { return nil }

        let capacity = AVAudioFrameCount(
            Double(file.length) * 48_000.0 / file.processingFormat.sampleRate) + 4096
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity)
        else { return nil }

        var done = false
        var conversionError: NSError?
        converter.convert(to: output, error: &conversionError) { _, status in
            if done { status.pointee = .endOfStream; return nil }
            guard let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                               frameCapacity: 8192) else {
                status.pointee = .endOfStream
                return nil
            }
            do { try file.read(into: input) } catch {
                status.pointee = .endOfStream
                return nil
            }
            if input.frameLength == 0 {
                done = true
                status.pointee = .endOfStream
                return nil
            }
            status.pointee = .haveData
            return input
        }
        guard conversionError == nil, let data = output.floatChannelData else { return nil }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(output.frameLength)))
    }
}
