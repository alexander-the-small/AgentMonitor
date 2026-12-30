# Agent Monitor

**Native macOS app** that visualizes live OpenCode agent / subagent hierarchies in real time.

Built entirely with Apple frameworks (SwiftUI + AppKit + Foundation).  
No Python, no Electron, no third-party packages.

![macOS](https://img.shields.io/badge/macOS-13%2B-blue)
![Swift](https://img.shields.io/badge/Swift-5.9%2B-orange)
![Xcode](https://img.shields.io/badge/Xcode-15%2B-blue)
![License](https://img.shields.io/badge/license-MIT-green)

---

## What it does

Agent Monitor connects to a running [OpenCode](https://github.com/sst/opencode) instance and shows:

- **Live hierarchy** of agents and their subagents (tree view)
- **Node-link graph** of the same hierarchy (Canvas-based)
- Real-time status (running / idle / completed / error)
- Token traffic, prompts, activity timeline
- Event console with structured logs
- Inspector panel for the selected agent

It also tails local OpenCode log files and can import/export NDJSON event traces.

---

## Requirements

- macOS 13 Ventura or later
- Xcode 15 or later
- A running OpenCode server (default `http://127.0.0.1:4096`)

---

## Quick Start

1. Clone this repository
2. Open `AgentMonitor.xcodeproj` in Xcode
3. Select **My Mac** as the run destination
4. Press **⌘R**

That’s it.

---

## Features

| Feature | Description |
|---------|-------------|
| **Live monitoring** | Connects to OpenCode via REST polling + SSE stream |
| **Hierarchy view** | Expandable outline of agents → subagents |
| **Graph view** | Native SwiftUI Canvas node-link diagram |
| **Event console** | Structured event feed with filtering |
| **Inspector** | Details, activity, prompts for selected node |
| **Import / Export** | NDJSON traces (compatible with common event printers) |
| **Keychain** | Optional secure storage of Basic Auth password |
| **Demo mode** | Load a sample hierarchy without a live server |

### Keyboard shortcuts

| Shortcut | Action |
|----------|--------|
| `⌘R` | Connect / Stop monitoring |
| `⌘O` | Import NDJSON trace |
| `⌘S` | Export events as NDJSON |
| `⌘K` | Clear logs |
| `⇧⌘D` | Load demo hierarchy |
| `⌘,` | Open Settings |

---

## How it connects (100% native)

- **OpenCode REST** – Polls sessions / active agents
- **OpenCode SSE** – Streams `GET /event` (with fallbacks to `/global/event` and `/api/event`)
- **HTTP Basic Auth** – Optional, password can be stored in Keychain
- **Local logs** – Tails structured lines from `~/.local/share/opencode/log` (and custom path)

All networking uses `URLSession`. No external dependencies.

---

## Settings

Open **Settings…** (`⌘,`) to configure:

- OpenCode server URL (default `http://127.0.0.1:4096`)
- Basic Auth username / password
- Poll interval
- Custom log directory

---

## Project Structure

```
AgentMonitor/
├── AgentMonitorApp.swift      # App entry + menu commands
├── ContentView.swift          # Main UI (sidebar + hierarchy/graph + console + inspector)
├── MonitorStore.swift         # Core state, networking, event ingestion
├── EventSources.swift         # SSE / log parsers and network helpers
├── Models.swift               # AgentNode, EventRecord, themes, enums
├── LaunchGraphView.swift      # Canvas-based node-link graph
├── SettingsView.swift         # Preferences form
├── Info.plist
├── AgentMonitor.entitlements
└── Assets.xcassets/
```

---

## Architecture notes

- **MonitorStore** is the single source of truth (`@MainActor ObservableObject`)
- Events are normalized into `AgentNode` trees
- Noise (model listing, LSP, file watcher, etc.) is filtered out
- Supports multi-directory OpenCode workspaces
- Graph layout is a simple depth-first positioning with bezier edges

---

## Building for distribution

1. In Xcode: **Product → Archive**
2. Distribute as Developer ID or App Store (requires signing)
3. Or just share the `.app` from the build products folder

The app requests **network client** entitlement and disables App Sandbox so it can talk to localhost and read log files.

---

## Screenshots

### Hierarchy View
![Hierarchy View](docs/screenshots/hierarchy.png)

### Graph View
![Graph View](docs/screenshots/graph.png)


---

## Contributing

Pull requests are welcome. Useful areas:

- Better graph layout algorithms
- Support for additional event sources
- Filtering / search improvements
- Dark mode polish
- Unit tests for the parsers

---

## License

MIT License – feel free to use, modify, and distribute.

---

**Made for people who run agents and want to actually see what they’re doing.**
