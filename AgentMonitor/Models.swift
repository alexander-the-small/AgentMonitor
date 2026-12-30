import Foundation
import SwiftUI

enum Theme {
    private static func rgb(_ r: Double, _ g: Double, _ b: Double) -> Color {
        Color(red: r / 255, green: g / 255, blue: b / 255)
    }
    // soft backgrounds
    static let canvas = rgb(251, 249, 255)
    static let header = rgb(240, 236, 252)
    static let lavender = rgb(232, 224, 255)
    static let mint = rgb(216, 244, 232)
    static let peach = rgb(255, 232, 218)
    // deeper tones of the same hues, readable as text
    static let violet = rgb(112, 92, 184)
    static let teal = rgb(46, 134, 112)
    static let blue = rgb(62, 122, 190)
    static let green = rgb(70, 140, 88)
    static let coral = rgb(196, 90, 92)
}

enum NodeKind: String, Codable, CaseIterable {
    case agent
    case subagent

    var symbolName: String {
        switch self {
        case .agent: return "cpu"
        case .subagent: return "arrow.turn.down.right"
        }
    }

    var label: String {
        switch self {
        case .agent: return "Agent"
        case .subagent: return "Subagent"
        }
    }
}

enum NodeStatus: String, Codable {
    case running
    case idle
    case completed
    case error

    var label: String {
        switch self {
        case .running: return "Running"
        case .idle: return "Idle"
        case .completed: return "Done"
        case .error: return "Error"
        }
    }

    var color: Color {
        switch self {
        case .running: return Theme.blue
        case .idle: return Color.secondary
        case .completed: return Theme.green
        case .error: return Theme.coral
        }
    }
}

struct AgentNode: Identifiable, Hashable {
    let id: String
    var parentID: String?
    var kind: NodeKind
    var name: String
    var agentRole: String?
    var directory: String?
    var source: String
    var status: NodeStatus
    var model: String?
    var detail: String
    var command: String?
    var startedAt: Date
    var updatedAt: Date
    var tokenCount: Int
    var children: [AgentNode] = []

    var optionalChildren: [AgentNode]? {
        children.isEmpty ? nil : children
    }

    var elapsedSeconds: TimeInterval {
        max(0, (status == .running ? Date() : updatedAt).timeIntervalSince(startedAt))
    }

    static func == (lhs: AgentNode, rhs: AgentNode) -> Bool {
        lhs.id == rhs.id &&
        lhs.parentID == rhs.parentID &&
        lhs.kind == rhs.kind &&
        lhs.name == rhs.name &&
        lhs.agentRole == rhs.agentRole &&
        lhs.directory == rhs.directory &&
        lhs.status == rhs.status &&
        lhs.detail == rhs.detail &&
        lhs.model == rhs.model &&
        lhs.tokenCount == rhs.tokenCount &&
        lhs.updatedAt == rhs.updatedAt &&
        lhs.children == rhs.children
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

struct EventRecord: Identifiable {
    let id = UUID()
    let timestamp: Date
    let nodeID: String?
    let source: String
    let channel: String
    let eventType: String
    let summary: String
    let rawJSON: String

    func toNDJSONLine() -> String {
        var payloadObj: Any = ["raw": rawJSON]
        if let data = rawJSON.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) {
            payloadObj = parsed
        }
        let dict: [String: Any] = [
            "timestamp": DateHelpers.isoFormatter.string(from: timestamp),
            "source": source,
            "channel": channel,
            "event_type": eventType,
            "summary": summary,
            "payload": payloadObj,
        ]
        guard let encoded = try? JSONSerialization.data(withJSONObject: dict),
              let line = String(data: encoded, encoding: .utf8) else {
            return rawJSON
        }
        return line
    }
}

enum SidebarScope: String, CaseIterable, Identifiable {
    case running = "Running"
    case all = "All Agents"
    case agents = "Agents"
    case subagents = "Subagents"
    case errors = "Errors"

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .running: return "bolt.circle"
        case .all: return "list.bullet.indent"
        case .agents: return "cpu"
        case .subagents: return "arrow.branch"
        case .errors: return "exclamationmark.triangle"
        }
    }
}

enum DisplayMode: String, CaseIterable, Identifiable {
    case tree = "Hierarchy"
    case graph = "Graph"

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .tree: return "list.bullet.indent"
        case .graph: return "point.3.connected.trianglepath.dotted"
        }
    }
}

enum DateHelpers {
    static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static let isoPlainFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    static let fullTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    static func parseISO(_ value: String) -> Date? {
        isoFormatter.date(from: value) ?? isoPlainFormatter.date(from: value)
    }

    static func fromMillis(_ ms: Double) -> Date {
        Date(timeIntervalSince1970: ms / 1000.0)
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        if seconds < 60 {
            return "\(Int(seconds))s"
        }
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return String(format: "%dm %02ds", mins, secs)
    }
}
