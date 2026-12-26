import AppKit
import Carbon.HIToolbox
import CoreFoundationKit
import Foundation
import OutputAndCloudKit
import ServiceManagement

public enum FilenameNamingPreset: String, CaseIterable, Identifiable, Sendable {
    case dateTime
    case dateTimeDimensions
    case custom

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .dateTime: "日期与时间"
        case .dateTimeDimensions: "日期、时间与尺寸"
        case .custom: "自定义模板…"
        }
    }

    public var template: String? {
        switch self {
        case .dateTime: "截图 {date} {time}"
        case .dateTimeDimensions: "截图 {date} {time} {width}x{height}"
        case .custom: nil
        }
    }
}

public struct HotKeyBinding: Codable, Sendable, Equatable, Hashable {
    public let keyCode: UInt32
    public let carbonModifiers: UInt32

    public init(keyCode: UInt32, carbonModifiers: UInt32) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
    }

    public static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var out: UInt32 = 0
        if flags.contains(.control) { out |= UInt32(controlKey) }
        if flags.contains(.option) { out |= UInt32(optionKey) }
        if flags.contains(.shift) { out |= UInt32(shiftKey) }
        if flags.contains(.command) { out |= UInt32(cmdKey) }
        return out
    }

    public var menuModifierFlags: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if (carbonModifiers & UInt32(controlKey)) != 0 { flags.insert(.control) }
        if (carbonModifiers & UInt32(optionKey)) != 0 { flags.insert(.option) }
        if (carbonModifiers & UInt32(shiftKey)) != 0 { flags.insert(.shift) }
        if (carbonModifiers & UInt32(cmdKey)) != 0 { flags.insert(.command) }
        return flags
    }

    public var reservedShortcutConflictMessage: String? {
        let keyName = Self.keyLabel(for: keyCode).isEmpty ? Self.reservedSpecialKeyLabel(for: keyCode) : Self.keyLabel(for: keyCode)
        guard !keyName.isEmpty else { return nil }
        let display = Self.modifierSymbolString(for: carbonModifiers) + keyName

        if carbonModifiers == UInt32(cmdKey), Self.reservedSingleCommandKeyCodes.contains(keyCode) {
            return "「\(display)」为系统或应用常用快捷键，请搭配 ⌃ 或 ⌥ 使用"
        }
        if carbonModifiers == UInt32(controlKey), keyCode == UInt32(kVK_Space) {
            return "「\(display)」为系统输入法切换快捷键，请更换其他组合"
        }
        if carbonModifiers == UInt32(controlKey | cmdKey), keyCode == UInt32(kVK_ANSI_Q) {
            return "「\(display)」为系统锁屏快捷键，请更换其他组合"
        }
        if carbonModifiers == UInt32(optionKey | cmdKey), keyCode == UInt32(kVK_Escape) {
            return "「\(display)」为系统强制退出快捷键，请更换其他组合"
        }
        return nil
    }

    public var isValidGlobalShortcut: Bool {
        guard reservedShortcutConflictMessage == nil else { return false }
        let requiredMask = UInt32(cmdKey | controlKey | optionKey)
        guard (carbonModifiers & requiredMask) != 0 else { return false }
        return !Self.keyLabel(for: keyCode).isEmpty
    }

    public var displayString: String {
        Self.modifierSymbolString(for: carbonModifiers) + Self.keyLabel(for: keyCode)
    }

    private static func modifierSymbolString(for modifiers: UInt32) -> String {
        var s = ""
        if (modifiers & UInt32(controlKey)) != 0 { s += "⌃" }
        if (modifiers & UInt32(optionKey)) != 0 { s += "⌥" }
        if (modifiers & UInt32(shiftKey)) != 0 { s += "⇧" }
        if (modifiers & UInt32(cmdKey)) != 0 { s += "⌘" }
        return s
    }

    public var menuKeyEquivalent: String {
        Self.menuKeyMap[keyCode] ?? ""
    }

    private static func keyLabel(for keyCode: UInt32) -> String {
        keyLabelMap[keyCode] ?? ""
    }

    private static func reservedSpecialKeyLabel(for keyCode: UInt32) -> String {
        reservedSpecialKeyLabelMap[keyCode] ?? ""
    }

    private static let reservedSingleCommandKeyCodes: Set<UInt32> = [
        UInt32(kVK_ANSI_Q), UInt32(kVK_ANSI_W), UInt32(kVK_ANSI_H), UInt32(kVK_ANSI_M),
        UInt32(kVK_ANSI_C), UInt32(kVK_ANSI_V), UInt32(kVK_ANSI_X), UInt32(kVK_ANSI_Z),
        UInt32(kVK_ANSI_A), UInt32(kVK_ANSI_S), UInt32(kVK_ANSI_N), UInt32(kVK_ANSI_O),
        UInt32(kVK_ANSI_P), UInt32(kVK_ANSI_T), UInt32(kVK_ANSI_F), UInt32(kVK_ANSI_Comma),
        UInt32(kVK_Tab), UInt32(kVK_Space)
    ]

    private static let reservedSpecialKeyLabelMap: [UInt32: String] = [
        UInt32(kVK_Space): "Space",
        UInt32(kVK_Tab): "Tab",
        UInt32(kVK_Escape): "Esc"
    ]

    private static let keyLabelMap: [UInt32: String] = [
        UInt32(kVK_ANSI_A): "A", UInt32(kVK_ANSI_B): "B", UInt32(kVK_ANSI_C): "C", UInt32(kVK_ANSI_D): "D",
        UInt32(kVK_ANSI_E): "E", UInt32(kVK_ANSI_F): "F", UInt32(kVK_ANSI_G): "G", UInt32(kVK_ANSI_H): "H",
        UInt32(kVK_ANSI_I): "I", UInt32(kVK_ANSI_J): "J", UInt32(kVK_ANSI_K): "K", UInt32(kVK_ANSI_L): "L",
        UInt32(kVK_ANSI_M): "M", UInt32(kVK_ANSI_N): "N", UInt32(kVK_ANSI_O): "O", UInt32(kVK_ANSI_P): "P",
        UInt32(kVK_ANSI_Q): "Q", UInt32(kVK_ANSI_R): "R", UInt32(kVK_ANSI_S): "S", UInt32(kVK_ANSI_T): "T",
        UInt32(kVK_ANSI_U): "U", UInt32(kVK_ANSI_V): "V", UInt32(kVK_ANSI_W): "W", UInt32(kVK_ANSI_X): "X",
        UInt32(kVK_ANSI_Y): "Y", UInt32(kVK_ANSI_Z): "Z",
        UInt32(kVK_ANSI_0): "0", UInt32(kVK_ANSI_1): "1", UInt32(kVK_ANSI_2): "2", UInt32(kVK_ANSI_3): "3",
        UInt32(kVK_ANSI_4): "4", UInt32(kVK_ANSI_5): "5", UInt32(kVK_ANSI_6): "6", UInt32(kVK_ANSI_7): "7",
        UInt32(kVK_ANSI_8): "8", UInt32(kVK_ANSI_9): "9",
        UInt32(kVK_ANSI_Minus): "-", UInt32(kVK_ANSI_Equal): "=", UInt32(kVK_ANSI_LeftBracket): "[",
        UInt32(kVK_ANSI_RightBracket): "]", UInt32(kVK_ANSI_Semicolon): ";", UInt32(kVK_ANSI_Quote): "'",
        UInt32(kVK_ANSI_Comma): ",", UInt32(kVK_ANSI_Period): ".", UInt32(kVK_ANSI_Slash): "/",
        UInt32(kVK_ANSI_Grave): "`",
        UInt32(kVK_F1): "F1", UInt32(kVK_F2): "F2", UInt32(kVK_F3): "F3", UInt32(kVK_F4): "F4",
        UInt32(kVK_F5): "F5", UInt32(kVK_F6): "F6", UInt32(kVK_F7): "F7", UInt32(kVK_F8): "F8",
        UInt32(kVK_F9): "F9", UInt32(kVK_F10): "F10", UInt32(kVK_F11): "F11", UInt32(kVK_F12): "F12"
    ]

    private static let menuKeyMap: [UInt32: String] = [
        UInt32(kVK_ANSI_A): "a", UInt32(kVK_ANSI_B): "b", UInt32(kVK_ANSI_C): "c", UInt32(kVK_ANSI_D): "d",
        UInt32(kVK_ANSI_E): "e", UInt32(kVK_ANSI_F): "f", UInt32(kVK_ANSI_G): "g", UInt32(kVK_ANSI_H): "h",
        UInt32(kVK_ANSI_I): "i", UInt32(kVK_ANSI_J): "j", UInt32(kVK_ANSI_K): "k", UInt32(kVK_ANSI_L): "l",
        UInt32(kVK_ANSI_M): "m", UInt32(kVK_ANSI_N): "n", UInt32(kVK_ANSI_O): "o", UInt32(kVK_ANSI_P): "p",
        UInt32(kVK_ANSI_Q): "q", UInt32(kVK_ANSI_R): "r", UInt32(kVK_ANSI_S): "s", UInt32(kVK_ANSI_T): "t",
        UInt32(kVK_ANSI_U): "u", UInt32(kVK_ANSI_V): "v", UInt32(kVK_ANSI_W): "w", UInt32(kVK_ANSI_X): "x",
        UInt32(kVK_ANSI_Y): "y", UInt32(kVK_ANSI_Z): "z",
        UInt32(kVK_ANSI_0): "0", UInt32(kVK_ANSI_1): "1", UInt32(kVK_ANSI_2): "2", UInt32(kVK_ANSI_3): "3",
        UInt32(kVK_ANSI_4): "4", UInt32(kVK_ANSI_5): "5", UInt32(kVK_ANSI_6): "6", UInt32(kVK_ANSI_7): "7",
        UInt32(kVK_ANSI_8): "8", UInt32(kVK_ANSI_9): "9",
        UInt32(kVK_ANSI_Minus): "-", UInt32(kVK_ANSI_Equal): "=", UInt32(kVK_ANSI_LeftBracket): "[",
        UInt32(kVK_ANSI_RightBracket): "]", UInt32(kVK_ANSI_Semicolon): ";", UInt32(kVK_ANSI_Quote): "'",
        UInt32(kVK_ANSI_Comma): ",", UInt32(kVK_ANSI_Period): ".", UInt32(kVK_ANSI_Slash): "/",
        UInt32(kVK_ANSI_Grave): "`"
    ]
}

