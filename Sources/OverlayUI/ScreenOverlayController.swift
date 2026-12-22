import ActionDSL
import AppKit
import CoreGraphics
import SwiftUI

// MARK: - System Cursor Hider (Mirrors Skydive's SystemCursor.NativeHide)

/// Ref-counted wrapper around CGDisplayHideCursor / CGDisplayShowCursor so the native macOS
/// arrow never fights our custom animated agent cursor, and ALWAYS restores on human input or exit.
@MainActor
public final class SystemCursorHider {
    private var isHidden: Bool = false

    public init() {}

    deinit {
        if isHidden {
            CGDisplayShowCursor(CGMainDisplayID())
        }
    }

    public func hideForAgent() {
        guard !isHidden else { return }
        CGDisplayHideCursor(CGMainDisplayID())
        isHidden = true
    }

    public func restoreForUser() {
        guard isHidden else { return }
        CGDisplayShowCursor(CGMainDisplayID())
        isHidden = false
    }
}

// MARK: - Overlay State Model

public struct ClickRippleEvent: Identifiable, Sendable {
    public let id = UUID()
    public let point: CGPoint // Global desktop points (top-left origin)
    public let button: MouseButton
    public let createdAt: Date = Date()
}

public struct PendingConfirmation: Identifiable, Sendable {
    public let id = UUID()
    public let point: CGPoint // Global desktop points (top-left origin)
    public let reason: String
    public let durationMs: Int
    public let createdAt: Date = Date()

    public init(point: CGPoint, reason: String, durationMs: Int) {
        self.point = point
        self.reason = reason
        self.durationMs = durationMs
    }
}

public struct CursorTrailNode: Identifiable, Sendable {
    public let id = UUID()
    public let point: CGPoint // Global desktop points (top-left origin)
    public let timestamp: Double
}

/// Preview breadcrumb rendered along the planned upcoming trajectory ("Ghost Future" overlay)
/// so extreme Fastest-tier speed feels calm, transparent, and legible in real time.
public struct GhostTrajectoryStep: Identifiable, Sendable, Equatable {
    public let id: String
    public let point: CGPoint // Global desktop points (top-left origin)
    public let label: String
    public let stepNumber: Int
    public var completed: Bool

    public init(id: String, point: CGPoint, label: String, stepNumber: Int, completed: Bool = false) {
        self.id = id
        self.point = point
        self.label = label
        self.stepNumber = stepNumber
        self.completed = completed
    }
}

@MainActor
public final class ScreenOverlayModel: ObservableObject {
    @Published public var agentCursorLocation: CGPoint?
    @Published public var agentCursorVelocity: CGVector = .zero
    @Published public var agentCursorPressed: Bool = false
    @Published public var cursorTrail: [CursorTrailNode] = []
    @Published public var agentStatusTag: String?
    @Published public var isAgentActive: Bool = false
    @Published public var ripples: [ClickRippleEvent] = []
    @Published public var ghostSteps: [GhostTrajectoryStep] = []
    @Published public var hiddenPins: Set<String> = []
    @Published public var drawings: [DrawingSpec] = []
    @Published public var userOffsets: [String: CGSize] = [:]
    @Published public var hoveredDrawingIDs: Set<String> = []
    @Published public var activeTransform: CoordinateTransform?
    @Published public var pendingConfirmation: PendingConfirmation?
    /// Exact rendered frames (in overlay-local top-left coordinates) reported by SwiftUI for cards & labels
    /// so hit-testing and the hover `×` button align pixel-perfectly to the real pill!
    public var renderedLocalFrames: [String: CGRect] = [:]

    private var confirmationContinuation: CheckedContinuation<Bool, Never>?
    private var lastCursorTime: Double = 0
    private var nextAutoDrawingNum: Int = 1

    public init() {}

