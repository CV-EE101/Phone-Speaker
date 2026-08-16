import Foundation
import os

/// Small wrapper so the lock lives at a stable address, which `os_unfair_lock`
/// requires. Taking `&someStoredProperty` is not safe for that.
final class UnfairLock {
    private let handle: os_unfair_lock_t

    init() {
        handle = UnsafeMutablePointer<os_unfair_lock_s>.allocate(capacity: 1)
        handle.initialize(to: os_unfair_lock_s())
    }

    deinit {
        handle.deinitialize(count: 1)
        handle.deallocate()
    }

    @inline(__always) func lock() { os_unfair_lock_lock(handle) }
    @inline(__always) func unlock() { os_unfair_lock_unlock(handle) }
}

/// Interleaved float samples shared between the network thread (producer) and
/// the audio render thread (consumer).
final class AudioRingBuffer: @unchecked Sendable {
    private let capacity: Int
    private let storage: UnsafeMutablePointer<Float>
    private let lock = UnfairLock()
    private var readIndex = 0
    private var writeIndex = 0
    private var filled = 0
    private var shortReads = 0

    /// While priming, reads return nothing so the cushion can build up. Without
    /// this the consumer drains every packet the moment it lands and the buffer
    /// sits at zero, underrunning on the slightest timing wobble.
    private var priming = true
    private var primeThreshold = 0

    init(capacity: Int) {
        self.capacity = max(capacity, 1024)
        storage = UnsafeMutablePointer<Float>.allocate(capacity: self.capacity)
        storage.initialize(repeating: 0, count: self.capacity)
    }

    deinit {
        storage.deinitialize(count: capacity)
        storage.deallocate()
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return filled
    }

    var underrunCount: Int {
        lock.lock(); defer { lock.unlock() }
        return shortReads
    }

    /// Hold playback until this many samples are queued.
    func prime(threshold: Int) {
        lock.lock()
        primeThreshold = threshold
        priming = true
        lock.unlock()
    }

    func write(_ source: UnsafePointer<Float>, count n: Int) {
        guard n > 0, n <= capacity else { return }
        lock.lock()
        makeRoomLocked(for: n)
        var written = 0
        while written < n {
            let chunk = min(n - written, capacity - writeIndex)
            (storage + writeIndex).update(from: source + written, count: chunk)
            writeIndex = (writeIndex + chunk) % capacity
            written += chunk
        }
        filled += n
        lock.unlock()
    }

    func writeSilence(count n: Int) {
        guard n > 0, n <= capacity else { return }
        lock.lock()
        makeRoomLocked(for: n)
        var written = 0
        while written < n {
            let chunk = min(n - written, capacity - writeIndex)
            (storage + writeIndex).update(repeating: 0, count: chunk)
            writeIndex = (writeIndex + chunk) % capacity
            written += chunk
        }
        filled += n
        lock.unlock()
    }

    /// Fills `destination` with up to `n` samples and reports how many it got.
    func read(into destination: UnsafeMutablePointer<Float>, count n: Int) -> Int {
        lock.lock()

        if priming {
            guard filled >= primeThreshold else {
                lock.unlock()
                return 0            // caller fills with silence meanwhile
            }
            priming = false
        }

        let available = min(n, filled)
        var done = 0
        while done < available {
            let chunk = min(available - done, capacity - readIndex)
            (destination + done).update(from: storage + readIndex, count: chunk)
            readIndex = (readIndex + chunk) % capacity
            done += chunk
        }
        filled -= available
        if available < n {
            shortReads += 1
            priming = true          // ran dry; rebuild the cushion first
        }
        lock.unlock()
        return available
    }

    func discard(_ n: Int) {
        lock.lock()
        let dropped = min(n, filled)
        readIndex = (readIndex + dropped) % capacity
        filled -= dropped
        lock.unlock()
    }

    func reset() {
        lock.lock()
        readIndex = 0
        writeIndex = 0
        filled = 0
        shortReads = 0
        priming = true
        lock.unlock()
    }

    private func makeRoomLocked(for n: Int) {
        guard filled + n > capacity else { return }
        let overflow = filled + n - capacity
        readIndex = (readIndex + overflow) % capacity
        filled -= overflow
    }
}