@MainActor
public final class AppPreferences: ObservableObject {
    public static let shared = AppPreferences()

    public static let hdrEnabledStorageKey = "aircap.pref.hdrEnabled"

    private enum Keys {
        static let hideDockIcon = "aircap.pref.hideDockIcon"
        static let launchAtLogin = "aircap.pref.launchAtLogin"
        static let showQuickOCRToast = "aircap.pref.showQuickOCRToast"
        static let hdrEnabled = AppPreferences.hdrEnabledStorageKey
        static let exportFormat = "aircap.pref.exportFormat"
        static let exportQuality = "aircap.pref.exportQuality"
        static let autoSaveEnabled = "aircap.pref.autoSaveEnabled"
        static let autoSaveDirectoryPath = "aircap.pref.autoSaveDirectoryPath"
        static let autoSaveDirectoryBookmark = "aircap.pref.autoSaveDirectoryBookmark"
        static let filenameTemplate = "aircap.pref.filenameTemplate"
        static let hotKeys = "aircap.pref.hotKeys"
    }

    private let defaults: UserDefaults
    private let manageSystemServices: Bool
    private var isInitializing = true
    private var isUpdatingDirectoryFromBookmark = false
    private var isRevertingLaunchAtLogin = false
    internal var loginServiceHandler: ((Bool) throws -> Void)?

