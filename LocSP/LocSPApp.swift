import SwiftUI

@main
struct LocSPApp: App {
    init() {
        locsp_init_tls()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}