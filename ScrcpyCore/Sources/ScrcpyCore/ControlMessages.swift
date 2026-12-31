import Foundation

public enum TouchAction: UInt8 {
    case down = 0, up = 1, move = 2
}

public enum AndroidKey: UInt32 {
    case home = 3, back = 4, volumeUp = 24, volumeDown = 25, power = 26, enter = 66, delete = 67, appSwitch = 187
}

/// Messages for scrcpy-server v5.2, as in ControlMessageReader.java.
public enum ControlMessages {
    static let typeTouch: UInt8 = 2
    static let typeDisplayPower: UInt8 = 10
    static let maxTextBytes = 300
    static let maxClipboardBytes = 256 * 1024 - 14

    static func key(_ key: AndroidKey, down: Bool) -> [UInt8] {
        var data: [UInt8] = [0, down ? 0 : 1]
        data.appendBE32(key.rawValue)
        data.appendBE32(0) // repeat
        data.appendBE32(0) // meta state
        return data
    }

    public static func press(_ key: AndroidKey) -> [[UInt8]] {
        [Self.key(key, down: true), Self.key(key, down: false)]
    }

    /// The server can only type characters found on a plain keyboard; others
    /// have to go through `clipboard(_:paste:)`.
    public static func canType(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { (0x20...0x7E).contains($0.value) }
    }

    public static func text(_ text: String) -> [[UInt8]] {
        let bytes = Array(text.utf8)
        return stride(from: 0, to: bytes.count, by: maxTextBytes).map { start in
            let part = bytes[start..<min(start + maxTextBytes, bytes.count)]
            var data: [UInt8] = [1]
            data.appendBE32(UInt32(part.count))
            return data + part
        }
    }

    static func touch(_ action: TouchAction, pointer: UInt64, x: Int, y: Int, width: Int, height: Int) -> [UInt8] {
        var data: [UInt8] = [typeTouch, action.rawValue]
        data.reserveCapacity(32)
        data.appendBE64(pointer)
        data.appendBE32(UInt32(bitPattern: Int32(x)))
        data.appendBE32(UInt32(bitPattern: Int32(y)))
        data.appendBE16(UInt16(clamping: width))
        data.appendBE16(UInt16(clamping: height))
        data.appendBE16(action == .up ? 0 : 0xFFFF) // pressure
        data.appendBE32(0) // action button
        data.appendBE32(0) // buttons
        return data
    }

    public static func clipboard(_ text: String, sequence: UInt64, paste: Bool) -> [UInt8] {
        var end = text.utf8.count
        let bytes = Array(text.utf8)
        if end > maxClipboardBytes {
            end = maxClipboardBytes
            while end > 0 && bytes[end] & 0xC0 == 0x80 { end -= 1 } // whole characters only
        }
        var data: [UInt8] = [9]
        data.appendBE64(sequence)
        data.append(paste ? 1 : 0)
        data.appendBE32(UInt32(end))
        return data + bytes[0..<end]
    }

    public static func displayPower(on: Bool) -> [UInt8] { [typeDisplayPower, on ? 1 : 0] }
    public static let notifications: [UInt8] = [5]
    public static let rotate: [UInt8] = [11]
    public static let resetVideo: [UInt8] = [17]
}

/// FIFO that keeps touch latency bounded: a new move replaces the waiting move
/// of the same finger, and waiting touches leave in one write. Nothing else is
/// dropped or reordered.
final class ControlQueue {
    private let state = NSCondition()
    private var pending: [[UInt8]] = []
    private var closed = false
    private static let maxJoined = 2048

    func offer(_ message: [UInt8]) {
        state.lock()
        defer { state.unlock() }
        if closed { return }
        if Self.isMove(message), let index = waitingMove(message[2..<10]) {
            pending[index] = message
        } else {
            pending.append(message)
        }
        state.signal()
    }

    private func waitingMove(_ pointer: ArraySlice<UInt8>) -> Int? {
        for index in pending.indices.reversed() {
            guard Self.isMove(pending[index]) else { return nil }
            if pending[index][2..<10] == pointer { return index }
        }
        return nil
    }

    /// Waits for the next write; nil once closed.
    func take() -> [UInt8]? {
        state.lock()
        defer { state.unlock() }
        while pending.isEmpty && !closed { state.wait() }
        if closed { return nil }
        var data = pending.removeFirst()
        guard Self.isTouch(data) else { return data }
        while let next = pending.first, Self.isTouch(next), data.count < Self.maxJoined {
            data += next
            pending.removeFirst()
        }
        return data
    }

    func close() {
        state.lock()
        closed = true
        pending.removeAll()
        state.broadcast()
        state.unlock()
    }

    private static func isTouch(_ message: [UInt8]) -> Bool {
        message.count >= 10 && message[0] == ControlMessages.typeTouch
    }

    private static func isMove(_ message: [UInt8]) -> Bool {
        isTouch(message) && message[1] == TouchAction.move.rawValue
    }
}
