import AppKit
import ApplicationServices
import Foundation

/// Event-driven macOS `AXObserver` nervous system.
///
/// Subscribes directly to the frontmost app's Accessibility notifications on a dedicated
/// background CFRunLoop thread so `DesktopRuntime` and Micro-FSMs wake up within ~1-3 ms
/// of a UI state change (sheet opened, focus shifted, title/value changed, layout updated)
/// instead of sleeping in slow polling loops.
public final class AXLiveObserver: @unchecked Sendable {
    public struct Event: Sendable, Equatable {
        public let revision: UInt64
        public let notification: String
        public let timestamp: Double
    }

    private let lock = NSLock()
    private var attachedPID: pid_t = -1
    private var observer: AXObserver?
    private var runLoopSource: CFRunLoopSource?
    private var workerThread: Thread?
    private var workerRunLoop: CFRunLoop?
    private var revision: UInt64 = 0
    private var recent: [Event] = []
    private var waiters: [(id: UUID, afterRevision: UInt64, continuation: CheckedContinuation<Bool, Never>)] = []

    private static let subscribedNotifications: [String] = [
        kAXFocusedUIElementChangedNotification,
        kAXFocusedWindowChangedNotification,
        kAXWindowCreatedNotification,
        kAXSheetCreatedNotification,
        kAXValueChangedNotification,
        kAXTitleChangedNotification,
        kAXLayoutChangedNotification,
        kAXSelectedChildrenChangedNotification,
        kAXUIElementDestroyedNotification,
    ]

    public init() {}

    deinit {
        detach()
    }

    /// Current monotonically increasing event revision across all observed AX notifications.
    public func currentRevision() -> UInt64 {
        lock.withLock { revision }
    }

    /// Attaches to the given process ID (reusing the active observer if already attached).
    /// Never attaches to our own process to avoid HIServices/SwiftUI main-thread reentrancy.
    public func attach(to pid: pid_t) {
        guard pid > 0, pid != getpid() else {
            detach()
            return
        }
        let alreadyAttached = lock.withLock { attachedPID == pid && observer != nil }
        if alreadyAttached { return }

        detach()

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var rawObserver: AXObserver?
        let createErr = AXObserverCreate(pid, { _, _, notification, userInfo in
            guard let userInfo else { return }
            let live = Unmanaged<AXLiveObserver>.fromOpaque(userInfo).takeUnretainedValue()
            live.recordNotification(notification as String)
        }, &rawObserver)
        guard createErr == .success, let obs = rawObserver else { return }

        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.08)
        for name in Self.subscribedNotifications {
            _ = AXObserverAddNotification(obs, appElement, name as CFString, refcon)
        }

        let source = AXObserverGetRunLoopSource(obs)
        lock.withLock {
            attachedPID = pid
            observer = obs
            runLoopSource = source
        }

        let thread = Thread { [weak self] in
            guard let self else { return }
            let rl = CFRunLoopGetCurrent()
            let src = self.lock.withLock { () -> CFRunLoopSource? in
                guard self.attachedPID == pid else { return nil }
                self.workerRunLoop = rl
                return self.runLoopSource
            }
            guard let src else { return }
            CFRunLoopAddSource(rl, src, .defaultMode)
            CFRunLoopRun()
        }
        thread.name = "ai.use.ax-live-observer"
        thread.qualityOfService = .userInteractive
        lock.withLock { workerThread = thread }
        thread.start()
    }

    /// Detaches the active observer and stops its background runloop.
    public func detach() {
        let (rl, src, pendingWaiters) = lock.withLock { () -> (CFRunLoop?, CFRunLoopSource?, [CheckedContinuation<Bool, Never>]) in
            let r = workerRunLoop
            let s = runLoopSource
            attachedPID = -1
            observer = nil
            runLoopSource = nil
            workerThread = nil
            workerRunLoop = nil
            let ws = waiters.map(\.continuation)
            waiters.removeAll()
            return (r, s, ws)
        }
        if let rl {
            if let src {
                CFRunLoopRemoveSource(rl, src, .defaultMode)
            }
            CFRunLoopStop(rl)
        }
        for cont in pendingWaiters {
            cont.resume(returning: false)
        }
    }

    /// Returns short notification names observed strictly after `sinceRevision` (capped to last 8).
    public func recentNotifications(since sinceRevision: UInt64) -> [String] {
        lock.withLock {
            recent.filter { $0.revision > sinceRevision }.suffix(8).map(\.notification)
        }
    }

    /// Programmatic trigger used in unit tests and synthetic hooks.
    public func recordNotification(_ name: String) {
        let now = ProcessInfo.processInfo.systemUptime
        let woken: [CheckedContinuation<Bool, Never>] = lock.withLock {
            revision &+= 1
            let rev = revision
            recent.append(Event(revision: rev, notification: name, timestamp: now))
            if recent.count > 48 {
                recent.removeFirst(recent.count - 48)
            }
            var ready: [CheckedContinuation<Bool, Never>] = []
            waiters.removeAll { waiter in
                if rev > waiter.afterRevision {
                    ready.append(waiter.continuation)
                    return true
                }
                return false
            }
            return ready
        }
        for cont in woken {
            cont.resume(returning: true)
        }
    }

    /// Suspends until an AX notification arrives after `afterRevision` or `timeoutMs` elapses.
    /// Wakes within ~1-2 ms of real OS events (zero polling!).
    public func waitForEvent(after afterRevision: UInt64, timeoutMs: Int) async -> Bool {
        if currentRevision() > afterRevision { return true }
        guard timeoutMs > 0 else { return false }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                let alreadyReady = lock.withLock { () -> Bool in
                    if revision > afterRevision { return true }
                    waiters.append((id: waiterID, afterRevision: afterRevision, continuation: cont))
                    return false
                }
                if alreadyReady {
                    cont.resume(returning: true)
                    return
                }
                Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(timeoutMs))
                    self?.cancelWaiter(id: waiterID)
                }
            }
        } onCancel: { [weak self] in
            self?.cancelWaiter(id: waiterID)
        }
    }

    private func cancelWaiter(id: UUID) {
        let removed: CheckedContinuation<Bool, Never>? = lock.withLock {
            guard let idx = waiters.firstIndex(where: { $0.id == id }) else { return nil }
            let item = waiters.remove(at: idx)
            return item.continuation
        }
        removed?.resume(returning: false)
    }
}
