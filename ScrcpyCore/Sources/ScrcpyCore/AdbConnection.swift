import Foundation

/// A two-way byte stream to a server on the target.
public protocol ServerStream: AnyObject {
    func readExact(_ count: Int) throws -> [UInt8]
    func write(_ data: [UInt8]) throws
    func close()
}

extension TCPSocket: ServerStream {}

/// One ADB connection over plain TCP ("adb tcpip"). All calls block, so use
/// it from background threads.
public final class AdbConnection {
    public let host: String
    /// Called when the target asks its user to allow this phone.
    public var onWaitingForApproval: (() -> Void)?
    /// Called once if the connection ends without `close()`.
    public var onLost: ((Error) -> Void)?

    private let socket: TCPSocket
    private let signer: AdbSigner
    private let lock = NSLock()
    private var streams: [UInt32: AdbStream] = [:]
    private var nextId: UInt32 = 1
    private var closed = false
    private(set) var maxPayload = AdbCommand.maxPayload
    public private(set) var model: String?

    private static let replyTimeout: TimeInterval = 10
    private static let approvalTimeout: TimeInterval = 120

    public init(host: String, port: Int, signer: AdbSigner) throws {
        self.host = host
        self.signer = signer
        socket = try TCPSocket.connect(host: host, port: port)
    }

    /// Returns once the target accepts this phone.
    public func authenticate() throws {
        do {
            try handshake()
        } catch {
            close()
            throw error
        }
        socket.setReadTimeout(0)
        startThread("adb-reader") { [weak self, socket] in
            var failure: Error = AdbError("The connection was closed.")
            do {
                while true {
                    let packet = try AdbPacket.read(from: socket)
                    guard let self = self else { return }
                    try self.handle(packet)
                }
            } catch {
                failure = error
            }
            self?.finish(failure)
        }
    }

    private func handshake() throws {
        socket.setReadTimeout(Self.replyTimeout)
        try send(AdbPacket(
            command: AdbCommand.cnxn,
            arg0: AdbCommand.version,
            arg1: UInt32(AdbCommand.maxPayload),
            payload: Array("host::".utf8)
        ))
        var tokens = 0
        while true {
            let packet = try AdbPacket.read(from: socket)
            switch packet.command {
            case AdbCommand.cnxn:
                if packet.arg1 > 0 { maxPayload = min(maxPayload, Int(packet.arg1)) }
                model = Self.model(inBanner: String(decoding: packet.payload, as: UTF8.self))
                return
            case AdbCommand.auth where packet.arg0 == AdbCommand.authToken:
                tokens += 1
                if tokens == 1 {
                    guard packet.payload.count == 20 else { throw AdbError("Unexpected ADB token size.") }
                    try send(AdbPacket(
                        command: AdbCommand.auth,
                        arg0: AdbCommand.authSignature,
                        arg1: 0,
                        payload: try signer.sign(token: packet.payload)
                    ))
                } else {
                    socket.setReadTimeout(Self.approvalTimeout)
                    try send(AdbPacket(
                        command: AdbCommand.auth,
                        arg0: AdbCommand.authPublicKey,
                        arg1: 0,
                        payload: signer.publicKeyPayload
                    ))
                    if tokens == 2 { onWaitingForApproval?() }
                }
            case AdbCommand.stls:
                throw AdbError(
                    "This phone uses Wireless debugging with a pairing code, which the iPhone app does not "
                        + "support yet. Turn on wireless ADB on port 5555 (adb tcpip 5555) instead."
                )
            default:
                continue
            }
        }
    }

    static func model(inBanner banner: String) -> String? {
        for part in banner.split(whereSeparator: { $0 == ";" || $0 == ":" }) {
            let pair = part.split(separator: "=", maxSplits: 1)
            if pair.count == 2, pair[0] == "ro.product.model" { return String(pair[1]) }
        }
        return nil
    }

    func send(_ packet: AdbPacket) throws {
        try socket.write(packet.encoded())
    }

