import Foundation

/// Calls arrive on background threads.
public protocol ScrcpySessionDelegate: AnyObject {
    func sessionVideoSize(_ size: VideoSize)
    func sessionVideoPacket(_ data: [UInt8], ptsUs: Int64, isConfig: Bool, isKeyFrame: Bool)
    func sessionSound(_ pcm: [UInt8])
    func sessionSoundUnavailable()
    func sessionClipboard(_ text: String)
    /// Not called after `stop()`.
    func sessionEnded(_ error: Error)
}

/// One scrcpy-server v5.2 session over an ADB connection. Mirrors
/// ScrcpySession.kt in the Android app.
public final class ScrcpySession {
    private let connection: AdbConnection
    private let files: ServerFiles
    private let settings: StreamSettings
    private weak var delegate: ScrcpySessionDelegate?

    private let id = UInt32.random(in: 1...0x3FFF_FFFF)
    private let queue = ControlQueue()
    private let lock = NSLock()
    private var streams: [ServerStream] = []
    private var stopped = false
    private var serverLog = ""
    private var serverExited = false
    private var displayOff = false
    private var control: ServerStream?
    private var direct: DirectLink?

    /// Whether video goes around ADB. Valid after `start()`.
    public var isDirect: Bool { direct != nil }
    public private(set) var usesFastEncoder = false

    private static let serverTimeout: TimeInterval = 8
    // Long enough to answer a root request on the target.
    private static let rootAudioTimeout: TimeInterval = 30
    private static let retryDelay: TimeInterval = 0.1
    private static let rootAudioMask: UInt32 = 0x4000_0000

    public init(
        connection: AdbConnection, files: ServerFiles, settings: StreamSettings, delegate: ScrcpySessionDelegate
    ) {
        self.connection = connection
        self.files = files
        self.settings = settings.sanitized
        self.delegate = delegate
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    /// Returns once video is about to flow.
    public func start() throws {
        do {
            try startServer()
        } catch {
            stop()
            throw error
        }
    }

    private func startServer() throws {
        let path = ScrcpyProtocol.serverPath(id)
        try connection.push(files.server, to: path)

        // These do not depend on each other, so they run at the same time.
        let group = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: group) { [self] in
            let list = try? connection.shell(ScrcpyProtocol.fastEncoderCheck(path: path), timeout: 4)
            usesFastEncoder = list?.contains("video-encoder=\(ScrcpyProtocol.fastEncoder)") ?? false
        }
        DispatchQueue.global(qos: .userInitiated).async(group: group) { [self] in
            if let helper = files.directHelper { direct = DirectLink.start(connection, helper: helper, id: id) }
        }
        let sdk = settings.audio
            ? Int(((try? connection.shell("getprop ro.build.version.sdk")) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines))
            : nil
        group.wait()
        if let direct = direct { try track(direct.shell) }

        let rootAudio = sdk.map { $0 < ScrcpyProtocol.shellAudioMinSdk } ?? false
        let serverAudio = settings.audio && !rootAudio
        let shell = try connection.open("shell:" + ScrcpyProtocol.serverCommand(
            id: id, settings: settings, audio: serverAudio, path: path, fast: usesFastEncoder
        ))
        try track(shell)
        startThread("scrcpy-log") { [weak self] in self?.readLog(shell) }

        // The server hands out its sockets in this order.
        let video = try openServerSocket()
        try track(video)
        let audio = serverAudio ? try openServerSocket() : nil
        if let audio = audio { try track(audio) }
        let control = try openServerSocket()
        try track(control)
        self.control = control

        let tooLate = DispatchWorkItem { video.close() }
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.serverTimeout, execute: tooLate)
        defer { tooLate.cancel() }
        _ = try video.readExact(1 + ScrcpyProtocol.deviceNameLength)
        let codec = try video.readExact(4).be32(0)
        guard codec == ScrcpyProtocol.codecH264 else {
            throw AdbError("The other phone cannot send H.264 video. " + logTail())
        }

