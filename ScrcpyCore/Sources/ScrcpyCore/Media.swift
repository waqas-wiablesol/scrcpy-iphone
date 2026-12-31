import Foundation

/// H.264 as Android sends it (start codes) turned into what iOS decodes
/// (length prefixes).
public struct H264Packet {
    public private(set) var sps: [UInt8]?
    public private(set) var pps: [UInt8]?
    /// The picture data, without parameter sets.
    public private(set) var picture: [UInt8] = []

    public init(annexB data: [UInt8]) {
        picture.reserveCapacity(data.count + 16)
        for range in Self.units(data) {
            switch data[range.lowerBound] & 0x1F {
            case 7: sps = Array(data[range])
            case 8: pps = Array(data[range])
            case 9: break // access unit delimiter
            default:
                picture.appendBE32(UInt32(range.count))
                picture += data[range]
            }
        }
    }

    static func units(_ data: [UInt8]) -> [Range<Int>] {
        data.withUnsafeBufferPointer { bytes in
            var result: [Range<Int>] = []
            var start = -1
            func finish(at end: Int) {
                guard start >= 0 else { return }
                var end = end
                while end > start && bytes[end - 1] == 0 { end -= 1 }
                if end > start { result.append(start..<end) }
            }
            var i = 0
            while i + 2 < bytes.count {
                if bytes[i + 2] > 1 {
                    i += 3 // no start code can include this byte
                } else if bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1 {
                    finish(at: i)
                    start = i + 3
                    i += 3
                } else {
                    i += 1
                }
            }
            finish(at: bytes.count)
            return result
        }
    }
}

/// Decoded pictures waiting for the screen. One is shown per refresh, and
/// pictures that waited too long are skipped so delay cannot build up.
public struct FrameQueue<Frame> {
    private var frames: [(frame: Frame, time: TimeInterval)] = []
    public private(set) var skipped = 0

    public init() {}

    public mutating func add(_ frame: Frame, at time: TimeInterval) { frames.append((frame, time)) }

    public mutating func removeAll() { frames.removeAll() }

    /// The picture for the refresh at `now`, if there is a new one.
    public mutating func next(now: TimeInterval, period: TimeInterval) -> Frame? {
        while frames.count > 1 && (frames.count > 3 || now - frames[0].time > 1.5 * period) {
            frames.removeFirst()
            skipped += 1
        }
        return frames.isEmpty ? nil : frames.removeFirst().frame
    }
}

/// Sound between the network and the speaker, 48 kHz stereo. Starts playing
/// once enough is stored to ride out Wi-Fi jitter, and drops old sound after a
/// stall so it never stays behind the picture.
public final class SoundBuffer {
    public static let sampleRate = 48_000
    static let startFrames = sampleRate * 45 / 1000
    static let maxFrames = sampleRate * 130 / 1000

    private let lock = NSLock()
    private var ring = [Int16](repeating: 0, count: 2 * maxFrames)
    private var readFrame = 0
    private var stored = 0
    private var playing = false

    public init() {}

    /// Little-endian 16-bit samples, left and right in turn.
    public func write(_ pcm: [UInt8]) {
        let frames = min(pcm.count / 4, Self.maxFrames)
        let skip = pcm.count / 4 - frames
        lock.lock()
        defer { lock.unlock() }
        if stored + frames > Self.maxFrames {
            let keep = max(0, Self.startFrames - frames)
            let drop = max(stored - keep, stored + frames - Self.maxFrames)
            readFrame = (readFrame + drop) % Self.maxFrames
            stored -= drop
        }
        var position = (readFrame + stored) % Self.maxFrames
        for i in skip..<(skip + frames) {
            ring[2 * position] = Int16(bitPattern: UInt16(pcm[4 * i]) | UInt16(pcm[4 * i + 1]) << 8)
            ring[2 * position + 1] = Int16(bitPattern: UInt16(pcm[4 * i + 2]) | UInt16(pcm[4 * i + 3]) << 8)
            position = position + 1 == Self.maxFrames ? 0 : position + 1
        }
        stored += frames
    }

    /// Fills both channels, with silence where there is no sound.
    public func read(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        lock.lock()
        defer { lock.unlock() }
        if !playing && stored >= Self.startFrames { playing = true }
        let count = playing ? min(frames, stored) : 0
        for i in 0..<count {
            left[i] = Float(ring[2 * readFrame]) / 32768
            right[i] = Float(ring[2 * readFrame + 1]) / 32768
            readFrame = readFrame + 1 == Self.maxFrames ? 0 : readFrame + 1
        }
        stored -= count
        if count < frames {
            playing = false
            for i in count..<frames {
                left[i] = 0
                right[i] = 0
            }
        }
    }
}

/// What the meter shows, counted over the time since the last `take()`.
public final class StreamMeter {
    public struct Reading: Equatable {
        public var receivedFps = 0.0
        public var shownFps = 0.0
        public var mbps = 0.0
        /// From the picture's arrival to the moment it is handed to the screen.
        public var delayMs = 0.0
    }

    private let lock = NSLock()
    private var started = monotonicSeconds()
    private var received = 0, shown = 0, bytes = 0
    private var delay = 0.0

    public init() {}

    public func onReceived(bytes count: Int) {
        lock.lock()
        received += 1
        bytes += count
        lock.unlock()
    }

    public func onShown(arrivedAt: TimeInterval, now: TimeInterval = monotonicSeconds()) {
        lock.lock()
        shown += 1
        delay += now - arrivedAt
        lock.unlock()
    }

    public func take(now: TimeInterval = monotonicSeconds()) -> Reading {
        lock.lock()
        defer { lock.unlock() }
        let time = max(now - started, 0.001)
        let reading = Reading(
            receivedFps: Double(received) / time,
            shownFps: Double(shown) / time,
            mbps: Double(bytes) * 8 / 1_000_000 / time,
            delayMs: shown > 0 ? delay / Double(shown) * 1000 : 0
        )
        started = now
        received = 0
        shown = 0
        bytes = 0
        delay = 0
        return reading
    }
}
