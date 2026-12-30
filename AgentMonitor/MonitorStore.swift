import AppKit
import Foundation
import Security
import SwiftUI
import UniformTypeIdentifiers

private enum KeychainStore {
    private static let service = "local.agentmonitor.macos.opencode"

    static func save(password: String, account: String) {
        let acct = account.isEmpty ? "opencode" : account
        let data = Data(password.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: acct,
        ]
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = data
        SecItemAdd(attrs as CFDictionary, nil)
    }

    static func load(account: String) -> String? {
        let acct = account.isEmpty ? "opencode" : account
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: acct,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(account: String) {
        let acct = account.isEmpty ? "opencode" : account
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: acct,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

private struct SubagentTaskHint {
    let key: String
    let parentSessionID: String
    let linkedSessionID: String?
    let subagentType: String
    let description: String
    let status: NodeStatus
    let startedAt: Date?
    let updatedAt: Date?
}

// A plain socket test: unlike URLSession, a refused connection logs nothing in Xcode
nonisolated func isPortOpen(_ address: String) -> Bool {
    guard let url = URL(string: address), let host = url.host else { return false }
    let port = url.port ?? (url.scheme == "https" ? 443 : 80)
    var hints = addrinfo()
    hints.ai_socktype = SOCK_STREAM
    var result: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, String(port), &hints, &result) == 0 else { return false }
    defer { freeaddrinfo(result) }
    var next = result
    while let info = next {
        let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
        if fd >= 0 {
            let open = connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0
            close(fd)
            if open { return true }
        }
        next = info.pointee.ai_next
    }
    return false
}

struct PromptEntry {
    let time: Date?
    let text: String
    var reply = ""
    var replyTime: Date? = nil
}

struct TokenTraffic: Equatable {
    var input = 0
    var output = 0
    var newInput = 0    // growth at the latest change
    var newOutput = 0
}

@MainActor
final class MonitorStore: ObservableObject {
    @Published var flatNodes: [String: AgentNode] = [:]
    @Published var rootOrder: [String] = []
    @Published var events: [EventRecord] = []
    @Published var selectedNodeID: String?
    @Published var scope: SidebarScope = .all
    @Published var displayMode: DisplayMode = .tree
    @Published var searchQuery: String = ""
    @Published var showEventConsole: Bool = true
    @Published var showInspector: Bool = true
    @Published var showHierarchy: Bool = true
    @Published var isConnected: Bool = false
    @Published var connectionNote: String = "Demo agents"
    @Published var lastSyncAt: Date?
    @Published var projectDirectoryCount: Int = 0
    @Published var showAuthPrompt: Bool = false
    @Published var authErrorMessage: String?
    @Published var authRequired: Bool = false
    @Published var rememberPasswordInKeychain: Bool = false

    @Published var opencodeURL: String = UserDefaults.standard.string(forKey: "opencodeURL") ?? "http://127.0.0.1:4096" {
        didSet { UserDefaults.standard.set(opencodeURL, forKey: "opencodeURL") }
    }
    @Published var opencodeUsername: String = UserDefaults.standard.string(forKey: "opencodeUsername") ?? "opencode" {
        didSet { UserDefaults.standard.set(opencodeUsername, forKey: "opencodeUsername") }
    }
    @Published var opencodePassword: String = ""
    @Published var pollInterval: Double = UserDefaults.standard.double(forKey: "pollInterval") > 0
        ? UserDefaults.standard.double(forKey: "pollInterval")
        : 1.2 {
        didSet { UserDefaults.standard.set(pollInterval, forKey: "pollInterval") }
    }
    @Published var customOpenCodeLogDir: String = UserDefaults.standard.string(forKey: "customOpenCodeLogDir") ?? "" {
        didSet { UserDefaults.standard.set(customOpenCodeLogDir, forKey: "customOpenCodeLogDir") }
    }

    private var openCodeSSETask: Task<Void, Never>?
    private var openCodePollTask: Task<Void, Never>?
    private var openCodeLogTailTask: Task<Void, Never>?

    private var knownDirectories: Set<String> = []
    private var sessionDirectories: [String: String] = [:]
    private var knownSessions: Set<String> = []
    private var previousStatuses: [String: NodeStatus] = [:]
    private var serverVersion: String?
    private var openCodeAuthFailed: Bool = false

    private struct SessionDetails {
        var stamp: Double
        var agent: String?
        var model: String?
        var error: String?
        var tasks: [SubagentTaskHint]
    }
    private var details: [String: SessionDetails] = [:]
    @Published var activity: [String: [String]] = [:]
    @Published var prompts: [String: String] = [:]         // typed to, or sent to, this session
    @Published var launchPrompts: [String: String] = [:]   // taken from the parent's launch call
    @Published var promptHistory: [String: [PromptEntry]] = [:]
    @Published var launchHistory: [String: [PromptEntry]] = [:]
    @Published var unpromptedReply: [String: String] = [:]   // answers with no prompt message before them
    @Published var firstPromptTime: [String: Date] = [:]
    @Published var unpromptedReplyTime: [String: Date] = [:]
    @Published var traffic: [String: TokenTraffic] = [:]
    private var stamps: [String: Double] = [:]
    private var restPollSucceeded: Bool = false

    var treeNodes: [AgentNode] {
        var childrenMap: [String: [AgentNode]] = [:]
        for node in flatNodes.values {
            if let pid = node.parentID, flatNodes[pid] != nil {
                childrenMap[pid, default: []].append(node)
            }
        }

        func build(_ id: String, seen: Set<String>) -> AgentNode? {
            guard !seen.contains(id), var node = flatNodes[id] else { return nil }
            var nextSeen = seen
            nextSeen.insert(id)
            let kids = (childrenMap[id] ?? [])
                .sorted {
                    if $0.status == .running && $1.status != .running { return true }
                    if $0.status != .running && $1.status == .running { return false }
                    return $0.updatedAt > $1.updatedAt
                }
                .compactMap { build($0.id, seen: nextSeen) }
            node.children = kids
            return node
        }

        let orderedRoots = rootOrder.filter { flatNodes[$0]?.parentID == nil || flatNodes[flatNodes[$0]?.parentID ?? ""] == nil }
        let orphanRoots = flatNodes.values
            .filter { node in
                !orderedRoots.contains(node.id) &&
                (node.parentID == nil || flatNodes[node.parentID ?? ""] == nil)
            }
            .map(\.id)

        let built = (orderedRoots + orphanRoots)
            .compactMap { build($0, seen: []) }
            .sorted {
                if $0.status == .running && $1.status != .running { return true }
                if $0.status != .running && $1.status == .running { return false }
                return $0.updatedAt > $1.updatedAt
            }

        return filterRoots(built)
    }

    var totalNodes: Int { flatNodes.count }
    var runningCount: Int { flatNodes.values.filter { $0.status == .running }.count }
    var agentCount: Int { flatNodes.values.filter { $0.kind == .agent }.count }
    var subagentCount: Int { flatNodes.values.filter { $0.kind == .subagent }.count }
    var errorCount: Int { flatNodes.values.filter { $0.status == .error }.count }

    var selectedNode: AgentNode? {
        guard let selectedNodeID else { return nil }
        return flatNodes[selectedNodeID]
    }

    func children(of parentID: String) -> [AgentNode] {
        flatNodes.values
            .filter { $0.parentID == parentID }
            .sorted {
                if $0.status == .running && $1.status != .running { return true }
                if $0.status != .running && $1.status == .running { return false }
                return $0.updatedAt > $1.updatedAt
            }
    }

    func ancestorChain(for id: String) -> [AgentNode] {
        var chain: [AgentNode] = []
        var cursor: String? = id
        var visited = Set<String>()
        while let current = cursor, !visited.contains(current), let node = flatNodes[current] {
            visited.insert(current)
            chain.append(node)
            cursor = node.parentID
        }
        return chain.reversed()
    }

    func scopedEvents(for nodeID: String?) -> [EventRecord] {
        guard let nodeID else { return Array(events.prefix(200)) }
        let descendants = collectDescendantIDs(of: nodeID)
        return events.filter { record in
            guard let nid = record.nodeID else { return false }
            return descendants.contains(nid)
        }
    }

    private func collectDescendantIDs(of rootID: String) -> Set<String> {
        var ids = Set<String>([rootID])
        var changed = true
        while changed {
            changed = false
            for node in flatNodes.values {
                if let pid = node.parentID, ids.contains(pid), !ids.contains(node.id) {
                    ids.insert(node.id)
                    changed = true
                }
            }
        }
        return ids
    }

    private func filterRoots(_ roots: [AgentNode]) -> [AgentNode] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        func matches(_ node: AgentNode) -> Bool {
            let scopeOK: Bool
            switch scope {
            case .running: scopeOK = node.status == .running
            case .all: scopeOK = true
            case .agents: scopeOK = node.kind == .agent
            case .subagents: scopeOK = node.kind == .subagent
            case .errors: scopeOK = node.status == .error
            }
            let queryOK = q.isEmpty ||
                node.name.lowercased().contains(q) ||
                node.detail.lowercased().contains(q) ||
                (node.agentRole?.lowercased().contains(q) ?? false) ||
                (node.model?.lowercased().contains(q) ?? false) ||
                (node.directory?.lowercased().contains(q) ?? false)
            return scopeOK && queryOK
        }

        func prune(_ node: AgentNode) -> AgentNode? {
            let kept = node.children.compactMap { prune($0) }
            if matches(node) || !kept.isEmpty {
                var copy = node
                copy.children = kept
                return copy
            }
            return nil
        }

        return roots.compactMap { prune($0) }
    }

    // MARK: - Lifecycle

    func startMonitoring() {
        stopMonitoring()
        clearAll()
        openCodeAuthFailed = false
        restPollSucceeded = false
        isConnected = true
        connectionNote = "Connecting to OpenCode…"

        startOpenCodePoller()
    }

    func stopMonitoring() {
        openCodeSSETask?.cancel()
        openCodeSSETask = nil
        openCodePollTask?.cancel()
        openCodePollTask = nil
        openCodeLogTailTask?.cancel()
        openCodeLogTailTask = nil
        isConnected = false
        if !flatNodes.isEmpty {
            connectionNote = "Paused"
        }
    }

    func clearLogs() {
        events = []
    }

    func clearAll() {
        flatNodes = [:]
        rootOrder = []
        events = []
        selectedNodeID = nil
        knownDirectories = []
        sessionDirectories = [:]
        knownSessions = []
        details = [:]
        activity = [:]
        prompts = [:]
        launchPrompts = [:]
        promptHistory = [:]
        launchHistory = [:]
        unpromptedReply = [:]
        firstPromptTime = [:]
        unpromptedReplyTime = [:]
        traffic = [:]
        stamps = [:]
        previousStatuses = [:]
        serverVersion = nil
        projectDirectoryCount = 0
        lastSyncAt = nil
    }

    func openAuthPrompt() {
        showAuthPrompt = true
    }

    func submitOpenCodeCredentials(url: String, username: String, password: String, rememberInKeychain: Bool) {
        let cleanURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanURL.isEmpty {
            opencodeURL = cleanURL
        }
        opencodeUsername = cleanUser.isEmpty ? "opencode" : cleanUser
        opencodePassword = password
        rememberPasswordInKeychain = rememberInKeychain

        if rememberInKeychain && !password.isEmpty {
            KeychainStore.save(password: password, account: opencodeUsername)
        } else if !rememberInKeychain {
            KeychainStore.delete(account: opencodeUsername)
        }

        authErrorMessage = nil
        authRequired = false
        openCodeAuthFailed = false
        showAuthPrompt = false

        startMonitoring()
    }

    func cancelAuthPrompt() {
        showAuthPrompt = false
        connectionNote = "Password required — click Password… to connect"
    }

    private func handleOpenCodeAuthFailure(_ reason: String) {
        guard !openCodeAuthFailed else { return }
        openCodeAuthFailed = true
        authRequired = true
        authErrorMessage = reason
        connectionNote = reason
        showAuthPrompt = true
    }

    // MARK: - OpenCode Multi-Directory Active Poller

    private func startOpenCodePoller() {
        let baseURL = opencodeURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let user = opencodeUsername
        let pass = opencodePassword
        let interval = max(0.5, min(10.0, pollInterval))

        openCodePollTask = Task { [weak self] in
            var isFirst = true
            while !Task.isCancelled {
                guard let self else { return }
                if self.openCodeAuthFailed { return }
                let ok = await self.pollOpenCodeOnce(baseURL: baseURL, user: user, pass: pass, isInitialSync: isFirst)
                isFirst = false
                if !ok { return }
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
        }
    }

    private func discoverDirectories(baseURL: String, user: String, pass: String) async {
        // 1. /project returns all tracked project worktrees
        for path in ["/project", "/api/project"] {
            guard let url = await Network.shared.buildURL(base: baseURL, path: path) else { continue }
            do {
                let data = try await Network.shared.getData(url, username: user, password: pass)
                let items = extractObjectArray(from: data, keys: ["data", "projects"])
                for item in items {
                    for key in ["worktree", "path", "directory"] {
                        if let dir = item[key] as? String, !dir.isEmpty {
                            knownDirectories.insert(dir)
                        }
                    }
                }
                break
            } catch let error as NSError where error.domain == "OpenCode" && (error.code == 401 || error.code == 403) {
                handleOpenCodeAuthFailure(error.localizedDescription)
                return
            } catch {
                continue
            }
        }

        // 2. /path returns the server's active directory / worktree
        for path in ["/path", "/api/path"] {
            guard let url = await Network.shared.buildURL(base: baseURL, path: path) else { continue }
            do {
                let data = try await Network.shared.getData(url, username: user, password: pass)
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    let root = (obj["data"] as? [String: Any]) ?? obj
                    for key in ["directory", "worktree", "cwd"] {
                        if let dir = root[key] as? String, !dir.isEmpty {
                            knownDirectories.insert(dir)
                        }
                    }
                }
                break
            } catch let error as NSError where error.domain == "OpenCode" && (error.code == 401 || error.code == 403) {
                handleOpenCodeAuthFailure(error.localizedDescription)
                return
            } catch {
                continue
            }
        }
    }

    private func pollOpenCodeOnce(baseURL: String, user: String, pass: String, isInitialSync: Bool) async -> Bool {
        func fetch(_ path: String, _ query: [URLQueryItem] = []) async throws -> Data {
            guard let url = await Network.shared.buildURL(base: baseURL, path: path, queryItems: query) else {
                throw URLError(.badURL)
            }
            return try await Network.shared.getData(url, username: user, password: pass)
        }

        let listening = await Task.detached { isPortOpen(baseURL) }.value
        if !listening {
            connectionNote = "OpenCode is not running at \(baseURL). Type: opencode"
            return true
        }

        do {
            // OpenCode 2: sessions (subagents carry parentID) and the ones working right now
            let list = extractObjectArray(from: try await fetch("/api/session"), keys: ["data"])
            let activeData = try await fetch("/api/session/active")
            let activeJSON = (try? JSONSerialization.jsonObject(with: activeData)) as? [String: Any]
            let busy = activeJSON?["data"] as? [String: Any] ?? [:]
            if Task.isCancelled { return false }

            let newest = list.sorted { sessionUpdatedMillis($0) > sessionUpdatedMillis($1) }
            let shown = newest.enumerated().filter { index, item in
                index < 40 || busy.keys.contains(item["id"] as? String ?? "")
            }.map { $0.element }

            let now = Date()
            for item in shown {
                guard let sid = item["id"] as? String else { continue }
                let parent = item["parentID"] as? String
                let agent = item["agent"] as? String
                let model = (item["model"] as? [String: Any])?["id"] as? String
                let outcome = item["outcome"] as? String
                let running = busy[sid] != nil
                let failed = outcome == "failed" || outcome == "error"
                let status: NodeStatus = running ? .running : (failed ? .error : (parent != nil ? .completed : .idle))
                let title = item["title"] as? String ?? sid
                let name = agent.map { "\($0) · \(title)" } ?? title
                let tokens = item["tokens"] as? [String: Any]
                let input = (tokens?["input"] as? NSNumber)?.intValue ?? 0
                let output = (tokens?["output"] as? NSNumber)?.intValue ?? 0
                let state = running ? "Working…" : (outcome ?? "idle")
                let detail = "\(state) · tokens: \(input) in, \(output) out"
                let nodeID = "session:\(sid)"

                let old = traffic[nodeID]
                if old?.input != input || old?.output != output {
                    traffic[nodeID] = TokenTraffic(input: input, output: output,
                                                   newInput: old.map { input - $0.input } ?? 0,
                                                   newOutput: old.map { output - $0.output } ?? 0)
                }

                // Messages: only for sessions that are working or have changed
                let stamp = sessionUpdatedMillis(item)
                let wasRunning = flatNodes[nodeID]?.status == .running
                if running || wasRunning || stamps[sid] != stamp,
                   let data = try? await fetch("/api/session/\(sid)/message") {
                    let messages = extractObjectArray(from: data, keys: ["data"])
                    collectPrompts(messages, nodeID: nodeID)
                    let lines = activityLines(messages)
                    if activity[nodeID] != lines { activity[nodeID] = lines }
                    stamps[sid] = stamp
                }

                upsertNode(id: nodeID, parentID: parent.map { "session:\($0)" },
                           kind: parent == nil ? .agent : .subagent, name: name, agentRole: agent,
                           directory: (item["location"] as? [String: Any])?["directory"] as? String,
                           status: status, model: model, detail: detail, command: "session=\(sid)",
                           startedAt: sessionCreatedDate(item) ?? now,
                           updatedAt: sessionUpdatedDate(item) ?? now)
                emitTransitionEvent(nodeID: nodeID, isSubagent: parent != nil, name: name, newStatus: status,
                                    detail: detail, isInitialSync: isInitialSync, timestamp: now)
            }

            restPollSucceeded = true
            authRequired = false
            lastSyncAt = now
            connectionNote = list.isEmpty
                ? "Connected to \(baseURL), but it has no sessions yet"
                : "Live · \(runningCount) running / \(totalNodes) total"
        } catch let error as NSError where error.domain == "OpenCode" {
            handleOpenCodeAuthFailure(error.localizedDescription)
            return false
        } catch {
            connectionNote = "Cannot read \(baseURL): \(error.localizedDescription). Start: opencode serve --port 4096"
        }
        return true
    }

    private func collectPrompts(_ messages: [[String: Any]], nodeID: String) {
        func created(_ m: [String: Any]) -> Double {
            (m["time"] as? [String: Any])?["created"] as? Double ?? 0
        }
        var own: [String] = []
        var history: [PromptEntry] = []
        var orphan: [String] = []
        for message in messages.sorted(by: { created($0) < created($1) }) {
            let time = created(message) > 0 ? DateHelpers.fromMillis(created(message)) : nil
            let parts = message["content"] as? [[String: Any]] ?? []
            if message["type"] as? String == "user" {
                let text = message["text"] as? String
                    ?? parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
                if !text.isEmpty {
                    own.append(text)
                    history.append(PromptEntry(time: time, text: text))
                }
            }
            if message["type"] as? String == "assistant" {
                let answer = parts.filter { $0["type"] as? String == "text" }
                    .compactMap { $0["text"] as? String }.joined(separator: "\n")
                if !answer.isEmpty {
                    // when the answer finished; while still running, when it started
                    let times = message["time"] as? [String: Any]
                    let answered = (times?["completed"] as? Double).map { DateHelpers.fromMillis($0) } ?? time
                    if history.isEmpty {
                        orphan.append(answer)
                        unpromptedReplyTime[nodeID] = answered
                    } else {
                        let last = history.count - 1
                        history[last].replyTime = answered
                        history[last].reply += (history[last].reply.isEmpty ? "" : "\n") + answer
                    }
                }
            }
            for part in parts where part["name"] as? String == "subagent" {
                let state = part["state"] as? [String: Any]
                if let child = (state?["metadata"] as? [String: Any])?["sessionID"] as? String,
                   let prompt = (state?["input"] as? [String: Any])?["prompt"] as? String {
                    launchPrompts["session:\(child)"] = prompt
                    launchHistory["session:\(child)"] = [PromptEntry(time: time, text: prompt)]
                }
            }
        }
        if !history.isEmpty { promptHistory[nodeID] = history }
        unpromptedReply[nodeID] = orphan.joined(separator: "\n")
        if let time = history.first?.time {
            firstPromptTime[nodeID] = min(time, firstPromptTime[nodeID] ?? time)
        }
        if !own.isEmpty { prompts[nodeID] = own.joined(separator: "\n\n———\n\n") }
    }

    // One bullet per prompt, thought, tool call, result and answer (oldest first)
    private func activityLines(_ messages: [[String: Any]]) -> [String] {
        func short(_ value: Any?) -> String {
            guard let value else { return "" }
            var text = value as? String ?? ""
            if !(value is String), JSONSerialization.isValidJSONObject(value),
               let data = try? JSONSerialization.data(withJSONObject: value) {
                text = String(decoding: data, as: UTF8.self)
            }
            return EventClassifiers.truncate(text, limit: 240)
        }
        func created(_ m: [String: Any]) -> Double {
            (m["time"] as? [String: Any])?["created"] as? Double ?? 0
        }

        var lines: [String] = []
        for message in messages.sorted(by: { created($0) < created($1) }) {
            let type = message["type"] as? String ?? "?"
            if type == "synthetic" {
                let from = (message["metadata"] as? [String: Any])?["agent"] as? String ?? "system"
                lines.append("📩 Result from \(from): \(short(message["text"]))")
            } else if type != "user", let text = message["text"] as? String {
                lines.append("• \(type): \(short(text))")
            }
            for part in message["content"] as? [[String: Any]] ?? [] {
                let kind = part["type"] as? String ?? "?"
                if kind == "text" {
                    if type != "user" { lines.append("💬 \(short(part["text"]))") }
                } else if kind == "reasoning" {
                    lines.append("🧠 \(short(part["text"]))")
                } else if kind == "tool" {
                    let state = part["state"] as? [String: Any] ?? [:]
                    let input = state["input"] as? [String: Any]
                    let name = part["name"] as? String ?? "tool"
                    let status = state["status"] as? String ?? ""
                    if name == "subagent" {
                        lines.append("🚀 Launches \(short(input?["agent"])) [\(status)]")
                    } else {
                        lines.append("🔧 \(name) [\(status)] \(short(state["input"]))")
                        let output = (state["content"] as? [[String: Any]] ?? [])
                            .compactMap { $0["text"] as? String }.joined(separator: " ")
                        if !output.isEmpty { lines.append("↳ \(short(output))") }
                    }
                    if let error = state["error"] { lines.append("⚠️ \(short(error))") }
                }
            }
            if let error = message["error"] { lines.append("⚠️ \(short(error))") }
        }
        return lines
    }

    private func emitTransitionEvent(
        nodeID: String,
        isSubagent: Bool,
        name: String,
        newStatus: NodeStatus,
        detail: String,
        isInitialSync: Bool,
        timestamp: Date
    ) {
        let prev = previousStatuses[nodeID]
        previousStatuses[nodeID] = newStatus
        if isInitialSync && newStatus != .running && newStatus != .error {
            return
        }
        guard prev != newStatus else { return }

        let prefix = isSubagent ? "subagent" : "agent"
        let evType: String
        let summary: String
        switch newStatus {
        case .running:
            evType = prev == nil ? "\(prefix).started" : "\(prefix).running"
            summary = detail.isEmpty ? "\(name) is running" : "\(name) — \(detail)"
        case .completed:
            evType = "\(prefix).completed"
            summary = "\(name) completed"
        case .error:
            evType = "\(prefix).error"
            summary = detail.isEmpty ? "\(name) hit an error" : "\(name) — \(detail)"
        case .idle:
            if prev == nil { return }
            evType = "\(prefix).idle"
            summary = "\(name) became idle"
        }

        appendEvent(
            nodeID: nodeID,
            timestamp: timestamp,
            channel: "poll",
            eventType: evType,
            summary: summary,
            rawJSON: "{\"id\":\"\(nodeID)\",\"status\":\"\(newStatus.rawValue)\"}"
        )
    }

    // MARK: - OpenCode SSE Stream (supplementary real-time push)

    private func makeSSESession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60 * 60 * 24
        return URLSession(configuration: config)
    }

