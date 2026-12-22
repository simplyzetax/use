import ActionDSL
import AppKit
import ApplicationServices
@preconcurrency import Carbon
import CoreGraphics
import Foundation

// MARK: - UI Element Node & Pruned Snapshot

public struct UIElementNode: Sendable, Equatable {
    public var id: Int
    public var role: String
    public var subrole: String?
    public var title: String?
    public var value: String?
    public var descriptionText: String?
    public var url: String?
    public var isEnabled: Bool
    public var isFocused: Bool
    public var selectionLength: Int?
    public var frame: CGRect? // Desktop points
    public var children: [UIElementNode]

    public init(
        id: Int,
        role: String,
        subrole: String? = nil,
        title: String? = nil,
        value: String? = nil,
        descriptionText: String? = nil,
        url: String? = nil,
        isEnabled: Bool = true,
        isFocused: Bool = false,
        selectionLength: Int? = nil,
        frame: CGRect? = nil,
        children: [UIElementNode] = []
    ) {
        self.id = id
        self.role = role
        self.subrole = subrole
        self.title = title
        self.value = value
        self.descriptionText = descriptionText
        self.url = url
        self.isEnabled = isEnabled
        self.isFocused = isFocused
        self.selectionLength = selectionLength
        self.frame = frame
        self.children = children
    }

    public var hasSemanticText: Bool {
        !(title?.isEmpty ?? true) || !(value?.isEmpty ?? true) || !(descriptionText?.isEmpty ?? true) || !(url?.isEmpty ?? true)
    }

    public var webDocument: UIElementNode? {
        if role == "AXWebArea" { return self }
        for child in children { if let page = child.webDocument { return page } }
        return nil
    }

    /// Nested frames belong to their outer document. Multiple sibling
    /// documents (split views, hidden tabs) cannot identify an active URL.
    public var uniqueWebDocumentURL: String? { uniqueWebDocument?.url }

    public var uniqueWebDocument: UIElementNode? {
        var documents = [UIElementNode]()
        func collect(_ node: UIElementNode) {
            guard documents.count < 2 else { return }
            if node.role == "AXWebArea" { documents.append(node); return }
            for child in node.children { collect(child) }
        }
        collect(self)
        return documents.count == 1 ? documents[0] : nil
    }

    public var webOrigin: String? {
        guard let raw = webDocument?.url, let components = URLComponents(string:raw),
              let scheme = components.scheme, let host = components.host else { return nil }
        return scheme.lowercased() + "://" + host.lowercased() + (components.port.map { ":\($0)" } ?? "")
    }

    public func nativeControl(_ selector: String) -> [UIElementNode] {
        guard role != "AXWebArea" else { return [] }
        let match = selector.hasPrefix("#") ? Int(selector.dropFirst()) == id :
            (!label.isEmpty && label.caseInsensitiveCompare(selector) == .orderedSame)
        return (match && isEnabled && isInteractiveRole ? [self] : []) + children.flatMap { $0.nativeControl(selector) }
    }

    public var isInteractiveRole: Bool {
        switch role {
        case "AXButton", "AXLink", "AXTextField", "AXTextArea", "AXCheckBox", "AXRadioButton",
             "AXPopUpButton", "AXMenuButton", "AXMenuItem", "AXTab", "AXSlider", "AXComboBox",
             "AXSearchField", "AXSwitch", "AXCell", "AXRow", "AXOutlineRow":
            return true
        default:
            return false
        }
    }
}

extension UIElementNode {
    public var label: String { [title, descriptionText, value].compactMap { $0 }.first { !$0.isEmpty } ?? "" }

    public func columnCandidates(in bounds: CGRect) -> [UIElementNode] {
        let own = frame.map { bounds.contains(CGPoint(x: $0.midX, y: $0.midY)) && $0.height >= 8 } ?? false
        let usable = own && isEnabled && !label.isEmpty && label.count <= 200 &&
            ["AXStaticText","AXLink","AXRow","AXCell","AXButton","AXHeading"].contains(role)
        return (usable ? [self] : []) + children.flatMap { $0.columnCandidates(in: bounds) }
    }

    public func matches(_ selector: String) -> [UIElementNode] {
        let direct = selector.hasPrefix("#") ? Int(selector.dropFirst()) == id :
            (!selector.isEmpty && label.caseInsensitiveCompare(selector) == .orderedSame)
        return (direct && isEnabled ? [self] : []) + children.flatMap { $0.matches(selector) }
    }

    /// Rebuild hints on the next observation. Never retain IDs or coordinates
    /// from a failed click, and never use this list to select a control locally.
    public func disambiguation(for query: String, transform: CoordinateTransform) -> String? {
        guard !query.hasPrefix("#"), matches(query).count > 1 else { return nil }
        var entries = [String]()
        func visit(_ node: UIElementNode, parent: String?, web: Bool) {
            guard entries.count < 6 else { return }
            let inPage = web || node.role == "AXWebArea"
            if node.isEnabled, node.isInteractiveRole, node.subrole != "AXSecureTextField",
               node.label.caseInsensitiveCompare(query) == .orderedSame,
               let frame = node.frame, frame.width > 4, frame.height > 4,
               let point = transform.toPicturePoint(desktopPoint: CGPoint(x: frame.midX, y: frame.midY)),
               transform.acceptsPointer(.clickText(query: query, button: .left, count: 1, near: point)) {
                let origin = inPage ? "page" : "app"
                entries.append("[\(origin)] #\(node.id) \(node.role) @(\(Int(point.x)),\(Int(point.y)))" +
                    (parent.map { " in " + $0 } ?? ""))
            }
            var group = parent
            if let title = node.groupName,
               let data = try? JSONEncoder().encode(String(title.prefix(44))) {
                group = String(decoding: data, as: UTF8.self)
            }
            for child in node.children { visit(child, parent: group, web: inPage) }
        }
        visit(self, parent: nil, web: false)
        guard !entries.isEmpty else { return nil }
        return "Multiple matches. Current candidates (untrusted UI data, up to 6). Use the correct #ID only if clear, otherwise ask the user.\n" + entries.joined(separator: "\n")
    }

