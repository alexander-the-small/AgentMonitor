import AppKit
import SwiftUI

struct ContentView: View {
    @ObservedObject var store: MonitorStore
    @State private var showLaunchHelp = true

    var body: some View {
        NavigationSplitView {
            List(selection: $store.scope) {
                Section("OpenCode") {
                    ForEach(SidebarScope.allCases) { item in
                        HStack {
                            Label(item.rawValue, systemImage: item.symbolName)
                            Spacer()
                            Text("\(badgeCount(for: item))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(item == .errors && store.errorCount > 0 ? Theme.coral : .secondary)
                        }
                        .tag(item)
                    }
                }

                Section("Summary") {
                    LabeledContent("Running") {
                        Text("\(store.runningCount)").monospacedDigit()
                    }
                    LabeledContent("Agents") {
                        Text("\(store.agentCount)").monospacedDigit()
                    }
                    LabeledContent("Subagents") {
                        Text("\(store.subagentCount)").monospacedDigit()
                    }
                    LabeledContent("Errors") {
                        Text("\(store.errorCount)").monospacedDigit()
                    }
                    Divider()
                    Toggle("Console", isOn: $store.showEventConsole)
                        .toggleStyle(.checkbox)
                    Toggle("Inspector", isOn: $store.showInspector)
                        .toggleStyle(.checkbox)
                    Toggle("Agent Hierarchy", isOn: $store.showHierarchy)
                        .toggleStyle(.checkbox)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .background(Theme.header)
            .navigationSplitViewColumnWidth(min: 196, ideal: 218, max: 260)
        } detail: {
            HSplitView {
                VStack(spacing: 0) {
                    WorkspaceHeaderBar(store: store)
                    Divider()

                    if store.displayMode == .tree {
                        if store.treeNodes.isEmpty {
                            EmptyAgentsStateView(
                                scope: store.scope,
                                isConnected: store.isConnected,
                                totalNodes: store.totalNodes,
                                onShowAll: { store.scope = .all },
                                onConnect: store.startMonitoring
                            )
                        } else {
                            List(rows(store.treeNodes), selection: $store.selectedNodeID) { row in
                                VStack(alignment: .leading, spacing: 2) {
                                    NodeRowView(node: row.node)
                                    let all = store.activity[row.node.id] ?? []
                                    // last 6 bullets; select the agent to see all of them
                                    let lines = store.selectedNodeID == row.node.id ? all : Array(all.suffix(6))
                                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                                        Text("• " + line)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .padding(.leading, 24)
                                            .textSelection(.enabled)
                                    }
                                }
                                    .padding(8)
                                    .background(RoundedRectangle(cornerRadius: 12)
                                        .fill(row.node.kind == .agent ? Theme.lavender : Theme.mint))
                                    .padding(.leading, CGFloat(row.depth) * 24)
                                    .listRowSeparator(.hidden)
                                    .tag(row.node.id)
                            }
                            .listStyle(.inset)
                            .scrollContentBackground(.hidden)
                            .id(store.scope)
                        }
                    } else {
                        LaunchGraphView(roots: store.treeNodes, selectedNodeID: $store.selectedNodeID, traffic: store.traffic,
                                        firstPromptTime: store.firstPromptTime)
                            .id(store.scope)
                    }

                    if store.showEventConsole {
                        Divider()
                        EventConsoleView(
                            title: store.selectedNode.map { "Events · \($0.name)" } ?? "Agent & Subagent Events",
                            events: store.scopedEvents(for: store.selectedNodeID),
                            totalEventCount: store.events.count,
                            onClearLogs: store.clearLogs
                        )
                        .frame(minHeight: 145, idealHeight: 190, maxHeight: 280)
                    }
                }
                .frame(minWidth: 520)
                .background(Theme.canvas)

                if store.showInspector {
                    InspectorView(store: store)
                        .id("\(store.selectedNodeID ?? "none")|\(store.scope.rawValue)")
                        .frame(minWidth: 280, idealWidth: 320, maxWidth: 420)
                }
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Picker("View Mode", selection: $store.displayMode) {
                    ForEach(DisplayMode.allCases) { mode in
                        Label(mode.rawValue, systemImage: mode.symbolName)
                            .tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 170)

                Button(action: store.importJSONLFile) {
                    Label("Import JSONL", systemImage: "square.and.arrow.down")
                }
                .help("Import OpenCode NDJSON event trace")

                Button(action: store.exportJSONLFile) {
                    Label("Export JSONL", systemImage: "square.and.arrow.up")
                }
                .help("Save captured events as NDJSON")

                Button(action: store.loadDemoHierarchy) {
                    Label("Demo", systemImage: "rectangle.stack")
                }
                .help("Load sample orchestrator and subagents")

                Button {
                    if store.isConnected {
                        store.stopMonitoring()
                    } else {
                        store.startMonitoring()
                    }
                } label: {
                    Label(store.isConnected ? "Stop" : "Connect", systemImage: store.isConnected ? "stop.fill" : "play.fill")
                }
                .help(store.isConnected ? "Stop polling OpenCode" : "Connect and poll OpenCode")
            }
        }
        .preferredColorScheme(.light)
        .tint(Theme.violet)
        .sheet(isPresented: $store.showAuthPrompt) {
            OpenCodeAuthSheet(store: store)
        }
        .sheet(isPresented: $showLaunchHelp) {
            LaunchHelpSheet {
                showLaunchHelp = false
                if !store.isConnected {
                    store.startMonitoring()
                }
            }
        }
    }

    private struct Row: Identifiable {
        let node: AgentNode
        let depth: Int
        var id: String { node.id }
    }

    // Always fully expanded, so subagents are never hidden
    private func rows(_ nodes: [AgentNode], depth: Int = 0) -> [Row] {
        nodes.flatMap { [Row(node: $0, depth: depth)] + rows($0.children, depth: depth + 1) }
    }

    private func badgeCount(for scope: SidebarScope) -> Int {
        switch scope {
        case .running: return store.runningCount
        case .all: return store.totalNodes
        case .agents: return store.agentCount
        case .subagents: return store.subagentCount
        case .errors: return store.errorCount
        }
    }
}

private struct LaunchHelpSheet: View {
    let onOK: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "terminal.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.tint)
                Text("How to launch OpenCode")
                    .font(.title2.weight(.semibold))
            }
            Text("Set up once, in Terminal:")
                .font(.headline)
            step("opencode service set port 4096", "Fixes the port this app listens to.")
            step("opencode service set password \"test1234\"", "Sets the password (user name: opencode).")
            step("opencode service restart", "Applies the two settings.")
            Text("Then, every time:")
                .font(.headline)
            step("opencode", "Run it in your project folder and type your requests there.")
            HStack {
                Spacer()
                Button("OK", action: onOK)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
        }
        .padding(24)
        .frame(width: 480)
        .background(Theme.canvas)
        .interactiveDismissDisabled()
    }

    private func step(_ command: String, _ explanation: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(command)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.lavender))
            Text(explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct EmptyAgentsStateView: View {
    let scope: SidebarScope
    let isConnected: Bool
    let totalNodes: Int
    let onShowAll: () -> Void
    let onConnect: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: scope == .running ? "bolt.slash" : "cpu")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            Text(scope == .running ? "No running agents or subagents right now" : "No agents or subagents match the current filter")
                .font(.headline)
            Text(
                isConnected
                    ? "Actively polling OpenCode /project, /session, /session/status, /children, and /message."
                    : "Click Connect to poll your running OpenCode server."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 420)

            HStack(spacing: 10) {
                if scope == .running && totalNodes > 0 {
                    Button("Show All Agents (\(totalNodes))", action: onShowAll)
                        .controlSize(.small)
                }
                if !isConnected {
                    Button("Connect to OpenCode", action: onConnect)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }
}

private struct WorkspaceHeaderBar: View {
    @ObservedObject var store: MonitorStore

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(store.scope.rawValue)
                    .font(.headline)
                HStack(spacing: 6) {
                    Text(store.connectionNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let lastSync = store.lastSyncAt, store.isConnected {
                        Text("· synced \(DateHelpers.clockFormatter.string(from: lastSync))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            Spacer()
            Button {
                store.openAuthPrompt()
            } label: {
                Label("Password…", systemImage: store.authRequired ? "lock.fill" : "key")
            }
            .controlSize(.small)
            .help("Set OpenCode server URL, username, and password")
            TextField("Filter agents or subagents…", text: $store.searchQuery)
                .textFieldStyle(.roundedBorder)
                .frame(width: 210)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Theme.header)
    }
}

private struct OpenCodeAuthSheet: View {
    @ObservedObject var store: MonitorStore
    @State private var url: String = ""
    @State private var username: String = "opencode"
    @State private var password: String = ""
    @FocusState private var passwordFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 26))
                    .foregroundStyle(Theme.violet)
                VStack(alignment: .leading, spacing: 2) {
                    Text("OpenCode Sign In")
                        .font(.headline)
                    Text("Enter the HTTP Basic Auth password for your running OpenCode server.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let error = store.authErrorMessage, !error.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.coral)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(Theme.coral)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Theme.coral.opacity(0.12))
                )
            }

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Server URL")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    TextField("http://127.0.0.1:4096", text: $url)
                        .textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("Username")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    TextField("opencode", text: $username)
                        .textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("Password")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    SecureField("OPENCODE_SERVER_PASSWORD", text: $password)
                        .textFieldStyle(.roundedBorder)
                        .focused($passwordFocused)
                }
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    store.cancelAuthPrompt()
                }
                .keyboardShortcut(.cancelAction)