    private func startOpenCodeSSE() {
        let baseURL = opencodeURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let user = opencodeUsername
        let pass = opencodePassword
        let session = makeSSESession()

        openCodeSSETask = Task { [weak self] in
            guard let self else { return }
            var backoffSeconds: UInt64 = 2
            let paths = ["/global/event", "/event", "/api/event"]

            defer {
                session.invalidateAndCancel()
            }

            while !Task.isCancelled {
                if self.openCodeAuthFailed { return }
                var sawNonSSE = false

                for path in paths {
                    if Task.isCancelled || self.openCodeAuthFailed { return }
                    guard let url = await Network.shared.buildURL(base: baseURL, path: path) else { continue }
                    let req = await Network.shared.makeRequest(
                        url,
                        username: user,
                        password: pass,
                        accept: "text/event-stream",
                        timeout: 30
                    )

                    do {
                        let (bytes, response) = try await session.bytes(for: req)
                        guard let http = response as? HTTPURLResponse else { continue }
                        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()

                        if http.statusCode == 401 || http.statusCode == 403 {
                            let reason = pass.isEmpty
                                ? "OpenCode requires a password (HTTP \(http.statusCode))."
                                : "Auth failed – check password"
                            self.handleOpenCodeAuthFailure(reason)
                            return
                        }
                        guard http.statusCode == 200 else { continue }
                        if !contentType.isEmpty && !contentType.contains("text/event-stream") {
                            sawNonSSE = true
                            continue
                        }

                        backoffSeconds = 2
                        var lineBuffer = Data()
                        var block: [String] = []

                        func flushLine() -> RawEventEnvelope? {
                            if let last = lineBuffer.last, last == 0x0D {
                                lineBuffer.removeLast()
                            }
                            let line = String(data: lineBuffer, encoding: .utf8) ?? ""
                            lineBuffer.removeAll(keepingCapacity: true)
                            if line.isEmpty {
                                let currentBlock = block
                                block.removeAll(keepingCapacity: true)
                                guard let parsed = EventClassifiers.parseSSEBlock(currentBlock) else {
                                    return nil
                                }
                                return RawEventEnvelope(
                                    timestamp: Date(),
                                    source: "opencode",
                                    channel: "sse",
                                    directory: parsed.directory,
                                    eventType: parsed.eventType,
                                    summary: parsed.eventType,
                                    payload: parsed.payload,
                                    rawText: parsed.raw
                                )
                            } else {
                                block.append(line)
                                return nil
                            }
                        }

                        for try await byte in bytes {
                            if Task.isCancelled { return }
                            if byte == 0x0A {
                                if let env = flushLine() {
                                    self.ingestSSEEnvelope(env)
                                }
                            } else {
                                lineBuffer.append(byte)
                            }
                        }
                        if !lineBuffer.isEmpty, let env = flushLine() {
                            self.ingestSSEEnvelope(env)
                        }
                        break
                    } catch {
                        if Task.isCancelled { return }
                        break
                    }
                }

                if Task.isCancelled { return }
                // Only prompt for password on non-SSE if REST polling hasn't succeeded either
                if sawNonSSE && !self.restPollSucceeded && pass.isEmpty && !self.openCodeAuthFailed {
                    self.handleOpenCodeAuthFailure("OpenCode returned a non-SSE response. Enter your password if authentication is enabled.")
                    return
                }
                try? await Task.sleep(nanoseconds: backoffSeconds * 1_000_000_000)
                backoffSeconds = min(backoffSeconds * 2, 15)
            }
        }
    }

