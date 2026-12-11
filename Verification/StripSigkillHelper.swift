import Darwin
import Foundation
import ImageProcessingKit

@MainActor
func runStripSigkillHelper() async {
    let buffer = StripDiskStagingBuffer(
        width: 32,
        spillThresholdPixels: 512,
        maxInMemoryReferenceStrips: 1
    )
    do {
        for index in 0..<8 {
            let pixels = Data(repeating: UInt8(index * 17), count: 32 * 150 * 4)
            _ = try buffer.appendStrip(rgbaPixels: pixels, height: 150)
        }
        for _ in 0..<100 where !buffer.hasSpilledToDisk {
            try await Task.sleep(for: .milliseconds(5))
        }
        let report = "spilled=\(buffer.hasSpilledToDisk ? 1 : 0)\nstaging=\(buffer.stagingDirectoryURL.path)\n"
        try report.write(
            to: VerificationPaths.outputURL(filename: "strip-sigkill-report.txt"),
            atomically: true,
            encoding: .utf8
        )
    } catch {
        try? "error=\(error.localizedDescription)\n".write(
            to: VerificationPaths.outputURL(filename: "strip-sigkill-report.txt"),
            atomically: true,
            encoding: .utf8
        )
    }
    _ = Darwin.kill(Darwin.getpid(), SIGKILL)
}
