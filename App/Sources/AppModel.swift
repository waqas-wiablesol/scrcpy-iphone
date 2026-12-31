import ScrcpyCore
import SwiftUI

/// The saved phones, and the way into a stream.
@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var devices: [SavedDevice] = []
    @Published var message: String?

    private static let storageKey = "devices"

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let saved = try? JSONDecoder().decode([SavedDevice].self, from: data) {
            devices = saved
        }
    }

    func save(_ device: SavedDevice) {
        devices.removeAll { $0.id == device.id }
        devices.append(device)
        store()
    }

    func remove(_ device: SavedDevice) {
        devices.removeAll { $0.id == device.id }
        store()
    }

    private func store() {
        devices.sort { ($0.lastUsed, $1.title) > ($1.lastUsed, $0.title) }
        UserDefaults.standard.set(try? JSONEncoder().encode(devices), forKey: Self.storageKey)
    }

    func connect(_ device: SavedDevice) {
        guard let top = Self.topViewController(), !(top is StreamViewController) else { return }
        do {
            let controller = StreamController(device: device, key: try PhoneKey.load(), files: try Self.serverFiles())
            controller.onFirstPicture = { [weak self] in
                guard let self = self, var saved = self.devices.first(where: { $0.id == device.id }) else { return }
                saved.lastUsed = Date()
                self.save(saved)
            }
            let screen = StreamViewController(controller: controller)
            screen.modalPresentationStyle = .fullScreen
            top.present(screen, animated: true)
        } catch {
            message = error.localizedDescription
        }
    }

    /// "-connect 192.168.1.5:5555" opens a stream at once, for automatic tests.
    func connectFromLaunchArguments() {
        guard let target = UserDefaults.standard.string(forKey: "connect") else { return }
        let parts = target.split(separator: ":")
        guard parts.count == 2, let port = Int(parts[1]) else { return }
        let device = SavedDevice(name: "Test phone", host: String(parts[0]), port: port)
        Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            connect(device)
        }
    }

    private static func serverFiles() throws -> ServerFiles {
        guard let server = file("scrcpy-server") else { throw AdbError("The app is incomplete. Install it again.") }
        return ServerFiles(
            server: server,
            rootAudioServer: file("scrcpy-server-rootaudio"),
            directHelper: file("scrcpy-direct")
        )
    }

    private static func file(_ name: String) -> [UInt8]? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "jar"),
              let data = try? Data(contentsOf: url)
        else { return nil }
        return [UInt8](data)
    }

    private static func topViewController() -> UIViewController? {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap { $0.windows }
        var top = (windows.first { $0.isKeyWindow } ?? windows.first)?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}
