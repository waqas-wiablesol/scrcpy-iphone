import CoreMedia
import ScrcpyCore
import VideoToolbox

struct DecodedFrame {
    var picture: CVPixelBuffer
    var arrivedAt: TimeInterval
}

/// Hardware H.264 decoder. Pictures come out as soon as each is ready.
final class VideoDecoder {
    /// Called on a decoder thread.
    var onFrame: ((DecodedFrame) -> Void)?
    /// Called when only a new key frame can bring the picture back.
    var onNeedsKeyFrame: (() -> Void)?

    private let lock = NSLock()
    private var sps: [UInt8] = []
    private var pps: [UInt8] = []
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var waitingForKeyFrame = true
    private var broken = false

    deinit { close() }

    /// Always called from the same thread.
    func decode(_ data: [UInt8], ptsUs: Int64, isKeyFrame: Bool, arrivedAt: TimeInterval) {
        let packet = H264Packet(annexB: data)
        if let sps = packet.sps, let pps = packet.pps, sps != self.sps || pps != self.pps {
            self.sps = sps
            self.pps = pps
            closeSession()
        }
        guard !packet.picture.isEmpty, !sps.isEmpty else { return }

        if takeBroken() {
            closeSession()
            onNeedsKeyFrame?()
        }
        if session == nil {
            waitingForKeyFrame = true
            openSession()
        }
        if waitingForKeyFrame && !isKeyFrame { return }
        guard let session = session, let sample = makeSample(packet.picture, ptsUs: ptsUs) else { return }
        waitingForKeyFrame = false

        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sample,
            flags: [._EnableAsynchronousDecompression, ._1xRealTimePlayback],
            infoFlagsOut: nil
        ) { [weak self] status, _, picture, _, _ in
            if let picture = picture, status == noErr {
                self?.onFrame?(DecodedFrame(picture: picture, arrivedAt: arrivedAt))
            } else if status != noErr {
                self?.markBroken()
            }
        }
        if status != noErr { markBroken() }
    }

    func close() {
        closeSession()
        sps = []
        pps = []
    }

    private func markBroken() {
        lock.lock()
        broken = true
        lock.unlock()
    }

    private func takeBroken() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let value = broken
        broken = false
        return value
    }

    private func closeSession() {
        if let session = session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        format = nil
    }

    private func openSession() {
        var format: CMVideoFormatDescription?
        sps.withUnsafeBufferPointer { sps in
            pps.withUnsafeBufferPointer { pps in
                guard let first = sps.baseAddress, let second = pps.baseAddress else { return }
                let pointers = [first, second]
                let sizes = [sps.count, pps.count]
                _ = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &format
                )
            }
        }
        guard let format = format else { return }
        let output: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        ]
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: format,
            decoderSpecification: nil,
            imageBufferAttributes: output as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        guard status == noErr, let session = session else { return }
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        self.format = format
        self.session = session
    }

    private func makeSample(_ picture: [UInt8], ptsUs: Int64) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: picture.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: picture.count,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        ) == kCMBlockBufferNoErr, let block = block else { return nil }
        let copied = picture.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(
                with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: picture.count
            )
        }
        guard copied == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: ptsUs, timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var size = picture.count
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sample
        )
        return sample
    }
}
