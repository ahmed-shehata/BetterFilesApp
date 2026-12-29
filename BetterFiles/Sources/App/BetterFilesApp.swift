import SwiftUI

@main
struct BetterFilesApp: App {
    @State private var locations = LocationStore()
    @State private var servers = RemoteServerStore()
    @State private var transfers = TransferCenter()

    init() {
        TemporaryDownload.removeLeftovers()
        #if DEBUG
        // Read debug launch flags now: UI test runners relaunch without them.
        _ = FileHasher.debugChunkDelay
        DemoLocations.installIfRequested(into: locations)
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(locations)
                .environment(servers)
                .environment(transfers)
                .onAppear {
                    TransferLog.watchNetwork()
                    transfers.onMove = { [servers, locations] job in
                        servers.filesMoved(job)
                        locations.filesMoved(job)
                    }
                }
                #if DEBUG
                .task { await SelfTest.runIfRequested(appFolder: locations.appFolder) }
                #endif
        }
    }
}
