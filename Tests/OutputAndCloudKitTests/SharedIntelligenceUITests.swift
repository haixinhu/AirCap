import AppKit
import CoreFoundationKit
import Foundation
@testable import IntelligenceOverlayKit
import SwiftUI
import Testing
import TranslationKit

@Suite(.serialized)
@MainActor
struct SharedIntelligenceUITests {
    private func assertCompactPositiveSize(_ view: some View, maxHeight: CGFloat = 56) {
        let host = NSHostingView(rootView: view.fixedSize())
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        #expect(size.width.isFinite && size.width > 0)
        #expect(size.height.isFinite && size.height > 0 && size.height <= maxHeight)
    }

    @Test
    func floatingToolbarVariantsAndControlsLayoutCompactly() {
        assertCompactPositiveSize(
            FloatingToolbar(shape: .capsule) {
                FloatingToolbarButton(symbol: "rectangle", help: "矩形", action: {})
                FloatingToolbarDivider(height: 16)
                FloatingToolbarButton(symbol: "checkmark", help: "完成", isSelected: true, action: {})
                FloatingToolbarButton(symbol: "trash", help: "删除", isDisabled: true, tint: .red, action: {})
            }
        )

        assertCompactPositiveSize(
            FloatingToolbar(shape: .roundedCard(12)) {
                FloatingToolbarButton(title: "确认", help: "确认", isProminent: true, useGlassBackground: false, action: {})
                FloatingToolbarMenu(title: "自动", help: "翻译方向") {
                    Button("自动识别") {}
                }
            }
        )
    }

    @Test
    func imageIntelligenceActionBarFitsCompactlyAcrossAllStates() {
        let store = ImageIntelligenceStore()
        defer { store.reset() }

        // 1. Idle state
        assertCompactPositiveSize(
            ImageIntelligenceActionBar(
                store: store,
                onSelectDirection: { _ in },
                onDownloadLanguagePack: {},
                onOpenEditor: {},
                onClose: {}
            )
        )

        // 2. Running state
        store.isRunning = true
        assertCompactPositiveSize(
            ImageIntelligenceActionBar(
                store: store,
                onSelectDirection: { _ in },
                onDownloadLanguagePack: {}
            )
        )
        store.isRunning = false

        // 3. Download language pack prompt state
        store.downloadSource = Locale.Language(identifier: "en-US")
        store.downloadTarget = Locale.Language(identifier: "zh-Hans")
        assertCompactPositiveSize(
            ImageIntelligenceActionBar(
                store: store,
                onSelectDirection: { _ in },
                onDownloadLanguagePack: {},
                onClose: {}
            )
        )
        store.downloadSource = nil
        store.downloadTarget = nil

        // 4. Error with empty blocks
        store.errorMessage = "未识别到文字"
        store.blocks = []
        assertCompactPositiveSize(
            ImageIntelligenceActionBar(
                store: store,
                onSelectDirection: { _ in },
                onDownloadLanguagePack: {},
                onClose: {}
            )
        )
        store.errorMessage = nil

        // 5. Populated with copied feedback states (.fullTranslation and .block)
        store.translatedText = "你好，世界"
        store.showingOriginal = true
        for kind in [ImageIntelligenceStore.CopiedKind.fullTranslation, .block] {
            store.lastCopiedKind = kind
            assertCompactPositiveSize(
                ImageIntelligenceActionBar(
                    store: store,
                    onSelectDirection: { _ in },
                    onDownloadLanguagePack: {},
                    onOpenEditor: {},
                    onClose: {}
                )
            )
        }
    }
}
