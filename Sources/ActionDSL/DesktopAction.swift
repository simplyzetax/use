import CoreGraphics
import Foundation

// MARK: - Speed & Cursor Configuration

public enum SpeedTier: String, CaseIterable, Codable, Sendable {
    case fastest = "fastest"
    case balanced = "balanced"
    case careful = "careful"

    public var displayName: String {
        switch self {
        case .fastest: return "Fastest"
        case .balanced: return "Balanced"
        case .careful: return "Careful"
        }
    }

    public var explanation: String {
        switch self {
        case .fastest: return "Instant cursor movement. Minimal reasoning by default."
        case .balanced: return "Visible cursor movement. Light planning, then fast actions."
        case .careful: return "Slower cursor movement. More reasoning and extra checks for some send shortcuts."
        }
    }

    public var defaultCursorSpeed: CursorSpeed {
        switch self {
        case .fastest: return .fast
        case .balanced: return .balanced
        case .careful: return .deliberate
        }
    }

    public var reflexReasoningEffort: ReasoningEffort {
        switch self {
        case .fastest: return .none
        case .balanced: return .none
        case .careful: return .low
        }
    }

    public var planningReasoningEffort: ReasoningEffort {
        switch self {
        case .fastest: return .none
        case .balanced: return .low
        case .careful: return .medium
        }
    }
}

public enum ReasoningEffort: String, CaseIterable, Codable, Sendable {
    case none
    case low
    case medium
    case high
}

public enum CursorSpeed: String, CaseIterable, Codable, Sendable {
    case deliberate
    case balanced
    case fast

    /// Calibration speed in desktop points/sec at 600 points distance (matching Skydive's Fitts model).
    public var referencePointsPerSecond: Double? {
        switch self {
        case .deliberate: return 1100.0
        case .balanced: return 2200.0
        case .fast: return nil // immediate teleport (0 ms)
        }
    }

    /// Computes logarithmic Fitts-like travel duration calibrated at 600 desktop points.
    public func travelDuration(distancePoints: Double, explicitSpeed: Double? = nil) -> TimeInterval {
        if let speed = explicitSpeed {
            if speed >= 12000 || speed <= 0 { return 0 }
            return distancePoints / max(1.0, speed)
        }
        guard let refRate = referencePointsPerSecond else { return 0 }
        if distancePoints < 2.0 { return 0 }
        // Calibrated so duration(600) == 600 / refRate, scaling logarithmically with distance.
        let baseDuration = 600.0 / refRate
        let logScale = log2(1.0 + distancePoints / 20.0) / log2(1.0 + 600.0 / 20.0)
        return max(0.016, min(0.45, baseDuration * logScale))
    }
}

// MARK: - Pointer & Keyboard Primitives

public enum MouseButton: String, Codable, Sendable {
    case left
    case right
    case middle
}

public enum SymbolicHotKey: String, CaseIterable, Codable, Sendable {
    case spotlight
    case spotlightWindow = "spotlight_window"
    case missionControl = "mission_control"
    case applicationWindows = "application_windows"
    case showDesktop = "show_desktop"
    case spaceLeft = "space_left"
    case spaceRight = "space_right"
    case focusMenuBar = "focus_menu_bar"
    case focusDock = "focus_dock"
    case focusNextWindow = "focus_next_window"
    case focusToolbar = "focus_toolbar"
    case focusStatusItems = "focus_status_items"
    case toggleDockAutohide = "toggle_dock_autohide"
    case screenshot
    case screenshotToClipboard = "screenshot_to_clipboard"
    case screenshotRegion = "screenshot_region"
    case screenshotRegionToClipboard = "screenshot_region_to_clipboard"
    case characterViewer = "character_viewer"
    case lookUpWord = "look_up_word"
    case previousInputSource = "previous_input_source"
    case nextInputSource = "next_input_source"
    case help
}

// MARK: - Vector & Glass Overlays

public enum DrawingTextStyle: String, CaseIterable, Codable, Sendable {
    case largeTitle = "largetitle"
    case title1
    case title2
    case title3
    case headline
    case body
    case callout
    case subheadline
    case footnote
    case caption1
    case caption2
}