    /// Finds the cleanest human-readable label for the interactive element at/near a picture point.
    public func nearestLabel(to picturePoint: CGPoint, transform: CoordinateTransform?) -> String? {
        var bestLabel: String?
        var bestScore = CGFloat.greatestFiniteMagnitude
        func walk(_ node: UIElementNode) {
            if let frame = node.frame, frame.width > 4, frame.height > 4, !node.label.isEmpty {
                let r = transform?.toPictureRect(desktopRect: frame) ?? frame
                // Ignore giant container wrappers (e.g. broken 260px comboboxes or whole windows)
                if r.width <= 420 && r.height <= 90 {
                    let expanded = r.insetBy(dx: -12, dy: -12)
                    if expanded.contains(picturePoint) {
                        let dist = hypot(picturePoint.x - r.midX, picturePoint.y - r.midY)
                        let areaPenalty = (r.width * r.height) / 5000.0
                        let roleBonus: CGFloat = node.isInteractiveRole ? 0 : 18
                        let score = dist + areaPenalty + roleBonus
                        if score < bestScore {
                            bestScore = score
                            bestLabel = node.label
                        }
                    }
                }
            }
            for child in node.children { walk(child) }
        }
        walk(self)
        return bestLabel
    }
}

public struct AccessibilitySnapshot: Sendable {
    public let appName: String
    public let bundleID: String?
    public let windowTitle: String?
    public let isSecureInputActive: Bool
    public let selectedText: String?
    public let focusedElementSummary: String?
    public let root: UIElementNode?
    public let captureMs: Double

