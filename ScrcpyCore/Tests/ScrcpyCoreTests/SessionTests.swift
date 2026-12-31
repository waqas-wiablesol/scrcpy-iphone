import XCTest
@testable import ScrcpyCore

/// Runs whole sessions against tools/fake_phone.py. FAKE_PHONES names the ports:
/// "with direct link,without direct link,Android 10".
final class SessionTests: XCTestCase {
    private final class Signer: AdbSigner {
        let publicKeyPayload = [UInt8]("key\0".utf8)
        func sign(token: [UInt8]) throws -> [UInt8] { [UInt8](repeating: 1, count: 256) }
    }

    private final class Recorder: ScrcpySessionDelegate {
        let state = NSCondition()
        var size: VideoSize?
        var packets: [(config: Bool, key: Bool)] = []
        var picture = 0
        var sound = 0
        var clipboard: [String] = []
        var error: Error?

        private func change(_ body: () -> Void) {
            state.lock()
            body()
            state.broadcast()
            state.unlock()
        }

        func wait(_ seconds: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
            let deadline = Date(timeIntervalSinceNow: seconds)
            state.lock()
            defer { state.unlock() }
            while !condition() { if !state.wait(until: deadline) { return condition() } }
            return true
        }

        func sessionVideoSize(_ size: VideoSize) { change { self.size = size } }
        func sessionVideoPacket(_ data: [UInt8], ptsUs: Int64, isConfig: Bool, isKeyFrame: Bool) {
            let packet = H264Packet(annexB: data)
            change {
                packets.append((isConfig, isKeyFrame))
                if isConfig ? (packet.sps != nil && packet.pps != nil) : !packet.picture.isEmpty { picture += 1 }
            }
        }
        func sessionSound(_ pcm: [UInt8]) { change { sound += pcm.count } }
        func sessionSoundUnavailable() { change { sound = -1_000_000_000 } }
        func sessionClipboard(_ text: String) { change { clipboard.append(text) } }
        func sessionEnded(_ error: Error) { change { self.error = error } }
    }

    private func check(phone index: Int, direct: Bool) throws {
        guard let list = ProcessInfo.processInfo.environment["FAKE_PHONES"] else {
            throw XCTSkip("FAKE_PHONES is not set")
        }
        let port = try XCTUnwrap(Int(list.split(separator: ",")[index]))
        let connection = try AdbConnection(host: "127.0.0.1", port: port, signer: Signer())
        defer { connection.close() }
        try connection.authenticate()
        XCTAssertEqual(connection.model, "Fake phone")

        let recorder = Recorder()
        let big = [UInt8](repeating: 7, count: 300_000)
        let session = ScrcpySession(
            connection: connection,
            files: ServerFiles(server: big, rootAudioServer: [1], directHelper: [2]),
            settings: StreamSettings(),
            delegate: recorder
        )
        try session.start()
        XCTAssertEqual(session.isDirect, direct)
        XCTAssertTrue(session.usesFastEncoder)
        XCTAssertTrue(recorder.wait { recorder.picture >= 90 && recorder.sound > 48_000 * 4 })
        XCTAssertEqual(recorder.size, VideoSize(width: 720, height: 1560))
        XCTAssertTrue(recorder.packets[0].config)
        XCTAssertTrue(recorder.packets[1].key)
        XCTAssertEqual(recorder.picture, recorder.packets.count)

        let tracker = TouchTracker { session.send($0) }
        tracker.setVideo(VideoSize(width: 720, height: 1560))
        let finger = try XCTUnwrap(tracker.down(VideoPoint(x: 10, y: 20)))
        tracker.move(finger, to: VideoPoint(x: 11, y: 21))
        tracker.up(finger)
        XCTAssertTrue(recorder.wait { recorder.clipboard.count >= 3 })
        XCTAssertEqual(recorder.clipboard, [
            "touch 0 0 10 20 720 1560", "touch 2 0 11 21 720 1560", "touch 1 0 11 21 720 1560",
        ])
        XCTAssertNotNil(session.ping())
        XCTAssertNil(recorder.error)

        session.stop()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertNil(recorder.error, "stopping is not an error")
    }

    func testDirectLink() throws { try check(phone: 0, direct: true) }
    func testEverythingThroughADB() throws { try check(phone: 1, direct: false) }
    func testRootSoundOnAndroid10() throws { try check(phone: 2, direct: true) }

    func testRefusedConnectionExplainsItself() {
        XCTAssertThrowsError(try AdbConnection(host: "127.0.0.1", port: 1, signer: Signer())) {
            XCTAssertTrue($0.localizedDescription.contains("wireless ADB is not on"), $0.localizedDescription)
        }
    }
}