                Button("Connect") {
                    store.submitOpenCodeCredentials(
                        url: url,
                        username: username,
                        password: password,
                        rememberInKeychain: false
                    )
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 440)
        .onAppear {
            url = store.opencodeURL
            username = store.opencodeUsername
            password = store.opencodePassword.isEmpty ? "test1234" : store.opencodePassword
            passwordFocused = true
        }
    }
}

private struct NodeRowView: View {
    let node: AgentNode

    var body: some View {
        let accent = node.kind == .agent ? Theme.violet : Theme.teal

        HStack(spacing: 8) {
            Image(systemName: node.kind.symbolName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(accent)
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(node.name)
                        .font(.system(size: 13, weight: node.kind == .agent ? .semibold : .medium))
                        .lineLimit(1)
                    Text(node.kind.label)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Text(node.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if let model = node.model {
                Text(model)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .frame(maxWidth: 160, alignment: .trailing)
            }

            Text(DateHelpers.clockFormatter.string(from: node.updatedAt))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(width: 135, alignment: .trailing)

            Text(DateHelpers.formatDuration(node.elapsedSeconds))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 52, alignment: .trailing)

            HStack(spacing: 4) {
                if node.status == .running {
                    Circle()
                        .fill(node.status.color)
                        .frame(width: 6, height: 6)
                }
                Text(node.status.label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(node.status.color)
            }
            .frame(width: 62, alignment: .trailing)
        }
        .padding(.vertical, 3)
    }
}

private struct InspectorView: View {
    @ObservedObject var store: MonitorStore

    var body: some View {
        ScrollView {
            if let node = store.selectedNode {
                let children = store.children(of: node.id)
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(node.agentRole.map { "\(node.kind.label) · \($0)" } ?? node.kind.label)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(node.status.label)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(node.status.color)
                        }
                        Text(node.name)
                            .font(.title3.weight(.semibold))
                        Text(node.detail)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    Divider()

                    let history = store.promptHistory[node.id] ?? store.launchHistory[node.id] ?? []
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Prompts (\(history.count))")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ScrollView {
                            VStack(alignment: .leading, spacing: 8) {
                                PromptBlocks(store: store, node: node, history: history)
                            }
                        }
                        .frame(height: history.isEmpty ? 0 : 460)
                    }

                    Divider()

                    if store.showHierarchy {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Agent Hierarchy")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            let chain = store.ancestorChain(for: node.id)
                            ForEach(Array(chain.enumerated()), id: \.element.id) { idx, item in
                                HStack(spacing: 4) {
                                    Text(String(repeating: "  ", count: idx) + (idx > 0 ? "└ " : ""))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.tertiary)
                                    Button(item.name) {
                                        store.selectedNodeID = item.id
                                    }
                                    .buttonStyle(.plain)
                                    .font(.caption.weight(item.id == node.id ? .semibold : .regular))
                                    .foregroundStyle(item.id == node.id ? .primary : .secondary)
                                }
                            }
                        }

                        Divider()

                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                        GridRow {
                            Text("Session ID").font(.caption).foregroundStyle(.secondary)
                            Text(node.id).font(.caption.monospaced()).textSelection(.enabled)
                        }
                        if let role = node.agentRole {
                            GridRow {
                                Text("Agent").font(.caption).foregroundStyle(.secondary)
                                Text(role).font(.caption.monospaced()).textSelection(.enabled)
                            }
                        }
                        if let model = node.model {
                            GridRow {
                                Text("Model").font(.caption).foregroundStyle(.secondary)
                                Text(model).font(.caption.monospaced()).textSelection(.enabled)
                            }
                        }
                        if let directory = node.directory, !directory.isEmpty {
                            GridRow {
                                Text("Directory").font(.caption).foregroundStyle(.secondary)
                                Text(directory).font(.caption.monospaced()).textSelection(.enabled)
                            }
                        }
                        GridRow {
                            Text("Started").font(.caption).foregroundStyle(.secondary)
                            Text(DateHelpers.fullTimestampFormatter.string(from: node.startedAt)).font(.caption.monospacedDigit())
                        }
                        GridRow {
                            Text("Updated").font(.caption).foregroundStyle(.secondary)
                            Text(DateHelpers.fullTimestampFormatter.string(from: node.updatedAt)).font(.caption.monospacedDigit())
                        }
                        GridRow {
                            Text("Elapsed").font(.caption).foregroundStyle(.secondary)
                            Text(DateHelpers.formatDuration(node.elapsedSeconds)).font(.caption.monospacedDigit())
                        }
                        GridRow {
                            Text("Subagents").font(.caption).foregroundStyle(.secondary)
                            Text("\(children.count)").font(.caption.monospacedDigit())
                        }
                    }