    private func ingestSSEEnvelope(_ env: RawEventEnvelope) {
        if let dir = env.directory, !dir.isEmpty {
            knownDirectories.insert(dir)
        }
        if EventClassifiers.shouldIgnoreNoise(eventType: env.eventType, summary: env.summary, rawText: env.rawText) {
            return
        }

        let props = (env.payload?["properties"] as? [String: Any]) ?? env.payload ?? [:]
        let info = (props["info"] as? [String: Any]) ?? props

        if env.eventType.hasPrefix("session.") {
            guard let sid = (info["id"] as? String) ?? (props["sessionID"] as? String), !sid.isEmpty else { return }
            let parentSid = info["parentID"] as? String
            let statusObj = props["status"] as? [String: Any]
            let statusKind = (statusObj?["type"] as? String ?? info["status"] as? String ?? "").lowercased()

            let status: NodeStatus
            if env.eventType == "session.error" {
                status = .error
            } else if env.eventType == "session.idle" || statusKind == "idle" {
                status = .idle
            } else if env.eventType == "session.deleted" {
                status = .completed
            } else if statusKind == "busy" || statusKind == "retry" || env.eventType == "session.created" {
                status = .running
            } else {
                status = flatNodes["session:\(sid)"]?.status ?? .idle
            }

            let existing = flatNodes["session:\(sid)"]
            let title = (info["title"] as? String) ?? existing?.name ?? sid
            let role = (info["agent"] as? String) ?? existing?.agentRole
            let dir = (info["directory"] as? String) ?? env.directory ?? sessionDirectories[sid] ?? existing?.directory
            if let dir, !dir.isEmpty {
                sessionDirectories[sid] = dir
                knownDirectories.insert(dir)
            }
            let detail: String
            if env.eventType == "session.error", let errMsg = extractErrorMessage(props["error"]) {
                detail = errMsg
            } else if let msg = statusObj?["message"] as? String, !msg.isEmpty {
                detail = "Retrying · \(msg)"
            } else {
                detail = existing?.detail ?? (status == .running ? (parentSid != nil ? "Running subagent" : "Running agent") : "Idle")
            }

            upsertNode(
                id: "session:\(sid)",
                parentID: parentSid.map { "session:\($0)" } ?? existing?.parentID,
                kind: (parentSid != nil || existing?.kind == .subagent) ? .subagent : .agent,
                name: title,
                agentRole: role,
                directory: dir,
                status: status,
                model: extractModelID(from: info) ?? existing?.model,
                detail: detail,
                command: "session=\(sid)",
                startedAt: existing?.startedAt ?? env.timestamp,
                updatedAt: env.timestamp
            )
            emitTransitionEvent(
                nodeID: "session:\(sid)",
                isSubagent: parentSid != nil || existing?.kind == .subagent,
                name: title,
                newStatus: status,
                detail: detail,
                isInitialSync: false,
                timestamp: env.timestamp
            )
        } else if env.eventType == "message.updated" {
            guard let sid = (info["sessionID"] as? String) ?? (props["sessionID"] as? String), !sid.isEmpty else { return }
            let nodeID = "session:\(sid)"
            guard var existing = flatNodes[nodeID] else { return }
            if let agent = info["agent"] as? String, !agent.isEmpty {
                existing.agentRole = agent
                if !existing.name.lowercased().hasPrefix(agent.lowercased()) {
                    existing.name = existing.name == sid ? agent : "\(agent) · \(existing.name)"
                }
            }
            if let mid = extractModelID(from: info) {
                existing.model = mid
            }
            if let errMsg = extractErrorMessage(info["error"]) {
                existing.status = .error
                existing.detail = errMsg
            }
            existing.updatedAt = env.timestamp
            flatNodes[nodeID] = existing
        } else if env.eventType == "message.part.updated" {
            guard let part = props["part"] as? [String: Any],
                  let sid = part["sessionID"] as? String, !sid.isEmpty else { return }
            if let hint = extractSubagentHint(from: part, parentSessionID: sid) {
                let targetID = hint.linkedSessionID.map { "session:\($0)" } ?? "subtask:\(hint.key)"
                let name = hint.description.isEmpty ? hint.subagentType : "\(hint.subagentType) · \(hint.description)"
                upsertNode(
                    id: targetID,
                    parentID: "session:\(sid)",
                    kind: .subagent,
                    name: name,
                    agentRole: hint.subagentType,
                    directory: env.directory ?? sessionDirectories[sid],
                    status: hint.status,
                    model: nil,
                    detail: hint.description.isEmpty ? "Subagent task" : hint.description,
                    command: "task(subagent_type=\"\(hint.subagentType)\")",
                    startedAt: hint.startedAt ?? env.timestamp,
                    updatedAt: hint.updatedAt ?? env.timestamp
                )
                emitTransitionEvent(
                    nodeID: targetID,
                    isSubagent: true,
                    name: name,
                    newStatus: hint.status,
                    detail: hint.description,
                    isInitialSync: false,
                    timestamp: env.timestamp
                )
            }
        }
    }

