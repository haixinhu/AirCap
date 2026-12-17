import AppKit
import Carbon.HIToolbox

public enum HotKeyAction: UInt32, Sendable, CaseIterable, Identifiable {
    case captureArea = 1
    case quickOCR = 2
    case cancelScrolling = 4
    case captureFullScreen = 5
    case captureWindow = 6
    case captureScrolling = 7
    case quickTranslate = 8

    public var id: UInt32 { rawValue }

    public static let configurableActions: [HotKeyAction] = [
        .captureArea, .quickOCR, .quickTranslate, .captureFullScreen, .captureWindow, .captureScrolling
    ]

    public var displayTitle: String {
        switch self {
        case .captureArea: "区域截图（含取色）"
        case .quickOCR: "截图识字"
        case .quickTranslate: "截图翻译"
        case .cancelScrolling: "取消滚动长截图"
        case .captureFullScreen: "全屏截图"
        case .captureWindow: "窗口截图"
        case .captureScrolling: "滚动长截图"
        }
    }
}

@MainActor
final class HotKeyManager {
    private nonisolated static let hotKeySignature = OSType(0x50534854)

    private var eventHandler: EventHandlerRef?
    private var hotKeys: [HotKeyAction: EventHotKeyRef] = [:]
    private var bindings: [HotKeyAction: (keyCode: UInt32, modifiers: UInt32)] = [:]
    private var handlers: [HotKeyAction: () -> Void] = [:]

    static func probeAvailable(keyCode: UInt32, modifiers: UInt32) -> OSStatus {
        var ref: EventHotKeyRef?
        let probeID = EventHotKeyID(signature: OSType(0x50534850), id: 0xFFFF)
        let status = RegisterEventHotKey(keyCode, modifiers, probeID, GetApplicationEventTarget(), 0, &ref)
        if status == noErr, let ref {
            UnregisterEventHotKey(ref)
        }
        return status
    }

    func registeredBinding(for action: HotKeyAction) -> (keyCode: UInt32, modifiers: UInt32)? {
        bindings[action]
    }

    func register(action: HotKeyAction, keyCode: UInt32, modifiers: UInt32, handler: @escaping () -> Void) -> OSStatus {
        if eventHandler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, ctx in
                guard let ctx, let event else { return OSStatus(eventNotHandledErr) }
                var id = EventHotKeyID()
                let paramStatus = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &id
                )
                guard paramStatus == noErr,
                      id.signature == HotKeyManager.hotKeySignature,
                      let action = HotKeyAction(rawValue: id.id) else {
                    return OSStatus(eventNotHandledErr)
                }
                let owner = Unmanaged<HotKeyManager>.fromOpaque(ctx).takeUnretainedValue()
                return MainActor.assumeIsolated {
                    guard owner.handlers[action] != nil else {
                        return OSStatus(eventNotHandledErr)
                    }
                    Task { @MainActor [weak owner] in
                        owner?.handlers[action]?()
                    }
                    return noErr
                }
            }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
        }
        if let existing = hotKeys.removeValue(forKey: action) {
            UnregisterEventHotKey(existing)
        }
        bindings.removeValue(forKey: action)
        handlers.removeValue(forKey: action)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            EventHotKeyID(signature: Self.hotKeySignature, id: action.rawValue),
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref {
            hotKeys[action] = ref
            bindings[action] = (keyCode, modifiers)
            handlers[action] = handler
        }
        return status
    }

    func unregister(action: HotKeyAction) {
        if let existing = hotKeys.removeValue(forKey: action) {
            UnregisterEventHotKey(existing)
        }
        bindings.removeValue(forKey: action)
        handlers.removeValue(forKey: action)
    }

    func unregisterAll() {
        hotKeys.values.forEach { UnregisterEventHotKey($0) }
        hotKeys.removeAll()
        bindings.removeAll()
        handlers.removeAll()
        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
    }

    isolated deinit {
        unregisterAll()
    }
}
