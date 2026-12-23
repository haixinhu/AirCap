import AirCapCore
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import WebKit

private func corpusWritePNG(_ image: CGImage, to url: URL) throws {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw CocoaError(.fileWriteUnknown)
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw CocoaError(.fileWriteUnknown)
    }
}

private func corpusRepoRoot() -> URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
}

@MainActor
private final class CorpusWebRenderer: NSObject, WKNavigationDelegate {
    private let window: NSWindow
    private let webView: WKWebView
    private var navigationContinuation: CheckedContinuation<Void, Never>?

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let rect = NSRect(x: 0, y: 0, width: 720, height: 480)
        webView = WKWebView(frame: rect, configuration: config)
        window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        super.init()
        window.alphaValue = 0.01
        window.isReleasedWhenClosed = false
        window.contentView = webView
        webView.navigationDelegate = self
    }

    func close() {
        window.orderOut(nil)
        window.close()
    }

    func resize(width: CGFloat, height: CGFloat) {
        window.setContentSize(NSSize(width: width, height: height))
        webView.setFrameSize(NSSize(width: width, height: height))
        window.orderBack(nil)
    }

    func loadHTML(_ html: String, baseURL: URL? = nil) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            navigationContinuation = cont
            webView.loadHTMLString(html, baseURL: baseURL)
        }
        try? await Task.sleep(for: .milliseconds(90))
    }

    func loadFile(_ url: URL) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            navigationContinuation = cont
            webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
        try? await Task.sleep(for: .milliseconds(160))
    }

    func eval(_ js: String) async -> Any? {
        try? await webView.evaluateJavaScript(js)
    }

    func snapshot(rect: CGRect? = nil, snapshotWidth: CGFloat? = nil) async -> CGImage? {
        let cfg = WKSnapshotConfiguration()
        if let rect { cfg.rect = rect }
        if let snapshotWidth { cfg.snapshotWidth = NSNumber(value: Double(snapshotWidth)) }
        return await withCheckedContinuation { (cont: CheckedContinuation<CGImage?, Never>) in
            webView.takeSnapshot(with: cfg) { image, _ in
                guard let image else {
                    cont.resume(returning: nil)
                    return
                }
                var proposed = CGRect(origin: .zero, size: image.size)
                cont.resume(returning: image.cgImage(forProposedRect: &proposed, context: nil, hints: nil))
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        navigationContinuation?.resume()
        navigationContinuation = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        navigationContinuation?.resume()
        navigationContinuation = nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        navigationContinuation?.resume()
        navigationContinuation = nil
    }
}

private func corpusIsNonBlank(_ image: CGImage) -> Bool {
    guard image.width > 0, image.height > 0,
          let srgb = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
            data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 128,
            space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else { return false }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: 32, height: 32))
    guard let data = ctx.data else { return false }
    let ptr = data.assumingMemoryBound(to: UInt8.self)
    var minV: UInt8 = 255
    var maxV: UInt8 = 0
    for i in 0..<(32 * 32 * 4) where i % 4 != 3 {
        let v = ptr[i]
        if v < minV { minV = v }
        if v > maxV { maxV = v }
    }
    return Int(maxV) - Int(minV) > 4
}

@MainActor
private func captureViewImage(_ view: NSView, size: NSSize, appearance: NSAppearance? = nil) -> CGImage? {
    let win = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
    win.isReleasedWhenClosed = false
    win.appearance = appearance
    win.alphaValue = 0.01
    view.frame = NSRect(origin: .zero, size: size)
    win.contentView = view
    win.orderBack(nil)
    win.displayIfNeeded()
    view.layoutSubtreeIfNeeded()
    RunLoop.current.run(until: Date().addingTimeInterval(0.08))
    view.layoutSubtreeIfNeeded()
    win.displayIfNeeded()
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
        win.close()
        return nil
    }
    view.cacheDisplay(in: view.bounds, to: rep)
    let cg = rep.cgImage
    win.close()
    return cg
}

private func htmlPage(title: String, style: String, body: String) -> String {
    """
    <!doctype html>
    <html><head><meta charset="utf-8"><title>\(title)</title>
    <style>
    * { box-sizing: border-box; margin: 0; padding: 0; }
    body { font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", sans-serif; -webkit-font-smoothing: antialiased; }
    \(style)
    </style></head><body>\(body)</body></html>
    """
}