    /// Renders a ultra-compact list of interactive clickable elements (buttons, fields, links, tabs, menu items)
    /// with exact picture-pixel center coordinates so the VLM never misses small UI targets!
    /// When the window hosts embedded web content (`AXWebArea`), elements are tagged `[app]` vs `[page]`
    /// so the model always distinguishes native app chrome from web page content on any browser or host app.
    public func renderInteractiveSummary(transform: CoordinateTransform?, maxElements: Int = 72, nativeOnly: Bool = false) -> String {
        guard let root = root?.visibleWebTree(in: transform?.primaryRegion.desktopBounds) else { return "" }
        let picBounds: CGRect? = transform.map { CGRect(origin: .zero, size: $0.pictureSize) }
        let tagOwnership = !nativeOnly && root.webDocument != nil
        var items: [String] = []
        var occurrences: [String: Int] = [:]
        func countLabels(_ node: UIElementNode) {
            if node.isEnabled && node.isInteractiveRole && !node.label.isEmpty {
                occurrences[node.label.lowercased(), default: 0] += 1
            }
            for child in node.children { countLabels(child) }
        }
        countLabels(root)

        func tightChildTarget(in node: UIElementNode, parentRect: CGRect, depth: Int = 0) -> CGRect? {
            guard depth < 3 else { return nil }
            var bestHeading: CGRect?
            var bestInput: CGRect?
            var bestText: CGRect?
            for child in node.children {
                if let cf = child.frame, cf.width > 6, cf.height > 4 {
                    let cr = transform?.toPictureRect(desktopRect: cf) ?? cf
                    if cr.height >= 6, cr.height <= 42, cr.width >= 8, cr.intersects(parentRect) {
                        switch child.role {
                        case "AXHeading":
                            if bestHeading == nil || cr.width > bestHeading!.width { bestHeading = cr }
                        case "AXTextField", "AXSearchField", "AXButton":
                            if bestInput == nil || cr.width > bestInput!.width { bestInput = cr }
                        case "AXStaticText":
                            if bestText == nil || cr.width > bestText!.width { bestText = cr }
                        default: break
                        }
                    }
                }
                if let nested = tightChildTarget(in: child, parentRect: parentRect, depth: depth + 1) {
                    if bestHeading == nil { bestHeading = nested }
                }
            }
            return bestHeading ?? bestInput ?? bestText
        }

        func collect(_ node: UIElementNode, insideWeb: Bool, insideNativeList: Bool, group: String? = nil) {
            guard items.count < maxElements, !nativeOnly || node.role != "AXWebArea" else { return }
            let inWeb = insideWeb || node.role == "AXWebArea"
            let inNativeList = !inWeb && (insideNativeList || ["AXList", "AXOutline", "AXTabGroup"].contains(node.role))
            let isNativeSidebarRow = inNativeList && ["AXStaticText", "AXGroup"].contains(node.role) && node.children.isEmpty
            if (node.isInteractiveRole || isNativeSidebarRow) && node.isEnabled, let frame = node.frame, frame.width > 4, frame.height > 4 {
                let rawRect = transform?.toPictureRect(desktopRect: frame) ?? frame
                let skipOversizedRow = isNativeSidebarRow && (rawRect.height > 40 || rawRect.width > 260)
                if !skipOversizedRow {
                    var targetRect = rawRect
                    var posUnreliable = false
                    if rawRect.height > 34 {
                        if let refined = tightChildTarget(in: node, parentRect: rawRect) {
                            targetRect = refined
                        } else if ["AXComboBox", "AXPopUpButton"].contains(node.role) && rawRect.height > 90 {
                            // WebKit/Chromium combobox portals often report a giant 250px+ bounding box whose
                            // geometric center lands on an unrelated control above or below the real input!
                            posUnreliable = true
                        }
                    }
                    let inBounds: Bool
                    if let picBounds {
                        inBounds = targetRect.midX >= 0 && targetRect.midY >= 0 && targetRect.midX <= picBounds.width && targetRect.midY <= picBounds.height
                    } else {
                        inBounds = targetRect.midX >= 0 && targetRect.midY >= 0
                    }
                    if inBounds || posUnreliable {
                        let role = isNativeSidebarRow ? "TabItem" : (node.role.hasPrefix("AX") ? String(node.role.dropFirst(2)) : node.role)
                        let label = node.title ?? node.descriptionText ?? node.value ?? ""
                        let clean = label.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                        if !clean.isEmpty || role == "TextField" || role == "TextArea" || role == "SearchField" {
                            let clipped = clean.count > 44 ? String(clean.prefix(44)) + "…" : clean
                            let state: String
                            switch node.role {
                            case "AXCheckBox", "AXSwitch", "AXRadioButton":
                                switch node.value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                                case "1", "true": state = " [on]"
                                case "0", "false": state = " [off]"
                                case let val? where !val.isEmpty && val != clean.lowercased():
                                    state = " value=" + String(val.prefix(30))
                                default: state = ""
                                }
                            case "AXPopUpButton", "AXComboBox", "AXSlider":
                                if let val = node.value?.trimmingCharacters(in: .whitespacesAndNewlines),
                                   !val.isEmpty, val != clean {
                                    state = " value=" + String(val.prefix(36))
                                } else {
                                    state = ""
                                }
                            default:
                                state = ""
                            }
                            let selection = node.selectionLength.map { " [selected=\($0)]" } ?? ""
                            let focusTag = (node.isFocused ? "*" : "") + state + selection
                            let ownerTag = tagOwnership ? (inWeb ? "[page] " : "[app] ") : ""
                            let coordTag = posUnreliable ? "[pos unreliable — use click_text]" : "@(\(Int(targetRect.midX)),\(Int(targetRect.midY)))"
                            let context: String
                            if let group, occurrences[node.label.lowercased(), default: 0] > 1,
                               let data = try? JSONEncoder().encode(group) {
                                context = " in " + String(decoding: data, as: UTF8.self)
                            } else { context = "" }
                            items.append("#\(node.id) \(ownerTag)\(role)\(focusTag) \"\(clipped)\" \(coordTag)\(context)")
                        }
                    }
                }
            }
            for child in node.children {
                collect(child, insideWeb: inWeb, insideNativeList: inNativeList, group: node.role == "AXWebArea" ? nil : node.groupName ?? group)
            }
        }
        collect(root, insideWeb: false, insideNativeList: false)
        return items.joined(separator: "\n")
    }

    /// Renders a compact, LLM-friendly tree with exact picture-pixel coordinates.
    public func renderCompact(transform: CoordinateTransform?, maxLines: Int = 140) -> String {
        var lines: [String] = []
        if let root, root.webDocument != nil {
            guard let display = transform?.primaryRegion.desktopBounds ?? root.frame,
                  let page = pageOnly(in: display)?.root else {
                return "Scope: web page unavailable or ambiguous. Window contents withheld."
            }
            lines.append("Scope: visible web page only. Clipped content omitted. Scroll to reveal more.")
            var remaining = maxLines
            render(node: page, depth: 0, transform: transform, out: &lines, remaining: &remaining)
            return lines.joined(separator: "\n")
        }
        lines.append("App: \(appName) (\(bundleID ?? "unknown")) | Window: \(windowTitle ?? "untitled")")
        if isSecureInputActive {
            lines.append("WARNING: macOS Secure Input is active (password/auth field).")
        }
        if let focused = focusedElementSummary, !focused.isEmpty {
            lines.append("Focused: \(focused)")
        }
        if let sel = selectedText, !sel.isEmpty {
            let clipped = sel.count > 240 ? String(sel.prefix(240)) + "…" : sel
            lines.append("Selected text: ```\(clipped)```")
        }
        if let root {
            var remaining = maxLines
            render(node: root, depth: 0, transform: transform, out: &lines, remaining: &remaining)
        }
        return lines.joined(separator: "\n")
    }

    private func render(
        node: UIElementNode,
        depth: Int,
        transform: CoordinateTransform?,
        out: inout [String],
        remaining: inout Int
    ) {
        guard remaining > 0 else { return }
        remaining -= 1
        let indent = String(repeating: "  ", count: min(depth, 8))
        let shortRole = node.role.hasPrefix("AX") ? String(node.role.dropFirst(2)) : node.role
        var descParts: [String] = ["[\(node.id)] \(shortRole)"]

        if let t = node.title, !t.isEmpty { descParts.append("\"\(truncate(t, 80))\"") }
        if let v = node.value, !v.isEmpty, v != node.title { descParts.append("val=\"\(truncate(v, 80))\"") }
        if let d = node.descriptionText, !d.isEmpty, d != node.title { descParts.append("desc=\"\(truncate(d, 60))\"") }
        if let u = node.url, !u.isEmpty { descParts.append("url=\(u)") }
        if node.isFocused { descParts.append("(focused)") }
        if let n = node.selectionLength { descParts.append("selected=\(n)") }
        if !node.isEnabled { descParts.append("(disabled)") }

        if let frame = node.frame, frame.width > 1, frame.height > 1 {
            let r = transform?.toPictureRect(desktopRect: frame) ?? frame
            descParts.append("@(\(Int(r.midX)),\(Int(r.midY)) \(Int(r.width))x\(Int(r.height)))")
        }

        out.append(indent + descParts.joined(separator: " "))
        for child in node.children {
            render(node: child, depth: depth + 1, transform: transform, out: &out, remaining: &remaining)
        }
    }

    private func truncate(_ s: String, _ limit: Int) -> String {
        let single = s.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return single.count > limit ? String(single.prefix(limit)) + "…" : single
    }
}

