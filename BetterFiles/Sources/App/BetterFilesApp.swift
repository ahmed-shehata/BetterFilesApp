import SwiftUI

@main
struct BetterFilesApp: App {
    @State private var locations = LocationStore()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(locations)
        }
    }
}
