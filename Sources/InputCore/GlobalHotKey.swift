@preconcurrency import Carbon
import Foundation

/// Global Carbon hotkey registration (default: Control + Space, matching Skydive).
public final class GlobalHotKey: @unchecked Sendable {
    private static let idLock = NSLock()
    private nonisolated(unsafe) static var nextID: UInt32 = 1

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private let hotKeyIDNumber: UInt32
    private let onPress: @Sendable () -> Void

    public init(
        keyCode: UInt32 = UInt32(kVK_Space),
        modifiers: UInt32 = UInt32(controlKey),
        onPress: @escaping @Sendable () -> Void
    ) {
        Self.idLock.lock()
        let assigned = Self.nextID
        Self.nextID += 1
        Self.idLock.unlock()
        self.hotKeyIDNumber = assigned
        self.onPress = onPress
        register(keyCode: keyCode, modifiers: modifiers)
    }

    deinit {
        unregister()
    }

    private func register(keyCode: UInt32, modifiers: UInt32) {
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let userData, let event else { return noErr }
                var incoming = EventHotKeyID()
                let err = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &incoming
                )
                guard err == noErr else { return noErr }
                let hotkey = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
                if incoming.id == hotkey.hotKeyIDNumber {
                    hotkey.onPress()
                }
                return noErr
            },
            1,
            &eventSpec,
            refcon,
            &eventHandlerRef
        )
        guard status == noErr else { return }

        let hotKeyID = EventHotKeyID(signature: OSType(0x5553_4548), id: hotKeyIDNumber) // 'USEH'
        RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
    }

    public func unregister() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }
}