public struct DrawingSpec: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable, Equatable {
        case box
        case rect
        case fill
        case line
        case arrow
        case circle
        case arc
        case polyline
        case ink
        case label
        case platter
        case card
    }

    public enum InkTool: String, Sendable, Equatable {
        case pen
        case highlighter
        case eraser
    }

    public let id: String
    public let groupID: String?
    public let kind: Kind
    public let points: [CGPoint] // Picture pixel coordinates
    public let radius: CGFloat?
    public let startAngle: CGFloat?
    public let endAngle: CGFloat?
    public let cornerRadius: CGFloat
    public let colorHex: String
    public let fillHex: String?
    public let strokeHex: String?
    public let width: CGFloat
    public let title: String?
    public let text: String?
    public let textStyle: DrawingTextStyle
    public let emphasized: Bool
    public let inkTool: InkTool

    public init(
        id: String = "",
        groupID: String? = nil,
        kind: Kind,
        points: [CGPoint],
        radius: CGFloat? = nil,
        startAngle: CGFloat? = nil,
        endAngle: CGFloat? = nil,
        cornerRadius: CGFloat = 12,
        colorHex: String = "#3B82F6",
        fillHex: String? = nil,
        strokeHex: String? = nil,
        width: CGFloat = 3.0,
        title: String? = nil,
        text: String? = nil,
        textStyle: DrawingTextStyle = .headline,
        emphasized: Bool = false,
        inkTool: InkTool = .pen
    ) {
        self.id = id
        self.groupID = groupID
        self.kind = kind
        self.points = points
        self.radius = radius
        self.startAngle = startAngle
        self.endAngle = endAngle
        self.cornerRadius = cornerRadius
        self.colorHex = colorHex
        self.fillHex = fillHex
        self.strokeHex = strokeHex
        self.width = width
        self.title = title
        self.text = text
        self.textStyle = textStyle
        self.emphasized = emphasized
        self.inkTool = inkTool
    }
}

public struct DrawingEdit: Sendable, Equatable {
    public let targetID: String // Matches either DrawingSpec.id or DrawingSpec.groupID
    public let delta: CGVector?
    public let moveTo: CGPoint?
    public let colorHex: String?
    public let fillHex: String?
    public let width: CGFloat?
    public let radius: CGFloat?
    public let title: String?
    public let text: String?
    public let groupID: String?

    public init(
        targetID: String,
        delta: CGVector? = nil,
        moveTo: CGPoint? = nil,
        colorHex: String? = nil,
        fillHex: String? = nil,
        width: CGFloat? = nil,
        radius: CGFloat? = nil,
        title: String? = nil,
        text: String? = nil,
        groupID: String? = nil
    ) {
        self.targetID = targetID
        self.delta = delta
        self.moveTo = moveTo
        self.colorHex = colorHex
        self.fillHex = fillHex
        self.width = width
        self.radius = radius
        self.title = title
        self.text = text
        self.groupID = groupID
    }
}

public struct DrawingExpand: Sendable, Equatable {
    public let targetID: String
    public let appendPoints: [CGPoint]
    public let appendText: String?
    public let deltaRadius: CGFloat?
    public let newRadius: CGFloat?
    public let boundsPoints: [CGPoint]

    public init(
        targetID: String,
        appendPoints: [CGPoint] = [],
        appendText: String? = nil,
        deltaRadius: CGFloat? = nil,
        newRadius: CGFloat? = nil,
        boundsPoints: [CGPoint] = []
    ) {
        self.targetID = targetID
        self.appendPoints = appendPoints
        self.appendText = appendText
        self.deltaRadius = deltaRadius
        self.newRadius = newRadius
        self.boundsPoints = boundsPoints
    }
}

// MARK: - Virtual File System & Episodic History (Skydive-Grade Learning Memory)

public enum VFSAction: Sendable, Equatable {
    case list
    case read(path: String, offset: Int?, limit: Int?)
    case write(path: String, content: String)
    case append(path: String, content: String)
    case patch(path: String, find: String, replace: String)
    case delete(path: String)
    case search(query: String)
    case memorize(fact: String, category: String?)
    case historySearch(query: String)
    case historyRecent(limit: Int)
}

// MARK: - Coordinate Mapping (Picture Pixels <-> Desktop Points)

public struct DisplayRegion: Sendable, Equatable {
    public let displayID: UInt32
    public let desktopBounds: CGRect     // Global CGDisplayBounds in desktop points (top-left origin)
    public let pictureRect: CGRect       // Location in the composite picture sent to the model (top-left origin, pixels)
    public let isPrimaryView: Bool
    public let isMouseDisplay: Bool

    public init(
        displayID: UInt32,
        desktopBounds: CGRect,
        pictureRect: CGRect,
        isPrimaryView: Bool,
        isMouseDisplay: Bool
    ) {
        self.displayID = displayID
        self.desktopBounds = desktopBounds
        self.pictureRect = pictureRect
        self.isPrimaryView = isPrimaryView
        self.isMouseDisplay = isMouseDisplay
    }
}