private func translationHTMLPages() -> [(String, String)] {
    var pages: [(String, String)] = []

    pages.append(("gh_diff_light", htmlPage(
        title: "GitHub PR Diff Light",
        style: """
        body { background:#fff; color:#1f2328; font-family:ui-monospace, SFMono-Regular, monospace; font-size:13px; }
        .hdr { background:#f6f8fa; border-bottom:1px solid #d0d7de; padding:12px 16px; font-family:-apple-system,sans-serif; font-weight:600; display:flex; justify-content:space-between; }
        .badge { background:#dafbe1; color:#1a7f37; padding:2px 8px; border-radius:12px; font-size:12px; }
        .row { display:flex; line-height:24px; border-bottom:1px solid #f0f2f4; }
        .ln { width:46px; text-align:right; padding-right:8px; color:#656d76; background:#f6f8fa; }
        .add { background:#e6ffec; } .del { background:#ffebe9; } .code { padding-left:12px; white-space:pre; }
        """,
        body: """
        <div class="hdr"><span>Sources/CoreFoundationKit/FeatureFlags.swift</span><span class="badge">+14 -3</span></div>
        <div class="row"><div class="ln">10</div><div class="code">public enum AirCapFeatureFlag: String, CaseIterable {</div></div>
        <div class="row del"><div class="ln">11</div><div class="code">-   // Legacy global defaults without override support</div></div>
        <div class="row add"><div class="ln">11</div><div class="code">+   case zeroLeakRedactionDefault = "zero_leak_redaction_default"</div></div>
        <div class="row add"><div class="ln">12</div><div class="code">+   case translationSceneV2 = "translation_scene_v2"</div></div>
        <div class="row add"><div class="ln">13</div><div class="code">+   case scrollingSlabPieceTable = "scrolling_slab_piece_table"</div></div>
        <div class="row"><div class="ln">14</div><div class="code">    public var defaultValue: Bool { false }</div></div>
        <div class="row"><div class="ln">15</div><div class="code">}</div></div>
        <div class="row del"><div class="ln">22</div><div class="code">-   return defaults.bool(forKey: flag.rawValue)</div></div>
        <div class="row add"><div class="ln">22</div><div class="code">+   return resolve(override: overrides[flag], env: env[flag.envKey])</div></div>
        <div class="row"><div class="ln">23</div><div class="code">} // Check AIRCAP_FLAG_ZERO_LEAK_REDACTION_DEFAULT</div></div>
        """
    )))

    pages.append(("gh_diff_dark", htmlPage(
        title: "GitHub PR Diff Dark",
        style: """
        body { background:#0d1117; color:#e6edf3; font-family:ui-monospace, SFMono-Regular, monospace; font-size:13px; }
        .hdr { background:#161b22; border-bottom:1px solid #30363d; padding:12px 16px; font-family:-apple-system,sans-serif; font-weight:600; display:flex; justify-content:space-between; }
        .row { display:flex; line-height:25px; }
        .ln { width:48px; text-align:right; padding-right:10px; color:#8b949e; background:#161b22; }
        .add { background:rgba(46,160,67,0.18); } .del { background:rgba(248,81,73,0.18); } .code { padding-left:12px; white-space:pre; }
        """,
        body: """
        <div class="hdr"><span>AnnotationRenderer.swift — Zero-Leak Redaction</span><span>Review required</span></div>
        <div class="row"><div class="ln">999</div><div class="code">static func makeIrreversibleBlurImage(region: CGRect) -> CGImage {</div></div>
        <div class="row del"><div class="ln">1001</div><div class="code">-   let seed = deterministicSeed(minX, minY, bucket) // 0 bits entropy</div></div>
        <div class="row add"><div class="ln">1001</div><div class="code">+   let perimeter = sampleExteriorBorderOnly(image, rect: region)</div></div>
        <div class="row add"><div class="ln">1002</div><div class="code">+   var nonce: UInt64 = 0; SecRandomCopyBytes(kSecRandomDefault, 8, &nonce)</div></div>
        <div class="row add"><div class="ln">1003</div><div class="code">+   return synthesizeFrostedGlass(perimeter: perimeter, nonce: nonce)</div></div>
        <div class="row"><div class="ln">1004</div><div class="code">}</div></div>
        """
    )))

    pages.append(("system_settings_icons", htmlPage(
        title: "System Settings Sidebar",
        style: """
        body { background:#eceef2; color:#1d1d1f; display:flex; height:100vh; font-size:14px; }
        .side { width:260px; background:#e2e5eb; padding:18px 12px; border-right:1px solid #cfd4dc; }
        .item { display:flex; align-items:center; gap:10px; padding:7px 10px; border-radius:7px; margin-bottom:2px; }
        .item.sel { background:#007aff; color:#fff; }
        .ico { width:24px; height:24px; border-radius:6px; display:inline-block; flex-shrink:0; }
        .main { flex:1; padding:24px; }
        .card { background:#fff; border:1px solid #d9dce2; border-radius:10px; padding:14px 16px; margin-bottom:12px; display:flex; justify-content:space-between; }
        """,
        body: """
        <div class="side">
          <div class="item"><span class="ico" style="background:#007aff"></span><span>Wi-Fi</span></div>
          <div class="item"><span class="ico" style="background:#0071e3"></span><span>Bluetooth</span></div>
          <div class="item"><span class="ico" style="background:#34c759"></span><span>Battery</span></div>
          <div class="item sel"><span class="ico" style="background:#8e8e93"></span><span>General</span></div>
          <div class="item"><span class="ico" style="background:#ff3b30"></span><span>Notifications</span></div>
          <div class="item"><span class="ico" style="background:#5856d6"></span><span>Focus</span></div>
          <div class="item"><span class="ico" style="background:#007aff"></span><span>Privacy &amp; Security</span></div>
        </div>
        <div class="main">
          <h2 style="margin-bottom:14px;font-size:20px;">General</h2>
          <div class="card"><span>About</span><span style="color:#6e6e73">MacBook Pro ›</span></div>
          <div class="card"><span>Software Update</span><span style="color:#6e6e73">macOS 27.3 ›</span></div>
          <div class="card"><span>Storage</span><span style="color:#6e6e73">412 GB available ›</span></div>
          <div class="card"><span>Login Items &amp; Extensions</span><span style="color:#6e6e73">AirCap ›</span></div>
        </div>
        """
    )))

    pages.append(("dark_ide_workspace", htmlPage(
        title: "Dark IDE Workspace",
        style: """
        body { background:#1e1f22; color:#bcbec4; display:flex; height:100vh; font-size:13px; }
        .tree { width:220px; background:#2b2d30; border-right:1px solid #393b40; padding:12px; line-height:26px; }
        .editor { flex:1; padding:18px; font-family:ui-monospace,SFMono-Regular,monospace; line-height:24px; }
        .kw { color:#cf8e6d; } .ty { color:#56a8f5; } .st { color:#6aab73; }
        """,
        body: """
        <div class="tree">
          <div>Build Configuration</div><div>Debug Navigator</div><div>Source Control</div>
          <div>Open Terminal</div><div>Run swift test</div><div>Inspector Panel</div>
          <div>Diagnostics Log</div><div>Package Dependencies</div>
        </div>
        <div class="editor">
          <div><span class="kw">struct</span> <span class="ty">TranslationScene</span> {</div>
          <div>&nbsp;&nbsp;<span class="kw">let</span> protectedIcons: [<span class="ty">CGRect</span>]</div>
          <div>&nbsp;&nbsp;<span class="kw">let</span> strokeMask: <span class="ty">BitMask</span></div>
          <div>&nbsp;&nbsp;<span class="kw">let</span> backend = <span class="st">"apple.offline"</span></div>
          <div>}</div>
        </div>
        """
    )))

    pages.append(("financial_hairline_table", htmlPage(
        title: "Financial Table",
        style: """
        body { background:#fafbfc; color:#18202c; padding:24px; font-size:13px; }
        table { width:100%; border-collapse:collapse; background:#fff; }
        th, td { border:1px solid #d5dbe3; padding:10px 14px; text-align:left; }
        th { background:#f0f3f7; font-weight:600; }
        td.num { text-align:right; font-variant-numeric:tabular-nums; }
        .pos { color:#12753a; } .neg { color:#b42318; }
        """,
        body: """
        <h3 style="margin-bottom:12px;">Quarterly Latency &amp; Memory Report</h3>
        <table>
          <thead><tr><th>Subsystem</th><th>Metric</th><th>Baseline</th><th>Target</th><th>Delta</th></tr></thead>
          <tbody>
            <tr><td>Scrolling Finalize</td><td>Extra Footprint</td><td class="num">238.7 MiB</td><td class="num">2.4 MiB</td><td class="num pos">-99.0%</td></tr>
            <tr><td>Translation 4K96</td><td>Surface Sampling</td><td class="num">7.27 ms</td><td class="num">1.80 ms</td><td class="num pos">-75.2%</td></tr>
            <tr><td>Collateral Damage</td><td>Non-OCR Pixels</td><td class="num">18,730 px</td><td class="num">0 px</td><td class="num pos">-100%</td></tr>
            <tr><td>Icon Erasure</td><td>case_05 Damage</td><td class="num">483 px</td><td class="num">0 px</td><td class="num neg">P0 Fix</td></tr>
            <tr><td>Max Canvas Cap</td><td>Output Height</td><td class="num">32,768 px</td><td class="num">262,144 px</td><td class="num pos">8.0x</td></tr>
          </tbody>
        </table>
        """
    )))

    pages.append(("vivid_gradient_hero", htmlPage(
        title: "Gradient Hero",
        style: """
        body { height:100vh; background:linear-gradient(135deg,#0f2027 0%,#2c5364 40%,#ff512f 100%); color:#fff; padding:48px; }
        h1 { font-size:44px; margin-bottom:16px; } p { font-size:18px; max-width:520px; opacity:.92; margin-bottom:28px; }
        .btn { display:inline-block; padding:12px 24px; border-radius:10px; font-weight:600; margin-right:12px; }
        .b1 { background:#00b341; color:#fff; } .b2 { background:#ff8800; color:#fff; } .b3 { background:#2563eb; color:#fff; }
        """,
        body: """
        <h1>Design without limits</h1>
        <p>Measure every visual defect directly on Retina screenshots before changing a single line of rendering code.</p>
        <span class="btn b1">Create Project</span><span class="btn b2">Upgrade Now</span><span class="btn b3">Learn More</span>
        """
    )))

    pages.append(("complex_poster_overlay", htmlPage(
        title: "Complex Poster",
        style: """
        body { height:100vh; background:
          repeating-linear-gradient(90deg, rgba(255,255,255,.16) 0px, rgba(255,255,255,.16) 4px, transparent 4px, transparent 56px),
          radial-gradient(circle at 20% 30%, #ff006e 0%, transparent 45%),
          radial-gradient(circle at 80% 70%, #3a86ff 0%, transparent 50%),
          radial-gradient(circle at 60% 20%, #ffbe0b 0%, transparent 40%),
          #121629;
          color:#fff; padding:56px; }
        h1 { font-size:42px; margin-bottom:18px; } h2 { font-size:28px; margin-bottom:14px; font-weight:500; } p { font-size:20px; }
        """,
        body: """
        <h1>Summer Design Conference</h1>
        <h2>Create something extraordinary</h2>
        <p>Cupertino · June 2027 · Native Graphics Track</p>
        """
    )))

    pages.append(("pricing_cards_3col", htmlPage(
        title: "Pricing Cards",
        style: """
        body { background:#f5f7fb; color:#111827; padding:32px; display:flex; gap:18px; }
        .card { flex:1; background:#fff; border:1px solid #e5e7eb; border-radius:14px; padding:22px; }
        .price { font-size:32px; font-weight:700; margin:12px 0; }
        .cta { display:block; text-align:center; background:#111827; color:#fff; padding:10px; border-radius:8px; margin-top:16px; }
        .pro { border-color:#2563eb; } .pro .cta { background:#2563eb; }
        """,
        body: """
        <div class="card"><h3>Starter</h3><div class="price">Free</div><p>Offline screenshot tools and basic annotations.</p><span class="cta">Get Started</span></div>
        <div class="card pro"><h3>Pro</h3><div class="price">$19</div><p>Unlimited scrolling capture and lossless export.</p><span class="cta">Start Trial</span></div>
        <div class="card"><h3>Team</h3><div class="price">$49</div><p>Shared templates and privacy audit reports.</p><span class="cta">Contact Sales</span></div>
        """
    )))

    pages.append(("chat_thread_avatars", htmlPage(
        title: "Chat Thread",
        style: """
        body { background:#fff; color:#1c1e21; padding:20px; font-size:14px; }
        .msg { display:flex; gap:12px; margin-bottom:18px; align-items:flex-start; }
        .av { width:36px; height:36px; border-radius:18px; flex-shrink:0; }
        .bubble { background:#f0f2f5; padding:10px 14px; border-radius:12px; max-width:520px; }
        .name { font-weight:600; margin-bottom:4px; } .tag { background:#e0f2fe; color:#0369a1; padding:1px 6px; border-radius:6px; font-size:11px; margin-left:6px; }
        """,
        body: """
        <div class="msg"><div class="av" style="background:#ef4444"></div><div><div class="name">Alice Chen<span class="tag">Core</span></div><div class="bubble">Did you verify that crop keeps blurStyle and redactionNonce?</div></div></div>
        <div class="msg"><div class="av" style="background:#3b82f6"></div><div><div class="name">Bob Lin<span class="tag">Security</span></div><div class="bubble">Yes, AnnotationDocument.swift:293 was dropping custom fields on rotate.</div></div></div>
        <div class="msg"><div class="av" style="background:#10b981"></div><div><div class="name">Carol Wu</div><div class="bubble">我们还需要检查多栏设置页的字号一致性。</div></div></div>
        """
    )))

    pages.append(("mixed_zh_en_code_docs", htmlPage(
        title: "Mixed Docs",
        style: """
        body { background:#ffffff; color:#1f2328; padding:28px; line-height:1.65; font-size:15px; }
        code { background:#eff1f3; padding:2px 6px; border-radius:5px; font-family:ui-monospace,SFMono-Regular,monospace; font-size:13px; }
        pre { background:#f6f8fa; border:1px solid #d0d7de; padding:14px; border-radius:8px; margin-top:14px; font-size:13px; }
        """,
        body: """
        <h2 style="margin-bottom:10px;">滚动长截图架构说明</h2>
        <p>使用 <code>StripDiskStagingBuffer</code> 进行加密落盘，并通过 <code>AIRCAP_FLAG_SCROLLING_SLAB_PIECE_TABLE=1</code> 切换至 Piece Table 模式。</p>
        <p>所有临时文件均保存在 <code>unlinked FD</code> 上，即使收到 <code>SIGKILL</code> 也不会残留明文像素。</p>
        <pre>Scripts/bench.sh --suite scrolling --save phase0-baseline</pre>
        """
    )))

    pages.append(("api_reference_urls", htmlPage(
        title: "API Reference",
        style: """
        body { background:#0f172a; color:#e2e8f0; padding:28px; font-size:14px; line-height:1.6; }
        .ep { background:#1e293b; border-left:4px solid #38bdf8; padding:12px 16px; border-radius:6px; margin-bottom:14px; font-family:ui-monospace,monospace; }
        .m { color:#34d399; font-weight:700; margin-right:8px; }
        """,
        body: """
        <h2 style="margin-bottom:14px;">CLI Flags &amp; Endpoints</h2>
        <div class="ep"><span class="m">FLAG</span>--perf-benchmark --suite all --output-json Build/Benchmarks/latest.json</div>
        <div class="ep"><span class="m">FLAG</span>--scrolling-memory-audit</div>
        <div class="ep"><span class="m">ENV</span>AIRCAP_FLAG_ZERO_LEAK_REDACTION_DEFAULT=true</div>
        <p>Documentation: https://developer.apple.com/documentation/translation</p>
        """
    )))

    pages.append(("translucent_modal", htmlPage(
        title: "Modal Dialog",
        style: """
        body { height:100vh; background:linear-gradient(120deg,#cbd5e1,#94a3b8); display:flex; align-items:center; justify-content:center; }
        .modal { width:440px; background:rgba(255,255,255,0.94); border-radius:16px; padding:24px; box-shadow:0 24px 60px rgba(15,23,42,0.32); }
        h3 { margin-bottom:8px; font-size:18px; } p { color:#475569; font-size:14px; margin-bottom:20px; }
        .actions { display:flex; justify-content:flex-end; gap:10px; }
        .btn { padding:8px 16px; border-radius:8px; font-size:14px; } .sec { background:#e2e8f0; } .pri { background:#007aff; color:#fff; }
        """,
        body: """
        <div class="modal">
          <h3>Privacy &amp; Security</h3>
          <p>AirCap processes all text recognition and translation locally on your Mac. No screenshots leave your device.</p>
          <div class="actions"><span class="btn sec">Not Now</span><span class="btn pri">Continue</span></div>
        </div>
        """
    )))

    pages.append(("narrow_icon_menu", htmlPage(
        title: "Icon Menu",
        style: """
        body { background:#202124; color:#e8eaed; padding:24px; }
        .menu { width:260px; background:#292a2d; border:1px solid #3c4043; border-radius:10px; padding:8px; }
        .row { display:flex; align-items:center; gap:10px; padding:10px 12px; border-radius:6px; font-size:14px; }
        .dot { width:10px; height:10px; border-radius:5px; } .sep { height:1px; background:#3c4043; margin:6px 0; }
        """,
        body: """
        <div class="menu">
          <div class="row"><span class="dot" style="background:#f28b82"></span><span>Favorites</span></div>
          <div class="row"><span class="dot" style="background:#8ab4f8"></span><span>Downloads</span></div>
          <div class="row"><span class="dot" style="background:#81c995"></span><span>Documents</span></div>
          <div class="sep"></div>
          <div class="row"><span class="dot" style="background:#fdd663"></span><span>Applications</span></div>
          <div class="row"><span class="dot" style="background:#c58af9"></span><span>Trash</span></div>
        </div>
        """
    )))

    pages.append(("status_pills_badges", htmlPage(
        title: "Status Pills",
        style: """
        body { background:#f8fafc; padding:32px; color:#0f172a; }
        .grid { display:grid; grid-template-columns:repeat(3,1fr); gap:16px; }
        .pill { background:#e2e8f0; border-radius:12px; padding:20px; display:flex; justify-content:space-between; align-items:center; font-size:16px; font-weight:500; }
        .st { font-size:12px; padding:3px 8px; border-radius:99px; color:#fff; }
        """,
        body: """
        <div class="grid">
          <div class="pill"><span>通用</span><span class="st" style="background:#16a34a">ON</span></div>
          <div class="pill"><span>显示器</span><span class="st" style="background:#2563eb">2x</span></div>
          <div class="pill"><span>网络</span><span class="st" style="background:#16a34a">OK</span></div>
          <div class="pill"><span>声音</span><span class="st" style="background:#64748b">72%</span></div>
          <div class="pill"><span>隐私</span><span class="st" style="background:#dc2626">P0</span></div>
          <div class="pill"><span>通知</span><span class="st" style="background:#d97706">12</span></div>
        </div>
        """
    )))

    pages.append(("email_inbox_list", htmlPage(
        title: "Email Inbox",
        style: """
        body { background:#fff; color:#1f2937; font-size:14px; }
        .row { display:flex; padding:14px 20px; border-bottom:1px solid #e5e7eb; gap:16px; align-items:center; }
        .from { width:160px; font-weight:600; } .sub { flex:1; } .time { width:80px; text-align:right; color:#6b7280; }
        .unread .sub { font-weight:600; }
        """,
        body: """
        <div class="row unread"><div class="from">Build System</div><div class="sub">AirCapVerify isolated bundle passed all 6 checks</div><div class="time">14:22</div></div>
        <div class="row"><div class="from">Security Audit</div><div class="sub">Known-font mosaic attack reproduced at 100% Top-1</div><div class="time">13:05</div></div>
        <div class="row unread"><div class="from">Design Review</div><div class="sub">Translation collateral damage breakdown attached</div><div class="time">11:48</div></div>
        <div class="row"><div class="from">Performance Bot</div><div class="sub">Scrolling finalize delta reached +238.7 MiB on 2560px</div><div class="time">09:15</div></div>
        <div class="row"><div class="from">Release Ops</div><div class="sub">Keep bundle ID com.aircap.app.dev for TCC continuity</div><div class="time">Yesterday</div></div>
        """
    )))

    pages.append(("kpi_dashboard_cards", htmlPage(
        title: "KPI Dashboard",
        style: """
        body { background:#111827; color:#f9fafb; padding:28px; display:grid; grid-template-columns:1fr 1fr; gap:18px; }
        .card { background:#1f2937; border:1px solid #374151; border-radius:14px; padding:22px; }
        .lbl { color:#9ca3af; font-size:13px; margin-bottom:8px; } .val { font-size:34px; font-weight:700; }
        .sub { color:#34d399; font-size:13px; margin-top:6px; }
        """,
        body: """
        <div class="card"><div class="lbl">Unit Tests Frozen</div><div class="val">441</div><div class="sub">0 edits allowed</div></div>
        <div class="card"><div class="lbl">Scrolling P50 Frame</div><div class="val">4.29 ms</div><div class="sub">Budget: 16.7 ms</div></div>
        <div class="card"><div class="lbl">4K96 Render Total</div><div class="val">26.94 ms</div><div class="sub">Sampling: 7.27 ms</div></div>
        <div class="card"><div class="lbl">Mosaic Top-1 Leak</div><div class="val">100.0%</div><div class="sub" style="color:#f87171">Known-seed P0</div></div>
        """
    )))

    return pages
}

