import SwiftUI

struct SettingsView: View {
    @ObservedObject var store: MonitorStore

    var body: some View {
        Form {
            Section("OpenCode Server") {
                TextField("Server URL", text: $store.opencodeURL)
                    .textFieldStyle(.roundedBorder)
                TextField("Basic Auth Username", text: $store.opencodeUsername)
                    .textFieldStyle(.roundedBorder)
                SecureField("Basic Auth Password (optional)", text: $store.opencodePassword)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Text("Poll Interval")
                    Spacer()
                    TextField("1.2", value: $store.pollInterval, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 80)
                    Text("sec")
                        .foregroundStyle(.secondary)
                }
            }

            Section("Optional Local Log Directory") {
                TextField("Default: ~/.local/share/opencode/log", text: $store.customOpenCodeLogDir)
                    .textFieldStyle(.roundedBorder)
                Text("Only structured agent and subagent lifecycle entries are parsed; raw server.log lines are hidden.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .padding(8)
    }
}