    // MARK: - Structured OpenCode Local Log Tailer (silent unless real session/agent signal)

    private func startOpenCodeLogTailer() {
        let dirs: [URL]
        if !customOpenCodeLogDir.trimmingCharacters(in: .whitespaces).isEmpty {
            dirs = [URL(fileURLWithPath: (customOpenCodeLogDir as NSString).expandingTildeInPath, isDirectory: true)]
        } else {
            dirs = NativeLogPaths.defaultOpenCodeDirs()
        }
        guard !dirs.isEmpty else { return }

        openCodeLogTailTask = Task { [weak self] in
            var activeFile: URL?
            var offset: UInt64 = 0

            while !Task.isCancelled {
                guard let self else { return }
                guard let latest = NativeLogPaths.newestLogFile(in: dirs) else {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    continue
                }

                if activeFile != latest {
                    activeFile = latest
                    let attrs = try? FileManager.default.attributesOfItem(atPath: latest.path)
                    offset = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
                }

                if let attrs = try? FileManager.default.attributesOfItem(atPath: latest.path),
                   let size = (attrs[.size] as? NSNumber)?.uint64Value {
                    if size < offset { offset = 0 }
                    if size > offset, let handle = try? FileHandle(forReadingFrom: latest) {
                        defer { try? handle.close() }
                        try? handle.seek(toOffset: offset)
                        let data = (try? handle.readToEnd()) ?? Data()
                        offset += UInt64(data.count)
                        if let text = String(data: data, encoding: .utf8) {
                            for line in text.split(whereSeparator: \.isNewline) {
                                if let parsed = EventClassifiers.parseOpenCodeLogLine(String(line)) {
                                    self.ingestParsedLogLine(parsed)
                                }
                            }
                        }
                    }
                }

                try? await Task.sleep(nanoseconds: 750_000_000)
            }
        }
    }

