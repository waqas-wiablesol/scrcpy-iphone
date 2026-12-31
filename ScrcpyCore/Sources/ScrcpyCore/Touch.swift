import Foundation

public struct VideoSize: Equatable {
    public var width: Int
    public var height: Int
    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

public struct VideoPoint: Equatable {
    public var x: Int
    public var y: Int
    public init(x: Int, y: Int) {
        self.x = x
        self.y = y
    }
}

/// Maps view coordinates to video pixels when the video fits inside the view
/// with black bars.
public enum InputMapper {
    /// Nil in the black bars, unless `clamped` moves the point to the edge.
    public static func map(
        x: Double, y: Double, viewWidth: Double, viewHeight: Double, video: VideoSize, clamped: Bool
    ) -> VideoPoint? {
        guard viewWidth > 0, viewHeight > 0, video.width > 0, video.height > 0 else { return nil }
        let scale = min(viewWidth / Double(video.width), viewHeight / Double(video.height))
        let vx = ((x - (viewWidth - Double(video.width) * scale) / 2) / scale).rounded(.down)
        let vy = ((y - (viewHeight - Double(video.height) * scale) / 2) / scale).rounded(.down)
        let maxX = Double(video.width - 1), maxY = Double(video.height - 1)
        if !clamped && !((0...maxX).contains(vx) && (0...maxY).contains(vy)) { return nil }
        return VideoPoint(x: Int(min(max(vx, 0), maxX)), y: Int(min(max(vy, 0), maxY)))
    }
}

/// Tracks the fingers pressed on the target. The server ignores touches tagged
/// with a size other than its current one, so releases sent shortly before a
/// size change are repeated with the new size; otherwise a finger lifted while
/// the target rotates would stay pressed there.
public final class TouchTracker {
    private struct Release {
        var pointer: UInt64
        var point: VideoPoint
        var video: VideoSize
        var time: TimeInterval
    }

    private let now: () -> TimeInterval
    private let send: ([UInt8]) -> Void
    private var active: [UInt64: VideoPoint] = [:]
    private var releases: [Release] = []
    public private(set) var video = VideoSize(width: 0, height: 0)

    static let repeatWindow: TimeInterval = 1
    static let maxPointers: UInt64 = 10 // scrcpy-server's own limit

    public init(now: @escaping () -> TimeInterval = monotonicSeconds, send: @escaping ([UInt8]) -> Void) {
        self.now = now
        self.send = send
    }

    /// Nil if too many fingers are down.
    public func down(_ point: VideoPoint) -> UInt64? {
        guard let pointer = (0..<Self.maxPointers).first(where: { active[$0] == nil }) else { return nil }
        active[pointer] = point
        emit(.down, pointer, point)
        return pointer
    }

    public func move(_ pointer: UInt64, to point: VideoPoint) {
        guard let last = active[pointer], last != point else { return }
        active[pointer] = point
        emit(.move, pointer, point)
    }

    /// Releases at `point`, or where the finger was last seen.
    public func up(_ pointer: UInt64, at point: VideoPoint? = nil) {
        guard let last = active.removeValue(forKey: pointer) else { return }
        release(pointer, point ?? last)
    }

    public func releaseAll() {
        for pointer in active.keys.sorted() { up(pointer) }
    }

    public func setVideo(_ size: VideoSize) {
        guard size != video else { return }
        video = size
        let oldest = now() - Self.repeatWindow
        let repeated = releases.filter { $0.time >= oldest && $0.video != size }
        releases.removeAll()
        for old in repeated { release(old.pointer, old.point) }
        releaseAll()
    }

    private func release(_ pointer: UInt64, _ point: VideoPoint) {
        let inside = VideoPoint(
            x: min(max(point.x, 0), max(video.width - 1, 0)),
            y: min(max(point.y, 0), max(video.height - 1, 0))
        )
        if releases.count >= Int(Self.maxPointers) { releases.removeFirst() }
        releases.append(Release(pointer: pointer, point: inside, video: video, time: now()))
        emit(.up, pointer, inside)
    }

    private func emit(_ action: TouchAction, _ pointer: UInt64, _ point: VideoPoint) {
        send(ControlMessages.touch(
            action, pointer: pointer, x: point.x, y: point.y, width: video.width, height: video.height
        ))
    }
}
