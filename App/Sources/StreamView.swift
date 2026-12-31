import AVFoundation
import ScrcpyCore
import UIKit

/// Shows the target's picture and forwards every finger on it.
final class StreamView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var videoLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }

    var tracker: TouchTracker?
    private var fingers: [UITouch: UInt64] = [:]

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isMultipleTouchEnabled = true
        videoLayer.videoGravity = .resizeAspect
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    func setVideoSize(_ size: VideoSize) {
        fingers.removeAll() // the tracker lifts them on the target
        tracker?.setVideo(size)
    }

    func releaseFingers() {
        fingers.removeAll()
        tracker?.releaseAll()
    }

    private func point(_ touch: UITouch, clamped: Bool) -> VideoPoint? {
        guard let tracker = tracker else { return nil }
        let location = touch.preciseLocation(in: self)
        return InputMapper.map(
            x: Double(location.x), y: Double(location.y),
            viewWidth: Double(bounds.width), viewHeight: Double(bounds.height),
            video: tracker.video, clamped: clamped
        )
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let point = point(touch, clamped: false) else { continue }
            fingers[touch] = tracker?.down(point)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let pointer = fingers[touch], let point = point(touch, clamped: true) else { continue }
            tracker?.move(pointer, to: point)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { lift(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { lift(touches) }

    private func lift(_ touches: Set<UITouch>) {
        for touch in touches {
            guard let pointer = fingers.removeValue(forKey: touch) else { continue }
            tracker?.up(pointer, at: point(touch, clamped: true))
        }
    }
}

/// Puts decoded pictures on the screen: one per refresh with smooth motion,
/// else each as soon as it is ready. Used from the main and decoder threads.
final class PicturePresenter {
    private let layer: AVSampleBufferDisplayLayer
    private let meter: StreamMeter
    private let lock = NSLock()
    private var frames = FrameQueue<DecodedFrame>()
    private var isSmooth: Bool

    init(layer: AVSampleBufferDisplayLayer, meter: StreamMeter, smooth: Bool) {
        self.layer = layer
        self.meter = meter
        isSmooth = smooth
    }

    var smooth: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return isSmooth
        }
        set {
            lock.lock()
            isSmooth = newValue
            frames.removeAll()
            lock.unlock()
        }
    }

    func receive(_ frame: DecodedFrame) {
        lock.lock()
        let queued = isSmooth
        if queued { frames.add(frame, at: monotonicSeconds()) }
        lock.unlock()
        if !queued { show(frame) }
    }

    /// Call once per screen refresh.
    func refresh(period: TimeInterval) {
        lock.lock()
        let frame = frames.next(now: monotonicSeconds(), period: period)
        lock.unlock()
        if let frame = frame { show(frame) }
    }

    private func show(_ frame: DecodedFrame) {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: frame.picture, formatDescriptionOut: &format
        )
        guard let format = format else { return }
        var timing = CMSampleTimingInfo(
            duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: frame.picture,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sample
        )
        guard let sample = sample else { return }
        if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(list) > 0 {
            let attachments = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                attachments,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue!).toOpaque()
            )
        }
        if layer.status == .failed { layer.flush() }
        layer.enqueue(sample)
        meter.onShown(arrivedAt: frame.arrivedAt)
    }
}

/// Brings up the iPhone keyboard and passes on what is typed.
final class KeyboardView: UIView, UIKeyInput {
    var onText: ((String) -> Void)?
    var onDelete: (() -> Void)?

    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no

    override var canBecomeFirstResponder: Bool { true }
    var hasText: Bool { true }
    func insertText(_ text: String) { onText?(text) }
    func deleteBackward() { onDelete?() }
}
