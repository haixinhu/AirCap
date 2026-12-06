import AppKit
import Carbon.HIToolbox

enum HotKeyAction: UInt32, Sendable, CaseIterable { case captureArea = 1, quickOCR = 2, quickTranslate = 3, cancelScrolling = 4 }

@MainActor
final class HotKeyManager {
    private var eventHandler: EventHandlerRef?
    private var hotKeys: [UInt32: EventHotKeyRef] = [:]
    private var handlers: [UInt32: () -> Void] = [:]

    func register(action: HotKeyAction, keyCode: UInt32, modifiers: UInt32, handler: @escaping () -> Void) -> OSStatus {
        if eventHandler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, ctx in
                guard let ctx, let event else { return noErr }
                var id = EventHotKeyID()
                guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr else { return noErr }
                let owner = Unmanaged<HotKeyManager>.fromOpaque(ctx).takeUnretainedValue(), key = id.id
                Task { @MainActor in owner.handlers[key]?() }
                return noErr
            }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
        }
        if let existing = hotKeys.removeValue(forKey: action.rawValue) { UnregisterEventHotKey(existing) }
        handlers[action.rawValue] = handler
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(keyCode, modifiers, EventHotKeyID(signature: OSType(0x50534854), id: action.rawValue), GetApplicationEventTarget(), 0, &ref)
        if status == noErr, let ref { hotKeys[action.rawValue] = ref }
        return status
    }

    func unregister(action: HotKeyAction) {
        if let existing = hotKeys.removeValue(forKey: action.rawValue) { UnregisterEventHotKey(existing) }
        handlers.removeValue(forKey: action.rawValue)
    }

    func unregisterAll() {
        hotKeys.values.forEach { UnregisterEventHotKey($0) }; hotKeys.removeAll(); handlers.removeAll()
        if let eventHandler { RemoveEventHandler(eventHandler); self.eventHandler = nil }
    }
}