private func buildScrollingHTML(category: String, variant: Int) -> (html: String, totalHeight: Int, stickyHeight: Int, offsets: [Int], hasReversal: Bool, hasLazySwap: Bool, expectedCapHit: Bool) {
    let vpW = 560
    let vpH = 420
    let rowsHTML: (Int, Bool) -> String = { count, dark in
        var s = ""
        for i in 0..<count {
            let hue = (i * 47 + variant * 29) % 360
            let bg = dark ? "hsl(\(hue),22%,16%)" : "hsl(\(hue),45%,94%)"
            let fg = dark ? "#e5e7eb" : "#111827"
            s += "<div class='card' style='background:\(bg);color:\(fg);border-left:5px solid hsl(\(hue),65%,50%)'><b>Section \(i + 1) · Variant \(variant)</b><p>Row content token=\(i * 97 + variant * 13) with unique deterministic text for ZNCC registration verification across real browser frames.</p></div>"
        }
        return s
    }

    switch category {
    case "sticky_header":
        let heights = [48, 64, 80, 56, 72]
        let sh = heights[variant % heights.count]
        let dark = variant % 2 == 1
        let html = htmlPage(
            title: "Sticky Header \(variant)",
            style: "body{background:\(dark ? "#0f172a" : "#f8fafc");margin:0} .hdr{position:sticky;top:0;height:\(sh)px;background:\(dark ? "#1e293b" : "#ffffff");color:\(dark ? "#f1f5f9" : "#0f172a");border-bottom:2px solid #3b82f6;display:flex;align-items:center;padding:0 16px;font-weight:700;z-index:10} .card{margin:12px 16px;padding:14px;border-radius:10px;font-size:13px;line-height:1.5}",
            body: "<div class='hdr'>Pinned Navigation Bar #\(variant)</div>" + rowsHTML(26, dark)
        )
        let offsets = (0..<14).map { $0 * 180 }
        return (html, 0, sh * 2, offsets, false, false, false)

    case "fixed_chrome":
        let isSidebar = variant >= 3
        let dark = variant % 2 == 0
        let bodyContent = isSidebar
            ? "<div style='display:flex'><div style='position:fixed;left:0;top:0;bottom:0;width:130px;background:#1f2937;color:#fff;padding:14px;font-size:12px'>Fixed Sidebar<br><br>Home<br>Docs<br>Diffs<br>Logs</div><div style='margin-left:130px;width:\(vpW - 130)px'>" + rowsHTML(24, dark) + "</div></div>"
            : rowsHTML(24, dark) + "<div style='position:fixed;bottom:0;left:0;right:0;height:44px;background:#2563eb;color:#fff;display:flex;align-items:center;justify-content:center;font-weight:600'>Fixed Bottom Action Bar</div>"
        let html = htmlPage(
            title: "Fixed Chrome \(variant)",
            style: "body{background:\(dark ? "#111827" : "#f3f4f6")} .card{margin:12px 14px;padding:14px;border-radius:8px;font-size:13px;line-height:1.45}",
            body: bodyContent
        )
        let offsets = (0..<14).map { $0 * 170 }
        return (html, 0, 0, offsets, false, false, false)

    case "code_diff":
        let dark = variant % 2 == 1
        var lines = ""
        for i in 0..<110 {
            let cls = i % 5 == 0 ? "add" : (i % 7 == 0 ? "del" : "")
            lines += "<div class='ln \(cls)'><span class='n'>\(i + 1)</span><span>func step_\(i)(v: Int) -> Int { return (v * 31 + \(i * 17 + variant)) & 0xffff }</span></div>"
        }
        let html = htmlPage(
            title: "Code Diff \(variant)",
            style: "body{background:\(dark ? "#0d1117" : "#fff");color:\(dark ? "#e6edf3" : "#1f2328");font-family:ui-monospace,monospace;font-size:11.5px} .ln{display:flex;line-height:22px;white-space:pre;padding:0 10px} .n{width:38px;color:#6e7681;text-align:right;padding-right:10px} .add{background:\(dark ? "rgba(46,160,67,0.22)" : "#e6ffec")} .del{background:\(dark ? "rgba(248,81,73,0.22)" : "#ffebe9")}",
            body: lines
        )
        let offsets = (0..<14).map { $0 * 150 }
        return (html, 0, 0, offsets, false, false, false)

    case "sticky_table":
        let dark = variant % 2 == 1
        var rows = ""
        for i in 0..<75 {
            rows += "<tr><td>Item-\(i)-\(variant)</td><td>\((i * 137) % 999) ms</td><td>\((i * 53) % 100)%</td><td>Row hash \(i * 23 + variant)</td></tr>"
        }
        let html = htmlPage(
            title: "Sticky Table \(variant)",
            style: "body{background:\(dark ? "#111827" : "#fff");color:\(dark ? "#f3f4f6" : "#111827");font-size:12px} table{width:100%;border-collapse:collapse} thead th{position:sticky;top:0;background:\(dark ? "#1f2937" : "#e5e7eb");padding:10px 12px;text-align:left;border-bottom:2px solid #6b7280;height:36px} td{padding:8px 12px;border-bottom:1px solid \(dark ? "#374151" : "#e5e7eb")} tbody tr:nth-child(even){background:\(dark ? "#172033" : "#f9fafb")}",
            body: "<table><thead><tr><th>Name</th><th>Latency</th><th>Coverage</th><th>Notes</th></tr></thead><tbody>\(rows)</tbody></table>"
        )
        let offsets = (0..<14).map { $0 * 160 }
        return (html, 0, 72, offsets, false, false, false)

    case "lazy_image":
        var cards = ""
        for i in 0..<22 {
            let hue = (i * 53 + variant * 19) % 360
            cards += "<div class='card'><div class='media' id='m\(i)' data-hue='\(hue)'>Placeholder #\(i)</div><p>Feed post #\(i) variant \(variant) with commentary text beneath media slot.</p></div>"
        }
        let html = htmlPage(
            title: "Lazy Feed \(variant)",
            style: "body{background:#f1f5f9;font-size:13px} .card{background:#fff;margin:12px 14px;padding:12px;border-radius:10px} .media{height:120px;border-radius:8px;background:#cbd5e1;display:flex;align-items:center;justify-content:center;font-weight:700;color:#475569;margin-bottom:8px}",
            body: cards
        )
        let offsets = (0..<14).map { $0 * 160 }
        return (html, 0, 0, offsets, false, true, false)

    case "photo_whitespace":
        var blocks = ""
        for i in 0..<18 {
            let h1 = (i * 71 + variant * 23) % 360
            let h2 = (h1 + 110) % 360
            blocks += "<div style='height:110px;margin:16px 20px;border-radius:12px;background:linear-gradient(125deg,hsl(\(h1),75%,52%),hsl(\(h2),70%,44%));color:#fff;padding:14px;font-weight:700'>Photo Block \(i + 1)</div>"
            if i % 3 == 1 {
                blocks += "<div style='height:90px;padding:24px;color:#64748b;font-size:12px'>Quiet editorial breathing room between chapters \(i + 1)</div>"
            }
        }
        let html = htmlPage(title: "Photo Article \(variant)", style: "body{background:#fff}", body: blocks)
        let offsets = (0..<14).map { $0 * 160 }
        return (html, 0, 0, offsets, false, false, false)

    case "reversal":
        let html = htmlPage(
            title: "Reversal \(variant)",
            style: "body{background:#f8fafc} .card{margin:12px 16px;padding:14px;border-radius:10px;font-size:13px;line-height:1.5}",
            body: rowsHTML(26, false)
        )
        let offsets = variant == 0
            ? [0, 180, 360, 540, 720, 900, 720, 540, 720, 900, 1080, 1260, 1440, 1620]
            : (variant == 1
                ? [600, 420, 240, 60, 0, 180, 360, 540, 720, 900, 1080, 1260]
                : [0, 200, 400, 600, 400, 600, 800, 1000, 800, 1000, 1200, 1400])
        return (html, 0, 0, offsets, true, false, false)

    case "ultra_tall":
        let count = variant == 0 ? 185 : 220
        var rows = ""
        for i in 0..<count {
            let h = (i * 37 + variant * 61) % 360
            rows += "<div style='height:110px;background:hsl(\(h),35%,92%);border-left:6px solid hsl(\(h),70%,48%);padding:12px 16px;font-size:14px;border-bottom:1px solid #cbd5e1'><b>UltraTall Row \(i + 1)</b><div style='margin-top:6px'>Marker=\(i * 1009 + variant) deterministic pattern</div></div>"
        }
        let html = htmlPage(title: "Ultra Tall \(variant)", style: "body{background:#fff}", body: rows)
        // Expected document height ~20,350 or ~24,200 logical -> ~40,700 or ~48,400 px at 2x Retina
        let step = 360
        let totalLogical = count * 110
        var offsets: [Int] = []
        var y = 0
        while y < totalLogical - vpH {
            offsets.append(y)
            y += step
        }
        offsets.append(max(0, totalLogical - vpH))
        return (html, totalLogical * 2, 0, offsets, false, false, true)

    default:
        return (htmlPage(title: "Default", style: "", body: rowsHTML(20, false)), 0, 0, (0..<12).map { $0 * 160 }, false, false, false)
    }
}

