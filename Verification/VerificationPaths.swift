import CoreGraphics
import Darwin
import Foundation
import OutputAndCloudKit

enum VerificationPaths {
    static func outputURL(filename: String) -> URL {
        let dirURL = resolvedDirectoryURL()
        try? FileManager.default.createDirectory(
            at: dirURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dirURL.path)
        return dirURL.appendingPathComponent(filename, isDirectory: false)
    }

    @concurrent
    static func savePNG(image: CGImage, scale: Double, to url: URL) async throws {
        try ImageOutputService.pngData(image: image, scale: scale).write(to: url, options: .atomic)
    }

    private static func resolvedDirectoryURL() -> URL {
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--verify-dir"), idx + 1 < args.count {
            let path = args[idx + 1]
            if !path.isEmpty {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
        }
        if let envDir = ProcessInfo.processInfo.environment["AIRCAP_VERIFY_DIR"], !envDir.isEmpty {
            return URL(fileURLWithPath: envDir, isDirectory: true)
        }
        return FileManager.default.temporaryDirectory.appendingPathComponent(
            "aircap-verify-\(getuid())",
            isDirectory: true
        )
    }
}