    private func ingestParsedLogLine(_ parsed: ParsedOpenCodeLogLine) {
        let nodeID = "session:\(parsed.sessionID)"
        let existing = flatNodes[nodeID]
        let isSub = parsed.parentID != nil || existing?.kind == .subagent
        let name = existing?.name ?? (parsed.agent.map { "\($0) · \(parsed.sessionID)" } ?? parsed.sessionID)
        let status = parsed.status ?? existing?.status ?? .idle

        upsertNode(
            id: nodeID,
            parentID: parsed.parentID.map { "session:\($0)" } ?? existing?.parentID,
            kind: isSub ? .subagent : .agent,
            name: name,
            agentRole: parsed.agent ?? existing?.agentRole,
            directory: existing?.directory,
            status: status,
            model: existing?.model,
            detail: parsed.summary,
            command: "session=\(parsed.sessionID)",
            startedAt: existing?.startedAt ?? parsed.timestamp,
            updatedAt: parsed.timestamp
        )
        emitTransitionEvent(
            nodeID: nodeID,
            isSubagent: isSub,
            name: name,
            newStatus: status,
            detail: parsed.summary,
            isInitialSync: false,
            timestamp: parsed.timestamp
        )
    }

    // MARK: - JSON Parsing Helpers

    private func extractObjectArray(from data: Data, keys: [String]) -> [[String: Any]] {
        let parsed = try? JSONSerialization.jsonObject(with: data)
        if let list = parsed as? [[String: Any]] {
            return list
        }
        if let obj = parsed as? [String: Any] {
            for key in keys {
                if let list = obj[key] as? [[String: Any]] {
                    return list
                }
            }
        }
        return []
    }

