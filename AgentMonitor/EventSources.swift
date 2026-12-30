import Foundation

struct RawEventEnvelope: Sendable {
    let timestamp: Date
    let source: String
    let channel: String
    let directory: String?
    let eventType: String
    let summary: String
    let payload: [String: Any]?
    let rawText: String
}

struct ParsedOpenCodeLogLine {
    let timestamp: Date
    let level: String
    let service: String
    let sessionID: String
    let parentID: String?
    let agent: String?
    let status: NodeStatus?
    let eventType: String
    let summary: String
    let raw: String
}

// MARK: - Network

actor Network {
    static let shared = Network()

    func buildURL(base: String, path: String, directory: String? = nil, queryItems: [URLQueryItem] = []) -> URL? {
        let cleanBase = base.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let cleanPath = path.hasPrefix("/") ? path : "/\(path)"
        guard var components = URLComponents(string: cleanBase + cleanPath) else { return nil }
        var items = queryItems
        if let directory, !directory.isEmpty {
            items.append(URLQueryItem(name: "directory", value: directory))
        }
        if !items.isEmpty {
            components.queryItems = items
        }
        return components.url
    }

    func makeRequest(
        _ url: URL,
        username: String = "opencode",
        password: String? = nil,
        directory: String? = nil,
        accept: String? = nil,
        timeout: TimeInterval = 12
    ) -> URLRequest {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = timeout
        if let accept, !accept.isEmpty {
            request.setValue(accept, forHTTPHeaderField: "Accept")
        }
        if let directory, !directory.isEmpty {
            request.setValue(directory, forHTTPHeaderField: "x-opencode-directory")
        }
        if let password, !password.isEmpty {
            let user = username.isEmpty ? "opencode" : username
            let credentials = "\(user):\(password)"
            if let data = credentials.data(using: .utf8) {
                request.setValue("Basic \(data.base64EncodedString())", forHTTPHeaderField: "Authorization")
            }
        }
        return request
    }

    func getData(
        _ url: URL,
        username: String = "opencode",
        password: String? = nil,
        directory: String? = nil
    ) async throws -> Data {
        let request = makeRequest(url, username: username, password: password, directory: directory)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw NSError(
                domain: "OpenCode",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "Auth failed – check password"]
            )
        }
        guard (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return data
    }
}

enum EventClassifiers {
    static func truncate(_ text: String, limit: Int = 200) -> String {
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if collapsed.count <= limit {
            return collapsed
        }
        let end = collapsed.index(collapsed.startIndex, offsetBy: max(0, limit - 1))
        return "\(collapsed[..<end])…"
    }

    static func parseSSEBlock(_ lines: [String]) -> (eventType: String, directory: String?, payload: [String: Any]?, raw: String)? {
        var eventName: String?
        var dataLines: [String] = []

        for line in lines {
            if line.isEmpty || line.hasPrefix(":") { continue }
            if line.hasPrefix("event:") {
                eventName = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("data:") {
                let value = String(line.dropFirst(5))
                dataLines.append(value.hasPrefix(" ") ? String(value.dropFirst()) : value)
            }
        }

        if eventName == nil && dataLines.isEmpty {
            return nil
        }

        let rawData = dataLines.joined(separator: "\n")
        if rawData == "[DONE]" {
            return (eventName ?? "stream.done", nil, ["done": true], lines.joined(separator: "\n"))
        }

        var payload: [String: Any]?
        var directory: String?
        if let data = rawData.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let dir = parsed["directory"] as? String, !dir.isEmpty {
                directory = dir
            }
            // `/global/event` wraps events as { "directory": "...", "payload": { "type": "...", "properties": {...} } }
            if let inner = parsed["payload"] as? [String: Any], inner["type"] is String {
                payload = inner
            } else {
                payload = parsed
            }
        } else if !rawData.isEmpty {
            payload = ["raw": rawData]
        }

        let resolvedType = eventName ?? (payload?["type"] as? String) ?? "message"
        return (resolvedType, directory, payload, lines.joined(separator: "\n"))
    }

