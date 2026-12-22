import CoreGraphics
import Foundation

/// Mirrors Skydive's `PhysicalInputMonitor` + `UserInputInterruption`:
/// - Listen-only CGEventTap that ignores all events tagged with `SyntheticEventTag.magicUserData`.
/// - Tracks physical pointer, keyboard, and click activity with independent quiet periods.
/// - Advances `revision` and `pictureRequiredAfter` whenever the human intervenes, so stale AI clicks
///   are cleanly NACKed until a fresh post-human screenshot is seen.
/// - Detects double-Escape within 400ms for instant emergency stop.
public final class PhysicalInputMonitor: @unchecked Sendable {
    public enum Activity: String, Sendable {
        case pointer
        case keyboard
        case click
    }

    public struct QuietPeriods: Sendable {
        public var pointerMs: Double = 400
        public var keyboardMs: Double = 600
        public var clickMs: Double = 800

        public init(pointerMs: Double = 400, keyboardMs: Double = 600, clickMs: Double = 800) {
            self.pointerMs = pointerMs
            self.keyboardMs = keyboardMs
            self.clickMs = clickMs
        }
    }

    public struct StateSnapshot: Sendable {
        public let revision: UInt64
        public let pictureRequiredAfter: Double
        public let resumeAfter: Double
        public let lastActivity: Activity?
        public let isQuiet: Bool
        public let lastPointerLocation: CGPoint?
    }

    public var quietPeriods: QuietPeriods
    public var onInterruption: (@Sendable (Activity, UInt64) -> Void)?
    public var onEmergencyDoubleEscape: (@Sendable () -> Void)?
    public var onPhysicalPointerSample: (@Sendable (CGPoint, Double) -> Void)?

    private let lock = NSLock()
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?

    private var revision: UInt64 = 0
    private var pictureRequiredAfter: Double = 0
    private var resumeAfter: Double = 0
    private var lastActivity: Activity?
    private var lastEscapeTime: Double = 0
    private var lastPointerLocation: CGPoint?
    private var isMonitoringActive: Bool = false

    public init(quietPeriods: QuietPeriods = QuietPeriods()) {
        self.quietPeriods = quietPeriods
    }

    deinit {
        stop()
    }

    @discardableResult
    public func start() -> Bool {
        lock.lock()
        if isMonitoringActive {
            lock.unlock()
            return true
        }
        isMonitoringActive = true
        lock.unlock()

        let mask: CGEventMask =
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.leftMouseDragged.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.scrollWheel.rawValue) |
            (1 << CGEventType.keyDown.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<PhysicalInputMonitor>.fromOpaque(userInfo).takeUnretainedValue()
                monitor.handleEvent(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: refcon
        ) else {
            lock.lock()
            isMonitoringActive = false
            lock.unlock()
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        lock.lock()
        eventTap = tap
        runLoopSource = source
        lock.unlock()

        let thread = Thread { [weak self] in
            guard let self else { return }
            let rl = CFRunLoopGetCurrent()
            let pair: (CFRunLoopSource?, CFMachPort?) = self.lock.withLock {
                self.tapRunLoop = rl
                return (self.runLoopSource, self.eventTap)
            }
            guard let source = pair.0, let tap = pair.1 else { return }
            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            CFRunLoopRun()
        }
        thread.name = "ai.use.physical-input-monitor"
        thread.qualityOfService = .userInteractive
        lock.lock()
        tapThread = thread
        lock.unlock()
        thread.start()
        return true
    }

    public func stop() {
        lock.lock()
        let tap = eventTap
        let rl = tapRunLoop
        eventTap = nil
        runLoopSource = nil
        tapRunLoop = nil
        tapThread = nil
        isMonitoringActive = false
        lock.unlock()

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let rl {
            CFRunLoopStop(rl)
        }
    }

    public func snapshot() -> StateSnapshot {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        return StateSnapshot(
            revision: revision,
            pictureRequiredAfter: pictureRequiredAfter,
            resumeAfter: resumeAfter,
            lastActivity: lastActivity,
            isQuiet: now >= resumeAfter,
            lastPointerLocation: lastPointerLocation
        )
    }

    public var isListening: Bool {
        lock.withLock { isMonitoringActive && eventTap != nil }
    }

    public func currentRevision() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return revision
    }

    /// Returns true if a human intervened AFTER the given capture timestamp or revision.
    public func isActionStale(capturedAtMonotonic: Double, startedAtRevision: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return revision != startedAtRevision || capturedAtMonotonic < pictureRequiredAfter
    }

    /// Wait until all physical input quiet periods have elapsed.
    public func waitUntilQuiet() async {
        while !Task.isCancelled {
            let now = ProcessInfo.processInfo.systemUptime
            let remaining = lock.withLock { resumeAfter - now }
            if remaining <= 0 { return }
            try? await Task.sleep(nanoseconds: UInt64(min(remaining, 0.1) * 1_000_000_000))
        }
    }

    /// Programmatic interruption hook (e.g., for voice barge-in or unit tests).
    public func recordExternalInterruption(_ activity: Activity, quietMs: Double? = nil) {
        let now = ProcessInfo.processInfo.systemUptime
        let dur = (quietMs ?? defaultQuietMs(for: activity)) / 1000.0
        lock.lock()
        revision &+= 1
        let rev = revision
        pictureRequiredAfter = max(pictureRequiredAfter, now)
        resumeAfter = max(resumeAfter, now + dur)
        lastActivity = activity
        let cb = onInterruption
        lock.unlock()
        cb?(activity, rev)
    }

    private func handleEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let tap = eventTap
            lock.unlock()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }

        // Ignore our own synthetic CGEvents!
        let userData = event.getIntegerValueField(.eventSourceUserData)
        if userData == SyntheticEventTag.magicUserData {
            return
        }

        let now = ProcessInfo.processInfo.systemUptime

        switch type {
        case .keyDown:
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            if keyCode == 53 { // Escape
                lock.lock()
                let delta = now - lastEscapeTime
                lastEscapeTime = now
                let emergencyCb = onEmergencyDoubleEscape
                lock.unlock()
                if delta > 0.02 && delta < 0.45 {
                    emergencyCb?()
                }
            }
            recordExternalInterruption(.keyboard)

        case .leftMouseDown, .rightMouseDown, .leftMouseDragged, .scrollWheel:
            let loc = event.location
            let sampleCb = lock.withLock { () -> (@Sendable (CGPoint, Double) -> Void)? in
                lastPointerLocation = loc
                return onPhysicalPointerSample
            }
            sampleCb?(loc, now)
            recordExternalInterruption(.click)

        case .mouseMoved:
            let loc = event.location
            let (prev, sampleCb) = lock.withLock { () -> (CGPoint?, (@Sendable (CGPoint, Double) -> Void)?) in
                let p = lastPointerLocation
                lastPointerLocation = loc
                return (p, onPhysicalPointerSample)
            }
            sampleCb?(loc, now)
            // Require >6 pt physical displacement to avoid micro-jitter false triggers
            if let prev, hypot(loc.x - prev.x, loc.y - prev.y) >= 6.0 {
                recordExternalInterruption(.pointer)
            }

        default:
            break
        }
    }

    private func defaultQuietMs(for activity: Activity) -> Double {
        switch activity {
        case .pointer: return quietPeriods.pointerMs
        case .keyboard: return quietPeriods.keyboardMs
        case .click: return quietPeriods.clickMs
        }
    }
}