    public func updateAgentCursor(to desktopPoint: CGPoint) {
        let now = ProcessInfo.processInfo.systemUptime
        if let prev = agentCursorLocation {
            let dt = max(0.004, now - lastCursorTime)
            let vx = (desktopPoint.x - prev.x) / dt
            let vy = (desktopPoint.y - prev.y) / dt
            agentCursorVelocity = CGVector(dx: vx, dy: vy)
            if hypot(desktopPoint.x - prev.x, desktopPoint.y - prev.y) > 4 {
                cursorTrail.append(CursorTrailNode(point: desktopPoint, timestamp: now))
                if cursorTrail.count > 10 {
                    cursorTrail.removeFirst(cursorTrail.count - 10)
                }
            }
        }
        lastCursorTime = now
        agentCursorLocation = desktopPoint

        // Decay trail after movement stops
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 140_000_000)
            guard let self else { return }
            let cutoff = ProcessInfo.processInfo.systemUptime - 0.13
            self.cursorTrail.removeAll { $0.timestamp < cutoff }
            if self.cursorTrail.isEmpty {
                self.agentCursorVelocity = .zero
            }
        }
    }

    public func showRipple(at desktopPoint: CGPoint, button: MouseButton) {
        agentCursorPressed = true
        let ev = ClickRippleEvent(point: desktopPoint, button: button)
        ripples.append(ev)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 110_000_000)
            self?.agentCursorPressed = false
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 450_000_000)
            self?.ripples.removeAll { $0.id == ev.id }
        }
    }

    public func pushGhostStep(id: String, desktopPoint: CGPoint, label: String) {
        if let idx = ghostSteps.firstIndex(where: { $0.id == id }) {
            ghostSteps[idx] = GhostTrajectoryStep(
                id: id,
                point: desktopPoint,
                label: label,
                stepNumber: ghostSteps[idx].stepNumber,
                completed: ghostSteps[idx].completed
            )
            return
        }
        let nextNum = (ghostSteps.last?.stepNumber ?? 0) + 1
        ghostSteps.append(GhostTrajectoryStep(id: id, point: desktopPoint, label: label, stepNumber: nextNum))
        if ghostSteps.count > 6 {
            ghostSteps.removeFirst(ghostSteps.count - 6)
        }
    }

    public func markGhostStepCompleted(id: String) {
        if let idx = ghostSteps.firstIndex(where: { $0.id == id }) {
            ghostSteps[idx].completed = true
        }
    }

    public func clearGhostSteps() {
        ghostSteps.removeAll()
    }

    public func addDrawing(_ spec: DrawingSpec, transform: CoordinateTransform?) {
        if let transform {
            activeTransform = transform
        }
        if spec.kind == .ink, spec.inkTool == .eraser {
            let eraseRadius = max(24.0, spec.width * 2.0)
            drawings.removeAll { existing in
                guard existing.kind == .ink else { return false }
                return existing.points.contains { ep in
                    spec.points.contains { hypot($0.x - ep.x, $0.y - ep.y) <= eraseRadius }
                }
            }
            return
        }

        let resolvedID: String
        if spec.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedID = "d\(nextAutoDrawingNum)"
            nextAutoDrawingNum += 1
        } else {
            resolvedID = spec.id
        }

        if let idx = drawings.firstIndex(where: { $0.id == resolvedID }) {
            let existing = drawings[idx]
            let updated = DrawingSpec(
                id: resolvedID,
                groupID: spec.groupID ?? existing.groupID,
                kind: spec.kind,
                points: spec.points,
                radius: spec.radius,
                startAngle: spec.startAngle,
                endAngle: spec.endAngle,
                cornerRadius: spec.cornerRadius,
                colorHex: spec.colorHex,
                fillHex: spec.fillHex,
                strokeHex: spec.strokeHex,
                width: spec.width,
                title: spec.title,
                text: spec.text,
                textStyle: spec.textStyle,
                emphasized: spec.emphasized,
                inkTool: spec.inkTool
            )
            drawings[idx] = updated
        } else {
            let created = DrawingSpec(
                id: resolvedID,
                groupID: spec.groupID,
                kind: spec.kind,
                points: spec.points,
                radius: spec.radius,
                startAngle: spec.startAngle,
                endAngle: spec.endAngle,
                cornerRadius: spec.cornerRadius,
                colorHex: spec.colorHex,
                fillHex: spec.fillHex,
                strokeHex: spec.strokeHex,
                width: spec.width,
                title: spec.title,
                text: spec.text,
                textStyle: spec.textStyle,
                emphasized: spec.emphasized,
                inkTool: spec.inkTool
            )
            drawings.append(created)
        }
    }

    /// Edits an existing drawing by `id` OR all drawings sharing `groupID` in place (no duplicates!).
    @discardableResult
    public func editDrawing(_ edit: DrawingEdit) -> Bool {
        let matchingIndices = drawings.indices.filter {
            drawings[$0].id == edit.targetID || drawings[$0].groupID == edit.targetID
        }
        guard !matchingIndices.isEmpty else { return false }

        // If absolute `moveTo` is given for a multi-element group, translate by offset from group's centroid
        var computedDelta = edit.delta
        if let targetCenter = edit.moveTo, computedDelta == nil {
            let allPts = matchingIndices.flatMap { drawings[$0].points }
            if !allPts.isEmpty {
                let minX = allPts.map(\.x).min() ?? 0
                let maxX = allPts.map(\.x).max() ?? 0
                let minY = allPts.map(\.y).min() ?? 0
                let maxY = allPts.map(\.y).max() ?? 0
                let curCenter = CGPoint(x: (minX + maxX) / 2, y: (minY + maxY) / 2)
                computedDelta = CGVector(dx: targetCenter.x - curCenter.x, dy: targetCenter.y - curCenter.y)
            }
        }

        for idx in matchingIndices {
            let old = drawings[idx]
            let newPoints: [CGPoint]
            if let d = computedDelta {
                newPoints = old.points.map { CGPoint(x: $0.x + d.dx, y: $0.y + d.dy) }
            } else {
                newPoints = old.points
            }
            drawings[idx] = DrawingSpec(
                id: old.id,
                groupID: edit.groupID ?? old.groupID,
                kind: old.kind,
                points: newPoints,
                radius: edit.radius ?? old.radius,
                startAngle: old.startAngle,
                endAngle: old.endAngle,
                cornerRadius: old.cornerRadius,
                colorHex: edit.colorHex ?? old.colorHex,
                fillHex: edit.fillHex ?? old.fillHex,
                strokeHex: edit.colorHex ?? old.strokeHex,
                width: edit.width ?? old.width,
                title: edit.title ?? old.title,
                text: edit.text ?? old.text,
                textStyle: old.textStyle,
                emphasized: old.emphasized,
                inkTool: old.inkTool
            )
        }
        return true
    }

    /// Expands an existing drawing in place: appends ink/polyline points, appends card/label text, or grows box/circle bounds.
    @discardableResult
    public func expandDrawing(_ expand: DrawingExpand) -> Bool {
        guard let idx = drawings.firstIndex(where: { $0.id == expand.targetID }) else { return false }
        let old = drawings[idx]

        var newPoints = old.points
        var newRadius = old.radius
        var newText = old.text

        switch old.kind {
        case .ink, .polyline:
            if !expand.appendPoints.isEmpty {
                newPoints.append(contentsOf: expand.appendPoints)
            }
        case .box, .rect, .fill, .platter:
            if expand.boundsPoints.count >= 2 {
                newPoints = Array(expand.boundsPoints.prefix(2))
            } else if !expand.appendPoints.isEmpty {
                let all = old.points + expand.appendPoints
                let minX = all.map(\.x).min() ?? 0
                let maxX = all.map(\.x).max() ?? 0
                let minY = all.map(\.y).min() ?? 0
                let maxY = all.map(\.y).max() ?? 0
                newPoints = [CGPoint(x: minX, y: minY), CGPoint(x: maxX, y: maxY)]
            }
        case .circle, .arc:
            if let nr = expand.newRadius {
                newRadius = max(4, nr)
            } else if let dr = expand.deltaRadius, let cur = old.radius {
                newRadius = max(4, cur + dr)
            }
        case .line, .arrow:
            if let last = expand.appendPoints.last, newPoints.count >= 2 {
                newPoints[1] = last
            }
        case .card, .label:
            if let extra = expand.appendText, !extra.isEmpty {
                let existing = old.text ?? ""
                newText = existing.isEmpty ? extra : (existing + "\n" + extra)
            }
        }

        drawings[idx] = DrawingSpec(
            id: old.id,
            groupID: old.groupID,
            kind: old.kind,
            points: newPoints,
            radius: newRadius,
            startAngle: old.startAngle,
            endAngle: old.endAngle,
            cornerRadius: old.cornerRadius,
            colorHex: old.colorHex,
            fillHex: old.fillHex,
            strokeHex: old.strokeHex,
            width: old.width,
            title: old.title,
            text: newText,
            textStyle: old.textStyle,
            emphasized: old.emphasized,
            inkTool: old.inkTool
        )
        return true
    }

    public func removeDrawing(idOrGroup: String) {
        let removedIDs = Set(drawings.filter { $0.id == idOrGroup || $0.groupID == idOrGroup }.map(\.id))
        drawings.removeAll { removedIDs.contains($0.id) }
        for id in removedIDs {
            userOffsets.removeValue(forKey: id)
            renderedLocalFrames.removeValue(forKey: id)
        }
        hoveredDrawingIDs.subtract(removedIDs)
    }

    public func removeDrawings(ids: Set<String>) {
        drawings.removeAll { ids.contains($0.id) }
        for id in ids {
            userOffsets.removeValue(forKey: id)
            renderedLocalFrames.removeValue(forKey: id)
        }
        hoveredDrawingIDs.subtract(ids)
    }

    public func clearDrawings() {
        drawings.removeAll()
        userOffsets.removeAll()
        renderedLocalFrames.removeAll()
        hoveredDrawingIDs.removeAll()
        nextAutoDrawingNum = 1
    }

    /// Compact summary of active on-screen drawings (picture pixel coords + IDs + groups)
    /// so the model can edit/expand/remove them instead of drawing blind duplicates!
    public func renderActiveDrawingsSummary(maxItems: Int = 36) -> String {
        guard !drawings.isEmpty else { return "" }
        var lines: [String] = []
        for spec in drawings.prefix(maxItems) {
            let grp = spec.groupID.map { " group=\($0)" } ?? ""
            let geom: String
            switch spec.kind {
            case .circle:
                let c = spec.points.first ?? .zero
                geom = "@(\(Int(c.x)),\(Int(c.y))) r=\(Int(spec.radius ?? 0))"
            case .arc:
                let c = spec.points.first ?? .zero
                geom = "@(\(Int(c.x)),\(Int(c.y))) r=\(Int(spec.radius ?? 0)) \(Int(spec.startAngle ?? 0))°..\(Int(spec.endAngle ?? 0))°"
            case .card, .label:
                let c = spec.points.first ?? .zero
                let snippet = String((spec.text ?? "").replacingOccurrences(of: "\n", with: " ").prefix(48))
                let titlePart = spec.title.map { "\($0) | " } ?? ""
                geom = "@(\(Int(c.x)),\(Int(c.y))) \"\(titlePart)\(snippet)\""
            case .ink, .polyline:
                let minX = Int(spec.points.map(\.x).min() ?? 0)
                let minY = Int(spec.points.map(\.y).min() ?? 0)
                let maxX = Int(spec.points.map(\.x).max() ?? 0)
                let maxY = Int(spec.points.map(\.y).max() ?? 0)
                let last = spec.points.last ?? .zero
                geom = "pts=\(spec.points.count) bbox=(\(minX),\(minY),\(maxX),\(maxY)) end=(\(Int(last.x)),\(Int(last.y)))"
            default:
                if spec.points.count >= 2 {
                    let a = spec.points[0], b = spec.points[1]
                    geom = "(\(Int(a.x)),\(Int(a.y)),\(Int(b.x)),\(Int(b.y)))"
                } else {
                    geom = ""
                }
            }
            lines.append("- id=\(spec.id)\(grp) \(spec.kind.rawValue) \(spec.colorHex) \(geom)")
        }
        if drawings.count > maxItems {
            lines.append("... +\(drawings.count - maxItems) more")
        }
        return lines.joined(separator: "\n")
    }

    public func requestConfirmation(at desktopPoint: CGPoint, reason: String, durationMs: Int) async -> Bool {
        if let existing = confirmationContinuation {
            existing.resume(returning: false)
            confirmationContinuation = nil
        }
        let item = PendingConfirmation(point: desktopPoint, reason: reason, durationMs: durationMs)
        pendingConfirmation = item
        return await withCheckedContinuation { cont in
            self.confirmationContinuation = cont
        }
    }

    public func resolveConfirmation(approved: Bool) {
        pendingConfirmation = nil
        if let cont = confirmationContinuation {
            confirmationContinuation = nil
            cont.resume(returning: approved)
        }
    }
}

