import Foundation

enum AdbCommand {
    static let sync: UInt32 = 0x434e_5953
    static let cnxn: UInt32 = 0x4e58_4e43
    static let open: UInt32 = 0x4e45_504f
    static let okay: UInt32 = 0x5941_4b4f
    static let clse: UInt32 = 0x4553_4c43
    static let wrte: UInt32 = 0x4554_5257
    static let auth: UInt32 = 0x4854_5541
    static let stls: UInt32 = 0x534c_5453

    static let version: UInt32 = 0x0100_0001
    static let authToken: UInt32 = 1
    static let authSignature: UInt32 = 2
    static let authPublicKey: UInt32 = 3
    static let maxPayload = 256 * 1024
    static let headerSize = 24
}

struct AdbPacket: Equatable {
    var command: UInt32
    var arg0: UInt32
    var arg1: UInt32
    var payload: [UInt8] = []

    func encoded() -> [UInt8] {
        var data: [UInt8] = []
        data.reserveCapacity(AdbCommand.headerSize + payload.count)
        data.appendLE32(command)
        data.appendLE32(arg0)
        data.appendLE32(arg1)
        data.appendLE32(UInt32(payload.count))
        data.appendLE32(payload.reduce(UInt32(0)) { $0 &+ UInt32($1) })
        data.appendLE32(~command)
        data += payload
        return data
    }

    static func read(from socket: TCPSocket) throws -> AdbPacket {
        let header = try socket.readExact(AdbCommand.headerSize)
        let command = header.le32(0)
        guard header.le32(20) == ~command else { throw AdbError("The other device did not answer like ADB.") }
        let length = Int(header.le32(12))
        guard length <= AdbCommand.maxPayload * 2 else { throw AdbError("Invalid ADB packet length: \(length)") }
        return AdbPacket(
            command: command,
            arg0: header.le32(4),
            arg1: header.le32(8),
            payload: try socket.readExact(length)
        )
    }
}
