import Foundation
#if canImport(Darwin)
import Darwin
private let streamSocket = SOCK_STREAM
#else
import Glibc
private let streamSocket = Int32(SOCK_STREAM.rawValue)
#endif

// The class below has methods with the same names as these system calls.
private func sysClose(_ fd: Int32) { _ = close(fd) }
private func sysConnect(_ fd: Int32, _ address: UnsafePointer<sockaddr>, _ length: socklen_t) -> Int32 {
    connect(fd, address, length)
}
private func sysShutdown(_ fd: Int32) { _ = shutdown(fd, Int32(SHUT_RDWR)) }

/// A blocking TCP connection. `close()` may be called from any thread and
/// ends blocked reads and writes.
public final class TCPSocket {
    private let fd: Int32
    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private var closed = false

    init(fd: Int32) {
        self.fd = fd
        setOption(Int32(IPPROTO_TCP), TCP_NODELAY, 1)
        #if canImport(Darwin)
        setOption(SOL_SOCKET, SO_NOSIGPIPE, 1)
        #endif
    }

    // Only here is the number certain not to be in use by another thread.
    deinit { sysClose(fd) }

    /// `realtime` asks Wi-Fi to send this connection's data ahead of bulk traffic.
    public static func connect(
        host: String,
        port: Int,
        timeout: TimeInterval = 8,
        realtime: Bool = false
    ) throws -> TCPSocket {
        guard (1...65535).contains(port) else { throw AdbError("The port must be between 1 and 65535.") }
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = streamSocket
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &list) == 0, let first = list else {
            throw AdbError("Could not find \(host). Check the address.")
        }
        defer { freeaddrinfo(list) }

        var lastError: Int32 = 0
        var next: UnsafeMutablePointer<addrinfo>? = first
        while let info = next {
            next = info.pointee.ai_next
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd < 0 { lastError = errno; continue }
            let result = TCPSocket(fd: fd)
            if realtime { result.markRealtime(ipv6: info.pointee.ai_family == AF_INET6) }
            lastError = connectWithTimeout(fd, info.pointee.ai_addr, info.pointee.ai_addrlen, timeout)
            if lastError == 0 { return result }
        }
        throw AdbError(
            connectMessage(host: host, port: port, code: lastError),
            isUnreachable: [EHOSTUNREACH, ENETUNREACH, EPERM].contains(lastError)
        )
    }

    private static func connectWithTimeout(
        _ fd: Int32,
        _ address: UnsafePointer<sockaddr>,
        _ length: socklen_t,
        _ timeout: TimeInterval
    ) -> Int32 {
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        defer { _ = fcntl(fd, F_SETFL, flags) }
        if sysConnect(fd, address, length) == 0 { return 0 }
        if errno != EINPROGRESS { return errno }

        let deadline = monotonicSeconds() + timeout
        while true {
            let left = deadline - monotonicSeconds()
            if left <= 0 { return ETIMEDOUT }
            var item = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&item, 1, Int32(left * 1000) + 1)
            if ready < 0 && errno == EINTR { continue }
            if ready < 0 { return errno }
            if ready == 0 { return ETIMEDOUT }
            var code: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            if getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &size) != 0 { return errno }
            return code
        }
    }

    private static func connectMessage(host: String, port: Int, code: Int32) -> String {
        switch code {
        case ECONNREFUSED:
            return "\(host) answered, but wireless ADB is not on at port \(port)."
        case ETIMEDOUT:
            return "\(host) did not answer. Check that both phones are on the same Wi-Fi."
        case EHOSTUNREACH, ENETUNREACH, EPERM:
            return "\(host) cannot be reached. Check that both phones are on the same Wi-Fi and that "
                + "Local Network is allowed for this app in Settings > Privacy & Security."
        default:
            return "Could not connect to \(host):\(port) (\(String(cString: strerror(code))))."
        }
    }

    private func setOption(_ level: Int32, _ name: Int32, _ value: Int32) {
        var number = value
        _ = setsockopt(fd, level, name, &number, socklen_t(MemoryLayout<Int32>.size))
    }

    private func markRealtime(ipv6: Bool) {
        #if canImport(Darwin)
        setOption(SOL_SOCKET, SO_NET_SERVICE_TYPE, NET_SERVICE_TYPE_VO)
        #endif
        if !ipv6 { setOption(Int32(IPPROTO_IP), IP_TOS, 0xB8) }
    }

    /// 0 waits for as long as it takes.
    func setReadTimeout(_ seconds: TimeInterval) {
        var value = timeval()
        value.tv_sec = numericCast(Int(seconds))
        value.tv_usec = numericCast(Int((seconds - seconds.rounded(.down)) * 1_000_000))
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
    }

    private var isClosed: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return closed
    }

    public func readExact(_ count: Int) throws -> [UInt8] {
        guard count > 0 else { return [] }
        var failure: AdbError?
        let data = [UInt8](unsafeUninitializedCapacity: count) { buffer, filled in
            filled = 0
            while filled < count {
                if isClosed { failure = AdbError("The connection was closed."); return }
                let n = recv(fd, buffer.baseAddress! + filled, count - filled, 0)
                if n > 0 {
                    filled += n
                } else if n == 0 {
                    failure = AdbError("The other phone closed the connection.")
                    return
                } else if errno == EINTR {
                    continue
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    failure = AdbError("The other phone stopped answering.")
                    return
                } else {
                    failure = AdbError("The connection was lost (\(String(cString: strerror(errno)))).")
                    return
                }
            }
        }
        if let failure = failure { throw failure }
        return data
    }

    public func write(_ data: [UInt8]) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        #if canImport(Darwin)
        let flags: Int32 = 0
        #else
        let flags = Int32(MSG_NOSIGNAL.rawValue)
        #endif
        try data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                if isClosed { throw AdbError("The connection was closed.") }
                let n = send(fd, raw.baseAddress! + sent, raw.count - sent, flags)
                if n > 0 {
                    sent += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw AdbError("The connection was lost (\(String(cString: strerror(errno)))).")
                }
            }
        }
    }

    public func close() {
        stateLock.lock()
        let first = !closed
        closed = true
        stateLock.unlock()
        if first { sysShutdown(fd) }
    }
}