    @Published public var hideDockIcon: Bool {
        didSet {
            guard !isInitializing else { return }
            defaults.set(hideDockIcon, forKey: Keys.hideDockIcon)
            onDockVisibilityChanged?(hideDockIcon)
        }
    }

    @Published public var launchAtLogin: Bool {
        didSet {
            guard !isInitializing, !isRevertingLaunchAtLogin else { return }
            applyLaunchAtLogin(launchAtLogin, previousValue: oldValue)
        }
    }

    @Published public var launchAtLoginError: String?

    @Published public var showQuickOCRToast: Bool {
        didSet {
            guard !isInitializing else { return }
            defaults.set(showQuickOCRToast, forKey: Keys.showQuickOCRToast)
        }
    }

    @Published public var hdrEnabled: Bool {
        didSet {
            guard !isInitializing else { return }
            defaults.set(hdrEnabled, forKey: Keys.hdrEnabled)
            onHDREnabledChanged?(hdrEnabled)
        }
    }

    @Published public var exportFormat: ImageExportFormat {
        didSet {
            guard !isInitializing else { return }
            defaults.set(exportFormat.rawValue, forKey: Keys.exportFormat)
            exportQuality = exportFormat.isLossy ? 0.88 : 1.0
        }
    }

    @Published public var exportQuality: Double {
        didSet {
            guard !isInitializing else { return }
            let clamped = min(1.0, max(0.5, exportQuality))
            if abs(clamped - exportQuality) > 0.0001 {
                exportQuality = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.exportQuality)
        }
    }