// MARK: - Full-Screen Overlay + Skydive-Style Hover GlassClosePanel (InkClosePanel) + Custom Cursor

@MainActor
public final class ScreenOverlayController {
    public let model: ScreenOverlayModel
    public let cursorHider = SystemCursorHider()
    public var onDrawingsChanged: ((Int) -> Void)?

    private var annotationPanel: NSPanel?
    private var closeButtonPanel: NSPanel?
    private var confirmPanel: NSPanel?
    private var hoverMonitor: Any?
    private var localHoverMonitor: Any?
    private var currentScreenFrame: CGRect = .zero
    private var hoveredCloseTargetKey: String?
    private var hoveredCloseMemberIDs: Set<String> = []
    private var closeButtonScreenRect: CGRect = .zero

    /// Number of logical drawing groups on screen (so a 15-stroke smiley counts as 1 drawing, not 15!).
    public var logicalDrawingGroupCount: Int {
        computeHoverGroups().count
    }

    private struct HoverGroup {
        let key: String
        let memberIDs: Set<String>
        let unionBounds: CGRect
    }

    /// Skydive-style `hoverGroups`: clusters drawings sharing `groupID` OR spatially touching/nearby (within 44pt)
    /// into a single dismissible drawing group with ONE frosted `×` close button!
    private func computeHoverGroups() -> [HoverGroup] {
        let specs = model.drawings.filter { !model.hiddenPins.contains($0.id) }
        let n = specs.count
        guard n > 0 else { return [] }

        let bounds = specs.map { desktopBounds(for: $0) }
        var parent = Array(0..<n)

        func find(_ x: Int) -> Int {
            var r = x
            while parent[r] != r { r = parent[r] }
            var cur = x
            while parent[cur] != r {
                let next = parent[cur]
                parent[cur] = r
                cur = next
            }
            return r
        }
        func unite(_ a: Int, _ b: Int) {
            let ra = find(a), rb = find(b)
            if ra != rb { parent[ra] = rb }
        }

        for i in 0..<n {
            for j in (i + 1)..<n {
                // 1. Explicit group=NAME / canvas=NAME always unites
                if let g1 = specs[i].groupID, let g2 = specs[j].groupID, g1 == g2 {
                    unite(i, j)
                    continue
                }
                // 2. Spatial proximity grouping for ungrouped strokes/shapes (Skydive `hoverGroups`)
                // Keep two independent cards separate unless explicitly grouped, while uniting nearby strokes/shapes!
                let bothCards = specs[i].kind == .card && specs[j].kind == .card
                if !bothCards {
                    let inflated = bounds[i].insetBy(dx: -44, dy: -44)
                    if inflated.intersects(bounds[j]) {
                        unite(i, j)
                    }
                }
            }
        }

        var buckets: [Int: [Int]] = [:]
        var order: [Int] = []
        for i in 0..<n {
            let r = find(i)
            if buckets[r] == nil { order.append(r) }
            buckets[r, default: []].append(i)
        }

        return order.compactMap { root in
            guard let indices = buckets[root], !indices.isEmpty else { return nil }
            let ids = Set(indices.map { specs[$0].id })
            var union = bounds[indices[0]]
            for idx in indices.dropFirst() {
                union = union.union(bounds[idx])
            }
            let key = ids.sorted().joined(separator: ",")
            return HoverGroup(key: key, memberIDs: ids, unionBounds: union)
        }
    }