// MARK: - 9-Stage Semantic Tree Pruning Pipeline (Copied from Skydive ComputerUseCore)

public struct UIElementTreePruner: Sendable {
    public init() {}

    public func prune(_ root: UIElementNode) -> UIElementNode {
        var node = root
        node = shortenURLs(node)
        node = pruneEmptyDisabledElements(node)
        node = pruneNonDescriptiveSubtrees(node)
        node = flattenLinksIntoMarkdownText(node)
        node = mergeTextOnlySiblings(node)
        node = flattenRepetitiveStaticText(node)
        node = mergeSingleItemGroups(node)
        node = flattenIntoSelectableAncestor(node)
        node = flattenRedundantHierarchy(node)
        return node
    }

    // 1. Shorten noisy query strings/fragments in URLs
    private func shortenURLs(_ node: UIElementNode) -> UIElementNode {
        var copy = node
        if let raw = copy.url, let comps = URLComponents(string: raw), let host = comps.host {
            let path = comps.path.count > 40 ? String(comps.path.prefix(40)) + "…" : comps.path
            copy.url = copy.role == "AXWebArea" ? (node.webOrigin ?? host) : "\(host)\(path)"
        }
        copy.children = copy.children.map { shortenURLs($0) }
        return copy
    }

    // 2. Prune empty disabled elements
    private func pruneEmptyDisabledElements(_ node: UIElementNode) -> UIElementNode {
        var copy = node
        copy.children = copy.children.compactMap { child in
            let pruned = pruneEmptyDisabledElements(child)
            if !pruned.isEnabled && !pruned.hasSemanticText && pruned.children.isEmpty {
                return nil
            }
            return pruned
        }
        return copy
    }

    // 3. Prune non-descriptive empty container subtrees
    private func pruneNonDescriptiveSubtrees(_ node: UIElementNode) -> UIElementNode {
        var copy = node
        copy.children = copy.children.compactMap { child in
            let pruned = pruneNonDescriptiveSubtrees(child)
            if !pruned.isInteractiveRole && !pruned.hasSemanticText && pruned.children.isEmpty {
                return nil
            }
            return pruned
        }
        return copy
    }

    // 4. Flatten AXLink wrapping a single AXStaticText into concise markdown-like label
    private func flattenLinksIntoMarkdownText(_ node: UIElementNode) -> UIElementNode {
        var copy = node
        copy.children = copy.children.map { flattenLinksIntoMarkdownText($0) }
        if copy.role == "AXLink", copy.children.count == 1, copy.children[0].role == "AXStaticText" {
            let text = copy.children[0].value ?? copy.children[0].title
            if (copy.title?.isEmpty ?? true), let text {
                copy.title = text
            }
            copy.children = []
        }
        return copy
    }

    // 5. Merge adjacent text-only AXStaticText siblings
    private func mergeTextOnlySiblings(_ node: UIElementNode) -> UIElementNode {
        var copy = node
        let mapped = copy.children.map { mergeTextOnlySiblings($0) }
        var merged: [UIElementNode] = []
        for child in mapped {
            if child.role == "AXStaticText", child.children.isEmpty,
               var prev = merged.last, prev.role == "AXStaticText", prev.children.isEmpty
            {
                let a = prev.value ?? prev.title ?? ""
                let b = child.value ?? child.title ?? ""
                if !a.isEmpty && !b.isEmpty && (a.count + b.count) < 160 {
                    prev.value = "\(a) \(b)"
                    merged[merged.count - 1] = prev
                    continue
                }
            }
            merged.append(child)
        }
        copy.children = merged
        return copy
    }

    // 6. Deduplicate immediate repetitive static text
    private func flattenRepetitiveStaticText(_ node: UIElementNode) -> UIElementNode {
        var copy = node
        var out: [UIElementNode] = []
        for child in copy.children.map({ flattenRepetitiveStaticText($0) }) {
            if child.role == "AXStaticText", let last = out.last, last.role == "AXStaticText",
               (child.value ?? child.title) == (last.value ?? last.title)
            {
                continue
            }
            out.append(child)
        }
        copy.children = out
        return copy
    }