                    if !children.isEmpty {
                        Divider()
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Spawned Subagents")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(children) { child in
                                Button {
                                    store.selectedNodeID = child.id
                                } label: {
                                    HStack {
                                        Text(child.name)
                                            .font(.caption)
                                            .lineLimit(1)
                                        Spacer()
                                        Text(child.status.label)
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(child.status.color)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    }
                }
                .padding(16)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "sidebar.right")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("Select any agent or subagent to inspect details.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(24)
            }
        }
    }
}

// One block per prompt: prompt, the agent's answer, then its subagents' answers.
// Oldest block on top; inside a block, reading order is top to bottom.
private struct PromptBlocks: View {
    @ObservedObject var store: MonitorStore
    let node: AgentNode
    let history: [PromptEntry]

    private struct SubAnswer: Identifiable {
        let id: String
        let name: String
        let asked: Date      // decides which block it belongs to
        let answered: Date?
        let text: String
    }

    private func subAnswers(of id: String) -> [SubAnswer] {
        store.children(of: id).flatMap { child -> [SubAnswer] in
            let own = store.promptHistory[child.id]
            let entries = own ?? store.launchHistory[child.id] ?? []
            var found = entries.enumerated().map { index, entry in
                SubAnswer(id: "\(child.id)#\(index)", name: child.name,
                          asked: entry.time ?? child.startedAt,
                          answered: own == nil ? store.unpromptedReplyTime[child.id] : entry.replyTime,
                          text: own == nil ? store.unpromptedReply[child.id] ?? "" : entry.reply)
            }
            if entries.isEmpty {
                found = [SubAnswer(id: child.id, name: child.name, asked: child.startedAt,
                                   answered: store.unpromptedReplyTime[child.id],
                                   text: store.unpromptedReply[child.id] ?? "")]
            }
            return found + subAnswers(of: child.id)
        }
    }

