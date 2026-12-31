import XCTest
@testable import ScrcpyCore

final class CoreTests: XCTestCase {
    func testPacketLayout() {
        let bytes = AdbPacket(command: AdbCommand.wrte, arg0: 1, arg1: 0x0203, payload: [0xFF, 2]).encoded()
        XCTAssertEqual(bytes, Array("WRTE".utf8) + [
            1, 0, 0, 0, 3, 2, 0, 0, 2, 0, 0, 0, 1, 1, 0, 0, 0xA8, 0xAD, 0xAB, 0xBA, 0xFF, 2,
        ])
    }

    /// Expected values were calculated with Python's big integers.
    func testAndroidKeyEncoding() throws {
        var modulus = (0..<256).map { UInt8(($0 * 37 + 11) & 255) }
        modulus[0] |= 0x80
        modulus[255] |= 1
        let encoded = try AdbPublicKey.androidEncoding(modulus: [0] + modulus, exponent: 65537)
        let rr = "489dcf435a9217b49bbdc20baf2d36a54eeede0f80ccf25bcb092bf41fde22f1"
            + "a7b14c5e6ef9ab8020a9648944e3722bbbe58f65650cd4ad0bcf68b9de6c7a02"
            + "c6dc475a2edfa8dd74add1b6dbcfd670a4e939011b5a0f9db3998222d09c99e7"
            + "a7be625b6594b14589ea0c25645d8fbfbc43786cb1e322923a83cb625d23795a"
            + "c01aecce54af4e8df7f73b752ca467ddfe205042856df5aca44534ff1589052d"
            + "b5d369090e3ff754a63e90204d986313ba92d973526095c85f923fcadfbe5b72"
            + "6807b83de066502d6ea6852989a9101fbf0fcb0e8b4a475f2f910b901aad701d"
            + "c2048f85c03327e54952471b4432c6c8b7923689b7d4998e7676c55a9ef16036"
        XCTAssertEqual(encoded.count, 524)
        XCTAssertEqual(encoded.le32(0), 64)
        XCTAssertEqual(encoded.le32(4), 0x17B9_3E29)
        XCTAssertEqual(Array(encoded[8..<264]), modulus.reversed())
        XCTAssertEqual(encoded[264..<520].map { hex8(UInt32($0)).suffix(2) }.joined(), rr)
        XCTAssertEqual(encoded.le32(520), 65537)
        XCTAssertThrowsError(try AdbPublicKey.androidEncoding(modulus: [1, 2, 3], exponent: 3))
    }

    func testReadsPKCS1Key() throws {
        let modulus = [UInt8](repeating: 0xAB, count: 256)
        let der: [UInt8] = [0x30, 0x82, 1, 10, 0x02, 0x82, 1, 1, 0] + modulus + [0x02, 3, 1, 0, 1]
        let key = try AdbPublicKey.parsePKCS1(der)
        XCTAssertEqual(key.modulus, [0] + modulus)
        XCTAssertEqual(key.exponent, 65537)
        XCTAssertThrowsError(try AdbPublicKey.parsePKCS1(Array(der.dropLast(4))))
    }

    func testModelFromBanner() {
        let banner = "device::ro.product.name=mh2lm;ro.product.model=LM-G850;features=cmd"
        XCTAssertEqual(AdbConnection.model(inBanner: banner), "LM-G850")
    }

    func testStreamHeaders() throws {
        XCTAssertEqual(
            try ScrcpyProtocol.parseHeader([0x80, 0, 0, 0, 0, 0, 2, 0xD0, 0, 0, 6, 0x18]),
            .size(width: 720, height: 1560)
        )
        XCTAssertEqual(
            try ScrcpyProtocol.parseHeader([0x20, 0, 0, 0, 0, 0, 0, 7, 0, 0, 0, 9]),
            .packet(ptsUs: 7, size: 9, isConfig: false, isKeyFrame: true)
        )
        XCTAssertEqual(
            try ScrcpyProtocol.parseHeader([0x40, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 9]),
            .packet(ptsUs: 0, size: 9, isConfig: true, isKeyFrame: false)
        )
        XCTAssertThrowsError(try ScrcpyProtocol.parseHeader([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]))
    }