    public init(model: ScreenOverlayModel = ScreenOverlayModel()) {
        self.model = model
    }

    public func showOverlay() {
        let screen = targetScreen()
        currentScreenFrame = screen.frame

        if annotationPanel == nil {
            let panel = NSPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.isReleasedWhenClosed = false
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            panel.contentView = NSHostingView(rootView: DesktopCanvasOverlayView(model: model, screenFrame: screen.frame))
            annotationPanel = panel
        } else if annotationPanel?.frame != screen.frame {
            annotationPanel?.setFrame(screen.frame, display: true)
            annotationPanel?.contentView = NSHostingView(rootView: DesktopCanvasOverlayView(model: model, screenFrame: screen.frame))
        }
        annotationPanel?.orderFrontRegardless()
        installHoverMonitorsIfNeeded()
    }

    public func setAgentCursorVisible(_ active: Bool) {
        model.isAgentActive = active
        if active {
            showOverlay()
            cursorHider.hideForAgent()
        } else {
            cursorHider.restoreForUser()
            model.cursorTrail.removeAll()
            model.ghostSteps.removeAll()
            model.agentCursorVelocity = .zero
            hideOverlayIfEmpty()
        }
    }

    public func hideOverlayIfEmpty() {
        if model.drawings.isEmpty && !model.isAgentActive {
            annotationPanel?.orderOut(nil)
            hideCloseButton()
            removeHoverMonitors()
        }
    }

    public func hideOverlay() {
        cursorHider.restoreForUser()
        annotationPanel?.orderOut(nil)
        hideCloseButton()
        hideConfirmationPanel()
        removeHoverMonitors()
    }

    // MARK: - Skydive-Style PointerHover -> Floating GlassCloseButton (InkClosePanel)

