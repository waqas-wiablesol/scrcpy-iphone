import Foundation

/// Reaches scrcpy-server over plain TCP instead of through ADB, which would
/// make pictures and touches wait for a reply on every packet. A small helper
/// on the target (source in direct/) passes the sockets on. It only accepts
/// whoever knows the random token it reports over ADB.
final class DirectLink {
    private let host: String
    private let port: Int
    private let token: [UInt8]
    /// The helper runs for as long as this stays open.
    let shell: AdbStream

    private static let startTimeout: TimeInterval = 5
    private static let connectTimeout: TimeInterval = 1.5
    private static let replyTimeout: TimeInterval = 3

    private init(host: String, port: Int, token: [UInt8], shell: AdbStream) {
        self.host = host
        self.port = port
        self.token = token
        self.shell = shell
    }

    /// Nil if it cannot be used, for example because a firewall blocks the port.
    static func start(_ connection: AdbConnection, helper: [UInt8], id: UInt32) -> DirectLink? {
        let path = ScrcpyProtocol.directPath(id)
        guard (try? connection.push(helper, to: path)) != nil,
              let shell = try? connection.open("shell:" + ScrcpyProtocol.directCommand(path: path))
        else { return nil }
        if let (port, token) = readGreeting(shell) {
            let link = DirectLink(host: connection.host, port: port, token: token, shell: shell)
            // Proves that the port is reachable before anything relies on it.
            if let test = try? link.open("") {
                test.close()
                return link
            }
        }
        shell.close()
        return nil
    }

    private static func readGreeting(_ shell: AdbStream) -> (Int, [UInt8])? {
        let deadline = Date(timeIntervalSinceNow: startTimeout)
        var text = ""
        while text.utf8.count < 4096, let part = try? shell.read(256, until: deadline) {
            text += String(decoding: part, as: UTF8.self)
            if let greeting = parseGreeting(text) { return greeting }
        }
        return nil
    }

    /// "DIRECT port token", once the whole line has arrived.
    static func parseGreeting(_ text: String) -> (Int, [UInt8])? {
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline })
        lines.removeLast() // incomplete
        for line in lines {
            let words = line.split(separator: " ")
            guard words.count == 3, words[0] == "DIRECT", let port = Int(words[1]), (1...65535).contains(port),
                  words[2].utf8.count == 64
            else { continue }
            let digits = Array(words[2])
            let token = stride(from: 0, to: 64, by: 2).compactMap { UInt8(String(digits[$0...($0 + 1)]), radix: 16) }
            if token.count == 32 { return (port, token) }
        }
        return nil
    }

    static func hello(token: [UInt8], socketName: String) -> [UInt8] {
        let name = Array(socketName.utf8)
        return token + [UInt8(name.count)] + name
    }

    /// Throws if the server does not listen on that socket (yet).
    func open(_ socketName: String) throws -> TCPSocket {
        let socket = try TCPSocket.connect(host: host, port: port, timeout: Self.connectTimeout, realtime: true)
        socket.setReadTimeout(Self.replyTimeout)
        do {
            try socket.write(Self.hello(token: token, socketName: socketName))
            guard try socket.readExact(1)[0] == 1 else { throw AdbError("The server is not ready.") }
        } catch {
            socket.close()
            throw error
        }
        socket.setReadTimeout(0)
        return socket
    }
}