    func testServerCommand() {
        let command = ScrcpyProtocol.serverCommand(
            id: 0xAB, settings: StreamSettings(maxSize: 1600, bitrateMbps: 12, maxFps: 60), audio: true,
            path: "/x.jar", fast: true
        )
        XCTAssertTrue(command.hasPrefix(
            "CLASSPATH=/x.jar app_process / com.genymobile.scrcpy.Server 5.2 scid=000000ab "
        ))
        for part in ["max_size=1600", "video_bit_rate=12000000", "max_fps=60", "audio=true", "audio_codec=raw",
                     "video_encoder=c2.qti.avc.encoder", "tunnel_forward=true"] {
            XCTAssertTrue(command.contains(" " + part), part)
        }
    }

    func testDirectGreeting() {
        let token = String(repeating: "0f", count: 32)
        XCTAssertNil(DirectLink.parseGreeting("DIRECT 4000 \(token)"))
        let greeting = DirectLink.parseGreeting("WARNING: linker\r\nDIRECT 4000 \(token)\r\n")
        XCTAssertEqual(greeting?.0, 4000)
        XCTAssertEqual(greeting?.1, [UInt8](repeating: 15, count: 32))
        XCTAssertNil(DirectLink.parseGreeting("DIRECT 70000 \(token)\n"))
        XCTAssertEqual(DirectLink.hello(token: [1, 2], socketName: "ab"), [1, 2, 2, 97, 98])
    }

    func testControlMessages() {
        XCTAssertEqual(ControlMessages.press(.back), [
            [0, 0, 0, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0], [0, 1, 0, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0],
        ])
        XCTAssertEqual(ControlMessages.touch(.down, pointer: 2, x: 258, y: 3, width: 720, height: 1560), [
            2, 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 1, 2, 0, 0, 0, 3, 2, 0xD0, 6, 0x18, 0xFF, 0xFF,
            0, 0, 0, 0, 0, 0, 0, 0,
        ])
        XCTAssertEqual(ControlMessages.text("hi"), [[1, 0, 0, 0, 2, 104, 105]])
        XCTAssertEqual(ControlMessages.text(String(repeating: "a", count: 301)).map(\.count), [305, 6])
        XCTAssertEqual(
            ControlMessages.clipboard("é", sequence: 1, paste: true), [9, 0, 0, 0, 0, 0, 0, 0, 1, 1, 0, 0, 0, 2, 0xC3, 0xA9]
        )
        let long = ControlMessages.clipboard(String(repeating: "é", count: 200_000), sequence: 1, paste: false)
        XCTAssertNotNil(String(bytes: long[14...], encoding: .utf8))
        XCTAssertTrue(ControlMessages.canType("Abc 1!"))
        XCTAssertFalse(ControlMessages.canType("é"))
    }

    private func touch(_ action: TouchAction, _ pointer: UInt64, _ x: Int) -> [UInt8] {
        ControlMessages.touch(action, pointer: pointer, x: x, y: 0, width: 10, height: 10)
    }

    func testQueueKeepsOnlyTheNewestMove() {
        let queue = ControlQueue()
        queue.offer(touch(.down, 0, 1))
        queue.offer(touch(.move, 0, 2))
        queue.offer(touch(.move, 1, 3))
        queue.offer(touch(.move, 0, 4))
        queue.offer(ControlMessages.rotate)
        queue.offer(touch(.move, 0, 5))
        XCTAssertEqual(queue.take(), touch(.down, 0, 1) + touch(.move, 0, 4) + touch(.move, 1, 3))
        XCTAssertEqual(queue.take(), ControlMessages.rotate)
        XCTAssertEqual(queue.take(), touch(.move, 0, 5))
        queue.close()
        XCTAssertNil(queue.take())
    }

    func testInputMapping() {
        let video = VideoSize(width: 100, height: 200)
        func map(_ x: Double, _ y: Double, clamped: Bool = false) -> VideoPoint? {
            InputMapper.map(x: x, y: y, viewWidth: 400, viewHeight: 400, video: video, clamped: clamped)
        }
        XCTAssertEqual(map(100, 0), VideoPoint(x: 0, y: 0))
        XCTAssertEqual(map(299, 399), VideoPoint(x: 99, y: 199))
        XCTAssertNil(map(99, 10))
        XCTAssertNil(map(300, 10))
        XCTAssertEqual(map(0, 500, clamped: true), VideoPoint(x: 0, y: 199))
    }