    private func installHoverMonitorsIfNeeded() {
        guard hoverMonitor == nil else { return }
        hoverMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handlePointerHover(atCocoaScreenPoint: NSEvent.mouseLocation)
            }
        }
        localHoverMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handlePointerHover(atCocoaScreenPoint: NSEvent.mouseLocation)
            }
            return event
        }
    }

    private func removeHoverMonitors() {
        if let m = hoverMonitor { NSEvent.removeMonitor(m); hoverMonitor = nil }
        if let m = localHoverMonitor { NSEvent.removeMonitor(m); localHoverMonitor = nil }
    }

    private func handlePointerHover(atCocoaScreenPoint cocoaPt: CGPoint) {
        guard !model.drawings.isEmpty else {
            hideCloseButton()
            return
        }

        // Keep close button visible while cursor is over the close button itself (with generous margin)
        if hoveredCloseTargetKey != nil, closeButtonScreenRect.insetBy(dx: -16, dy: -16).contains(cocoaPt) {
            model.hoveredDrawingIDs = hoveredCloseMemberIDs
            return
        }

        // Convert AppKit bottom-left cocoaPt -> global top-left desktop point
        let primaryHeight = NSScreen.screens.first?.frame.height ?? currentScreenFrame.height
        let desktopPt = CGPoint(x: cocoaPt.x, y: primaryHeight - cocoaPt.y)

        // Hit-test topmost hover group first
        let groups = computeHoverGroups()
        for group in groups.reversed() {
            if group.unionBounds.insetBy(dx: -14, dy: -14).contains(desktopPt) {
                model.hoveredDrawingIDs = group.memberIDs
                showCloseButton(for: group)
                return
            }
        }

        model.hoveredDrawingIDs.removeAll()
        hideCloseButton()
    }

    private func showCloseButton(for group: HoverGroup) {
        let size: CGFloat = 22
        let bounds = group.unionBounds
        let primaryHeight = NSScreen.screens.first?.frame.height ?? currentScreenFrame.height
        // Tuck the frosted `×` circle snugly onto the exact top-right corner of the hovered pill/drawing
        let cocoaX = min(max(currentScreenFrame.minX + 6, bounds.maxX - size * 0.55), currentScreenFrame.maxX - size - 6)
        let cocoaY = min(max(currentScreenFrame.minY + 6, primaryHeight - bounds.minY - size * 0.45), currentScreenFrame.maxY - size - 6)
        let rect = NSRect(x: cocoaX, y: cocoaY, width: size, height: size)

        if hoveredCloseTargetKey == group.key, let existing = closeButtonPanel, existing.isVisible {
            existing.setFrame(rect, display: true)
            closeButtonScreenRect = rect
            return
        }

        hoveredCloseTargetKey = group.key
        hoveredCloseMemberIDs = group.memberIDs
        closeButtonScreenRect = rect

        let memberIDs = group.memberIDs
        let panel = NSPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = false // Clickable!
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: GlassCloseCircleButton { [weak self] in
            guard let self else { return }
            self.model.removeDrawings(ids: memberIDs)
            self.hideCloseButton()
            self.onDrawingsChanged?(self.logicalDrawingGroupCount)
            self.hideOverlayIfEmpty()
        })

        closeButtonPanel?.orderOut(nil)
        closeButtonPanel = panel
        panel.orderFrontRegardless()
    }

    private func hideCloseButton() {
        hoveredCloseTargetKey = nil
        hoveredCloseMemberIDs.removeAll()
        closeButtonScreenRect = .zero
        closeButtonPanel?.orderOut(nil)
        closeButtonPanel = nil
    }

    private func desktopBounds(for spec: DrawingSpec) -> CGRect {
        // Use exact measured SwiftUI frame when available (cards & labels) so hover & `×` placement are pixel-accurate!
        if let localRect = model.renderedLocalFrames[spec.id], localRect.width > 4, localRect.height > 4 {
            let primaryHeight = NSScreen.screens.first?.frame.height ?? currentScreenFrame.height
            let screenTopDesktopY = primaryHeight - currentScreenFrame.maxY
            return CGRect(
                x: currentScreenFrame.minX + localRect.minX,
                y: screenTopDesktopY + localRect.minY,
                width: localRect.width,
                height: localRect.height
            )
        }
        let mapPic: (CGPoint) -> CGPoint = { [weak self] picPt in
            guard let self, let transform = self.model.activeTransform else { return picPt }
            if case let .desktopPoint(dpt, _) = transform.resolve(picturePoint: picPt) { return dpt }
            return picPt
        }
        let offset = model.userOffsets[spec.id] ?? .zero
        switch spec.kind {
        case .card:
            let c = mapPic(spec.points.first ?? .zero)
            let w = max(160, min(360, spec.width))
            let h: CGFloat = 62
            return CGRect(x: c.x - w / 2 + offset.width, y: c.y - h / 2 + offset.height, width: w, height: h)
        case .label:
            let c = mapPic(spec.points.first ?? .zero)
            let w: CGFloat = min(360, max(100, CGFloat((spec.text?.count ?? 12) * 8 + 26)))
            let h: CGFloat = 36
            return CGRect(x: c.x - w / 2 + offset.width, y: c.y - h / 2 + offset.height, width: w, height: h)
        case .circle, .arc:
            let c = mapPic(spec.points.first ?? .zero)
            let r = spec.radius ?? 40
            return CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
        default:
            let pts = spec.points.map(mapPic)
            guard let first = pts.first else { return .zero }
            var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
            for p in pts.dropFirst() {
                minX = min(minX, p.x); maxX = max(maxX, p.x)
                minY = min(minY, p.y); maxY = max(maxY, p.y)
            }
            return CGRect(x: minX + offset.width, y: minY + offset.height, width: max(24, maxX - minX), height: max(24, maxY - minY))
        }
    }

    private func targetScreen() -> NSScreen {
        if let primaryID = model.activeTransform?.primaryRegion.displayID {
            for screen in NSScreen.screens {
                if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                   num.uint32Value == primaryID
                {
                    return screen
                }
            }
        }
        return NSScreen.main ?? NSScreen.screens[0]
    }

    // MARK: - Interactive Safety ClickPausePill

    public func presentConfirmationPanel(for confirmation: PendingConfirmation) {
        let screen = targetScreen()
        let width: CGFloat = 310
        let height: CGFloat = 86

        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let cocoaY = primaryHeight - confirmation.point.y
        let originX = min(max(screen.frame.minX + 16, confirmation.point.x - width / 2), screen.frame.maxX - width - 16)
        let originY = min(max(screen.frame.minY + 16, cocoaY + 24), screen.frame.maxY - height - 48)
        let rect = NSRect(x: originX, y: originY, width: width, height: height)

        let panel = NSPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: ClickPausePillView(confirmation: confirmation) { [weak self] approved in
            self?.model.resolveConfirmation(approved: approved)
            self?.hideConfirmationPanel()
        })
        confirmPanel?.orderOut(nil)
        confirmPanel = panel
        panel.orderFrontRegardless()
    }

    public func hideConfirmationPanel() {
        confirmPanel?.orderOut(nil)
        confirmPanel = nil
    }
}

// MARK: - Skydive-Style Hover Glass Close Circle (`DesktopControl.GlassCloseButton`)

private struct GlassCloseCircleButton: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(.ultraThinMaterial)
                Circle()
                    .fill(isHovered ? Color.red.opacity(0.88) : Color(red: 0.14, green: 0.14, blue: 0.15).opacity(0.92))
                Circle()
                    .strokeBorder(.white.opacity(isHovered ? 0.55 : 0.28), lineWidth: 0.85)
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.white)
            }
            .frame(width: 22, height: 22)
            .scaleEffect(isHovered ? 1.08 : 1.0)
            .animation(.spring(response: 0.18, dampingFraction: 0.75), value: isHovered)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Dismiss annotation")
    }
}

// MARK: - Full-Screen Canvas: Drawings + Freehand Ink + Skydive Custom Agent Cursor

private struct DesktopCanvasOverlayView: View {
    @ObservedObject var model: ScreenOverlayModel
    let screenFrame: CGRect

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Animated vector shapes, arrows, arcs, and freehand ink strokes
            ForEach(model.drawings.filter { !isSwiftUICardKind($0.kind) }) { spec in
                AnimatedDrawingShapeView(spec: spec, mapPoint: pictureToLocal)
            }

            // Liquid Glass Platters, Styled Labels (with [[sf:...]] icons), and On-Screen Text Cards
            ForEach(model.drawings.filter { isSwiftUICardKind($0.kind) && !model.hiddenPins.contains($0.id) }) { spec in
                annotationCardView(spec)
                    .transition(.scale(scale: 0.92).combined(with: .opacity))
            }

            // Click Ripples
            ForEach(model.ripples) { ripple in
                let localPt = toLocalPoint(desktopPoint: ripple.point)
                RippleCircleView(color: ripple.button == .right ? .orange : .cyan)
                    .position(localPt)
            }

            // Ghost Future Trajectory Overlay (faint translucent arcs & numbered intent nodes ahead of cursor!)
            if model.isAgentActive, !model.ghostSteps.isEmpty {
                GhostTrajectoryLayer(
                    cursorLocation: model.agentCursorLocation.map { toLocalPoint(desktopPoint: $0) },
                    steps: model.ghostSteps.map { step in
                        GhostTrajectoryStep(
                            id: step.id,
                            point: toLocalPoint(desktopPoint: step.point),
                            label: step.label,
                            stepNumber: step.stepNumber,
                            completed: step.completed
                        )
                    }
                )
            }