        startThread("scrcpy-video") { [weak self] in self?.run { try $0.readVideo(video) } }
        startThread("scrcpy-control") { [weak self] in self?.run { try $0.readControl(control) } }
        startThread("scrcpy-input") { [weak self, queue] in
            while let data = queue.take() {
                do { try control.write(data) } catch { self?.fail(error); return }
            }
        }
        if let audio = audio {
            startThread("scrcpy-audio") { [weak self] in self?.readSound(audio) }
        } else if let sdk = sdk, rootAudio {
            startThread("scrcpy-audio") { [weak self] in self?.runRootAudio(sdk: sdk) }
        }
    }

    public func send(_ message: [UInt8]) {
        if message.first == ControlMessages.typeDisplayPower && message.count > 1 {
            lock.lock()
            displayOff = message[1] == 0
            lock.unlock()
        }
        queue.offer(message)
    }

    public func send(_ messages: [[UInt8]]) { messages.forEach(send) }

    /// Milliseconds for a round trip. Opening a socket that does not exist is
    /// refused at once and starts nothing on the target.
    public func ping() -> Double? {
        let start = monotonicSeconds()
        if let stream = try? connection.open("localabstract:scrcpy_controller_ping") { stream.close() }
        return isStopped ? nil : (monotonicSeconds() - start) * 1000
    }

    public func stop() { _ = end() }

    private func fail(_ error: Error) {
        guard end() else { return }
        delegate?.sessionEnded(error)
    }

    private func end() -> Bool {
        lock.lock()
        if stopped {
            lock.unlock()
            return false
        }
        stopped = true
        let open = streams
        streams.removeAll()
        let restore = displayOff
        lock.unlock()
        queue.close()
        // Never leave the target's screen switched off.
        if restore { try? control?.write(ControlMessages.displayPower(on: true)) }
        for stream in open.reversed() { stream.close() }
        return true
    }

    private func track(_ stream: ServerStream) throws {
        lock.lock()
        let late = stopped
        if !late { streams.append(stream) }
        lock.unlock()
        if late {
            stream.close()
            throw AdbError("The session was stopped.")
        }
    }

    private func run(_ body: (ScrcpySession) throws -> Void) {
        do { try body(self) } catch { fail(error) }
    }

    private func openSocket(_ name: String) throws -> ServerStream {
        if let direct = direct { return try direct.open(name) }
        return try connection.open("localabstract:" + name)
    }

    private func openServerSocket() throws -> ServerStream {
        let deadline = monotonicSeconds() + Self.serverTimeout
        while true {
            lock.lock()
            let exited = serverExited, over = stopped
            lock.unlock()
            if over { throw AdbError("The session was stopped.") }
            if exited { throw AdbError("The server on the other phone stopped. " + logTail()) }
            do {
                return try openSocket(ScrcpyProtocol.socketName(id))
            } catch {
                if monotonicSeconds() > deadline { throw error }
                Thread.sleep(forTimeInterval: Self.retryDelay)
            }
        }
    }

    private func logTail() -> String {
        lock.lock()
        defer { lock.unlock() }
        return serverLog.split(whereSeparator: { $0.isNewline }).suffix(6).joined(separator: " | ")
    }

    private func readLog(_ shell: AdbStream) {
        while let part = try? shell.read(4096) {
            lock.lock()
            serverLog = String((serverLog + String(decoding: part, as: UTF8.self)).suffix(8192))
            lock.unlock()
        }
        lock.lock()
        serverExited = true
        lock.unlock()
        // While starting, openServerSocket() reports it instead.
        if control != nil { fail(AdbError("The server on the other phone stopped. " + logTail())) }
    }

    private func readVideo(_ stream: ServerStream) throws {
        while !isStopped {
            switch try ScrcpyProtocol.parseHeader(try stream.readExact(ScrcpyProtocol.headerSize)) {
            case let .size(width, height):
                delegate?.sessionVideoSize(VideoSize(width: width, height: height))
            case let .packet(ptsUs, size, isConfig, isKeyFrame):
                let data = try stream.readExact(size)
                delegate?.sessionVideoPacket(data, ptsUs: ptsUs, isConfig: isConfig, isKeyFrame: isKeyFrame)
            }
        }
    }

    private func readControl(_ stream: ServerStream) throws {
        while !isStopped {
            switch try stream.readExact(1)[0] {
            case 0:
                let length = Int(try stream.readExact(4).be32(0))
                guard length <= 256 * 1024 else { throw AdbError("Invalid clipboard length.") }
                delegate?.sessionClipboard(String(decoding: try stream.readExact(length), as: UTF8.self))
            case 1:
                _ = try stream.readExact(8) // clipboard received
            case 2:
                let header = try stream.readExact(4)
                _ = try stream.readExact(Int(header[2]) << 8 | Int(header[3]))
            case let type:
                throw AdbError("Unknown message \(type) from the other phone.")
            }
        }
    }

    /// Sound problems never end the session.
    private func readSound(_ stream: ServerStream, onStarted: (() -> Void)? = nil) {
        do {
            // Anything else means that the target does not allow capture.
            guard try stream.readExact(4).be32(0) == ScrcpyProtocol.codecRaw else {
                delegate?.sessionSoundUnavailable()
                return
            }
            var started = false
            while !isStopped {
                let header = try ScrcpyProtocol.parseHeader(try stream.readExact(ScrcpyProtocol.headerSize))
                guard case let .packet(_, size, _, _) = header else { continue }
                let pcm = try stream.readExact(size)
                if !started {
                    started = true
                    onStarted?()
                }
                delegate?.sessionSound(pcm)
            }
        } catch {
            if !isStopped { delegate?.sessionSoundUnavailable() }
        }
    }

    /// Android 10 only lets root capture sound, so a second server does it.
    private func runRootAudio(sdk: Int) {
        do {
            guard sdk >= ScrcpyProtocol.rootAudioMinSdk, let jar = files.rootAudioServer else {
                throw AdbError("Sound needs Android 10 with root, or Android 11.")
            }
            let audioId = id ^ Self.rootAudioMask
            let path = ScrcpyProtocol.rootAudioPath(audioId)
            try connection.push(jar, to: path)
            let shell = try connection.open("shell:" + ScrcpyProtocol.rootAudioCommand(id: audioId, path: path))
            try track(shell)
            let exited = DispatchSemaphore(value: 0)
            startThread("scrcpy-audio-log") {
                while (try? shell.read(1024)) != nil {}
                exited.signal()
            }
            let deadline = monotonicSeconds() + Self.rootAudioTimeout
            var stream: ServerStream?
            while stream == nil {
                stream = try? openSocket(ScrcpyProtocol.socketName(audioId))
                if stream != nil { break }
                if isStopped || monotonicSeconds() > deadline { throw AdbError("No sound.") }
                if exited.wait(timeout: .now() + Self.retryDelay) == .success { throw AdbError("No root access.") }
            }
            guard let sound = stream else { return }
            try track(sound)
            readSound(sound, onStarted: { [connection] in
                startThread("scrcpy-volume") { _ = try? connection.shell(ScrcpyProtocol.fullCaptureVolume) }
            })
        } catch {
            if !isStopped { delegate?.sessionSoundUnavailable() }
        }
    }
}
