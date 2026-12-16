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
        self.frame = frame
        self.children = children
    }

    public var hasSemanticText: Bool {
        !(title?.isEmpty ?? true) || !(value?.isEmpty ?? true) || !(descriptionText?.isEmpty ?? true) || !(url?.isEmpty ?? true)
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
    public func renderInteractiveSummary(transform: CoordinateTransform?, maxElements: Int = 48) -> String {
        guard let root else { return "" }
        let picBounds: CGRect? = transform.map { CGRect(origin: .zero, size: $0.pictureSize) }
        var items: [String] = []
        func collect(_ node: UIElementNode) {
            guard items.count < maxElements else { return }
            if node.isInteractiveRole && node.isEnabled, let frame = node.frame, frame.width > 4, frame.height > 4 {
                let r = transform?.toPictureRect(desktopRect: frame) ?? frame
                let inBounds: Bool
                if let picBounds {
                    inBounds = r.midX >= 0 && r.midY >= 0 && r.midX <= picBounds.width && r.midY <= picBounds.height
                } else {
                    inBounds = r.midX >= 0 && r.midY >= 0
                }
                if inBounds {
                    let role = node.role.hasPrefix("AX") ? String(node.role.dropFirst(2)) : node.role
                    let label = node.title ?? node.descriptionText ?? node.value ?? ""
                    let clean = label.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty || role == "TextField" || role == "TextArea" || role == "SearchField" {
                        let clipped = clean.count > 44 ? String(clean.prefix(44)) + "…" : clean
                        let focusTag = node.isFocused ? "*" : ""
                        items.append("#\(node.id) \(role)\(focusTag) \"\(clipped)\" @(\(Int(r.midX)),\(Int(r.midY)))")
                    }
                }
            }
            for child in node.children {
                collect(child)
            }
        }
        collect(root)
        return items.joined(separator: "\n")
    }

    /// Renders a compact, LLM-friendly tree with exact picture-pixel coordinates.
    public func renderCompact(transform: CoordinateTransform?, maxLines: Int = 140) -> String {
        var lines: [String] = []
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
            copy.url = "\(host)\(path)"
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
            if (c.role == "AXGroup" || c.role == "AXGenericElement" || c.role == "AXScrollArea"),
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
    private var nextID = 0
    private var currentWindow: AXUIElement?
    private var cached: (time: Double, sample: Double, snapshot: AccessibilitySnapshot)?
    private var owner: pid_t = -1

    public func liveNode(_ id: Int, pid: pid_t, focus: Bool? = nil, expected: UIElementNode? = nil) -> UIElementNode? {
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

    public func captureSnapshot(for targetApp: NSRunningApplication?, sample: Double? = nil, raw: Bool = false) -> AccessibilitySnapshot {
        graphLock.lock()
        defer { graphLock.unlock() }
        let t0 = ProcessInfo.processInfo.systemUptime
        let secureInput = Self.isSecureInputActive()

        guard let app = targetApp ?? NSWorkspace.shared.frontmostApplication else {
            return AccessibilitySnapshot(
                appName: "Unknown",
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

        let windowTitle = copyStringAttribute(rootAX, kAXTitleAttribute as CFString)

        var focusedElemObj: CFTypeRef?
        var selectedText: String?
        var focusedSummary: String?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedElemObj) == .success,
           let fObj = focusedElemObj
        {
            let fAX = fObj as! AXUIElement
            selectedText = copyStringAttribute(fAX, kAXSelectedTextAttribute as CFString)
            let fRole = copyStringAttribute(fAX, kAXRoleAttribute as CFString) ?? "Element"
            let fTitle = copyStringAttribute(fAX, kAXTitleAttribute as CFString) ?? copyStringAttribute(fAX, kAXDescriptionAttribute as CFString)
            focusedSummary = fTitle.map { "\(fRole) \"\($0)\"" } ?? fRole
        }

        if !raw, let sample, sample > 0, let cached, cached.sample == sample, t0 - cached.time < 1.2,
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
        var counter = 0
        let rawTree = traverse(rootAX, depth: 0, counter: &counter)
        ids = ids.filter { handles[$0.value] != nil }
        let prunedTree = raw ? rawTree : rawTree.map { pruner.prune($0) }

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
        if let sample, !raw { cached = (t0, sample, snapshot) }
        return snapshot
    }

    private static let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute,
        kAXValueAttribute, kAXDescriptionAttribute, "AXURL", kAXEnabledAttribute, kAXFocusedAttribute,
        kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute]

    private func traverse(_ element: AXUIElement, depth: Int, counter: inout Int) -> UIElementNode? {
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
        let subrole = read(1) as? String
        let title = read(2) as? String
        let value = read(3) as? String
        let desc = read(4) as? String
        let link = read(5)
        let url = link as? String ?? (link as? URL)?.absoluteString
        let isEnabled = (read(6) as? NSNumber)?.boolValue ?? true
        let isFocused = (read(7) as? NSNumber)?.boolValue ?? false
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
                    if let childNode = traverse(child, depth: depth + 1, counter: &counter) {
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