            // Skydive-Style Custom Animated Agent Cursor (replaces hidden system cursor!)
            if model.isAgentActive, let cursorPt = model.agentCursorLocation {
                SkydiveAgentCursorLayer(
                    location: toLocalPoint(desktopPoint: cursorPt),
                    velocity: model.agentCursorVelocity,
                    isPressed: model.agentCursorPressed,
                    trail: model.cursorTrail.map { toLocalPoint(desktopPoint: $0.point) },
                    statusTag: model.agentStatusTag
                )
            }
        }
        .frame(width: screenFrame.width, height: screenFrame.height)
        .coordinateSpace(name: "overlayCanvas")
        .animation(.spring(response: 0.25, dampingFraction: 0.85), value: model.drawings.count)
    }

    private func isSwiftUICardKind(_ kind: DrawingSpec.Kind) -> Bool {
        kind == .label || kind == .platter || kind == .card
    }

    /// Converts global macOS top-left desktop coordinates into local SwiftUI top-left coordinates of `screenFrame`.
    private func toLocalPoint(desktopPoint: CGPoint) -> CGPoint {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screenFrame.height
        // Top of this screen in global top-left desktop coordinates:
        let screenTopDesktopY = primaryHeight - screenFrame.maxY
        return CGPoint(
            x: desktopPoint.x - screenFrame.minX,
            y: desktopPoint.y - screenTopDesktopY
        )
    }

    private func pictureToLocal(_ picPt: CGPoint) -> CGPoint {
        guard let transform = model.activeTransform else { return picPt }
        if case let .desktopPoint(desktop, _) = transform.resolve(picturePoint: picPt) {
            return toLocalPoint(desktopPoint: desktop)
        }
        return picPt
    }

    @ViewBuilder
    private func annotationCardView(_ spec: DrawingSpec) -> some View {
        let isHovered = model.hoveredDrawingIDs.contains(spec.id)
        switch spec.kind {
        case .platter:
            if spec.points.count >= 2 {
                let a = pictureToLocal(spec.points[0])
                let b = pictureToLocal(spec.points[1])
                let w = max(24, abs(b.x - a.x))
                let h = max(24, abs(b.y - a.y))
                let tint = Color(hex: spec.fillHex ?? spec.colorHex) ?? .white
                RoundedRectangle(cornerRadius: spec.cornerRadius, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: spec.cornerRadius, style: .continuous)
                            .fill(tint.opacity(0.10))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: spec.cornerRadius, style: .continuous)
                            .strokeBorder(tint.opacity(isHovered ? 0.75 : 0.42), lineWidth: isHovered ? 1.75 : 1.25)
                    )
                    .shadow(color: .black.opacity(0.24), radius: 14, y: 6)
                    .frame(width: w, height: h)
                    .position(x: min(a.x, b.x) + w / 2, y: min(a.y, b.y) + h / 2)
            }

        case .label:
            if let pt = spec.points.first, let rawText = spec.text {
                let local = pictureToLocal(pt)
                let color = Color(hex: spec.colorHex) ?? .white
                let measured = model.renderedLocalFrames[spec.id]
                let clampW = measured?.width ?? 220
                let clampH = measured?.height ?? 38
                ViewThatFits(in: .horizontal) {
                    RichSymbolText(rawText, font: font(for: spec.textStyle, emphasized: spec.emphasized), color: color)
                        .fixedSize()
                    RichSymbolText(rawText, font: font(for: spec.textStyle, emphasized: spec.emphasized), color: color)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: 360, alignment: .leading)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color(red: 0.11, green: 0.11, blue: 0.12).opacity(0.90))
                )
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(.white.opacity(isHovered ? 0.45 : 0.18), lineWidth: isHovered ? 1.25 : 0.75)
                )
                .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
                .background(
                    GeometryReader { g in
                        Color.clear
                            .onAppear { model.renderedLocalFrames[spec.id] = g.frame(in: .named("overlayCanvas")) }
                            .onChange(of: g.frame(in: .named("overlayCanvas"))) { _, rect in
                                model.renderedLocalFrames[spec.id] = rect
                            }
                    }
                )
                .position(clampedCenter(local, maxW: clampW, maxH: clampH))
            }

        case .card:
            if let pt = spec.points.first, let bodyText = spec.text {
                let local = pictureToLocal(pt)
                let accent = Color(hex: spec.colorHex) ?? .blue
                let maxCardW = max(180, min(420, spec.width))
                let hasTitle = !(spec.title?.isEmpty ?? true)
                let measured = model.renderedLocalFrames[spec.id]
                let clampW = measured?.width ?? min(280, maxCardW)
                let clampH = measured?.height ?? 68

                let cardContent = VStack(alignment: .leading, spacing: hasTitle ? 4 : 0) {
                    if let title = spec.title, !title.isEmpty {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(accent)
                                .frame(width: 7, height: 7)
                            RichSymbolText(title, font: .system(size: 13.5, weight: .bold, design: .rounded), color: .white)
                        }
                    }
                    RichSymbolText(bodyText, font: .system(size: 14, weight: .medium, design: .default), color: .white.opacity(0.96))
                        .lineSpacing(2.5)
                }

                // Hug short Skydive-style pills skin-tight horizontally; wrap cleanly at maxCardW if longer!
                ViewThatFits(in: .horizontal) {
                    cardContent.fixedSize()
                    cardContent
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: maxCardW - 26, alignment: .leading)
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color(red: 0.11, green: 0.11, blue: 0.12).opacity(0.92))
                )
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    hasTitle ? accent.opacity(isHovered ? 0.80 : 0.42) : .white.opacity(isHovered ? 0.42 : 0.16),
                                    .white.opacity(0.08),
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: isHovered ? 1.25 : 0.85
                        )
                )
                .shadow(color: .black.opacity(0.34), radius: 12, y: 5)
                .background(
                    GeometryReader { g in
                        Color.clear
                            .onAppear { model.renderedLocalFrames[spec.id] = g.frame(in: .named("overlayCanvas")) }
                            .onChange(of: g.frame(in: .named("overlayCanvas"))) { _, rect in
                                model.renderedLocalFrames[spec.id] = rect
                            }
                    }
                )
                .position(clampedCenter(local, maxW: clampW, maxH: clampH))
            }

        default:
            EmptyView()
        }
    }

    private func clampedCenter(_ pt: CGPoint, maxW: CGFloat, maxH: CGFloat) -> CGPoint {
        let x = min(max(maxW / 2 + 16, pt.x), screenFrame.width - maxW / 2 - 16)
        let y = min(max(maxH / 2 + 36, pt.y), screenFrame.height - maxH / 2 - 24)
        return CGPoint(x: x, y: y)
    }

    private func font(for style: DrawingTextStyle, emphasized: Bool) -> Font {
        let weight: Font.Weight = emphasized ? .bold : .semibold
        switch style {
        case .largeTitle: return .system(size: 28, weight: .bold, design: .rounded)
        case .title1: return .system(size: 22, weight: .bold, design: .rounded)
        case .title2: return .system(size: 18, weight: weight, design: .rounded)
        case .title3: return .system(size: 16, weight: weight, design: .rounded)
        case .headline: return .system(size: 14, weight: .semibold, design: .rounded)
        case .body: return .system(size: 13.5, weight: emphasized ? .semibold : .regular, design: .rounded)
        case .callout: return .system(size: 13, weight: weight, design: .rounded)
        case .subheadline: return .system(size: 12.5, weight: weight, design: .rounded)
        case .footnote: return .system(size: 11.5, weight: weight, design: .rounded)
        case .caption1: return .system(size: 11, weight: weight, design: .rounded)
        case .caption2: return .system(size: 10, weight: weight, design: .rounded)
        }
    }
}