    @Published public var autoSaveEnabled: Bool {
        didSet {
            guard !isInitializing else { return }
            defaults.set(autoSaveEnabled, forKey: Keys.autoSaveEnabled)
        }
    }

    @Published public var autoSaveDirectoryPath: String {
        didSet {
            guard !isInitializing else { return }
            defaults.set(autoSaveDirectoryPath, forKey: Keys.autoSaveDirectoryPath)
            if !isUpdatingDirectoryFromBookmark,
               autoSaveDirectoryPath != oldValue {
                defaults.removeObject(forKey: Keys.autoSaveDirectoryBookmark)
            }
        }
    }

    @Published public var filenameTemplate: String {
        didSet {
            guard !isInitializing else { return }
            defaults.set(filenameTemplate, forKey: Keys.filenameTemplate)
        }
    }

    @Published public private(set) var hotKeys: [HotKeyAction: HotKeyBinding]
    @Published public var hotKeyStatuses: [HotKeyAction: OSStatus] = [:]

    var onDockVisibilityChanged: ((Bool) -> Void)?
    public var onHDREnabledChanged: ((Bool) -> Void)?
    var onHotKeysChanged: (() -> Void)?
    var onHotKeyRecordingChanged: ((Bool) -> Void)?
    var onRevalidateHotKeys: (() -> Void)?
    var hotKeyConflictProbe: ((HotKeyAction, HotKeyBinding) -> OSStatus)?
    private var isHotKeyRecordingActive = false

    public var hasHotKeyConflicts: Bool {
        hotKeyStatuses.values.contains { $0 != noErr }
    }

    public func revalidateHotKeys() {
        onRevalidateHotKeys?()
    }

    public static var defaultHotKeys: [HotKeyAction: HotKeyBinding] {
        let mods = UInt32(controlKey | optionKey | cmdKey)
        return [
            .captureArea: HotKeyBinding(keyCode: UInt32(kVK_ANSI_P), carbonModifiers: mods),
            .quickOCR: HotKeyBinding(keyCode: UInt32(kVK_ANSI_O), carbonModifiers: mods),
            .quickTranslate: HotKeyBinding(keyCode: UInt32(kVK_ANSI_T), carbonModifiers: mods),
            .captureScrolling: HotKeyBinding(keyCode: UInt32(kVK_ANSI_L), carbonModifiers: mods)
        ]
    }

