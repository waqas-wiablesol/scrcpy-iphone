import Foundation

public struct StreamSettings: Codable, Equatable {
    public var maxSize = 1280
    public var bitrateMbps = 4
    /// 0 leaves the target's own rate.
    public var maxFps = 0
    public var audio = true

    public init(maxSize: Int = 1280, bitrateMbps: Int = 4, maxFps: Int = 0, audio: Bool = true) {
        self.maxSize = maxSize
        self.bitrateMbps = bitrateMbps
        self.maxFps = maxFps
        self.audio = audio
    }

    public static let sizeRange = 320...4096
    public static let bitrateRange = 1...100
    public static let fpsChoices = [0, 30, 60, 90, 120]

    public var sanitized: StreamSettings {
        var copy = self
        copy.maxSize = min(max(maxSize, Self.sizeRange.lowerBound), Self.sizeRange.upperBound)
        copy.bitrateMbps = min(max(bitrateMbps, Self.bitrateRange.lowerBound), Self.bitrateRange.upperBound)
        copy.maxFps = min(max(maxFps, 0), 240)
        return copy
    }

    public var summary: String {
        "\(maxSize) px, \(bitrateMbps) Mbps, " + (maxFps > 0 ? "\(maxFps) FPS" : "no FPS limit")
            + (audio ? ", sound on" : ", sound off")
    }
}

public struct SavedDevice: Codable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var host: String
    public var port: Int
    public var settings: StreamSettings
    public var lastUsed: Date

    public init(
        id: String = UUID().uuidString,
        name: String = "",
        host: String = "",
        port: Int = 5555,
        settings: StreamSettings = StreamSettings(),
        lastUsed: Date = .distantPast
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.settings = settings
        self.lastUsed = lastUsed
    }

    public var title: String { name.isEmpty ? host : name }

    public static func cleanHost(_ input: String) -> String {
        input.trimmingCharacters(in: CharacterSet(charactersIn: "[] \t\r\n"))
    }

    public static func isValidHost(_ input: String) -> Bool {
        let host = cleanHost(input)
        return !host.isEmpty && !host.contains { $0.isWhitespace || $0 == "/" }
    }
}