// MARK: - Authentic Skydive-Grade Agent Pointer Cursor (`SkydiveCursorView`)

private struct SkydiveAgentCursorLayer: View {
    let location: CGPoint
    let velocity: CGVector
    let isPressed: Bool
    let trail: [CGPoint]
    let statusTag: String?

    var body: some View {
        let speed = hypot(velocity.dx, velocity.dy)
        let tiltDeg = max(-8, min(8, Double(velocity.dx) / 320.0))
        let pressScale: CGFloat = isPressed ? 0.88 : 1.0

        ZStack(alignment: .topLeading) {
            // Subtle, ultra-delicate motion trail only during fast flights
            if trail.count >= 2 && speed > 180 {
                Canvas { ctx, _ in
                    for i in 1..<trail.count {
                        let frac = CGFloat(i) / CGFloat(trail.count)
                        var seg = Path()
                        seg.move(to: trail[i - 1])
                        seg.addLine(to: trail[i])
                        ctx.stroke(
                            seg,
                            with: .color(Color.white.opacity(0.22 * frac)),
                            style: StrokeStyle(lineWidth: max(1.0, 3.0 * frac), lineCap: .round)
                        )
                    }
                }
            }

            // Razor-sharp native macOS arrow rendered directly from NSCursor.arrow.image
            // with a subtle translucent pearlescent aura so it looks 100% Apple-native + clearly agent-controlled!
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [Color.cyan.opacity(isPressed ? 0.42 : 0.22), Color.clear],
                            center: .center,
                            startRadius: 1,
                            endRadius: 16
                        )
                    )
                    .frame(width: 32, height: 32)
                    .position(x: location.x, y: location.y)

                NativeCursorArrowImage()
                    .scaleEffect(pressScale, anchor: .topLeading)
                    .rotationEffect(.degrees(tiltDeg), anchor: .topLeading)
                    .shadow(color: .black.opacity(0.32), radius: 2.5, x: 0, y: 1.5)
                    .position(x: location.x + 11, y: location.y + 11)
            }
        }
    }
}

private struct NativeCursorArrowImage: View {
    private static let arrowNSImage: NSImage = NSCursor.arrow.image
    private static let hotSpot: NSPoint = NSCursor.arrow.hotSpot

    var body: some View {
        let size = Self.arrowNSImage.size
        Image(nsImage: Self.arrowNSImage)
            .resizable()
            .interpolation(.high)
            .frame(width: size.width, height: size.height)
            .offset(x: (size.width / 2) - Self.hotSpot.x - 11, y: (size.height / 2) - Self.hotSpot.y - 11)
    }
}

// MARK: - Inline SF Symbols Renderer (`[[sf:arrow.right]]`)

private struct RichSymbolText: View {
    let raw: String
    let font: Font
    let color: Color

    init(_ raw: String, font: Font, color: Color) {
        self.raw = raw
        self.font = font
        self.color = color
    }

    var body: some View {
        buildText()
            .font(font)
            .foregroundStyle(color)
            .multilineTextAlignment(.leading)
    }

    private func buildText() -> Text {
        let pattern = #"\[\[sf:([a-zA-Z0-9.\-]+)\]\]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return Text(raw)
        }
        let ns = raw as NSString
        let matches = regex.matches(in: raw, range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty { return Text(raw) }

        var result = Text("")
        var cursor = 0
        for m in matches {
            if m.range.location > cursor {
                let prefix = ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
                result = result + Text(prefix)
            }
            let symName = ns.substring(with: m.range(at: 1))
            result = result + Text(Image(systemName: symName))
            cursor = m.range.location + m.range.length
        }
        if cursor < ns.length {
            result = result + Text(ns.substring(from: cursor))
        }
        return result
    }
}

// MARK: - Animated Vector & Freehand Ink Renderer

private struct AnimatedDrawingShapeView: View {
    let spec: DrawingSpec
    let mapPoint: (CGPoint) -> CGPoint
    @State private var trimEnd: CGFloat = 0

    var body: some View {
        let strokeColor = Color(hex: spec.strokeHex ?? spec.colorHex) ?? .blue
        let fillColor = Color(hex: spec.fillHex ?? spec.colorHex) ?? strokeColor
        let path = buildPath()

        ZStack {
            if spec.kind == .fill {
                path.fill(fillColor.opacity(0.28 * trimEnd))
            } else if spec.kind == .box || spec.kind == .rect || spec.kind == .circle {
                path.fill(fillColor.opacity((spec.fillHex != nil ? 0.24 : 0.10) * trimEnd))
            }

            if spec.kind != .fill {
                let opacity: Double = (spec.kind == .ink && spec.inkTool == .highlighter) ? 0.36 : 0.96
                path
                    .trim(from: 0, to: trimEnd)
                    .stroke(
                        strokeColor.opacity(opacity),
                        style: StrokeStyle(
                            lineWidth: spec.width,
                            lineCap: .round,
                            lineJoin: .round
                        )
                    )
                    .shadow(color: strokeColor.opacity(spec.kind == .ink && spec.inkTool == .highlighter ? 0 : 0.35), radius: 5)
            }
        }
        .onAppear {
            let dur: Double = spec.kind == .ink ? 0.34 : 0.22
            withAnimation(.easeOut(duration: dur)) {
                trimEnd = 1.0
            }
        }
    }