    private func handle(_ packet: AdbPacket) throws {
        lock.lock()
        let stream = streams[packet.arg1]
        lock.unlock()
        switch packet.command {
        case AdbCommand.okay:
            stream?.onOkay(remoteId: packet.arg0)
        case AdbCommand.wrte:
            try stream?.onData(packet.payload)
        case AdbCommand.clse:
            remove(packet.arg1)
            stream?.onClosed(nil)
        default:
            break
        }
    }

    public func open(_ destination: String) throws -> AdbStream {
        lock.lock()
        if closed {
            lock.unlock()
            throw AdbError("Not connected.")
        }
        let id = nextId
        nextId += 1
        let stream = AdbStream(connection: self, localId: id)
        streams[id] = stream
        lock.unlock()
        do {
            try send(AdbPacket(command: AdbCommand.open, arg0: id, arg1: 0, payload: Array(destination.utf8) + [0]))
            try stream.waitUntilOpen()
        } catch {
            stream.close()
            throw error
        }
        return stream
    }

    /// Everything the command printed, up to `timeout`.
    public func shell(_ command: String, timeout: TimeInterval = 10) throws -> String {
        let stream = try open("shell:" + command)
        defer { stream.close() }
        return String(decoding: try stream.readAll(timeout: timeout), as: UTF8.self)
    }

    public func push(_ data: [UInt8], to path: String) throws {
        let stream = try open("sync:")
        defer { stream.close() }
        try stream.write(Self.syncSend(data, to: path, time: UInt32(Date().timeIntervalSince1970)))
        let reply = try stream.readExact(8)
        let length = Int(reply.le32(4))
        switch String(decoding: reply[0..<4], as: UTF8.self) {
        case "OKAY":
            return
        case "FAIL" where length <= 1024 * 1024:
            let reason = String(decoding: try stream.readExact(length), as: UTF8.self)
            throw AdbError("Could not copy a file to the other phone: \(reason)")
        default:
            throw AdbError("Unexpected answer while copying a file.")
        }
    }

    static func syncSend(_ data: [UInt8], to path: String, time: UInt32) -> [UInt8] {
        let target = Array("\(path),33188".utf8) // a regular file, 0644
        var out = Array("SEND".utf8)
        out.appendLE32(UInt32(target.count))
        out += target
        var offset = 0
        while offset < data.count {
            let count = min(64 * 1024, data.count - offset)
            out += Array("DATA".utf8)
            out.appendLE32(UInt32(count))
            out += data[offset..<(offset + count)]
            offset += count
        }
        out += Array("DONE".utf8)
        out.appendLE32(time)
        return out
    }

    func remove(_ id: UInt32) {
        lock.lock()
        streams[id] = nil
        lock.unlock()
    }

    public func close() {
        end(nil)
    }

    private func finish(_ error: Error) {
        if end(error) { onLost?(error) }
    }

    @discardableResult
    private func end(_ error: Error?) -> Bool {
        lock.lock()
        let first = !closed
        closed = true
        let remaining = Array(streams.values)
        streams.removeAll()
        lock.unlock()
        socket.close()
        for stream in remaining { stream.onClosed(error ?? AdbError("The connection was closed.")) }
        return first
    }
}

/// One service opened over an `AdbConnection`.
public final class AdbStream: ServerStream {
    private weak var connection: AdbConnection?
    private let localId: UInt32
    private let state = NSCondition()
    private let writeLock = NSLock()
    private var remoteId: UInt32 = 0
    private var chunks: [[UInt8]] = []
    /// Bytes of the first chunk that were already read.
    private var position = 0
    private var buffered = 0
    private var heldAcks = 0
    private var acknowledged = false
    private var ended = false
    private var failure: Error?

    private static let openTimeout: TimeInterval = 10
    private static let writeTimeout: TimeInterval = 15
    /// The target may send more once less than this is waiting to be read.
    private static let maxBuffered = 2 * 1024 * 1024

    init(connection: AdbConnection, localId: UInt32) {
        self.connection = connection
        self.localId = localId
    }