public struct CoordinateTransform: Sendable, Equatable {
    public let pictureSize: CGSize
    public let regions: [DisplayRegion]
    public let primaryRegion: DisplayRegion

    public init(pictureSize: CGSize, regions: [DisplayRegion], primaryRegion: DisplayRegion) {
        self.pictureSize = pictureSize
        self.regions = regions
        self.primaryRegion = primaryRegion
    }

    public enum HitResult: Sendable, Equatable {
        case desktopPoint(CGPoint, displayID: UInt32)
        case peekThumbnail(displayID: UInt32)
    }

    /// Pointer dispatch cannot use the clamping intended for rendering.
    /// Only a move or click may select a display thumbnail.
    public func acceptsPointer(_ action: DesktopAction) -> Bool {
        func displayed(_ point: CGPoint) -> Bool {
            regions.contains { $0.pictureRect.contains(point) }
        }
        func primary(_ point: CGPoint) -> Bool {
            primaryRegion.pictureRect.contains(point) &&
                !regions.contains { !$0.isPrimaryView && $0.pictureRect.contains(point) }
        }
        switch action {
        case .move(let x, let y, false, _): return displayed(CGPoint(x: x, y: y))
        case .click(_, _, let point?): return displayed(point)
        case .drag(let start, let end, _, _): return primary(end) && (start.map(primary) ?? true)
        case .scroll(_, _, let point?), .clickText(_, _, _, let point?): return primary(point)
        default: return true
        }
    }

    /// Maps a model coordinate (picture pixels, top-left origin) to global macOS desktop points or a multi-monitor thumbnail peek.
    public func resolve(picturePoint: CGPoint) -> HitResult {
        // Check thumbnails first (non-primary regions)
        for region in regions where !region.isPrimaryView {
            if region.pictureRect.contains(picturePoint) {
                return .peekThumbnail(displayID: region.displayID)
            }
        }
        // Clamp into primary view
        let r = primaryRegion.pictureRect
        let nx = max(0, min(1, (picturePoint.x - r.minX) / max(1, r.width)))
        let ny = max(0, min(1, (picturePoint.y - r.minY) / max(1, r.height)))
        let d = primaryRegion.desktopBounds
        let pt = CGPoint(x: d.minX + nx * d.width, y: d.minY + ny * d.height)
        return .desktopPoint(pt, displayID: primaryRegion.displayID)
    }

    /// Maps a global macOS desktop point (top-left origin) into primary picture pixels.
    public func toPicturePoint(desktopPoint: CGPoint) -> CGPoint? {
        let d = primaryRegion.desktopBounds
        guard d.width > 0, d.height > 0 else { return nil }
        let nx = (desktopPoint.x - d.minX) / d.width
        let ny = (desktopPoint.y - d.minY) / d.height
        let r = primaryRegion.pictureRect
        return CGPoint(x: r.minX + nx * r.width, y: r.minY + ny * r.height)
    }

    /// Maps a global macOS desktop rect into primary picture pixel coordinates.
    public func toPictureRect(desktopRect: CGRect) -> CGRect {
        let d = primaryRegion.desktopBounds
        let r = primaryRegion.pictureRect
        guard d.width > 0, d.height > 0 else { return .zero }
        let sx = r.width / d.width
        let sy = r.height / d.height
        return CGRect(
            x: r.minX + (desktopRect.minX - d.minX) * sx,
            y: r.minY + (desktopRect.minY - d.minY) * sy,
            width: desktopRect.width * sx,
            height: desktopRect.height * sy
        )
    }
}

// MARK: - Complete Desktop Action Vocabulary

public enum DesktopAction: Sendable, Equatable {
    case move(x: Double, y: Double, relative: Bool, speed: Double?)
    case click(button: MouseButton, count: Int, point: CGPoint?)
    case clickText(query: String, button: MouseButton, count: Int, near: CGPoint?)
    case drag(from: CGPoint?, to: CGPoint, button: MouseButton, speed: Double?)
    case scroll(dy: Int, dx: Int, point: CGPoint?)
    case press(keys: [String])
    case holdKey(key: String)
    case holdMouse(button: MouseButton)
    case release
    case releaseKey(String)
    case rhythm(PracticePlan, adapt: Bool)
    case text(String)
    case hotkey(SymbolicHotKey)
    case sleep(milliseconds: Int)
    case wait(milliseconds: Int)
    case inspect
    case research(query: String, resume: Bool)
    case local(LocalCommand)
    case confirm(milliseconds: Int, point: CGPoint, reason: String)
    case cancelConfirmation
    case draw(DrawingSpec)
    case editDrawing(DrawingEdit)
    case expandDrawing(DrawingExpand)
    case removeDrawing(targetID: String)
    case clearAnnotations
    case vfs(VFSAction)
    case status(String)
    case openApp(String)
    case openURL(String)
    case openURLInApp(url: String, app: String)
    case done(summary: String)
    case stop(reason: String?)