    private func extractActiveStatuses(from data: Data) -> [String: String?] {
        let parsed = try? JSONSerialization.jsonObject(with: data)
        var result: [String: String?] = [:]

        func ingestMap(_ map: [String: Any]) {
            for (sid, rawValue) in map {
                if let info = rawValue as? [String: Any] {
                    let kind = (info["type"] as? String)?.lowercased() ?? ""
                    let status = (info["status"] as? String)?.lowercased() ?? ""
                    if kind == "busy" || kind == "retry" || kind == "running" || status == "busy" || status == "running" {
                        result[sid] = info["message"] as? String
                    }
                } else if let str = rawValue as? String {
                    let lower = str.lowercased()
                    if lower == "busy" || lower == "retry" || lower == "running" {
                        result[sid] = nil
                    }
                } else if let active = rawValue as? Bool, active {
                    result[sid] = nil
                }
            }
        }

        if let dict = parsed as? [String: Any] {
            if let dataDict = dict["data"] as? [String: Any] {
                ingestMap(dataDict)
            } else if let dataArr = dict["data"] as? [String] {
                for sid in dataArr { result[sid] = nil }
            } else {
                ingestMap(dict)
            }
        } else if let list = parsed as? [String] {
            for sid in list { result[sid] = nil }
        } else if let list = parsed as? [[String: Any]] {
            for item in list {
                if let sid = (item["id"] as? String) ?? (item["sessionID"] as? String) {
                    result[sid] = item["message"] as? String
                }
            }
        }
        return result
    }

