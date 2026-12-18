import ActionDSL
import Foundation

/// Short, local structural history for a single page task. No labels, URLs,
/// field values, screenshots, selected text or instructions are copied here.
public struct PageProgress: Sendable {
    private var pageID: Int?
    private var positions: [Int: CGPoint] = [:]
    private var history: [String] = []

    public init() {}

    public mutating func record(_ page: UIElementNode, turn: Int, transform: CoordinateTransform) -> String {
        guard page.role == "AXWebArea" else { self = Self(); return "" }
        if pageID != page.id { self = Self(); pageID = page.id }
        var current = [Int: CGPoint]()
        var focus = ""
        func visit(_ node: UIElementNode) {
            guard node.subrole != "AXSecureTextField" else { return }
            if node.isEnabled && node.isInteractiveRole, let frame = node.frame,
               let point = transform.toPicturePoint(desktopPoint: CGPoint(x: frame.midX, y: frame.midY)) {
                current[node.id] = point
                if node.isFocused {
                    focus = "focus #\(node.id)" + (node.selectionLength.map { " selected=\($0)" } ?? "")
                }
            }
            for child in node.children { visit(child) }
        }
        visit(page)
        var changes = [String]()
        let entered = current.keys.filter { positions[$0] == nil }.sorted()
        let left = positions.keys.filter { current[$0] == nil }.sorted()
        let moved = current.keys.sorted().compactMap { id -> String? in
            guard let now = current[id], let then = positions[id],
                  abs(now.x - then.x) > 1 || abs(now.y - then.y) > 1 else { return nil }
            return "#\(id) (\(Int(then.x)),\(Int(then.y)))→(\(Int(now.x)),\(Int(now.y)))"
        }
        for (verb, ids) in [("appeared", entered), ("disappeared", left)] where !ids.isEmpty {
            changes.append(verb + " " + ids.prefix(8).map { "#\($0)" }.joined(separator:",") + (ids.count > 8 ? ",…" : ""))
        }
        if !moved.isEmpty { changes.append("moved " + moved.prefix(3).joined(separator:", ")) }
        if changes.isEmpty { changes.append("same control IDs and positions") }
        if !focus.isEmpty { changes.append(focus) }
        positions = current
        history.append("T\(turn) " + changes.joined(separator:" · "))
        if history.count > 20 { history.removeFirst() }
        return "\nObserved page changes in picture pixels (historical IDs, never target them without a fresh match):\n" +
            history.joined(separator:"\n") + "\n"
    }
}
