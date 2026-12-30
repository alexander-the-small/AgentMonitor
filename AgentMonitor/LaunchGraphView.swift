import SwiftUI

private struct GraphPositionedNode: Identifiable {
    let node: AgentNode
    let x: CGFloat
    let y: CGFloat
    var id: String { node.id }
}

private struct GraphEdge: Identifiable {
    let id: String
    let from: CGPoint
    let to: CGPoint
    let isActive: Bool
}

struct LaunchGraphView: View {
    let roots: [AgentNode]
    @Binding var selectedNodeID: String?
    let traffic: [String: TokenTraffic]
    let firstPromptTime: [String: Date]

    private let nodeWidth: CGFloat = 236
    private let nodeHeight: CGFloat = 108
    private let colGap: CGFloat = 56
    private let rowGap: CGFloat = 16
    private let padX: CGFloat = 28
    private let padY: CGFloat = 24

    private func computeLayout() -> (nodes: [GraphPositionedNode], edges: [GraphEdge], size: CGSize) {
        var positioned: [GraphPositionedNode] = []
        var edges: [GraphEdge] = []
        var currentRow: CGFloat = 0
        var maxDepth = 0

        func visit(_ node: AgentNode, depth: Int) -> GraphPositionedNode {
            maxDepth = max(maxDepth, depth)
            let x = padX + CGFloat(depth) * (nodeWidth + colGap)

            if node.children.isEmpty {
                let y = padY + currentRow * (nodeHeight + rowGap)
                currentRow += 1
                let item = GraphPositionedNode(node: node, x: x, y: y)
                positioned.append(item)
                return item
            }

            let childItems = node.children.map { visit($0, depth: depth + 1) }
            let minY = childItems.first?.y ?? padY
            let maxY = childItems.last?.y ?? padY
            let y = (minY + maxY) / 2
            let item = GraphPositionedNode(node: node, x: x, y: y)
            positioned.append(item)

            for child in childItems {
                edges.append(GraphEdge(
                    id: "\(node.id)->\(child.id)",
                    from: CGPoint(x: x + nodeWidth, y: y + nodeHeight / 2),
                    to: CGPoint(x: child.x, y: child.y + nodeHeight / 2),
                    isActive: child.node.status == .running
                ))
            }
            return item
        }

        for (index, root) in roots.enumerated() {
            _ = visit(root, depth: 0)
            if index < roots.count - 1 {
                currentRow += 0.5
            }
        }

        let width = max(640, padX * 2 + CGFloat(maxDepth + 1) * nodeWidth + CGFloat(maxDepth) * colGap)
        let height = max(320, padY * 2 + max(1, currentRow) * (nodeHeight + rowGap))
        return (positioned, edges, CGSize(width: width, height: height))
    }

    var body: some View {
        let layout = computeLayout()

        if roots.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                Text("No running agents or subagents match the active filter.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView([.horizontal, .vertical]) {
                ZStack(alignment: .topLeading) {
                    Canvas { context, _ in
                        for edge in layout.edges {
                            var path = Path()
                            let midX = edge.from.x + (edge.to.x - edge.from.x) * 0.5
                            path.move(to: edge.from)
                            path.addCurve(
                                to: edge.to,
                                control1: CGPoint(x: midX, y: edge.from.y),
                                control2: CGPoint(x: midX, y: edge.to.y)
                            )
                            let color = edge.isActive
                                ? Theme.violet.opacity(0.8)
                                : Color.secondary.opacity(0.35)
                            context.stroke(path, with: .color(color), lineWidth: edge.isActive ? 1.8 : 1.2)
                        }
                    }

                    ForEach(layout.nodes) { item in
                        GraphNodeCard(
                            node: item.node,
                            isSelected: item.node.id == selectedNodeID,
                            tokens: traffic[item.node.id] ?? TokenTraffic(),
                            promptTime: item.node.kind == .agent ? firstPromptTime[item.node.id] : nil
                        )
                        .frame(width: nodeWidth, height: nodeHeight)
                        .position(x: item.x + nodeWidth / 2, y: item.y + nodeHeight / 2)
                        .onTapGesture {
                            selectedNodeID = item.node.id
                        }
                    }
                }
                .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
            }
            .background(Theme.canvas)
        }
    }
}

private struct GraphNodeCard: View {
    let node: AgentNode
    let isSelected: Bool
    let tokens: TokenTraffic
    let promptTime: Date?

    var body: some View {
        let accent = node.kind == .agent ? Theme.violet : Theme.teal

        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(node.agentRole ?? node.kind.label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(accent)
                    .lineLimit(1)
                Spacer()
                HStack(spacing: 4) {
                    if node.status == .running {
                        Circle()
                            .fill(node.status.color)
                            .frame(width: 6, height: 6)
                    }
                    Text(node.status.label)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(node.status.color)
                }
            }

            Text(node.name)
                .font(.system(size: 12.5, weight: .semibold))
                .lineLimit(1)

            HStack {
                Text(node.model ?? DateHelpers.clockFormatter.string(from: node.updatedAt))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Text(DateHelpers.formatDuration(node.elapsedSeconds))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if let promptTime {
                Text("First prompt: " + DateHelpers.fullTimestampFormatter.string(from: promptTime))
                    .font(.caption2.monospacedDigit())
                    .lineLimit(1)
            }

            HStack(spacing: 8) {
                Text("↓ in \(tokens.input.formatted())" + (tokens.newInput > 0 ? " (+\(tokens.newInput.formatted()))" : ""))
                Spacer()
                Text("↑ out \(tokens.output.formatted())" + (tokens.newOutput > 0 ? " (+\(tokens.newOutput.formatted()))" : ""))
            }
            .font(.caption2.monospacedDigit())
            .lineLimit(1)
            .minimumScaleFactor(0.7)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(isSelected ? Theme.peach : (node.kind == .agent ? Theme.lavender : Theme.mint))
                .shadow(color: .black.opacity(0.08), radius: 4, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(isSelected ? Theme.violet : Color.secondary.opacity(0.28), lineWidth: isSelected ? 1.5 : 1)
        )
    }
}