@MainActor
private func recordAppKitTableSequence(id: String, rowCount: Int, variant: Int, outDir: URL) throws -> RealScrollingManifest {
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    final class DS: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        let count: Int
        let variant: Int
        init(count: Int, variant: Int) { self.count = count; self.variant = variant }
        func numberOfRows(in tableView: NSTableView) -> Int { count }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let tf = NSTextField(labelWithString: "Row \(row + 1) · Native NSTableView v\(variant) · Key=\((row * 97 + variant * 19) % 10000)")
            tf.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
            tf.textColor = variant == 1 ? .white : .labelColor
            return tf
        }
    }

    let size = NSSize(width: 560, height: 420)
    let scroll = NSScrollView(frame: NSRect(origin: .zero, size: size))
    scroll.hasVerticalScroller = true
    scroll.scrollerStyle = .overlay
    let table = NSTableView(frame: scroll.bounds)
    table.headerView = nil
    table.rowHeight = 32
    table.usesAlternatingRowBackgroundColors = true
    let col = NSTableColumn(identifier: .init("c"))
    col.width = 540
    table.addTableColumn(col)
    let ds = DS(count: rowCount, variant: variant)
    table.dataSource = ds
    table.delegate = ds
    scroll.documentView = table

    let win = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
    win.isReleasedWhenClosed = false
    win.alphaValue = 0.01
    win.appearance = variant == 1 ? NSAppearance(named: .darkAqua) : NSAppearance(named: .aqua)
    win.contentView = scroll
    win.orderBack(nil)
    table.reloadData()
    win.displayIfNeeded()
    scroll.layoutSubtreeIfNeeded()

    let maxScroll = max(0, table.frame.height - scroll.contentView.bounds.height)
    let step: CGFloat = 180
    var offsets: [Int] = []
    var y: CGFloat = 0
    while y < maxScroll {
        offsets.append(Int(y.rounded()))
        y += step
    }
    offsets.append(Int(maxScroll.rounded()))

    var files: [String] = []
    var actualScale = 1.0
    for (idx, off) in offsets.enumerated() {
        scroll.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(off)))
        scroll.reflectScrolledClipView(scroll.contentView)
        scroll.displayIfNeeded()
        if let rep = scroll.bitmapImageRepForCachingDisplay(in: scroll.bounds) {
            scroll.cacheDisplay(in: scroll.bounds, to: rep)
            if let cg = rep.cgImage {
                let name = String(format: "frame_%03d.png", idx)
                try corpusWritePNG(cg, to: outDir.appendingPathComponent(name))
                files.append(name)
                if idx == 0 {
                    actualScale = Double(cg.height) / Double(size.height)
                }
            }
        }
    }
    win.close()
    let expectedPx = Int((table.frame.height * actualScale).rounded())
    return RealScrollingManifest(
        id: id,
        category: "appkit_nstableview",
        frameFiles: files,
        expectedHeightPx: expectedPx,
        scale: max(1.0, actualScale),
        stickyHeaderHeightPx: 0,
        offsetsPx: offsets,
        hasReversal: false,
        hasLazySwap: false,
        expectedCapHit: false
    )
}

