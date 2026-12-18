import ActionDSL
import Foundation
import AppKit

extension UIElementNode {
    /// A WebKit scrollable div may be an AXGroup rather than AXScrollArea.
    /// Apply its clip before the tree pruner collapses unnamed containers.
    func visibleWebTree(in clip: CGRect? = nil, insidePage: Bool = false) -> UIElementNode? {
        let page = insidePage || role == "AXWebArea"
        var limit = clip
        var node = self
        if page, subrole == "AXSecureTextField" { return nil }
        if let frame, !frame.isEmpty {
            let visible = clip?.intersection(frame) ?? frame
            if page {
                guard !visible.isEmpty else { return nil }
                // A partially visible button must not receive a substitute click
                // point. Its real center might land on an unrelated sibling.
                if isInteractiveRole && !visible.contains(CGPoint(x: frame.midX, y: frame.midY)) { return nil }
                if !isInteractiveRole { node.frame = visible }
            }
            if page || ["AXWindow", "AXScrollArea", "AXGroup", "AXSplitGroup"].contains(role) {
                limit = visible
            }
        } else if page && (role == "AXWebArea" || role == "AXScrollArea") {
            return nil
        }
        node.children = children.compactMap { $0.visibleWebTree(in: limit, insidePage: page) }
        return node
    }

    var groupName: String? {
        guard ["AXGroup", "AXRow", "AXOutlineRow", "AXList", "AXRadioGroup"].contains(role),
              let name = [title, descriptionText].compactMap({ $0 }).first(where: { !$0.isEmpty }) else { return nil }
        return String(name.prefix(44)).replacingOccurrences(of: "\n", with: " ")
    }

    /// Keep a full URL only in the local navigation verifier.
    func withoutPageURLs() -> Self {
        var node = self
        node.url = nil
        node.children = children.map { $0.withoutPageURLs() }
        return node
    }
}

extension AccessibilitySnapshot {
    /// Fail closed for split views, missing geometry and secure input. Never
    /// substitute the window for a page if the page disappears during inspect.
    public func pageOnly(in display: CGRect) -> AccessibilitySnapshot? {
        guard !isSecureInputActive, let root, let document = root.uniqueWebDocument,
              let page = root.visibleWebTree(in: display)?.uniqueWebDocument,
              page.id == document.id, let bounds = page.frame, !bounds.isEmpty else { return nil }
        return AccessibilitySnapshot(appName: appName, bundleID: bundleID, windowTitle: nil,
            isSecureInputActive: false, selectedText: nil, focusedElementSummary: nil,
            root: page.withoutPageURLs(), captureMs: captureMs)
    }
}

/// Only actions whose target can be checked against the observed page.
public enum PageAction {
    case passive
    case control(UIElementNode, focus: Bool)
    case pointer(CGPoint)
    case editing
    case observeChange

    public static func requested(in input: String) -> Bool {
        input.split(maxSplits: 1, whereSeparator: \.isWhitespace).first?.lowercased() == "/page"
    }

    public static func resolve(_ action: DesktopAction, root: UIElementNode, transform: CoordinateTransform) -> Self? {
        guard root.role == "AXWebArea", let bounds = root.frame else { return nil }
        switch action {
        case .inspect, .done, .stop, .status, .wait, .sleep, .local(.waitFor(.changed, _)), .local(.waitFor(.settled, _)):
            return .passive
        case .local(.waitFor(.semantic, _)), .local(.waitFor(.element, _)):
            return .observeChange
        case let .click(.left, _, point?), let .scroll(_, _, point?):
            guard transform.primaryRegion.pictureRect.contains(point),
                  case let .desktopPoint(pt, _) = transform.resolve(picturePoint: point),
                  bounds.contains(pt) else { return nil }
            return .pointer(pt)
        case .text: return .editing
        case let .press(keys):
            return [["cmd","a"], ["command","a"], ["backspace"], ["delete"]].contains(keys) ? .editing : nil
        case let .local(.focus(query)), let .local(.press(query)), let .clickText(query, .left, 1, _):
            let nodes = root.matches(query).filter { $0.isInteractiveRole && $0.frame != nil }
            let target: UIElementNode
            if case let .clickText(_, _, _, hint?) = action {
                let hits = nodes.filter { node in
                    guard let frame = node.frame else { return false }
                    return transform.toPictureRect(desktopRect: frame).contains(hint)
                }
                guard hits.count == 1, let hit = hits.first else { return nil }
                target = hit
            } else {
                guard nodes.count == 1, let hit = nodes.first else { return nil }
                target = hit
            }
            guard let rect = target.frame, bounds.contains(CGPoint(x: rect.midX, y: rect.midY)) else { return nil }
            if case .local(.focus) = action { return .control(target, focus: true) }
            return .control(target, focus: false)
        default: return nil
        }
    }
}

public enum PageChange: Sendable {
    case changed, timedOut, identityLost

    public var note: String {
        switch self {
        case .changed:
            "Visible page changed. Requested condition NOT evaluated. Check the fresh observation for the result or a loading state."
        case .timedOut:
            "No visible page change before timeout. Requested condition NOT evaluated. Check the latest visible text."
        case .identityLost:
            "Page identity lost. Do not rely on the previous observation."
        }
    }
}

extension AXSnapshotter {
    /// A page change requests a new observation, never a claim that the
    /// model's natural-language condition succeeded. No secondary vision API.
    public func waitForPageChange(from page: UIElementNode, in app: NSRunningApplication,
                                  display: CGRect) async throws -> PageChange {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(2600))
        repeat {
            try await Task.sleep(for: .milliseconds(130))
            let fresh = captureSnapshot(for: app, raw: true, includeWindowContext: false)
            guard let tree = fresh.pageOnly(in: display)?.root, tree.id == page.id else {
                return .identityLost
            }
            if tree != page {
                return .changed
            }
        } while ContinuousClock.now < deadline
        return .timedOut
    }
}
