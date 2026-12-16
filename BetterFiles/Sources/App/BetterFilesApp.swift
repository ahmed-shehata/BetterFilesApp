import SwiftUI

@main
struct BetterFilesApp: App {
    @State private var locations = LocationStore()
    @State private var transfers = TransferCenter()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(locations)
                .environment(transfers)
                #if DEBUG
                .task { await SelfTest.runIfRequested(appFolder: locations.appFolder) }
                #endif
        }
    }
}
