import SwiftUI

struct SettingsView: View {
    @AppStorage(RelayMethod.key) private var relayMethod = RelayMethod.storeFirst
    @AppStorage(TransferLog.detailedKey) private var detailedLogs = false
    @State private var keepRunning = KeepRunningMethod.current
    @State private var location = LocationUse()
    @State private var permission = LocationUse.Permission.notAsked
    @Environment(\.openURL) private var openURL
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
                Picker("Keep Running in Background", selection: $keepRunning) {
                    ForEach(KeepRunningMethod.allCases) { method in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(method.title)
                            Text(method.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(method)
                        .accessibilityIdentifier("keepRunning-\(method.rawValue)")
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                if keepRunning == .location, permission == .denied || permission == .approximate {
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    } label: {
                        Label(permission == .denied ? "Allow Location in iOS Settings" : "Turn On Precise Location in iOS Settings",
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                    .accessibilityIdentifier("allowLocation")
                }
            } header: {
                Text("Keep Running in Background")
            } footer: {
                Text(keepRunning == .location && permission != .allowed
                     ? "Until location is allowed, silent audio is used instead."
                     : "For files copied to or from a server, when you leave the app or lock the screen. Uses more battery during transfers.")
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
        .onChange(of: keepRunning) {
            UserDefaults.standard.set(keepRunning.rawValue, forKey: KeepRunningMethod.key)
            if keepRunning == .location, location.permission == .notAsked { location.askPermission() }
            transfers.keepRunningChanged()
        }
        .onAppear {
            permission = location.permission
            location.onPermission = {
                let new = location.permission
                guard new != permission else { return }
                permission = new
                // A running transfer can use it right away.
                if keepRunning == .location { transfers.keepRunningChanged() }
            }
        }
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
