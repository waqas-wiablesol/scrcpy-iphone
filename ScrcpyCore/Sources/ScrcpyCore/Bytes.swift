import Foundation

public struct AdbError: LocalizedError, Equatable {
    public let message: String
    /// iOS reports this while it asks the user about Local Network access.
    public let isUnreachable: Bool

    public init(_ message: String, isUnreachable: Bool = false) {
        self.message = message
        self.isUnreachable = isUnreachable
    }

    public var errorDescription: String? { message }
}

extension Array where Element == UInt8 {
    mutating func appendLE32(_ value: UInt32) {
        for shift in stride(from: 0, to: 32, by: 8) { append(UInt8(truncatingIfNeeded: value >> UInt32(shift))) }
    }

    mutating func appendBE16(_ value: UInt16) {
        append(UInt8(truncatingIfNeeded: value >> 8))
        append(UInt8(truncatingIfNeeded: value))
    }

    mutating func appendBE32(_ value: UInt32) {
        for shift in stride(from: 24, through: 0, by: -8) { append(UInt8(truncatingIfNeeded: value >> UInt32(shift))) }
    }

    mutating func appendBE64(_ value: UInt64) {
        for shift in stride(from: 56, through: 0, by: -8) { append(UInt8(truncatingIfNeeded: value >> UInt64(shift))) }
    }

    func le32(_ offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for i in 0..<4 { value |= UInt32(self[offset + i]) << UInt32(8 * i) }
        return value
    }

    func be32(_ offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for i in 0..<4 { value = value << 8 | UInt32(self[offset + i]) }
        return value
    }

    func be64(_ offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 { value = value << 8 | UInt64(self[offset + i]) }
        return value
    }
}

func hex8(_ value: UInt32) -> String {
    let digits = String(value, radix: 16)
    return String(repeating: "0", count: 8 - digits.count) + digits
}

/// Time that keeps counting at the same rate whatever happens to the clock.
public func monotonicSeconds() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

/// Runs [body] on a thread of its own, for work that blocks.
func startThread(_ name: String, _ body: @escaping () -> Void) {
    let thread = Thread { body() }
    thread.name = name
    thread.qualityOfService = .userInteractive
    thread.start()
}