    /// Parses OpenCode's structured log lines (`timestamp=... level=... service=...` or `INFO 2026-... service=...`)
    /// and returns a result ONLY when the line carries a real session/agent/subagent lifecycle signal.
    /// Raw server.log chatter returns nil so it never pollutes the interface.
    static func parseOpenCodeLogLine(_ raw: String) -> ParsedOpenCodeLogLine? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let kv = parseKeyValues(trimmed)
        let level = (kv["level"] ?? extractLeadingLevel(trimmed) ?? "").uppercased()
        let service = (kv["service"] ?? "").lowercased()
        let message = (kv["message"] ?? kv["msg"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerMsg = message.lowercased()
        let lowerAll = trimmed.lowercased()

        // Drop HTTP/model-discovery/server noise immediately
        if lowerAll.contains("/v1/models") ||
            lowerAll.contains("/api/v0/models") ||
            lowerAll.contains("/api/models") ||
            lowerAll.contains("listing models") ||
            lowerAll.contains("models listed") ||
            lowerAll.contains("received request:") ||
            lowerAll.contains("server.log") ||
            service == "lsp" ||
            service == "watcher" ||
            service == "snapshot" ||
            service == "vcs" ||
            service == "file" {
            return nil
        }

        let sessionID = kv["sessionID"]
            ?? kv["sessionId"]
            ?? kv["session_id"]
            ?? extractSessionIDToken(trimmed)
        guard let sessionID, !sessionID.isEmpty else { return nil }

        let parentID = kv["parentID"] ?? kv["parentId"] ?? kv["parent_id"]
        let agent = kv["subagent"] ?? kv["agent"] ?? kv["subagent_type"]
        let statusRaw = (kv["status"] ?? "").lowercased()

        var status: NodeStatus?
        var eventType: String?
        if level == "ERROR" || lowerMsg.contains("error") || lowerMsg.contains("failed") || statusRaw == "error" {
            status = .error
            eventType = (parentID != nil || kv["subagent"] != nil) ? "subagent.error" : "agent.error"
        } else if lowerMsg.contains("idle") || lowerMsg.contains("finished") || lowerMsg.contains("completed") || statusRaw == "idle" || statusRaw == "completed" {
            status = lowerMsg.contains("completed") || statusRaw == "completed" ? .completed : .idle
            eventType = (parentID != nil || kv["subagent"] != nil) ? "subagent.idle" : "agent.idle"
        } else if lowerMsg.contains("loop") || lowerMsg.contains("running") || lowerMsg.contains("busy") || lowerMsg.contains("started") || lowerMsg.contains("spawn") || lowerMsg.contains("created") || statusRaw == "busy" || statusRaw == "running" {
            status = .running
            eventType = (parentID != nil || kv["subagent"] != nil) ? "subagent.running" : "agent.running"
        }

        guard let resolvedStatus = status, let resolvedType = eventType else { return nil }

        let ts: Date
        if let rawTS = kv["timestamp"], let parsed = DateHelpers.parseISO(rawTS) {
            ts = parsed
        } else if let isoToken = extractISOTimestamp(trimmed), let parsed = DateHelpers.parseISO(isoToken) {
            ts = parsed
        } else {
            ts = Date()
        }

        let label = agent.map { "\($0) · \(sessionID)" } ?? sessionID
        let summaryText = message.isEmpty ? resolvedType : truncate("\(label) — \(message)", limit: 160)

        return ParsedOpenCodeLogLine(
            timestamp: ts,
            level: level.isEmpty ? "INFO" : level,
            service: service,
            sessionID: sessionID,
            parentID: parentID,
            agent: agent,
            status: resolvedStatus,
            eventType: resolvedType,
            summary: summaryText,
            raw: trimmed
        )
    }

    private static func parseKeyValues(_ line: String) -> [String: String] {
        var result: [String: String] = [:]
        var i = line.startIndex

        while i < line.endIndex {
            while i < line.endIndex && line[i].isWhitespace {
                i = line.index(after: i)
            }
            if i >= line.endIndex { break }

            let keyStart = i
            while i < line.endIndex && line[i] != "=" && !line[i].isWhitespace {
                i = line.index(after: i)
            }
            guard i < line.endIndex, line[i] == "=" else {
                while i < line.endIndex && !line[i].isWhitespace {
                    i = line.index(after: i)
                }
                continue
            }

            let key = String(line[keyStart..<i])
            i = line.index(after: i) // skip '='
            if i >= line.endIndex {
                result[key] = ""
                break
            }

            let value: String
            if line[i] == "\"" {
                i = line.index(after: i)
                var buf = ""
                while i < line.endIndex {
                    let ch = line[i]
                    if ch == "\\", let next = line.index(i, offsetBy: 1, limitedBy: line.endIndex), next < line.endIndex {
                        buf.append(line[next])
                        i = line.index(after: next)
                        continue
                    }
                    if ch == "\"" {
                        i = line.index(after: i)
                        break
                    }
                    buf.append(ch)
                    i = line.index(after: i)
                }
                value = buf
            } else {
                let valStart = i
                while i < line.endIndex && !line[i].isWhitespace {
                    i = line.index(after: i)
                }
                value = String(line[valStart..<i])
            }
            if !key.isEmpty {
                result[key] = value
            }
        }
        return result
    }

    private static func extractLeadingLevel(_ line: String) -> String? {
        for lvl in ["ERROR", "WARN", "INFO", "DEBUG"] {
            if line.hasPrefix(lvl + " ") || line.hasPrefix("[\(lvl)]") {
                return lvl
            }
        }
        return nil
    }

    private static func extractISOTimestamp(_ line: String) -> String? {
        guard let range = line.range(of: #"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z?"#, options: .regularExpression) else {
            return nil
        }
        return String(line[range])
    }

    private static func extractSessionIDToken(_ line: String) -> String? {
        guard let range = line.range(of: #"ses_[A-Za-z0-9_-]+"#, options: .regularExpression) else {
            return nil
        }
        return String(line[range])
    }

    static func shouldIgnoreNoise(eventType: String, summary: String, rawText: String) -> Bool {
        let ev = eventType.lowercased()
        let ignoredTypes: Set<String> = [
            "server.log",
            "log.line",
            "http.get",
            "http.request",
            "model.discovered",
            "model.state_changed",
            "server.reachable",
            "sse.http",
            "sse.closed",
            "sse.error",
            "sse.unexpected",
            "file.watcher.updated",
        ]
        if ignoredTypes.contains(ev) {
            return true
        }
        let haystack = "\(summary) \(rawText)".lowercased()
        let noisyMarkers = [
            "/v1/models",
            "/api/v0/models",
            "/api/models",
            "received request:",
            "get /v1/",
            "post /v1/",
            "get /api/",
            "post /api/",
            "models listed",
            "listing models",
        ]
        return noisyMarkers.contains { haystack.contains($0) }
    }
}

/// Pure Foundation helper for locating OpenCode's rotating `.log` files on macOS.
enum NativeLogPaths {
    static func defaultOpenCodeDirs() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent(".local/share/opencode/log", isDirectory: true),
            home.appendingPathComponent("Library/Application Support/opencode/log", isDirectory: true),
        ]
        return uniqueExistingDirs(candidates)
    }

    static func uniqueExistingDirs(_ urls: [URL]) -> [URL] {
        let fm = FileManager.default
        var seen = Set<String>()
        var result: [URL] = []
        for url in urls {
            let path = url.standardizedFileURL.path
            if !seen.contains(path), fm.fileExists(atPath: path) {
                seen.insert(path)
                result.append(url)
            }
        }
        return result
    }

    static func newestLogFile(in directories: [URL]) -> URL? {
        let fm = FileManager.default
        var newest: (URL, Date)?

        for dir in directories {
            guard let enumerator = fm.enumerator(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for case let fileURL as URL in enumerator {
                guard fileURL.pathExtension.lowercased() == "log",
                      let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                      values.isRegularFile == true,
                      let modDate = values.contentModificationDate else { continue }

                if let current = newest {
                    if modDate > current.1 {
                        newest = (fileURL, modDate)
                    }
                } else {
                    newest = (fileURL, modDate)
                }
            }
        }
        return newest?.0
    }
}