    public init(defaults: UserDefaults = .standard, manageSystemServices: Bool = true) {
        self.defaults = defaults
        self.manageSystemServices = manageSystemServices

        let desktopPath = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first?.path
            ?? NSHomeDirectory() + "/Desktop"

        self.hideDockIcon = defaults.bool(forKey: Keys.hideDockIcon)
        if manageSystemServices {
            self.launchAtLogin = SMAppService.mainApp.status == .enabled
        } else {
            self.launchAtLogin = defaults.bool(forKey: Keys.launchAtLogin)
        }
        self.showQuickOCRToast = defaults.bool(forKey: Keys.showQuickOCRToast)
        self.hdrEnabled = defaults.object(forKey: Keys.hdrEnabled) as? Bool ?? true

        let resolvedFormat: ImageExportFormat
        let migratedLegacyFormat: Bool
        if let rawFmt = defaults.string(forKey: Keys.exportFormat) {
            if rawFmt == ImageExportFormat.heic.rawValue && !HDRPolicy.current.allowsExport {
                resolvedFormat = .jpeg
                defaults.set(ImageExportFormat.jpeg.rawValue, forKey: Keys.exportFormat)
                migratedLegacyFormat = true
            } else if let fmt = ImageExportFormat(rawValue: rawFmt) {
                resolvedFormat = fmt
                migratedLegacyFormat = false
            } else if rawFmt == "webp" {
                resolvedFormat = .jpeg
                defaults.set(ImageExportFormat.jpeg.rawValue, forKey: Keys.exportFormat)
                migratedLegacyFormat = true
            } else {
                resolvedFormat = .png
                migratedLegacyFormat = false
            }
        } else {
            resolvedFormat = .png
            migratedLegacyFormat = false
        }
        self.exportFormat = resolvedFormat

        if migratedLegacyFormat {
            self.exportQuality = 0.88
            defaults.set(0.88, forKey: Keys.exportQuality)
        } else {
            let storedQ = defaults.object(forKey: Keys.exportQuality) as? Double ?? (resolvedFormat.isLossy ? 0.88 : 1.0)
            self.exportQuality = min(1.0, max(0.5, storedQ))
        }
        self.autoSaveEnabled = defaults.bool(forKey: Keys.autoSaveEnabled)
        var initialDirPath = defaults.string(forKey: Keys.autoSaveDirectoryPath) ?? desktopPath
        if let bookmarkData = defaults.data(forKey: Keys.autoSaveDirectoryBookmark),
           let resolved = try? SecurityScopedBookmarkStore.resolveBookmarkData(bookmarkData) {
            initialDirPath = resolved.url.path
            defaults.set(initialDirPath, forKey: Keys.autoSaveDirectoryPath)
            Self.refreshBookmarkIfStale(resolved, in: defaults)
        }
        self.autoSaveDirectoryPath = initialDirPath
        self.filenameTemplate = defaults.string(forKey: Keys.filenameTemplate) ?? "截图 {date} {time}"

        if let data = defaults.data(forKey: Keys.hotKeys),
           let decoded = try? JSONDecoder().decode([UInt32: HotKeyBinding].self, from: data) {
            var map: [HotKeyAction: HotKeyBinding] = [:]
            for (raw, binding) in decoded {
                if let action = HotKeyAction(rawValue: raw), HotKeyAction.configurableActions.contains(action) {
                    map[action] = binding
                }
            }
            self.hotKeys = map
        } else {
            self.hotKeys = Self.defaultHotKeys
        }

        self.isInitializing = false
    }

    public var hasPersistedDirectoryBookmark: Bool {
        defaults.data(forKey: Keys.autoSaveDirectoryBookmark) != nil
    }

    public func setAutoSaveDirectory(_ url: URL) {
        let standardized = url.standardizedFileURL
        isUpdatingDirectoryFromBookmark = true
        autoSaveDirectoryPath = standardized.path
        isUpdatingDirectoryFromBookmark = false
        if let data = try? SecurityScopedBookmarkStore.createBookmarkData(for: standardized) {
            defaults.set(data, forKey: Keys.autoSaveDirectoryBookmark)
        } else {
            defaults.removeObject(forKey: Keys.autoSaveDirectoryBookmark)
        }
    }

