import SwiftUI

@main
struct ScrcpyApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environmentObject(model)
                .onAppear { model.connectFromLaunchArguments() }
        }
    }
}
