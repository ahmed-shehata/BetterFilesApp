import SwiftUI

struct SettingsView: View {
    @AppStorage(RelayMethod.key) private var relayMethod = RelayMethod.storeFirst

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
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
    }
}
