import AppKit
import Carbon.HIToolbox

enum HotKeyAction: UInt32, Sendable, CaseIterable {
    case captureArea = 1
    case quickOCR = 2
    case quickTranslate = 3
}

@MainActor
final class HotKeyManager {
    private var eventHandler: EventHandlerRef?
    private var hotKeys: [UInt32: EventHotKeyRef] = [:]
    private var handlers: [UInt32: () -> Void] = [:]

    func register(
        action: HotKeyAction,
        keyCode: UInt32,
        modifiers: UInt32,
        handler: @escaping () -> Void
    ) -> OSStatus {
        installHandlerIfNeeded()
        if let existing = hotKeys.removeValue(forKey: action.rawValue) {
            UnregisterEventHotKey(existing)
        }
        handlers[action.rawValue] = handler

        let identifier = EventHotKeyID(signature: OSType(0x50534854), id: action.rawValue)
        var hotKeyRef: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            identifier,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        if status == noErr, let hotKeyRef {
            hotKeys[action.rawValue] = hotKeyRef
        }
        return status
    }

    func unregisterAll() {
        for hotKey in hotKeys.values {
            UnregisterEventHotKey(hotKey)
        }
        hotKeys.removeAll()
        handlers.removeAll()
        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
    }

    private func installHandlerIfNeeded() {
        guard eventHandler == nil else { return }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let context = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, context in
                guard let context, let event else { return noErr }
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard status == noErr else { return noErr }
                let owner = Unmanaged<HotKeyManager>.fromOpaque(context).takeUnretainedValue()
                let id = hotKeyID.id
                Task { @MainActor in
                    owner.handlers[id]?()
                }
                return noErr
            },
            1,
            &eventType,
            context,
            &eventHandler
        )
    }
}