    public var shortDescription: String {
        switch self {
        case let .move(x, y, rel, _):
            return rel ? "Move \(Int(x)),\(Int(y))" : "Move to \(Int(x)), \(Int(y))"
        case let .click(btn, count, _):
            let prefix = count == 2 ? "Double-click" : (count == 3 ? "Triple-click" : "Click")
            return btn == .left ? prefix : "\(prefix) (\(btn.rawValue))"
        case let .clickText(query, btn, count, _):
            let prefix = count == 2 ? "Double-click text" : (count == 3 ? "Triple-click text" : "Click text")
            let clipped = query.count > 28 ? String(query.prefix(28)) + "…" : query
            return btn == .left ? "\(prefix) \"\(clipped)\"" : "\(prefix) (\(btn.rawValue)) \"\(clipped)\""
        case let .drag(_, to, _, _):
            return "Drag to \(Int(to.x)), \(Int(to.y))"
        case let .scroll(dy, dx, _):
            return "Scroll \(dy), \(dx)"
        case let .press(keys):
            return "Press \(keys.joined(separator: "+"))"
        case let .holdKey(k):
            return "Hold \(k)"
        case let .holdMouse(btn):
            return "Hold \(btn.rawValue) mouse"
        case .release:
            return "Release input"
        case .releaseKey(let key): return "Release " + key
        case let .rhythm(plan, adapt): return (adapt ? "practice " : "rhythm ") + plan.specification
        case let .text(s):
            let preview = s.count > 24 ? String(s.prefix(24)) + "…" : s
            return "Type \"\(preview)\""
        case let .hotkey(hk):
            return "Hotkey \(hk.rawValue)"
        case let .sleep(ms), let .wait(ms):
            return "Wait \(ms) ms"
        case let .local(cmd): return cmd.description
        case .research: return "Background research"
        case .inspect:
            return "Inspect UI tree"
        case let .confirm(_, _, reason):
            return "Confirm: \(reason)"
        case .cancelConfirmation:
            return "Cancel confirmation"
        case let .draw(spec):
            return "Annotate (\(spec.kind.rawValue))"
        case let .editDrawing(edit):
            return "Edit drawing \(edit.targetID)"
        case let .expandDrawing(exp):
            return "Expand drawing \(exp.targetID)"
        case let .removeDrawing(targetID):
            return "Remove drawing \(targetID)"
        case .clearAnnotations:
            return "Clear annotations"
        case let .vfs(v):
            switch v {
            case .list: return "List memory notes"
            case let .read(p, _, _): return "Read \(p)"
            case let .write(p, _): return "Write \(p)"
            case let .append(p, _): return "Append \(p)"
            case let .patch(p, _, _): return "Update \(p)"
            case let .delete(p): return "Delete \(p)"
            case let .search(q): return "Search memory: \(q)"
            case .memorize: return "Remembered preference"
            case let .historySearch(q): return "Search history: \(q)"
            case .historyRecent: return "Check recent history"
            }
        case let .status(msg):
            return msg
        case let .openApp(app):
            return "Open \(app)"
        case let .openURL(url):
            return "Open \(url)"
        case let .openURLInApp(url, app):
            return "Open \(url) in \(app)"
        case let .done(summary):
            return summary.isEmpty ? "Done" : summary
        case let .stop(reason):
            return reason ?? "Stopped"
        }
    }
}

// MARK: - Speculative / Streaming Command Events (Skydive begin -> delta -> ready -> cancelled)

public struct StreamingCommandUpdate: Sendable, Equatable {
    public enum Operation: Sendable, Equatable {
        case begin(commandType: String)
        case delta(appendText: String)
        case previewDrawing(DrawingSpec)
        case prefetchCursor(CGPoint)
        case ready(DesktopAction)
        case cancelled(reason: String)
    }

    public let commandID: String
    public let operation: Operation

    public init(commandID: String, operation: Operation) {
        self.commandID = commandID
        self.operation = operation
    }
}