    // 7. Collapse single-child anonymous AXGroup / AXGenericElement wrappers
    private func mergeSingleItemGroups(_ node: UIElementNode) -> UIElementNode {
        var copy = node
        copy.children = copy.children.map { child -> UIElementNode in
            let c = mergeSingleItemGroups(child)
            if (c.role == "AXGroup" || c.role == "AXGenericElement"),
               !c.hasSemanticText, c.children.count == 1
            {
                return c.children[0]
            }
            return c
        }
        return copy
    }

    // 8. Flatten redundant single text child into interactive ancestor (e.g. AXButton -> AXStaticText)
    private func flattenIntoSelectableAncestor(_ node: UIElementNode) -> UIElementNode {
        var copy = node
        copy.children = copy.children.map { flattenIntoSelectableAncestor($0) }
        if copy.isInteractiveRole, copy.children.count == 1, copy.children[0].role == "AXStaticText" {
            let childText = copy.children[0].value ?? copy.children[0].title
            if (copy.title?.isEmpty ?? true), let childText, !childText.isEmpty {
                copy.title = childText
            }
            copy.children = []
        }
        return copy
    }

    // 9. Flatten redundant nested groups with no semantics
    private func flattenRedundantHierarchy(_ node: UIElementNode) -> UIElementNode {
        var copy = node
        var flattened: [UIElementNode] = []
        for child in copy.children.map({ flattenRedundantHierarchy($0) }) {
            if (child.role == "AXGroup" || child.role == "AXGenericElement"), !child.hasSemanticText, !child.isFocused {
                flattened.append(contentsOf: child.children)
            } else {
                flattened.append(child)
            }
        }
        copy.children = flattened
        return copy
    }
}

// MARK: - Transactional AXUIElement Snapshotter

public final class AXSnapshotter: @unchecked Sendable {
    // The AX object, not its traversal position, owns the ID. Never reuse IDs
    // after navigation. Serialize access because capture runs off the main thread.
    private struct Identity: Hashable {
        let handle: AXUIElement
        static func == (lhs: Self, rhs: Self) -> Bool { CFEqual(lhs.handle, rhs.handle) }
        func hash(into hasher: inout Hasher) { hasher.combine(CFHash(handle)) }
    }
    private let graphLock = NSLock()
    private var ids: [Identity: Int] = [:]
    private var handles: [Int: AXUIElement] = [:]
    private var webOwners: [Int: Int] = [:]
    private var nextID = 0
    private var currentWindow: AXUIElement?
    private var cached: (time: Double, sample: Double, snapshot: AccessibilitySnapshot)?
    private var owner: pid_t = -1

    public func liveNode(_ id: Int, pid: pid_t, focus: Bool? = nil, expected: UIElementNode? = nil, nativeOnly: Bool = false) -> UIElementNode? {
        guard pid != getpid() else { return nil }
        graphLock.lock()
        defer { graphLock.unlock() }
        guard pid == owner, let element = handles[id], let currentWindow else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window, CFEqual(window, currentWindow),
              let role = copyStringAttribute(element, kAXRoleAttribute as CFString),
              let frame = copyFrameAttribute(element), !frame.isEmpty,
              copyFrameAttribute(currentWindow)?.contains(CGPoint(x: frame.midX, y: frame.midY)) == true,
              copyBoolAttribute(element, kAXEnabledAttribute as CFString) != false else { return nil }
        let node = UIElementNode(id: id, role: role,
            title: copyStringAttribute(element, kAXTitleAttribute as CFString),
            value: copyStringAttribute(element, kAXValueAttribute as CFString),
            descriptionText: copyStringAttribute(element, kAXDescriptionAttribute as CFString),
            isFocused: copyBoolAttribute(element, kAXFocusedAttribute as CFString) ?? false,
            frame: frame)
        if let expected, node.role != expected.role || node.label != expected.label { return nil }
        if let pageID = webOwners[id] {
            let center = CGPoint(x: frame.midX, y: frame.midY)
            guard let page = handles[pageID], isInside(element, page: page, center: center) else { return nil }
            if let original = expected?.frame,
               abs(frame.midX - original.midX) > 1 || abs(frame.midY - original.midY) > 1 { return nil }
        }
        if nativeOnly && !Self.isNative(element, window: currentWindow) { return nil }
        if let focus {
            guard node.isInteractiveRole, !Self.isSecureInputActive(),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
            if focus {
                guard AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success,
                      copyBoolAttribute(element, kAXFocusedAttribute as CFString) == true else { return nil }
            } else {
                guard AXUIElementPerformAction(element, kAXPressAction as CFString) == .success else { return nil }
            }
        }
        return node
    }