@MainActor
func runBuildRealCorpus() async {
    let root = corpusRepoRoot()
    let corpusRoot = root.appendingPathComponent("Build/RealCorpus", isDirectory: true)
    let transDir = corpusRoot.appendingPathComponent("translation", isDirectory: true)
    let dropDir = transDir.appendingPathComponent("user_drop", isDirectory: true)
    let scrollDir = corpusRoot.appendingPathComponent("scrolling", isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: dropDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: scrollDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try "Drop personal screenshots here (PNG). This directory is gitignored under Build/.\n"
            .write(to: dropDir.appendingPathComponent("README.txt"), atomically: true, encoding: .utf8)
    } catch {
        print("[corpus] directory setup error: \(error)")
        NSApp.terminate(nil)
        return
    }

    // 1. Copy 4 real workspace screenshots
    let imagesDir = root.deletingLastPathComponent().appendingPathComponent("images", isDirectory: true)
    var transCount = 0
    var transNonBlank = 0
    func saveTrans(_ image: CGImage, name: String) {
        let ok = corpusIsNonBlank(image)
        if !ok { print("[corpus][WARN] blank translation PNG detected: \(name)") }
        do {
            try corpusWritePNG(image, to: transDir.appendingPathComponent(name))
            transCount += 1
            if ok { transNonBlank += 1 }
        } catch {
            print("[corpus][ERROR] write failed \(name): \(error)")
        }
    }
    for name in ["image2.png", "image7.png", "image9.png", "image18.png"] {
        let src = imagesDir.appendingPathComponent(name)
        let dst = transDir.appendingPathComponent("ws_\(name)")
        if FileManager.default.fileExists(atPath: src.path) {
            try? FileManager.default.removeItem(at: dst)
            try? FileManager.default.copyItem(at: src, to: dst)
            transCount += 1
            transNonBlank += 1
        }
    }

    let renderer = CorpusWebRenderer()
    defer { renderer.close() }

    // 2. Render 6 Retina viewports of real macOS27.html
    let macHTML = root.deletingLastPathComponent().appendingPathComponent("macOS27.html")
    if FileManager.default.fileExists(atPath: macHTML.path) {
        renderer.resize(width: 720, height: 480)
        await renderer.loadFile(macHTML)
        let docH = (await renderer.eval("document.documentElement.scrollHeight") as? NSNumber)?.intValue ?? 3000
        let positions = [0, docH / 6, docH / 3, docH / 2, (docH * 2) / 3, max(0, docH - 600)]
        for (idx, pos) in positions.enumerated() {
            if idx % 2 == 1 {
                _ = await renderer.eval("document.body.style.filter='invert(0.92) hue-rotate(180deg)';")
            } else {
                _ = await renderer.eval("document.body.style.filter='none';")
            }
            _ = await renderer.eval("window.scrollTo(0, \(pos));")
            try? await Task.sleep(for: .milliseconds(70))
            if let cg = await renderer.snapshot(snapshotWidth: 1440) {
                saveTrans(cg, name: String(format: "macos27_html_%02d.png", idx + 1))
            }
        }
    }

    // 3. Render 16 realistic HTML/CSS UI pages via real WKWebView
    renderer.resize(width: 720, height: 480)
    for (name, html) in translationHTMLPages() {
        await renderer.loadHTML(html)
        if let cg = await renderer.snapshot(snapshotWidth: 1440) {
            saveTrans(cg, name: "ui_\(name).png")
        }
    }

    // 4. Capture 6 real macOS AppKit / SwiftUI views
    let hostPrefs = NSHostingView(rootView: AirCapSettingsView(preferences: .shared))
    if let cg = captureViewImage(hostPrefs, size: NSSize(width: 680, height: 480)) {
        saveTrans(cg, name: "native_settings_light.png")
    }
    let hostPrefsDark = NSHostingView(rootView: AirCapSettingsView(preferences: .shared))
    if let cg = captureViewImage(hostPrefsDark, size: NSSize(width: 680, height: 480), appearance: NSAppearance(named: .darkAqua)) {
        saveTrans(cg, name: "native_settings_dark.png")
    }
    let hostHotkeys = NSHostingView(rootView: HotKeysSettingsView(preferences: .shared))
    if let cg = captureViewImage(hostHotkeys, size: NSSize(width: 680, height: 460)) {
        saveTrans(cg, name: "native_hotkeys.png")
    }
    let hostExport = NSHostingView(rootView: CaptureExportSettingsView(preferences: .shared))
    if let cg = captureViewImage(hostExport, size: NSSize(width: 680, height: 460)) {
        saveTrans(cg, name: "native_export.png")
    }
    // Native AppKit Inspector Form
    func makeInspectorView(dark: Bool) -> NSStackView {
        let stack = NSStackView(frame: NSRect(x: 0, y: 0, width: 420, height: 320))
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 24, left: 24, bottom: 24, right: 24)
        stack.wantsLayer = true
        stack.layer?.backgroundColor = dark
            ? NSColor(srgbRed: 0.118, green: 0.122, blue: 0.133, alpha: 1.0).cgColor
            : NSColor.white.cgColor
        for label in ["Screenshot Inspector", "Color Space: Display P3", "Resolution: 2880 × 1920", "Redaction Mode: Zero-Leak Glass", "Export Format: Lossless PNG"] {
            let tf = NSTextField(labelWithString: label)
            tf.font = label.contains("Inspector") ? .boldSystemFont(ofSize: 18) : .systemFont(ofSize: 14)
            tf.textColor = dark ? .white : .labelColor
            stack.addArrangedSubview(tf)
        }
        return stack
    }
    if let cg = captureViewImage(makeInspectorView(dark: false), size: NSSize(width: 420, height: 320)) {
        saveTrans(cg, name: "native_inspector_light.png")
    }
    if let cg = captureViewImage(makeInspectorView(dark: true), size: NSSize(width: 420, height: 320), appearance: NSAppearance(named: .darkAqua)) {
        saveTrans(cg, name: "native_inspector_dark.png")
    }
    print("[corpus] translation PNGs created: \(transCount) non_blank=\(transNonBlank)/\(transCount)")

    // 5. Record 40 real scrolling sequences (6 macOS27.html + 5 sticky + 5 fixed + 4 diff + 4 table + 4 lazy + 4 photo + 3 reversal + 3 AppKit + 2 ultra-tall)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    var scrollCount = 0

    func recordWebSequence(id: String, category: String, width: CGFloat, height: CGFloat, html: String?, fileURL: URL?, offsets: [Int], stickyHeightPx: Int, expectedOverride: Int, hasReversal: Bool, hasLazySwap: Bool, expectedCapHit: Bool, darkFilter: Bool = false) async {
        renderer.resize(width: width, height: height)
        if let fileURL {
            await renderer.loadFile(fileURL)
        } else if let html {
            await renderer.loadHTML(html)
        }
        let filterCSS = darkFilter ? "invert(0.92) hue-rotate(180deg)" : "none"
        _ = await renderer.eval("document.body.style.filter='\(filterCSS)';")
        let seqDir = scrollDir.appendingPathComponent(id, isDirectory: true)
        try? FileManager.default.removeItem(at: seqDir)
        try? FileManager.default.createDirectory(at: seqDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let docH = (await renderer.eval("document.documentElement.scrollHeight") as? NSNumber)?.intValue ?? Int(height)
        let vpH = Int(height)
        let clampedOffsets = offsets.map { max(0, min($0, max(0, docH - vpH))) }
        let snapW = width * 2.0
        var files: [String] = []
        var actualScale = 2.0
        for (idx, off) in clampedOffsets.enumerated() {
            if hasLazySwap && idx >= 4 && idx <= 8 {
                _ = await renderer.eval("var e=document.getElementById('m\(idx)'); if(e){var h=e.getAttribute('data-hue'); e.style.background='linear-gradient(135deg,hsl('+h+',80%,48%),hsl('+((Number(h)+90)%360)+',75%,38%))'; e.style.color='#fff'; e.textContent='Loaded Photo #\(idx)';}")
            }
            _ = await renderer.eval("window.scrollTo(0, \(off));")
            try? await Task.sleep(for: .milliseconds(45))
            if let cg = await renderer.snapshot(snapshotWidth: snapW) {
                let name = String(format: "frame_%03d.png", idx)
                try? corpusWritePNG(cg, to: seqDir.appendingPathComponent(name))
                files.append(name)
                if idx == 0 {
                    actualScale = Double(cg.height) / Double(height)
                }
            }
        }
        let minOff = clampedOffsets.min() ?? 0
        let maxOff = clampedOffsets.max() ?? 0
        let expectedHeightPx = expectedOverride > 0 ? expectedOverride : Int((Double(maxOff - minOff + vpH) * actualScale).rounded())
        let manifest = RealScrollingManifest(
            id: id, category: category, frameFiles: files,
            expectedHeightPx: expectedHeightPx, scale: actualScale,
            stickyHeaderHeightPx: stickyHeightPx, offsetsPx: clampedOffsets,
            hasReversal: hasReversal, hasLazySwap: hasLazySwap, expectedCapHit: expectedCapHit
        )
        if let data = try? encoder.encode(manifest) {
            try? data.write(to: seqDir.appendingPathComponent("manifest.json"), options: .atomic)
            scrollCount += 1
        }
    }

    // 6x real macOS27.html
    if FileManager.default.fileExists(atPath: macHTML.path) {
        let presets: [(String, CGFloat, [Int])] = [
            ("01_macos27_steady", 560, (0..<14).map { $0 * 180 }),
            ("02_macos27_fast", 560, (0..<12).map { $0 * 280 }),
            ("03_macos27_jitter", 560, [0, 90, 210, 260, 410, 490, 620, 770, 820, 980, 1140, 1290]),
            ("04_macos27_pause", 560, [0, 180, 180, 360, 540, 540, 720, 900, 1080, 1080, 1260]),
            ("05_macos27_dark", 560, (0..<12).map { $0 * 200 }),
            ("06_macos27_wide", 680, (0..<12).map { $0 * 210 })
        ]
        for (idx, preset) in presets.enumerated() {
            await recordWebSequence(
                id: preset.0, category: "macos27_html", width: preset.1, height: 420,
                html: nil, fileURL: macHTML, offsets: preset.2,
                stickyHeightPx: 0, expectedOverride: 0, hasReversal: false, hasLazySwap: false, expectedCapHit: false,
                darkFilter: idx == 4
            )
        }
    }

    let specs: [(String, Int)] = [
        ("sticky_header", 5),
        ("fixed_chrome", 5),
        ("code_diff", 4),
        ("sticky_table", 4),
        ("lazy_image", 4),
        ("photo_whitespace", 4),
        ("reversal", 3),
        ("ultra_tall", 2)
    ]
    var seqIdx = 7
    for (cat, count) in specs {
        for v in 0..<count {
            let built = buildScrollingHTML(category: cat, variant: v)
            let id = String(format: "%02d_%@_%d", seqIdx, cat, v)
            seqIdx += 1
            await recordWebSequence(
                id: id, category: cat, width: 560, height: 420,
                html: built.html, fileURL: nil, offsets: built.offsets,
                stickyHeightPx: built.stickyHeight, expectedOverride: built.totalHeight,
                hasReversal: built.hasReversal, hasLazySwap: built.hasLazySwap, expectedCapHit: built.expectedCapHit
            )
        }
    }

    // 3x real AppKit NSTableView
    for v in 0..<3 {
        let id = String(format: "%02d_appkit_table_%d", seqIdx, v)
        seqIdx += 1
        do {
            let manifest = try recordAppKitTableSequence(id: id, rowCount: 90 + v * 20, variant: v, outDir: scrollDir.appendingPathComponent(id, isDirectory: true))
            let data = try encoder.encode(manifest)
            try data.write(to: scrollDir.appendingPathComponent(id).appendingPathComponent("manifest.json"), options: .atomic)
            scrollCount += 1
        } catch {
            print("[corpus] AppKit table \(id) error: \(error)")
        }
    }

    print("[corpus] scrolling sequences created: \(scrollCount) at \(scrollDir.path)")
    NSApp.terminate(nil)
}