    private func parseMessages(_ messages: [[String: Any]], sessionID: String) -> (agentRole: String?, modelID: String?, errorMessage: String?, subagents: [SubagentTaskHint]) {
        var agentRole: String?
        var modelID: String?
        var errorMessage: String?
        var subagents: [SubagentTaskHint] = []

        for entry in messages {
            let info = (entry["info"] as? [String: Any]) ?? entry
            if let role = info["agent"] as? String, !role.isEmpty {
                agentRole = role
            }
            if let mid = extractModelID(from: info) {
                modelID = mid
            }
            if let err = extractErrorMessage(info["error"]) {
                errorMessage = err
            }
            if let parts = entry["parts"] as? [[String: Any]] {
                for part in parts {
                    if let hint = extractSubagentHint(from: part, parentSessionID: sessionID) {
                        subagents.append(hint)
                    }
                }
            }
        }
        return (agentRole, modelID, errorMessage, subagents)
    }

    private func extractSubagentHint(from part: [String: Any], parentSessionID: String) -> SubagentTaskHint? {
        let ptype = (part["type"] as? String)?.lowercased() ?? ""

        if ptype == "subtask" {
            let agent = (part["agent"] as? String) ?? "subagent"
            let desc = (part["description"] as? String) ?? ""
            let id = (part["id"] as? String) ?? "\(parentSessionID):\(agent):\(desc)"
            return SubagentTaskHint(
                key: id,
                parentSessionID: parentSessionID,
                linkedSessionID: nil,
                subagentType: agent,
                description: desc,
                status: .running,
                startedAt: nil,
                updatedAt: nil
            )
        }

        if ptype == "tool" {
            let tool = (part["tool"] as? String)?.lowercased() ?? ""
            guard tool == "task" || tool == "subagent" else { return nil }
            let state = (part["state"] as? [String: Any]) ?? [:]
            let input = (state["input"] as? [String: Any]) ?? [:]
            let meta = (state["metadata"] as? [String: Any]) ?? [:]
            let time = (state["time"] as? [String: Any]) ?? [:]

            let statusRaw = (state["status"] as? String)?.lowercased() ?? "running"
            let status: NodeStatus
            switch statusRaw {
            case "completed": status = .completed
            case "error": status = .error
            case "pending", "running": status = .running
            default: status = .idle
            }

            let subagentType = (input["subagent_type"] as? String)
                ?? (input["agent"] as? String)
                ?? "subagent"
            let description = (input["description"] as? String)
                ?? (state["title"] as? String)
                ?? ""
            let linkedID = (meta["sessionId"] as? String)
                ?? (meta["sessionID"] as? String)
                ?? (input["session_id"] as? String)
            let callID = (part["callID"] as? String)
                ?? (part["id"] as? String)
                ?? "\(parentSessionID):\(subagentType):\(description)"

            let startedAt = (time["start"] as? Double).map { DateHelpers.fromMillis($0) }
            let updatedAt = (time["end"] as? Double).map { DateHelpers.fromMillis($0) } ?? startedAt

            return SubagentTaskHint(
                key: callID,
                parentSessionID: parentSessionID,
                linkedSessionID: linkedID,
                subagentType: subagentType,
                description: description,
                status: status,
                startedAt: startedAt,
                updatedAt: updatedAt
            )
        }

        return nil
    }

    private func mergeSessionDict(existing: [String: Any]?, incoming: [String: Any]) -> [String: Any] {
        guard var merged = existing else { return incoming }
        for (k, v) in incoming {
            if let str = v as? String, str.isEmpty { continue }
            merged[k] = v
        }
        return merged
    }

    private func extractModelID(from item: [String: Any]) -> String? {
        if let mid = item["modelID"] as? String, !mid.isEmpty { return mid }
        if let modelObj = item["model"] as? [String: Any],
           let mid = modelObj["modelID"] as? String, !mid.isEmpty {
            return mid
        }
        if let modelStr = item["model"] as? String, !modelStr.isEmpty { return modelStr }
        return nil
    }

    private func extractErrorMessage(_ value: Any?) -> String? {
        guard let value else { return nil }
        if let str = value as? String, !str.isEmpty { return EventClassifiers.truncate(str, limit: 160) }
        if let dict = value as? [String: Any] {
            if let data = dict["data"] as? [String: Any], let msg = data["message"] as? String, !msg.isEmpty {
                return EventClassifiers.truncate(msg, limit: 160)
            }
            if let msg = dict["message"] as? String, !msg.isEmpty { return EventClassifiers.truncate(msg, limit: 160) }
            if let name = dict["name"] as? String, !name.isEmpty { return name }
        }
        return nil
    }

    private func sessionCreatedDate(_ item: [String: Any]) -> Date? {
        guard let time = item["time"] as? [String: Any],
              let created = time["created"] as? Double else { return nil }
        return DateHelpers.fromMillis(created)
    }

    private func sessionUpdatedDate(_ item: [String: Any]) -> Date? {
        guard let time = item["time"] as? [String: Any],
              let updated = time["updated"] as? Double else { return nil }
        return DateHelpers.fromMillis(updated)
    }

    private func sessionUpdatedMillis(_ item: [String: Any]?) -> Double {
        guard let time = item?["time"] as? [String: Any],
              let updated = time["updated"] as? Double else { return 0 }
        return updated
    }

    // MARK: - Import / Export