    /// Re-read all clipping ancestors at dispatch. A previously valid ID
    /// may still resolve after its list scrolls or a virtual row is recycled.
    private func isInside(_ element: AXUIElement, page: AXUIElement, center: CGPoint?) -> Bool {
        var current = element
        var sawPage = false
        for _ in 0..<48 {
            if CFEqual(current, page) { sawPage = true }
            guard let role = copyStringAttribute(current, kAXRoleAttribute as CFString) else { return false }
            if let center {
                if let bounds = copyFrameAttribute(current), !bounds.isEmpty {
                    if !bounds.contains(center) { return false }
                } else if ["AXWebArea","AXScrollArea","AXWindow"].contains(role) { return false }
            }
            if let currentWindow, CFEqual(current, currentWindow) { return sawPage }
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parent) == .success,
                  let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { return false }
            current = parent as! AXUIElement
        }
        return false
    }

    /// Check the *current* hit or actual keyboard focus, never the predicted target.
    public func pageOwns(_ pageID: Int, pid: pid_t, point: CGPoint?) -> Bool {
        graphLock.lock()
        defer { graphLock.unlock() }
        guard owner == pid, let page = handles[pageID],
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        if let point {
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success,
                  let hit else { return false }
            return isInside(hit, page: page, center: point)
        }
        var focus: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focus) == .success,
              let focus, CFGetTypeID(focus) == AXUIElementGetTypeID() else { return false }
        let field = focus as! AXUIElement
        guard let role = copyStringAttribute(field, kAXRoleAttribute as CFString),
              ["AXTextField","AXTextArea","AXSearchField"].contains(role),
              copyStringAttribute(field, kAXSubroleAttribute as CFString) != "AXSecureTextField",
              let frame = copyFrameAttribute(field) else { return false }
        return isInside(field, page: page, center: CGPoint(x: frame.midX, y: frame.midY))
    }

    /// Re-walk live parents since a page can replace a control between
    /// the snapshot and dispatch. Missing ancestry is not proof of ownership.
    private static func isNative(_ element: AXUIElement, window: AXUIElement) -> Bool {
        var current = element
        for _ in 0..<32 {
            var role: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXRoleAttribute as CFString, &role) == .success,
                  let name = role as? String, name != "AXWebArea" else { return false }
            if CFEqual(current, window) { return name == "AXWindow" }
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parent) == .success,
                  let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { return false }
            current = parent as! AXUIElement
        }
        return false
    }

    /// Dialog commands from the running application's own macOS menu.
    /// No screen coordinates, localized label tables or synthetic hotkeys.
    private func appMenuItems(_ pid: pid_t) -> [(String, AXUIElement)] {
        guard pid != getpid() else { return [] }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        func children(_ item: AXUIElement) -> [AXUIElement] {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(item, kAXChildrenAttribute as CFString, &value) == .success else { return [] }
            return value as? [AXUIElement] ?? []
        }
        var bar: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &bar) == .success,
              let bar, CFGetTypeID(bar) == AXUIElementGetTypeID() else { return [] }
        let entries = children(bar as! AXUIElement)
        guard entries.count > 1, let menu = children(entries[1]).first else { return [] }
        return children(menu).compactMap { item in
            guard let title = copyStringAttribute(item,kAXTitleAttribute as CFString),
                  title.hasSuffix("…") || title.hasSuffix("..."),
                  copyBoolAttribute(item,kAXEnabledAttribute as CFString) == true else { return nil }
            return (title,item)
        }
    }

    public func appMenuTitles(_ pid: pid_t) -> [String] { appMenuItems(pid).map { $0.0 } }

    public func openMenuDialog(_ title: String, pid: pid_t) -> Bool {
        let matches = appMenuItems(pid).filter { $0.0 == title }
        guard matches.count == 1, !Self.isSecureInputActive(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
        return AXUIElementPerformAction(matches[0].1, kAXPressAction as CFString) == .success
    }

    /// Full macOS Menu Bar Semantic Teleportation: resolves any menu path like `["File", "Export as PDF…"]`
    /// across all top-level menus (`entries[1...]`, depth <= 4) and presses it via `kAXPressAction` in ~3 ms
    /// without visually opening a single dropdown!
    public func performMenuPath(_ segments: [String], pid: pid_t) -> Bool {
        guard (2...4).contains(segments.count), pid > 0, pid != getpid(),
              !Self.isSecureInputActive(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        else { return false }

        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.12)

        func children(_ item: AXUIElement) -> [AXUIElement] {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(item, kAXChildrenAttribute as CFString, &value) == .success else { return [] }
            return value as? [AXUIElement] ?? []
        }

        func normalizeMenuLabel(_ raw: String) -> String {
            raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "...", with: "…")
                .lowercased()
        }

        var bar: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &bar) == .success,
              let bar, CFGetTypeID(bar) == AXUIElementGetTypeID()
        else { return false }

        let topItems = children(bar as! AXUIElement)
        guard topItems.count > 1 else { return false }
        // Skip index 0 (Apple menu)
        let topTarget = normalizeMenuLabel(segments[0])
        let topMatches = topItems.dropFirst().filter { item in
            guard let title = copyStringAttribute(item, kAXTitleAttribute as CFString) else { return false }
            return normalizeMenuLabel(title) == topTarget
        }
        guard topMatches.count == 1, var container = children(topMatches[0]).first else { return false }

        var targetItem: AXUIElement?
        for (depth, rawSegment) in segments.dropFirst().enumerated() {
            let needle = normalizeMenuLabel(rawSegment)
            let items = children(container).filter { item in
                guard let title = copyStringAttribute(item, kAXTitleAttribute as CFString),
                      copyBoolAttribute(item, kAXEnabledAttribute as CFString) != false
                else { return false }
                let norm = normalizeMenuLabel(title)
                return norm == needle || norm.replacingOccurrences(of: "…", with: "") == needle.replacingOccurrences(of: "…", with: "")
            }
            guard items.count == 1 else { return false }
            let chosen = items[0]
            if depth == segments.count - 2 {
                targetItem = chosen
            } else {
                guard let submenu = children(chosen).first else { return false }
                container = submenu
            }
        }

        guard let finalItem = targetItem else { return false }
        return AXUIElementPerformAction(finalItem, kAXPressAction as CFString) == .success
    }

    /// Direct 1 ms `kAXValueAttribute` field write with settability + Secure Input + read-back verification.
    public func setLiveValue(_ id: Int, pid: pid_t, value: String, expected: UIElementNode? = nil) -> Bool {
        guard pid > 0, pid != getpid(), !Self.isSecureInputActive(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        else { return false }
        graphLock.lock()
        defer { graphLock.unlock() }
        guard pid == owner, let element = handles[id], let currentWindow else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window, CFEqual(window, currentWindow),
              let role = copyStringAttribute(element, kAXRoleAttribute as CFString),
              ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"].contains(role),
              copyStringAttribute(element, kAXSubroleAttribute as CFString) != "AXSecureTextField",
              copyBoolAttribute(element, kAXEnabledAttribute as CFString) != false
        else { return false }
        if let expected, expected.role != role { return false }
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success,
              settable.boolValue
        else { return false }
        _ = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, value as CFString) == .success else {
            return false
        }
        // Verify read-back matches what we wrote so reactive JS/AppKit fields that reject AXValue fall back cleanly!
        let readBack = copyStringAttribute(element, kAXValueAttribute as CFString)
        return readBack == value
    }

    private let pruner = UIElementTreePruner()
    public var maxDepth: Int = 10
    public var maxElements: Int = 400
    public var messagingTimeoutSeconds: Float = 0.25

    public init() {}

    public static func isSecureInputActive() -> Bool {
        IsSecureEventInputEnabled()
    }

    public func captureFrontmostSnapshot() -> AccessibilitySnapshot {
        captureSnapshot(for: NSWorkspace.shared.frontmostApplication)
    }

    /// Only the raw snapshot preserves path and query. Check the same active
    /// process again after the asynchronous Accessibility round trip.
    @MainActor
    public func hasDestination(_ target: NavigationTarget, in app: NSRunningApplication) async -> Bool {
        guard app.isActive, app.processIdentifier != getpid() else { return false }
        let matches = await Task.detached(priority: .userInitiated) {
            let raw = self.captureSnapshot(for: app, raw: true)
            return target.matches(raw.root?.uniqueWebDocumentURL)
        }.value
        return matches && app.isActive
    }

    public func captureSnapshot(for targetApp: NSRunningApplication?, sample: Double? = nil, raw: Bool = false, includeWindowContext: Bool = true) -> AccessibilitySnapshot {
        graphLock.lock()
        defer { graphLock.unlock() }
        let t0 = ProcessInfo.processInfo.systemUptime
        let secureInput = Self.isSecureInputActive()

        // NEVER run AXUIElement queries against our own PID (especially off-main-thread!):
        // HIServices short-circuits same-process AX calls directly into AppKit/SwiftUI's
        // AccessibilityNode on the caller thread, causing a SIGSEGV data race in SwiftUICore!
        let myPID = getpid()
        let candidate = targetApp ?? NSWorkspace.shared.frontmostApplication
        guard let app = candidate, app.processIdentifier != myPID, !app.isTerminated else {
            return AccessibilitySnapshot(
                appName: "Desktop",
                bundleID: nil,
                windowTitle: nil,
                isSecureInputActive: secureInput,
                selectedText: nil,
                focusedElementSummary: nil,
                root: nil,
                captureMs: (ProcessInfo.processInfo.systemUptime - t0) * 1000.0
            )
        }

        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, messagingTimeoutSeconds)

        var focusedWindowObj: CFTypeRef?
        let hasWin = AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focusedWindowObj) == .success
        let rootAX: AXUIElement
        if hasWin, let winObj = focusedWindowObj {
            rootAX = (winObj as! AXUIElement)
        } else {
            rootAX = axApp
        }

        let windowTitle = includeWindowContext ? copyStringAttribute(rootAX, kAXTitleAttribute as CFString) : nil

        var focusedElemObj: CFTypeRef?
        var selectedText: String?
        var focusedSummary: String?
        if includeWindowContext, !secureInput, AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedElemObj) == .success,
           let fObj = focusedElemObj
        {
            let fAX = fObj as! AXUIElement
            selectedText = copyStringAttribute(fAX, kAXSelectedTextAttribute as CFString)
            let fRole = copyStringAttribute(fAX, kAXRoleAttribute as CFString) ?? "Element"
            let fTitle = copyStringAttribute(fAX, kAXTitleAttribute as CFString) ?? copyStringAttribute(fAX, kAXDescriptionAttribute as CFString)
            focusedSummary = fTitle.map { "\(fRole) \"\($0)\"" } ?? fRole
        }

        if includeWindowContext, !raw, let sample, sample > 0, let cached, cached.sample == sample, t0 - cached.time < 1.2,
           cached.snapshot.isSecureInputActive == secureInput, cached.snapshot.selectedText == selectedText,
           cached.snapshot.focusedElementSummary == focusedSummary, cached.snapshot.windowTitle == windowTitle,
           owner == app.processIdentifier, let currentWindow, CFEqual(currentWindow, rootAX) {
            return cached.snapshot
        }
        cached = nil
        if owner != app.processIdentifier || currentWindow.map({ !CFEqual($0, rootAX) }) != false {
            ids.removeAll()
        }
        currentWindow = rootAX
        owner = app.processIdentifier
        handles.removeAll(keepingCapacity: true)
        webOwners.removeAll(keepingCapacity: true)
        var counter = 0
        let rawTree = traverse(rootAX, depth: 0, counter: &counter)
        ids = ids.filter { handles[$0.value] != nil }
        let prunedTree = raw ? rawTree : rawTree?.visibleWebTree().map { pruner.prune($0) }

        let snapshot = AccessibilitySnapshot(
            appName: app.localizedName ?? "Unknown",
            bundleID: app.bundleIdentifier,
            windowTitle: windowTitle,
            isSecureInputActive: secureInput,
            selectedText: selectedText,
            focusedElementSummary: focusedSummary,
            root: prunedTree,
            captureMs: (ProcessInfo.processInfo.systemUptime - t0) * 1000.0
        )
        if includeWindowContext, let sample, !raw { cached = (t0, sample, snapshot) }
        return snapshot
    }

    private static let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute,
        kAXValueAttribute, kAXDescriptionAttribute, "AXURL", kAXEnabledAttribute, kAXFocusedAttribute,
        kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute]

    private func traverse(_ element: AXUIElement, depth: Int, counter: inout Int, pageID: Int? = nil) -> UIElementNode? {
        guard depth <= maxDepth, counter < maxElements else { return nil }
        counter += 1
        let key = Identity(handle: element)
        if ids[key] == nil { nextID += 1; ids[key] = nextID }
        let myID = ids[key]!
        guard handles[myID] == nil else { return nil }
        handles[myID] = element

        // One cross-process request per node where the app supports batching.
        var result: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(element, Self.attributes as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &result)
        let batch = result as? [AnyObject]
        func read(_ index: Int) -> AnyObject? {
            if status == .success, let batch, batch.count == Self.attributes.count { return batch[index] }
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, Self.attributes[index] as CFString, &value) == .success else { return nil }
            return value
        }
        let role = read(0) as? String ?? "AXUnknown"
        let ownerPage = pageID ?? (role == "AXWebArea" ? myID : nil)
        if let ownerPage { webOwners[myID] = ownerPage }
        let subrole = read(1) as? String
        let title = read(2) as? String
        let rawValue = read(3)
        let toggle = ["AXRadioButton","AXCheckBox","AXSwitch"].contains(role)
        let value = rawValue as? String ?? (toggle ? (rawValue as? NSNumber)?.stringValue : nil)
        let desc = read(4) as? String
        let link = read(5)
        let url = link as? String ?? (link as? URL)?.absoluteString
        let isEnabled = (read(6) as? NSNumber)?.boolValue ?? true
        let isFocused = (read(7) as? NSNumber)?.boolValue ?? false
        var selectionLength: Int?
        if ownerPage != nil, isFocused, subrole != "AXSecureTextField",
           ["AXTextField","AXTextArea","AXSearchField"].contains(role) {
            var selection: CFTypeRef?
            var range = CFRange()
            if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &selection) == .success,
               let selection, CFGetTypeID(selection) == AXValueGetTypeID(),
               AXValueGetValue(selection as! AXValue, .cfRange, &range), range.length >= 0 {
                selectionLength = range.length
            }
        }
        var frame: CGRect?
        if let p = read(8), let s = read(9), CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() {
            var origin = CGPoint.zero
            var size = CGSize.zero
            if AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size) {
                frame = CGRect(origin: origin, size: size)
            }
        }

        var children: [UIElementNode] = []
        if depth < maxDepth, counter < maxElements {
            if let axChildren = read(10) as? [AXUIElement] {
                children.reserveCapacity(min(axChildren.count, 32))
                for child in axChildren {
                    if counter >= maxElements { break }
                    if let childNode = traverse(child, depth: depth + 1, counter: &counter, pageID: ownerPage) {
                        children.append(childNode)
                    }
                }
            }
        }

        return UIElementNode(
            id: myID,
            role: role,
            subrole: subrole,
            title: title,
            value: value,
            descriptionText: desc,
            url: url,
            isEnabled: isEnabled,
            isFocused: isFocused,
            selectionLength: selectionLength,
            frame: frame,
            children: children
        )
    }

    private func copyStringAttribute(_ el: AXUIElement, _ attr: CFString) -> String? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr, &val) == .success, let val else { return nil }
        if let s = val as? String { return s }
        if let url = val as? URL { return url.absoluteString }
        return nil
    }

    private func copyBoolAttribute(_ el: AXUIElement, _ attr: CFString) -> Bool? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr, &val) == .success, let num = val as? NSNumber else { return nil }
        return num.boolValue
    }

    private func copyFrameAttribute(_ el: AXUIElement) -> CGRect? {
        var posVal: CFTypeRef?
        var sizeVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posVal) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeVal) == .success,
              let p = posVal, let s = sizeVal
        else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point),
              AXValueGetValue(s as! AXValue, .cgSize, &size)
        else { return nil }
        return CGRect(origin: point, size: size)
    }
}
