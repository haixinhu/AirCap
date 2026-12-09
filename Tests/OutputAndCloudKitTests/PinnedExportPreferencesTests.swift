import CoreGraphics
import Foundation
import Testing
@testable import OutputAndCloudKit

@Suite(.serialized)
@MainActor
struct PinnedExportPreferencesTests {
    private func makeImage() throws -> CGImage {
        let context = try #require(CGContext(
            data: nil,
            width: 160,
            height: 100,
            bitsPerComponent: 8,
            bytesPerRow: 160 * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try #require(context.makeImage())
    }

    @Test
    func pinnedSaveUsesInjectedExportPreferences() async throws {
        let panel = PinnedImagePanel(image: try makeImage(), scale: 1)
        defer { panel.close() }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pinned-export-test-\(UUID().uuidString)")
        let expected = PinnedExportPreferences(
            format: .jpeg,
            quality: 0.72,
            filenameTemplate: "Pinned_{width}x{height}",
            directoryURL: directory,
            usesAutoSaveDirectory: true
        )
        panel.exportPreferencesProvider = { expected }

        var received: PinnedExportPreferences?
        panel.saveHandler = { _, _, preferences in
            received = preferences
        }
        panel.saveImage()

        for _ in 0..<100 where received == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let actual = try #require(received)
        #expect(actual.format == .jpeg)
        #expect(abs(actual.quality - 0.72) < 1e-6)
        #expect(actual.filenameTemplate == "Pinned_{width}x{height}")
        #expect(actual.directoryURL == directory)
        #expect(actual.usesAutoSaveDirectory)
    }

    @Test
    func pinnedSaveFailureProvidesVisibleErrorFeedback() async throws {
        let panel = PinnedImagePanel(image: try makeImage(), scale: 1)
        defer { panel.close() }
        panel.saveHandler = { _, _, _ in
            throw ImageOutputError.compositionFailed
        }

        panel.saveImage()
        for _ in 0..<100 where panel.lastActionErrorMessage == nil {
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(panel.lastActionErrorMessage?.contains("保存失败") == true)
        #expect(panel.lastActionErrorMessage?.contains("无法合成图像") == true)
        #expect(panel.intelligenceStore.errorMessage?.contains("保存失败") == true)
        let content = try #require(panel.contentView as? PinnedImageContentView)
        #expect(content.actionFeedbackTitle == "保存失败")
    }
}