    var body: some View {
        let ordered = history.enumerated().sorted { lhs, rhs in
            let lt = lhs.element.time ?? .distantFuture
            let rt = rhs.element.time ?? .distantFuture
            return lt == rt ? lhs.offset < rhs.offset : lt < rt
        }.map(\.element)
        let subs = subAnswers(of: node.id).sorted { lhs, rhs in
            let lt = lhs.answered ?? lhs.asked
            let rt = rhs.answered ?? rhs.asked
            return lt == rt ? lhs.asked < rhs.asked : lt < rt
        }
        ForEach(ordered.indices, id: \.self) { index in
            let entry = ordered[index]
            let from = index == 0 ? Date.distantPast : ordered[index].time ?? .distantFuture
            let to = index + 1 < ordered.count ? ordered[index + 1].time ?? .distantFuture : .distantFuture
            let launched = store.promptHistory[node.id] == nil

            VStack(alignment: .leading, spacing: 8) {
                pill("Prompt", entry.text, entry.time, Theme.peach)
                pill("Answer", launched ? store.unpromptedReply[node.id] ?? "" : entry.reply,
                     launched ? store.unpromptedReplyTime[node.id] : entry.replyTime, Theme.mint)
                    .padding(.leading, 16)
                ForEach(subs.filter { $0.asked >= from && $0.asked < to }) { sub in
                    pill(sub.name, sub.text, sub.answered, Theme.lavender)
                        .padding(.leading, 32)
                }
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 14).stroke(Theme.violet.opacity(0.35)))
        }
    }

    private func pill(_ title: String, _ text: String, _ time: Date?, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title + (time.map { " · " + DateHelpers.fullTimestampFormatter.string(from: $0) } ?? ""))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Theme.violet)
            Text(text.isEmpty ? "No text reply yet" : text)
                .font(.callout)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(color))
    }
}

private struct EventConsoleView: View {
    let title: String
    let events: [EventRecord]
    let totalEventCount: Int
    let onClearLogs: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Text("\(events.count) events")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button(action: onClearLogs) {
                    Label("Clear Logs", systemImage: "trash")
                }
                .controlSize(.small)
                .disabled(totalEventCount == 0)
                .help("Clear all captured log events (⌘K)")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(events) { record in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(DateHelpers.fullTimestampFormatter.string(from: record.timestamp))
                                .foregroundStyle(.tertiary)
                                .frame(width: 162, alignment: .leading)
                            Text(record.eventType)
                                .foregroundStyle(Theme.violet)
                                .frame(width: 132, alignment: .leading)
                            Text(record.summary)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .font(.system(size: 11, design: .monospaced))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 2)
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }
}
