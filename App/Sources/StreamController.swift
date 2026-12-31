import Foundation
import ScrcpyCore

/// Keeps one phone connected and streaming while its screen is open. Used on
/// the main thread; `onFrame` is the only callback from another one.
final class StreamController {
    enum Status: Equatable {
        case connecting
        case waitingForApproval
        case starting
        case streaming
        case reconnecting
        case failed(String)
    }

    let device: SavedDevice
    let meter = StreamMeter()
    let sound = SoundPlayer()
    var onStatus: ((Status) -> Void)?
    var onVideoSize: ((VideoSize) -> Void)?
    var onClipboard: ((String) -> Void)?
    var onFrame: ((DecodedFrame) -> Void)?
    var onFirstPicture: (() -> Void)?
    private(set) var status = Status.connecting { didSet { onStatus?(status) } }
    private(set) var soundUnavailable = false

    private let key: AdbSigner
    private let files: ServerFiles
    private var attempt: Attempt?
    private var retriesLeft = 0
    private var clipboardSequence: UInt64 = 0

    private static let maxRetries = 5

    init(device: SavedDevice, key: AdbSigner, files: ServerFiles) {
        self.device = device
        self.key = key
        self.files = files
    }

    func start() {
        retriesLeft = 0
        soundUnavailable = false
        begin(.connecting)
    }

    func stop() {
        attempt?.cancel()
        attempt = nil
        sound.stop()
    }

    private func begin(_ status: Status) {
        attempt?.cancel()
        self.status = status
        let attempt = Attempt(owner: self, device: device, key: key, files: files)
        self.attempt = attempt
        attempt.run()
    }

    func send(_ messages: [[UInt8]]) { attempt?.send(messages) }
    func send(_ message: [UInt8]) { send([message]) }

    /// Types text, or pastes it if it has characters Android cannot type.
    func type(_ text: String) {
        if ControlMessages.canType(text) {
            send(ControlMessages.text(text))
        } else {
            clipboardSequence += 1
            send(ControlMessages.clipboard(text, sequence: clipboardSequence, paste: true))
        }
    }

    func ping(_ completion: @escaping (Double?) -> Void) {
        guard let attempt = attempt else { return completion(nil) }
        attempt.ping(completion)
    }

    fileprivate func update(_ attempt: Attempt, _ status: Status) {
        guard attempt === self.attempt else { return }
        self.status = status
        guard status == .streaming else { return }
        retriesLeft = Self.maxRetries
        if device.settings.audio { sound.start() }
        onFirstPicture?()
    }

    fileprivate func videoSize(_ attempt: Attempt, _ size: VideoSize) {
        if attempt === self.attempt { onVideoSize?(size) }
    }

    fileprivate func clipboard(_ attempt: Attempt, _ text: String) {
        if attempt === self.attempt { onClipboard?(text) }
    }

    fileprivate func noSound(_ attempt: Attempt) {
        if attempt === self.attempt { soundUnavailable = true }
    }

    fileprivate func failed(_ attempt: Attempt, _ error: Error) {
        guard attempt === self.attempt else { return }
        attempt.cancel()
        self.attempt = nil
        guard retriesLeft > 0 else {
            sound.stop()
            status = .failed(error.localizedDescription)
            return
        }
        retriesLeft -= 1
        status = .reconnecting
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self = self, self.attempt == nil, self.status == .reconnecting else { return }
            self.begin(.reconnecting)
        }
    }
}

/// One connection with its session and decoder, never reused.
private final class Attempt: ScrcpySessionDelegate {
    private weak var owner: StreamController?
    private let device: SavedDevice
    private let key: AdbSigner
    private let files: ServerFiles
    private let decoder = VideoDecoder()
    private let meter: StreamMeter
    private let sound: SoundBuffer
    private let lock = NSLock()
    private var connection: AdbConnection?
    private var session: ScrcpySession?
    private var cancelled = false
    private var sawPicture = false

    /// How long iOS may take to ask about Local Network access.
    private static let permissionTime: TimeInterval = 20

    init(owner: StreamController, device: SavedDevice, key: AdbSigner, files: ServerFiles) {
        self.owner = owner
        self.device = device
        self.key = key
        self.files = files
        meter = owner.meter
        sound = owner.sound.buffer
        decoder.onFrame = { [weak self] frame in self?.show(frame) }
        decoder.onNeedsKeyFrame = { [weak self] in self?.send([ControlMessages.resetVideo]) }
    }

    func run() {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                try connect()
            } catch {
                report(error)
            }
        }
    }

    private func connect() throws {
        let connection = try openConnection()
        connection.onWaitingForApproval = { [weak self] in
            self?.onMain { $0.update($1, .waitingForApproval) }
        }
        connection.onLost = { [weak self] error in self?.report(error) }
        guard keep({ self.connection = connection }) else { return connection.close() }
        try connection.authenticate()
        onMain { $0.update($1, .starting) }

        let session = ScrcpySession(connection: connection, files: files, settings: device.settings, delegate: self)
        guard keep({ self.session = session }) else { return connection.close() }
        try session.start()
    }

    private func openConnection() throws -> AdbConnection {
        let start = monotonicSeconds()
        while true {
            do {
                return try AdbConnection(host: device.host, port: device.port, signer: key)
            } catch let error as AdbError where error.isUnreachable {
                if isCancelled || monotonicSeconds() - start > Self.permissionTime { throw error }
                Thread.sleep(forTimeInterval: 1)
            }
        }
    }

    private var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    /// Runs `store` unless this attempt was cancelled meanwhile.
    private func keep(_ store: () -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { return false }
        store()
        return true
    }

    func cancel() {
        lock.lock()
        let first = !cancelled
        cancelled = true
        let session = self.session, connection = self.connection
        lock.unlock()
        guard first else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            session?.stop()
            connection?.close()
        }
    }

    func send(_ messages: [[UInt8]]) {
        lock.lock()
        let session = cancelled ? nil : self.session
        lock.unlock()
        session?.send(messages)
    }

    func ping(_ completion: @escaping (Double?) -> Void) {
        lock.lock()
        let session = self.session
        lock.unlock()
        DispatchQueue.global(qos: .userInitiated).async {
            let time = session?.ping()
            DispatchQueue.main.async { completion(time) }
        }
    }

    private func onMain(_ body: @escaping (StreamController, Attempt) -> Void) {
        DispatchQueue.main.async { [self] in
            if let owner = owner { body(owner, self) }
        }
    }

    private func report(_ error: Error) {
        onMain { $0.failed($1, error) }
    }

    private func show(_ frame: DecodedFrame) {
        guard let owner = owner, !isCancelled else { return }
        owner.onFrame?(frame)
        lock.lock()
        let first = !sawPicture
        sawPicture = true
        lock.unlock()
        if first { onMain { $0.update($1, .streaming) } }
    }

    func sessionVideoSize(_ size: VideoSize) { onMain { $0.videoSize($1, size) } }

    func sessionVideoPacket(_ data: [UInt8], ptsUs: Int64, isConfig: Bool, isKeyFrame: Bool) {
        if !isConfig { meter.onReceived(bytes: data.count) }
        decoder.decode(data, ptsUs: ptsUs, isKeyFrame: isKeyFrame, arrivedAt: monotonicSeconds())
    }

    func sessionSound(_ pcm: [UInt8]) { sound.write(pcm) }
    func sessionSoundUnavailable() { onMain { $0.noSound($1) } }
    func sessionClipboard(_ text: String) { onMain { $0.clipboard($1, text) } }
    func sessionEnded(_ error: Error) { report(error) }
}