    func importJSONLFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json, .plainText]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.title = "Import OpenCode NDJSON Trace"
        guard panel.runModal() == .OK, let url = panel.url,
              let content = try? String(contentsOf: url, encoding: .utf8) else { return }

        stopMonitoring()
        clearAll()
        var imported = 0
        for line in content.split(whereSeparator: \.isNewline) {
            if ingestNDJSONLine(String(line)) {
                imported += 1
            }
        }
        scope = .all
        connectionNote = "Imported \(url.lastPathComponent) (\(imported) events)"
    }

    func exportJSONLFile() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "opencode-agents.jsonl"
        panel.title = "Export Events as NDJSON"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let content = events.reversed().map { $0.toNDJSONLine() }.joined(separator: "\n") + "\n"
        try? content.write(to: url, atomically: true, encoding: .utf8)
    }

    @discardableResult
    func ingestNDJSONLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        guard (obj["source"] as? String ?? "opencode") == "opencode" else { return false }
        let eventType = (obj["event_type"] as? String) ?? "event"
        let summary = (obj["summary"] as? String) ?? ""
        if EventClassifiers.shouldIgnoreNoise(eventType: eventType, summary: summary, rawText: trimmed) {
            return false
        }
        let ts = (obj["timestamp"] as? String).flatMap { DateHelpers.parseISO($0) } ?? Date()
        let payload = obj["payload"] as? [String: Any]
        ingestSSEEnvelope(RawEventEnvelope(
            timestamp: ts,
            source: "opencode",
            channel: (obj["channel"] as? String) ?? "import",
            directory: payload?["directory"] as? String,
            eventType: eventType,
            summary: summary,
            payload: payload,
            rawText: trimmed
        ))
        return true
    }

    // MARK: - Store Mutations

    private func appendEvent(
        nodeID: String?,
        timestamp: Date,
        channel: String,
        eventType: String,
        summary: String,
        rawJSON: String
    ) {
        let record = EventRecord(
            timestamp: timestamp,
            nodeID: nodeID,
            source: "opencode",
            channel: channel,
            eventType: eventType,
            summary: summary,
            rawJSON: rawJSON
        )
        events.insert(record, at: 0)
        if events.count > 1500 {
            events.removeLast(events.count - 1500)
        }
    }

    private func upsertNode(
        id: String,
        parentID: String?,
        kind: NodeKind,
        name: String,
        agentRole: String?,
        directory: String?,
        status: NodeStatus,
        model: String?,
        detail: String,
        command: String?,
        startedAt: Date,
        updatedAt: Date
    ) {
        if var existing = flatNodes[id] {
            existing.status = status
            existing.detail = detail
            existing.updatedAt = max(existing.updatedAt, updatedAt)
            if existing.kind != kind && kind == .subagent { existing.kind = kind }
            if !name.isEmpty && (existing.name.isEmpty || id.hasSuffix(":\(existing.name)") || name.contains(" · ") || !existing.name.contains(" · ")) {
                existing.name = name
            }
            if let agentRole, !agentRole.isEmpty { existing.agentRole = agentRole }
            if let directory, !directory.isEmpty { existing.directory = directory }
            if let model, !model.isEmpty { existing.model = model }
            if let command, !command.isEmpty { existing.command = command }
            if let parentID {
                existing.parentID = parentID
                rootOrder.removeAll { $0 == id }
            }
            flatNodes[id] = existing
        } else {
            let node = AgentNode(
                id: id,
                parentID: parentID,
                kind: kind,
                name: name,
                agentRole: agentRole,
                directory: directory,
                source: "opencode",
                status: status,
                model: model,
                detail: detail,
                command: command,
                startedAt: startedAt,
                updatedAt: updatedAt,
                tokenCount: 0
            )
            flatNodes[id] = node
            if parentID == nil && !rootOrder.contains(id) {
                rootOrder.append(id)
            }
            if selectedNodeID == nil {
                selectedNodeID = id
            }
        }
    }

    func loadDemoHierarchy() {
        stopMonitoring()
        clearAll()
        let now = Date()
        let demo: [AgentNode] = [
            AgentNode(id: "session:ses_orch", parentID: nil, kind: .agent, name: "orchestrator · Atlas refactor", agentRole: "orchestrator", directory: "~/projects/atlas-api", source: "opencode", status: .running, model: "qwen2.5-coder-14b-instruct", detail: "Coordinating 3 subagents across parser & tests", command: "session=ses_orch", startedAt: now.addingTimeInterval(-182), updatedAt: now, tokenCount: 0),
            AgentNode(id: "session:ses_explore", parentID: "session:ses_orch", kind: .subagent, name: "explore · Map parser call sites", agentRole: "explore", directory: "~/projects/atlas-api", source: "opencode", status: .running, model: "qwen2.5-coder-7b-instruct", detail: "Scanning src/ingest callers", command: "session=ses_explore", startedAt: now.addingTimeInterval(-120), updatedAt: now.addingTimeInterval(-2), tokenCount: 0),
            AgentNode(id: "session:ses_tests", parentID: "session:ses_orch", kind: .subagent, name: "general · Run integration tests", agentRole: "general", directory: "~/projects/atlas-api", source: "opencode", status: .running, model: "qwen2.5-coder-14b-instruct", detail: "Running parser & retry suites", command: "session=ses_tests", startedAt: now.addingTimeInterval(-74), updatedAt: now.addingTimeInterval(-1), tokenCount: 0),
            AgentNode(id: "session:ses_review", parentID: "session:ses_orch", kind: .subagent, name: "review · Strict type check", agentRole: "review", directory: "~/projects/atlas-api", source: "opencode", status: .error, model: "qwen2.5-coder-7b-instruct", detail: "Unused import in retry.test.ts:14", command: "session=ses_review", startedAt: now.addingTimeInterval(-98), updatedAt: now.addingTimeInterval(-42), tokenCount: 0),
        ]
        for node in demo {
            flatNodes[node.id] = node
            if node.parentID == nil { rootOrder.append(node.id) }
        }
        events = [
            EventRecord(timestamp: now.addingTimeInterval(-2), nodeID: "session:ses_tests", source: "opencode", channel: "poll", eventType: "subagent.started", summary: "general · Run integration tests — Running parser & retry suites", rawJSON: "{\"id\":\"session:ses_tests\",\"status\":\"running\"}"),
            EventRecord(timestamp: now.addingTimeInterval(-42), nodeID: "session:ses_review", source: "opencode", channel: "poll", eventType: "subagent.error", summary: "review · Strict type check — Unused import in retry.test.ts:14", rawJSON: "{\"id\":\"session:ses_review\",\"status\":\"error\"}"),
            EventRecord(timestamp: now.addingTimeInterval(-120), nodeID: "session:ses_explore", source: "opencode", channel: "poll", eventType: "subagent.started", summary: "explore · Map parser call sites — Scanning src/ingest callers", rawJSON: "{\"id\":\"session:ses_explore\",\"status\":\"running\"}"),
            EventRecord(timestamp: now.addingTimeInterval(-182), nodeID: "session:ses_orch", source: "opencode", channel: "poll", eventType: "agent.started", summary: "orchestrator · Atlas refactor is running", rawJSON: "{\"id\":\"session:ses_orch\",\"status\":\"running\"}"),
        ]
        scope = .running
        selectedNodeID = "session:ses_orch"
        connectionNote = "Demo agents — click Connect for live OpenCode"
    }
}
