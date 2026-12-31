import SwiftUI

struct SettingsView: View {
    @AppStorage(RelayMethod.key) private var relayMethod = RelayMethod.storeFirst
    @AppStorage(TransferLog.detailedKey) private var detailedLogs = false
    @AppStorage(BackgroundKeeper.key) private var keepsRunning = true
    @State private var hasLog = false
    @Environment(TransferCenter.self) private var transfers

    var body: some View {
        Form {
            Section {
                Picker("Copying Between Servers", selection: $relayMethod) {
                    ForEach(RelayMethod.allCases) { method in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(method.title)
                            Text(method.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(method)
                        .accessibilityIdentifier(method.rawValue)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: {
                Text("Copying Between Servers")
            } footer: {
                Text("Changes apply from the next file. Files that don't fit on this device always use Both at Once.")
            }

            Section {
                Toggle("Keep Running in Background", isOn: $keepsRunning)
                    .accessibilityIdentifier("keepsRunning")
            } header: {
                Text("Server Transfers")
            } footer: {
                Text("Plays silent audio while files are copied to or from a server, so iOS doesn't pause the app when you leave it or lock the screen. Uses more battery during transfers. Your music keeps playing.")
            }

            Section {
                Toggle("Detailed Logs", isOn: $detailedLogs)
                    .accessibilityIdentifier("detailedLogs")
                if hasLog {
                    ShareLink(item: TransferLog.url) { Label("Send Log…", systemImage: "square.and.arrow.up") }
                        .accessibilityIdentifier("sendLog")
                    Button("Delete Log", systemImage: "trash", role: .destructive) {
                        TransferLog.clear()
                        hasLog = false
                    }
                    .accessibilityIdentifier("deleteLog")
                }
            } header: {
                Text("Logs")
            } footer: {
                Text("If transfers are slow or fail, turn this on, try again, then send the log. It has speeds, timings and connection details, but no file names, server names, addresses or passwords. It stays on this device unless you send it.")
            }
        }
        .onChange(of: keepsRunning) { transfers.keepRunningChanged() }
        .onChange(of: detailedLogs) {
            TransferLog.add("Detailed logs \(detailedLogs ? "on. \(TransferLog.system)" : "off")")
            TransferLog.watchNetwork()
            hasLog = true
        }
        .task(id: transfers.revision) { hasLog = TransferLog.exists }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
    }
}
