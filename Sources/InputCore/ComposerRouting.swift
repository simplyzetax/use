import AppKit
import CoreGraphics

/// A destination for one synthetic gesture only. The physical mouse continues
/// to use WindowServer hit testing, including Use's Stop button.
public struct ComposerDestination: Equatable, Sendable {
    let pid: pid_t
    let window: Int
    let bounds: CGRect
    let primaryHeight: CGFloat

    @MainActor
    public static func behind(_ panel: NSPanel?, at point: CGPoint) throws -> Self? {
        guard let panel, panel.isVisible, !panel.ignoresMouseEvents else { return nil }
        let height = CGDisplayBounds(CGMainDisplayID()).height
        let cocoa = CGPoint(x: point.x, y: height - point.y)
        guard panel.frame.contains(cocoa) else { return nil }
        let id = panel.windowNumber
        guard id > 0 else { throw InputExecutionError.missingWindow }
        guard NSWindow.windowNumber(at: cocoa, belowWindowWithWindowNumber: 0) == id else { return nil }

        let target = NSWindow.windowNumber(at: cocoa, belowWindowWithWindowNumber: id)
        guard target > 0, let number = CGWindowID(exactly: target),
              let list = CGWindowListCopyWindowInfo(.optionIncludingWindow, number) as? [[String: Any]],
              let info = list.first,
              let owner = info[kCGWindowOwnerPID as String] as? NSNumber,
              owner.int32Value > 0, owner.int32Value != getpid(),
              let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: dictionary),
              rect.contains(point) else { throw InputExecutionError.missingWindow }
        return Self(pid: owner.int32Value, window: target, bounds: rect, primaryHeight: height)
    }

    /// The receiving app uses the window number embedded by NSEvent, not just
    /// the CG window-under-pointer fields. For a foreign window the CG point
    /// must be relative to its top-left. Setting .location afterwards loses it.
    func templatePoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x - bounds.minX, y: primaryHeight - (point.y - bounds.minY))
    }

    @MainActor
    func directed(_ original: CGEvent, at point: CGPoint) throws -> CGEvent {
        guard original.getIntegerValueField(.eventSourceUserData) == SyntheticEventTag.magicUserData
        else { throw InputExecutionError.eventCreationFailed }
        let type: NSEvent.EventType
        switch original.type {
        case .leftMouseDown, .otherMouseDown: type = .leftMouseDown
        case .leftMouseUp, .otherMouseUp: type = .leftMouseUp
        case .leftMouseDragged, .otherMouseDragged: type = .leftMouseDragged
        case .rightMouseDown: type = .rightMouseDown
        case .rightMouseUp: type = .rightMouseUp
        case .rightMouseDragged: type = .rightMouseDragged
        case .scrollWheel: type = .mouseMoved
        default: throw InputExecutionError.eventCreationFailed
        }
        let count = original.getIntegerValueField(.mouseEventClickState)
        guard let event = NSEvent.mouseEvent(with: type, location: templatePoint(point), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window, context: nil,
            eventNumber: 0, clickCount: Int(count), pressure: type == .leftMouseUp || type == .rightMouseUp ? 0 : 1)?.cgEvent
        else { throw InputExecutionError.eventCreationFailed }
        event.type = original.type
        event.flags = original.flags
        event.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.magicUserData)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window))
        if original.type == .scrollWheel {
            for field: CGEventField in [.scrollWheelEventIsContinuous, .scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2,
                                        .scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2] {
                event.setIntegerValueField(field, value: original.getIntegerValueField(field))
            }
            for field: CGEventField in [.scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2] {
                event.setDoubleValueField(field, value: original.getDoubleValueField(field))
            }
        } else {
            event.setIntegerValueField(.mouseEventClickState, value: count)
            event.setIntegerValueField(.mouseEventButtonNumber, value: original.getIntegerValueField(.mouseEventButtonNumber))
        }
        return event
    }
}
