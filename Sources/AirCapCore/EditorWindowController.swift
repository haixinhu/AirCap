import AppKit
import SwiftUI

@MainActor
final class EditorWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?

    func show(store: CaptureStore) {
        if window == nil {
            let hostingController = NSHostingController(rootView: DeepEditorRootView(store: store))
            let win = NSWindow(contentViewController: hostingController)
            win.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            win.setContentSize(NSSize(width: 1080, height: 700))
            win.title = "AirCap · 轻截"
            win.titleVisibility = .hidden
            win.titlebarAppearsTransparent = true
            win.titlebarSeparatorStyle = .none
            win.toolbarStyle = .unified
            win.isMovableByWindowBackground = false
            win.minSize = NSSize(width: 940, height: 460)
            win.isReleasedWhenClosed = false
            win.delegate = self
            win.center()
            window = win
        }

        guard let window else { return }
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            if let editor = store.editor {
                let canvasSize = editor.document.canvasSize
                let chromeW = 24.0
                let chromeH = 116.0
                let minW = 940.0
                let minH = 460.0
                let maxW = visible.width * 0.86
                let maxH = visible.height * 0.84

                var targetW = min(max(minW, canvasSize.width + chromeW), maxW)
                let fitScale = min(editor.maxAutoFitZoom, (targetW - chromeW) / max(1.0, canvasSize.width))
                let desiredH = canvasSize.height * fitScale + chromeH
                let targetH = min(max(minH, desiredH), maxH)
                if desiredH > maxH {
                    let heightScale = (targetH - chromeH) / max(1.0, canvasSize.height)
                    targetW = min(maxW, max(minW, canvasSize.width * heightScale + chromeW))
                }
                window.setFrame(
                    NSRect(
                        x: visible.midX - targetW / 2,
                        y: visible.midY - targetH / 2,
                        width: targetW,
                        height: targetH
                    ),
                    display: true
                )
                editor.updateAutoFit(for: CGSize(width: targetW, height: max(200, targetH - 96)))
                editor.resetZoomToFit()
            } else if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(window.frame) }) {
                let size = window.frame.size
                window.setFrameOrigin(NSPoint(
                    x: visible.midX - size.width / 2,
                    y: visible.midY - size.height / 2
                ))
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func hide() {
        window?.orderOut(nil)
    }

    var allNonPanelWindow: NSWindow? { window }
}

private struct DeepEditorRootView: View {
    @ObservedObject var store: CaptureStore

    var body: some View {
        Group {
            if let editor = store.editor {
                EditorView(store: editor, captureStore: store)
                    .id(ObjectIdentifier(editor))
            } else {
                Text("暂无待编辑截图。可通过菜单栏或全局热键截图。")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .windowBackgroundColor))
            }
        }
        .frame(minWidth: 940, minHeight: 460)
    }
}
