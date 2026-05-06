import SwiftUI

@main
struct SocketPortManagerApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        MenuBarExtra("Ports", systemImage: "network") {
            ContentView()
                .environmentObject(model)
                .frame(width: 720, height: 520)
        }
        .menuBarExtraStyle(.window)
    }
}