    func testReleaseIsRepeatedAfterRotation() {
        var time = 0.0
        var sent: [[UInt8]] = []
        let tracker = TouchTracker(now: { time }, send: { sent.append($0) })
        tracker.setVideo(VideoSize(width: 100, height: 200))
        XCTAssertEqual(tracker.down(VideoPoint(x: 5, y: 150)), 0)
        XCTAssertEqual(tracker.down(VideoPoint(x: 6, y: 6)), 1)
        tracker.up(0)
        sent.removeAll()
        time = 0.5
        tracker.setVideo(VideoSize(width: 200, height: 100))
        XCTAssertEqual(sent, [
            ControlMessages.touch(.up, pointer: 0, x: 5, y: 99, width: 200, height: 100),
            ControlMessages.touch(.up, pointer: 1, x: 6, y: 6, width: 200, height: 100),
        ])
        sent.removeAll()
        time = 5
        tracker.setVideo(VideoSize(width: 100, height: 200))
        XCTAssertEqual(sent, [])
    }

    func testH264StartCodes() {
        let packet = H264Packet(annexB: [0, 0, 0, 1, 0x67, 1, 0, 0, 1, 0x68, 2, 0, 0, 0, 1, 0x65, 0, 0, 3, 1, 9])
        XCTAssertEqual(packet.sps, [0x67, 1])
        XCTAssertEqual(packet.pps, [0x68, 2])
        XCTAssertEqual(packet.picture, [0, 0, 0, 6, 0x65, 0, 0, 3, 1, 9])
        XCTAssertEqual(H264Packet(annexB: []).picture, [])
        XCTAssertEqual(H264Packet(annexB: [0, 0, 1]).picture, [])
    }

    func testFrameQueueSkipsOldFrames() {
        var queue = FrameQueue<Int>()
        let period = 1.0 / 60
        XCTAssertNil(queue.next(now: 0, period: period))
        queue.add(1, at: 0)
        queue.add(2, at: 0.01)
        XCTAssertEqual(queue.next(now: 0.016, period: period), 1)
        XCTAssertEqual(queue.next(now: 0.033, period: period), 2)
        for i in 3...8 { queue.add(i, at: 0.05) }
        XCTAssertEqual(queue.next(now: 0.05, period: period), 6)
        XCTAssertEqual(queue.next(now: 0.2, period: period), 8)
        XCTAssertEqual(queue.skipped, 4)
    }

    func testSoundBuffer() {
        let buffer = SoundBuffer()
        func read(_ frames: Int) -> [Float] {
            var left = [Float](repeating: 9, count: frames), right = left
            buffer.read(left: &left, right: &right, frames: frames)
            XCTAssertEqual(left, right.map { -$0 })
            return left
        }
        func pcm(_ value: Int16, _ frames: Int) -> [UInt8] {
            let l = UInt16(bitPattern: value), r = UInt16(bitPattern: -value)
            return (0..<frames).flatMap { _ in
                [UInt8(l & 255), UInt8(l >> 8), UInt8(r & 255), UInt8(r >> 8)]
            }
        }
        buffer.write(pcm(16384, 100))
        XCTAssertEqual(read(10), [Float](repeating: 0, count: 10), "waits until enough is stored")
        buffer.write(pcm(16384, SoundBuffer.startFrames))
        XCTAssertEqual(read(10), [Float](repeating: 0.5, count: 10))
        // After a stall only recent sound is left.
        for _ in 0..<20 { buffer.write(pcm(8192, 960)) }
        XCTAssertEqual(read(10), [Float](repeating: 0.25, count: 10))
        let rest = read(SoundBuffer.maxFrames)
        XCTAssertEqual(rest.last, 0)
        XCTAssertLessThan(rest.filter { $0 != 0 }.count, SoundBuffer.maxFrames)
    }
}