    private func buildPath() -> Path {
        var path = Path()
        switch spec.kind {
        case .box, .rect, .fill:
            guard spec.points.count >= 2 else { return path }
            let a = mapPoint(spec.points[0])
            let b = mapPoint(spec.points[1])
            let rect = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
            path.addRoundedRect(in: rect, cornerSize: CGSize(width: spec.cornerRadius, height: spec.cornerRadius))

        case .line:
            guard spec.points.count >= 2 else { return path }
            path.move(to: mapPoint(spec.points[0]))
            path.addLine(to: mapPoint(spec.points[1]))

        case .arrow:
            guard spec.points.count >= 2 else { return path }
            let start = mapPoint(spec.points[0])
            let end = mapPoint(spec.points[1])
            path.move(to: start)
            path.addLine(to: end)
            let angle = atan2(end.y - start.y, end.x - start.x)
            let headLen: CGFloat = max(14, spec.width * 4.2)
            let spread: CGFloat = .pi / 6.5
            let p1 = CGPoint(x: end.x - headLen * cos(angle - spread), y: end.y - headLen * sin(angle - spread))
            let p2 = CGPoint(x: end.x - headLen * cos(angle + spread), y: end.y - headLen * sin(angle + spread))
            path.move(to: p1)
            path.addLine(to: end)
            path.addLine(to: p2)

        case .circle:
            guard let center = spec.points.first, let r = spec.radius else { return path }
            let c = mapPoint(center)
            path.addEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))

        case .arc:
            guard let center = spec.points.first, let r = spec.radius,
                  let startDeg = spec.startAngle, let endDeg = spec.endAngle
            else { return path }
            let c = mapPoint(center)
            path.addArc(center: c, radius: r, startAngle: .degrees(Double(startDeg)), endAngle: .degrees(Double(endDeg)), clockwise: false)

        case .polyline:
            guard spec.points.count >= 2 else { return path }
            let mapped = spec.points.map(mapPoint)
            path.move(to: mapped[0])
            for pt in mapped.dropFirst() {
                path.addLine(to: pt)
            }

        case .ink:
            guard spec.points.count >= 2 else { return path }
            let pts = spec.points.map(mapPoint)
            path.move(to: pts[0])
            if pts.count == 2 {
                path.addLine(to: pts[1])
            } else {
                for i in 1..<(pts.count - 1) {
                    let mid = CGPoint(x: (pts[i].x + pts[i + 1].x) / 2, y: (pts[i].y + pts[i + 1].y) / 2)
                    path.addQuadCurve(to: mid, control: pts[i])
                }
                if let last = pts.last {
                    path.addLine(to: last)
                }
            }

        case .label, .platter, .card:
            break
        }
        return path
    }
}

private struct RippleCircleView: View {
    let color: Color
    @State private var expanded = false

    var body: some View {
        Circle()
            .stroke(color, lineWidth: expanded ? 1 : 3)
            .frame(width: expanded ? 56 : 12, height: expanded ? 56 : 12)
            .opacity(expanded ? 0 : 0.95)
            .onAppear {
                withAnimation(.easeOut(duration: 0.42)) {
                    expanded = true
                }
            }
    }
}

private struct GhostTrajectoryLayer: View {
    let cursorLocation: CGPoint?
    let steps: [GhostTrajectoryStep]

    var body: some View {
        ZStack(alignment: .topLeading) {
            Canvas { ctx, _ in
                var anchors: [CGPoint] = []
                if let cursorLocation { anchors.append(cursorLocation) }
                anchors.append(contentsOf: steps.filter { !$0.completed }.map(\.point))
                guard anchors.count >= 2 else { return }
                for i in 1..<anchors.count {
                    let a = anchors[i - 1], b = anchors[i]
                    let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2 - min(28, hypot(b.x - a.x, b.y - a.y) * 0.12))
                    var curve = Path()
                    curve.move(to: a)
                    curve.addQuadCurve(to: b, control: mid)
                    ctx.stroke(
                        curve,
                        with: .color(Color.cyan.opacity(0.32)),
                        style: StrokeStyle(lineWidth: 1.8, lineCap: .round, dash: [5, 5])
                    )
                }
            }
            ForEach(steps.filter { !$0.completed }) { step in
                HStack(spacing: 4) {
                    Text("\(step.stepNumber)")
                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .frame(width: 16, height: 16)
                        .background(Circle().fill(Color.cyan.opacity(0.85)))
                    if !step.label.isEmpty {
                        Text(step.label)
                            .font(.system(size: 10, weight: .medium, design: .rounded))
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.black.opacity(0.58)))
                .overlay(Capsule().strokeBorder(Color.cyan.opacity(0.45), lineWidth: 0.8))
                .position(x: step.point.x, y: max(18, step.point.y - 20))
            }
        }
    }
}

// MARK: - Interactive Safety ClickPausePill

private struct ClickPausePillView: View {
    let confirmation: PendingConfirmation
    let onResolve: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised.fill")
                    .foregroundStyle(.orange)
                Text(confirmation.reason)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
            }
            HStack(spacing: 8) {
                Button("Approve (Tab)") {
                    onResolve(true)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .keyboardShortcut(.tab, modifiers: [])

                Button("Cancel (Esc)") {
                    onResolve(false)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .keyboardShortcut(.escape, modifiers: [])
            }
        }
        .padding(12)
        .frame(width: 300, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.orange.opacity(0.55), lineWidth: 1.25)
        )
    }
}

// MARK: - Color Hex Helper

public extension Color {
    init?(hex: String) {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") { cleaned.removeFirst() }
        guard cleaned.count == 6 || cleaned.count == 8, let val = UInt64(cleaned, radix: 16) else {
            return nil
        }
        if cleaned.count == 6 {
            let r = Double((val >> 16) & 0xFF) / 255.0
            let g = Double((val >> 8) & 0xFF) / 255.0
            let b = Double(val & 0xFF) / 255.0
            self.init(red: r, green: g, blue: b)
        } else {
            let r = Double((val >> 24) & 0xFF) / 255.0
            let g = Double((val >> 16) & 0xFF) / 255.0
            let b = Double((val >> 8) & 0xFF) / 255.0
            let a = Double(val & 0xFF) / 255.0
            self.init(red: r, green: g, blue: b, opacity: a)
        }
    }
}
