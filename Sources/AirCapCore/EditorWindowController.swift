import AppKit
import CoreFoundationKit
import SwiftUI

@MainActor
final class EditorWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    var onWindowWillClose: (() -> Void)?

    func show(store: CaptureStore) {
        if window == nil {
            let win = NSWindow(contentViewController: NSHostingController(rootView: DeepEditorRootView(store: store)))
            win.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            win.setContentSize(NSSize(width: 1080, height: 700)); win.title = "AirCap · 轻截"
            win.titleVisibility = .hidden; win.titlebarAppearsTransparent = true; win.titlebarSeparatorStyle = .none
            win.toolbarStyle = .unified; win.isMovableByWindowBackground = false; win.minSize = NSSize(width: 940, height: 460)
            win.isReleasedWhenClosed = false; win.delegate = self; win.center(); window = win
        }
        guard let window else { return }
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let vis = screen.visibleFrame
            if let editor = store.editor {
                let cs = editor.document.canvasSize, cw = 24.0, ch = 116.0, minW = 940.0, minH = 460.0, maxW = vis.width * 0.86, maxH = vis.height * 0.84
                var tw = min(max(minW, cs.width + cw), maxW)
                let dh = cs.height * min(editor.maxAutoFitZoom, (tw - cw) / max(1.0, cs.width)) + ch
                let th = min(max(minH, dh), maxH)
                if dh > maxH { tw = min(maxW, max(minW, cs.width * ((th - ch) / max(1.0, cs.height)) + cw)) }
                window.setFrame(NSRect(x: vis.midX - tw / 2, y: vis.midY - th / 2, width: tw, height: th), display: true)
                editor.updateAutoFit(for: CGSize(width: tw, height: max(200, th - 96))); editor.resetZoomToFit()
            } else if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(window.frame) }) {
                let sz = window.frame.size; window.setFrameOrigin(NSPoint(x: vis.midX - sz.width / 2, y: vis.midY - sz.height / 2))
            }
        }
        NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
    }

    func hide() { window?.orderOut(nil) }
    var allNonPanelWindow: NSWindow? { window }
    func windowWillClose(_ notification: Notification) { onWindowWillClose?() }
}

struct LegacyObservedEditorBridge<Content: View>: View {
    @ObservedObject var store: EditorStore
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
    }
}

private struct DeepEditorRootView: View {
    @ObservedObject var store: CaptureStore
    var body: some View {
        Group {
            if let editor = store.editor {
                if ArchitectureFlags.observableEditorEnabled {
                    EditorView(store: editor, captureStore: store, preferences: store.appPreferences).id(ObjectIdentifier(editor))
                } else {
                    LegacyObservedEditorBridge(store: editor) {
                        EditorView(store: editor, captureStore: store, preferences: store.appPreferences)
                    }
                    .id(ObjectIdentifier(editor))
                }
            } else {
                let areaShortcut = store.appPreferences.hotKeys[.captureArea]?.displayString ?? "⌃⌥⌘P"
                VStack(spacing: 10) {
                    Image(systemName: "camera.viewfinder")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(.tertiary)
                    Text("暂无待编辑截图")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                    Text("按 \(areaShortcut) 区域截图，或点击顶部菜单栏图标开始")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
            }
        }
        .frame(minWidth: 940, minHeight: 460)
    }
}
