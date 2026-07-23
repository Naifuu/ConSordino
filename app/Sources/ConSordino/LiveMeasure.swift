import AVFoundation
import Darwin
import Foundation

/// `ConSordino --live [rnnoise|dfn] [seconds]`
///
/// Runs the real AUHAL chain — same engine, same worker thread, same rings the
/// menu bar app uses — and reports what it actually costs while running.
///
/// This measures something the offline `--bench` cannot: CoreAudio's realtime
/// threads, the ring buffers, CoreML kept warm between hops, and the steady
/// state rather than a flat-out file crunch. `--bench` answers "how fast can
/// this process audio"; this answers "what does it cost to sit there doing it".
enum LiveMeasure {

    static func run(args: [String]) -> Int32 {
        let kind: SuppressorKind = args.contains("dfn") || args.contains("deepFilterNet")
            ? .deepFilterNet : .rnnoise
        let seconds = args.compactMap(Double.init).first ?? 20

        if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            var granted = false
            let sem = DispatchSemaphore(value: 0)
            AVCaptureDevice.requestAccess(for: .audio) { granted = $0; sem.signal() }
            sem.wait()
            guard granted else {
                FileHandle.standardError.write(Data("microphone access denied\n".utf8))
                return 1
            }
        }

        // "bypass" measures the audio path with the denoiser skipped, which
        // separates the cost of the plumbing (two AUHALs, rings, worker) from
        // the cost of the engine itself.
        let bypass = args.contains("bypass")

        // The virtual device is hidden unless something is beating the
        // heartbeat, and a hidden device is excluded from the device list the
        // engine enumerates. Without this, --live could only ever report
        // "the ConSordino audio device is not installed".
        let heartbeat = Heartbeat()
        heartbeat.start()
        defer { heartbeat.stop() }

        var waited = 0.0
        while AudioEngine.deviceID(named: AudioEngine.outputDeviceName, input: false) == nil,
              waited < 3 {
            usleep(150_000)
            waited += 0.15
        }

        print("ConSordino live measurement")
        print("engine: \(bypass ? "bypass" : kind.displayName)   duration: \(Int(seconds))s\n")

        // Baseline before the chain exists, so the engine's own cost is
        // separable from the process's fixed overhead.
        let baseRSS = residentMB()
        let engine = AudioEngine(kind: kind)
        engine.denoiseEnabled = !bypass

        do { try engine.start() } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            return 1
        }

        // Let CoreML warm up and the rings reach steady state before sampling;
        // including startup would flatter or penalise whichever engine loads
        // more lazily.
        print("warming up (3s)...")
        Thread.sleep(forTimeInterval: 3)

        let cpuStart = cpuSeconds()
        let wallStart = Date()
        var peakRSS = residentMB()
        var samples: [Double] = []

        let interval = 1.0
        var lastCPU = cpuStart
        var lastWall = wallStart

        while Date().timeIntervalSince(wallStart) < seconds {
            Thread.sleep(forTimeInterval: interval)
            let nowCPU = cpuSeconds()
            let nowWall = Date()
            let pct = (nowCPU - lastCPU) / nowWall.timeIntervalSince(lastWall) * 100
            samples.append(pct)
            peakRSS = max(peakRSS, residentMB())
            lastCPU = nowCPU
            lastWall = nowWall
            print(String(format: "  %4.1fs   cpu %5.2f%%   rss %6.1f MB",
                         nowWall.timeIntervalSince(wallStart), pct, residentMB()))
        }

        let totalCPU = cpuSeconds() - cpuStart
        let elapsed = Date().timeIntervalSince(wallStart)
        engine.stop()

        let mean = samples.reduce(0, +) / Double(max(samples.count, 1))
        let sorted = samples.sorted()
        let p95 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]

        print("")
        print("engine            \(bypass ? "bypass (plumbing only)" : kind.displayName)")
        print(String(format: "mean CPU          %.2f %% of one core", mean))
        print(String(format: "p95 CPU           %.2f %%", p95))
        print(String(format: "overall CPU       %.2f %% (%.1fs cpu / %.1fs wall)",
                     totalCPU / elapsed * 100, totalCPU, elapsed))
        print(String(format: "RSS at start      %.1f MB", baseRSS))
        print(String(format: "RSS peak          %.1f MB  (+%.1f MB)", peakRSS, peakRSS - baseRSS))
        return 0
    }

    private static func cpuSeconds() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        return Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6
             + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
    }

    private static func residentMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return r == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : 0
    }
}
