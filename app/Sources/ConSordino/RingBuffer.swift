import Synchronization

/// Single-producer / single-consumer lock-free float ring buffer.
///
/// One thread writes, one thread reads. `write` is the producer's only entry
/// point; `read` and `discard` belong to the consumer, because both advance
/// `readIndex` and two writers to that index is a data race.
///
/// Ordering matters and is not decorative: the producer's sample writes must be
/// visible before the index that publishes them, or the consumer can read
/// frames that were never written. Hence release on publish, acquire on
/// observe.
final class RingBuffer: @unchecked Sendable {

    private let capacity: Int
    private let storage: UnsafeMutablePointer<Float>

    /// Monotonic counts, wrapped only when indexing. At 48 kHz, 2^64 frames is
    /// longer than the universe has been around, so wrap is not a concern.
    private let writeIndex = Atomic<UInt64>(0)
    private let readIndex = Atomic<UInt64>(0)

    init(capacity: Int) {
        self.capacity = capacity
        self.storage = .allocate(capacity: capacity)
        self.storage.initialize(repeating: 0, count: capacity)
    }

    deinit {
        storage.deinitialize(count: capacity)
        storage.deallocate()
    }

    /// Never traps. A previous version computed `Int(write &- read)`, which on a
    /// corrupted pair produced a near-UInt64.max value and trapped inside
    /// `Int(_:)` — on a realtime audio thread.
    var count: Int {
        let w = writeIndex.load(ordering: .acquiring)
        let r = readIndex.load(ordering: .acquiring)
        return w >= r ? Int(w &- r) : 0
    }

    // MARK: - Producer

    /// Drops the hop entirely if there is not enough room, rather than
    /// partially writing — a torn frame is worse than a dropped one. Only
    /// reachable if the consumer stalls, and it self-heals once it resumes.
    func write(_ src: UnsafePointer<Float>, count n: Int) {
        let w = writeIndex.load(ordering: .relaxed)      // only we write this
        let r = readIndex.load(ordering: .acquiring)
        // Same clamp as `count`: Int(w &- r) on a corrupted pair traps, and
        // this runs on a realtime thread.
        guard capacity - (w >= r ? Int(w &- r) : 0) >= n else { return }

        for i in 0..<n {
            storage[Int((w &+ UInt64(i)) % UInt64(capacity))] = src[i]
        }
        writeIndex.store(w &+ UInt64(n), ordering: .releasing)
    }

    // MARK: - Consumer

    /// Fills `dst` with `n` frames, zero-padding if the buffer runs dry.
    func read(into dst: UnsafeMutablePointer<Float>, count n: Int) {
        let r = readIndex.load(ordering: .relaxed)       // only we write this
        let w = writeIndex.load(ordering: .acquiring)
        let have = min(w >= r ? Int(w &- r) : 0, n)

        for i in 0..<have {
            dst[i] = storage[Int((r &+ UInt64(i)) % UInt64(capacity))]
        }
        if have < n {
            // Underrun: emit silence rather than stale audio.
            for i in have..<n { dst[i] = 0 }
        }
        readIndex.store(r &+ UInt64(have), ordering: .releasing)
    }

    /// Drops the oldest frames to bound latency when the producer outruns the
    /// consumer — the two audio devices have independent clocks.
    ///
    /// CONSUMER ONLY. Calling this from the producer gives `readIndex` two
    /// writers performing a non-atomic read-modify-write.
    func discard(_ n: Int) {
        // `count` carries the overflow clamp; the same expression written out
        // here would trap on a corrupted pair, on a realtime thread.
        let drop = min(n, count)
        guard drop > 0 else { return }
        let r = readIndex.load(ordering: .relaxed)
        readIndex.store(r &+ UInt64(drop), ordering: .releasing)
    }

    /// Only safe while no thread is touching the buffer.
    func reset() {
        readIndex.store(writeIndex.load(ordering: .acquiring), ordering: .releasing)
    }
}
