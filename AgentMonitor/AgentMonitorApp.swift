import SwiftUI

@main
struct AgentMonitorApp: App {
    @StateObject private var store = MonitorStore()

    var body: some Scene {
        WindowGroup("Agent Monitor") {
            ContentView(store: store)
                .frame(minWidth: 1100, minHeight: 680)
        }
        .windowStyle(.titleBar)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Import NDJSON Trace…") {
                    store.importJSONLFile()
                }
                .keyboardShortcut("o", modifiers: [.command])

                Button("Export Events as NDJSON…") {
                    store.exportJSONLFile()
                }
                .keyboardShortcut("s", modifiers: [.command])
            }
            CommandMenu("Monitor") {
                Button(store.isConnected ? "Stop Monitoring" : "Connect Live") {
                    if store.isConnected {
                        store.stopMonitoring()
                    } else {
                        store.startMonitoring()
                    }
                }
                .keyboardShortcut("r", modifiers: [.command])

                Button("Load Demo Hierarchy") {
                    store.loadDemoHierarchy()
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])

                Button("Clear Logs") {
                    store.clearLogs()
                }
                .keyboardShortcut("k", modifiers: [.command])

                Divider()

                Toggle("Show Event Console", isOn: $store.showEventConsole)
                Toggle("Show Inspector", isOn: $store.showInspector)
            }
        }

        Settings {
            SettingsView(store: store)
        }
    }
}