    func onOkay(remoteId id: UInt32) {
        state.lock()
        if remoteId == 0 { remoteId = id } else { acknowledged = true }
        state.broadcast()
        state.unlock()
    }

    func onData(_ data: [UInt8]) throws {
        state.lock()
        if !data.isEmpty {
            chunks.append(data)
            buffered += data.count
        }
        let hold = buffered > Self.maxBuffered
        if hold { heldAcks += 1 }
        state.broadcast()
        state.unlock()
        if !hold { try acknowledge(1) }
    }

    private func acknowledge(_ count: Int) throws {
        for _ in 0..<count {
            try connection?.send(AdbPacket(command: AdbCommand.okay, arg0: localId, arg1: remoteId))
        }
    }

    func onClosed(_ error: Error?) {
        state.lock()
        if !ended {
            ended = true
            failure = error
        }
        state.broadcast()
        state.unlock()
    }

    func waitUntilOpen() throws {
        let deadline = Date(timeIntervalSinceNow: Self.openTimeout)
        state.lock()
        defer { state.unlock() }
        while remoteId == 0 {
            if ended { throw failure ?? AdbError("The other phone refused the request.") }
            if !state.wait(until: deadline) { throw AdbError("The other phone did not answer in time.") }
        }
    }

    /// Up to `limit` bytes, or nil at the end of the stream. Waits for as long
    /// as it takes without a deadline.
    public func read(_ limit: Int, until deadline: Date? = nil) throws -> [UInt8]? {
        state.lock()
        while chunks.isEmpty {
            if ended {
                let error = failure
                state.unlock()
                if let error = error { throw error }
                return nil
            }
            guard let deadline = deadline else {
                state.wait()
                continue
            }
            if !state.wait(until: deadline) {
                state.unlock()
                throw AdbError("The other phone did not answer in time.")
            }
        }
        let chunk = chunks[0]
        let count = min(limit, chunk.count - position)
        let data = position == 0 && count == chunk.count ? chunk : Array(chunk[position..<(position + count)])
        position += count
        if position == chunk.count {
            chunks.removeFirst()
            position = 0
        }
        buffered -= count
        var acks = 0
        if heldAcks > 0 && buffered <= Self.maxBuffered && !ended {
            acks = heldAcks
            heldAcks = 0
        }
        state.unlock()
        try acknowledge(acks)
        return data
    }

    public func readExact(_ count: Int) throws -> [UInt8] {
        var data: [UInt8] = []
        data.reserveCapacity(count)
        while data.count < count {
            guard let part = try read(count - data.count) else {
                throw AdbError("The other phone closed the stream.")
            }
            data += part
        }
        return data
    }

    func readAll(timeout: TimeInterval) throws -> [UInt8] {
        let deadline = Date(timeIntervalSinceNow: timeout)
        var data: [UInt8] = []
        while let part = try read(64 * 1024, until: deadline) { data += part }
        return data
    }

    public func write(_ data: [UInt8]) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        var offset = 0
        while offset < data.count {
            guard let connection = connection else { throw AdbError("Not connected.") }
            let count = min(connection.maxPayload, data.count - offset)
            state.lock()
            acknowledged = false
            let isOver = ended
            state.unlock()
            if isOver { throw AdbError("The other phone closed the stream.") }
            try connection.send(AdbPacket(
                command: AdbCommand.wrte,
                arg0: localId,
                arg1: remoteId,
                payload: Array(data[offset..<(offset + count)])
            ))
            let deadline = Date(timeIntervalSinceNow: Self.writeTimeout)
            state.lock()
            defer { state.unlock() }
            while !acknowledged {
                if ended { throw failure ?? AdbError("The other phone closed the stream.") }
                if !state.wait(until: deadline) { throw AdbError("The other phone stopped answering.") }
            }
            offset += count
        }
    }

    public func close() {
        state.lock()
        let tell = !ended
        let remote = remoteId
        ended = true
        state.broadcast()
        state.unlock()
        connection?.remove(localId)
        if tell { try? connection?.send(AdbPacket(command: AdbCommand.clse, arg0: localId, arg1: remote)) }
    }
}
