import CoreFoundationKit
import CoreGraphics
import Foundation
import Testing

@Suite("HistoricalBugPropertyTests.CoreFoundationKit")
struct CoreFoundationHistoricalBugPropertyTests {
    // BEGIN_HISTORICAL_TEST:f248d42
    @Test("f248d42: build-app.sh isolates --verify bundle and stages atomically")
    func historical_f248d42_buildScriptIsolatesVerifyBundle() throws {
        var url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: url.appendingPathComponent("Package.swift").path) {
            let parent = url.deletingLastPathComponent()
            if parent.path == url.path { break }
            url = parent
        }
        let scriptURL = url.appendingPathComponent("Scripts/build-app.sh")
        let content = try String(contentsOf: scriptURL, encoding: .utf8)
        #expect(content.contains("AirCapVerify.app"))
        #expect(content.contains("CFBundleExecutable"))
        #expect(content.contains("mktemp -d"))
        #expect(!content.contains("cp \"$ROOT/.build/release/$PRODUCT\" \"$APP/Contents/MacOS/AirCap\""))
    }
    // END_HISTORICAL_TEST:f248d42
}