    private static func refreshBookmarkIfStale(_ resolved: ResolvedBookmark, in defaults: UserDefaults) {
        guard resolved.isStale else { return }
        let accessed = resolved.url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                resolved.url.stopAccessingSecurityScopedResource()
            }
        }
        if let refreshed = try? SecurityScopedBookmarkStore.createBookmarkData(for: resolved.url) {
            defaults.set(refreshed, forKey: Keys.autoSaveDirectoryBookmark)
        }
    }

    private static func isInsideTrash(_ url: URL) -> Bool {
        var relationship: FileManager.URLRelationship = .other
        do {
            try FileManager.default.getRelationship(
                &relationship,
                of: .trashDirectory,
                in: .userDomainMask,
                toItemAt: url
            )
            return relationship == .same || relationship == .contains
        } catch {
            return false
        }
    }

    public var autoSaveDirectoryURL: URL? {
        if let data = defaults.data(forKey: Keys.autoSaveDirectoryBookmark),
           let resolved = try? SecurityScopedBookmarkStore.resolveBookmarkData(data),
           !Self.isInsideTrash(resolved.url) {
            Self.refreshBookmarkIfStale(resolved, in: defaults)
            if resolved.url.path != autoSaveDirectoryPath {
                let nextPath = resolved.url.path
                Task { @MainActor [weak self] in
                    guard let self, self.autoSaveDirectoryPath != nextPath else { return }
                    self.isUpdatingDirectoryFromBookmark = true
                    self.autoSaveDirectoryPath = nextPath
                    self.isUpdatingDirectoryFromBookmark = false
                }
            }
            return resolved.url
        }
        let trimmed = autoSaveDirectoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return URL(fileURLWithPath: trimmed, isDirectory: true)
    }

    public var filenameNamingPreset: FilenameNamingPreset {
        if filenameTemplate == FilenameNamingPreset.dateTime.template {
            return .dateTime
        }
        if filenameTemplate == FilenameNamingPreset.dateTimeDimensions.template {
            return .dateTimeDimensions
        }
        return .custom
    }

    public func conflictingAction(for binding: HotKeyBinding, excluding action: HotKeyAction) -> HotKeyAction? {
        hotKeys.first { $0.key != action && $0.value == binding }?.key
    }

    public func setHotKeyRecordingActive(_ active: Bool) {
        guard active != isHotKeyRecordingActive else { return }
        isHotKeyRecordingActive = active
        onHotKeyRecordingChanged?(active)
    }

    @discardableResult
    public func setHotKey(_ binding: HotKeyBinding?, for action: HotKeyAction) -> String? {
        guard HotKeyAction.configurableActions.contains(action) else { return nil }
        if let binding {
            if let reserved = binding.reservedShortcutConflictMessage {
                return reserved
            }
            guard binding.isValidGlobalShortcut else {
                return "快捷键至少需包含 ⌘ / ⌃ / ⌥ 修饰键与有效主键"
            }
            if let conflict = conflictingAction(for: binding, excluding: action) {
                return "与「\(conflict.displayTitle)」快捷键冲突"
            }
            if let probe = hotKeyConflictProbe {
                let status = probe(action, binding)
                if status != noErr {
                    return "快捷键已被系统或其他应用占用，请更换其他组合"
                }
            }
            hotKeys[action] = binding
            hotKeyStatuses.removeValue(forKey: action)
        } else {
            hotKeys.removeValue(forKey: action)
            hotKeyStatuses.removeValue(forKey: action)
        }
        persistHotKeys()
        onHotKeysChanged?()
        return nil
    }

    public func resetHotKeysToDefaults() {
        hotKeys = Self.defaultHotKeys
        hotKeyStatuses = [:]
        persistHotKeys()
        onHotKeysChanged?()
    }

    private func persistHotKeys() {
        var encodedMap: [UInt32: HotKeyBinding] = [:]
        for (action, binding) in hotKeys {
            encodedMap[action.rawValue] = binding
        }
        if let data = try? JSONEncoder().encode(encodedMap) {
            defaults.set(data, forKey: Keys.hotKeys)
        }
    }

    private func applyLaunchAtLogin(_ enabled: Bool, previousValue: Bool) {
        guard loginServiceHandler != nil || manageSystemServices else {
            defaults.set(enabled, forKey: Keys.launchAtLogin)
            return
        }
        launchAtLoginError = nil
        do {
            if let handler = loginServiceHandler {
                try handler(enabled)
            } else if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            defaults.set(enabled, forKey: Keys.launchAtLogin)
        } catch {
            launchAtLoginError = "设置开机自启失败：\(error.localizedDescription)"
            isRevertingLaunchAtLogin = true
            launchAtLogin = previousValue
            defaults.set(previousValue, forKey: Keys.launchAtLogin)
            isRevertingLaunchAtLogin = false
        }
    }
}
