import CoreFoundationKit
import CoreImage
import Foundation
import Metal
import os

public final class MetalRenderContext: @unchecked Sendable {
    public static let shared = MetalRenderContext()

    public struct PipelineTelemetry: Sendable, Codable, Equatable {
        public let deviceName: String?
        public let hasUnifiedMemory: Bool
        public let loadedFromBundledMetallib: Bool
        public let loadedFromBinaryArchive: Bool
        public let libraryCompileMs: Double
        public let pipelineCreateMs: Double

        public init(
            deviceName: String?,
            hasUnifiedMemory: Bool,
            loadedFromBundledMetallib: Bool,
            loadedFromBinaryArchive: Bool,
            libraryCompileMs: Double,
            pipelineCreateMs: Double
        ) {
            self.deviceName = deviceName
            self.hasUnifiedMemory = hasUnifiedMemory
            self.loadedFromBundledMetallib = loadedFromBundledMetallib
            self.loadedFromBinaryArchive = loadedFromBinaryArchive
            self.libraryCompileMs = libraryCompileMs
            self.pipelineCreateMs = pipelineCreateMs
        }
    }

    static let embeddedShaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    kernel void aircap_passthrough_half(
        texture2d<half, access::read> inTex [[texture(0)]],
        texture2d<half, access::write> outTex [[texture(1)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) {
            return;
        }
        outTex.write(inTex.read(gid), gid);
    }
    """

    public let device: MTLDevice?
    public let commandQueue: MTLCommandQueue?
    public let ciContext: CIContext

    public var isMetalAvailable: Bool {
        device != nil && commandQueue != nil
    }

    private struct State: @unchecked Sendable {
        var library: MTLLibrary?
        var binaryArchive: MTLBinaryArchive?
        var pipelines: [String: MTLComputePipelineState] = [:]
        var loadedFromBundledMetallib = false
        var loadedFromBinaryArchive = false
        var libraryCompileMs = 0.0
        var pipelineCreateMs = 0.0
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    private init() {
        let mtlDevice = MTLCreateSystemDefaultDevice()
        self.device = mtlDevice
        self.commandQueue = mtlDevice?.makeCommandQueue()
        if let mtlDevice {
            self.ciContext = CIContext(
                mtlDevice: mtlDevice,
                options: [
                    .workingColorSpace: BitmapContextFactory.extendedLinearDisplayP3,
                    .cacheIntermediates: false
                ]
            )
        } else {
            self.ciContext = CIContext(
                options: [
                    .useSoftwareRenderer: true,
                    .workingColorSpace: BitmapContextFactory.extendedLinearDisplayP3,
                    .cacheIntermediates: false
                ]
            )
        }
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Double {
        let d = start.duration(to: .now)
        return Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
    }

    private static func sourceFNV64Hex(_ source: String) -> String {
        var hash: UInt64 = 0xCBF29CE484222325
        for byte in source.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001B3
        }
        return String(format: "%016llx", hash)
    }

    private static func sanitizeComponent(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let mapped = value.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let s = String(mapped)
        return s.isEmpty ? "gpu" : s
    }

    private func binaryArchiveURL(for device: MTLDevice) -> URL? {
        guard let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let bundleID = Self.sanitizeComponent(Bundle.main.bundleIdentifier ?? "com.aircap.app.dev")
        let dir = cachesDir.appendingPathComponent(bundleID, isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let devName = Self.sanitizeComponent(device.name)
        let hashHex = Self.sourceFNV64Hex(Self.embeddedShaderSource)
        return dir.appendingPathComponent("aircap-metal-v1-\(devName)-\(hashHex).metallib")
    }

    private func ensureLibraryLocked(_ state: inout State, device: MTLDevice) -> MTLLibrary? {
        if let existing = state.library {
            return existing
        }
        let t0 = ContinuousClock.now
        if let bundledURL = Bundle.main.url(forResource: "AirCapShaders", withExtension: "metallib"),
           let bundled = try? device.makeLibrary(URL: bundledURL) {
            state.library = bundled
            state.loadedFromBundledMetallib = true
            state.libraryCompileMs = Self.elapsedMs(since: t0)
            return bundled
        }
        guard let compiled = try? device.makeLibrary(source: Self.embeddedShaderSource, options: nil) else {
            state.libraryCompileMs = Self.elapsedMs(since: t0)
            return nil
        }
        state.library = compiled
        state.loadedFromBundledMetallib = false
        state.libraryCompileMs = Self.elapsedMs(since: t0)
        return compiled
    }

    public func prewarmAsync() {
        guard isMetalAvailable else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            _ = self.computePipeline(named: "aircap_passthrough_half")
        }
    }

    @discardableResult
    public func computePipeline(named name: String, bypassArchive: Bool = false) -> MTLComputePipelineState? {
        guard let device else { return nil }
        return lock.withLock { state in
            if !bypassArchive, let cached = state.pipelines[name] {
                return cached
            }
            guard let library = ensureLibraryLocked(&state, device: device),
                  let function = library.makeFunction(name: name) else {
                return nil
            }
            let t0 = ContinuousClock.now
            let descriptor = MTLComputePipelineDescriptor()
            descriptor.computeFunction = function

            if bypassArchive {
                guard let cold = try? device.makeComputePipelineState(
                    descriptor: descriptor,
                    options: [],
                    reflection: nil
                ) else {
                    return nil
                }
                state.pipelineCreateMs = Self.elapsedMs(since: t0)
                return cold
            }

            let archiveURL = binaryArchiveURL(for: device)
            var loadedArchive = false
            if state.binaryArchive == nil,
               let archiveURL,
               FileManager.default.fileExists(atPath: archiveURL.path) {
                let archiveDesc = MTLBinaryArchiveDescriptor()
                archiveDesc.url = archiveURL
                if let existingArchive = try? device.makeBinaryArchive(descriptor: archiveDesc) {
                    state.binaryArchive = existingArchive
                    loadedArchive = true
                }
            }
            if let existingArchive = state.binaryArchive {
                descriptor.binaryArchives = [existingArchive]
                loadedArchive = true
            }

            guard let pipeline = try? device.makeComputePipelineState(
                descriptor: descriptor,
                options: [],
                reflection: nil
            ) else {
                return nil
            }
            let elapsed = Self.elapsedMs(since: t0)
            state.pipelines[name] = pipeline
            state.loadedFromBinaryArchive = loadedArchive
            state.pipelineCreateMs = elapsed

            if !loadedArchive, let archiveURL {
                let writeDesc = MTLBinaryArchiveDescriptor()
                if let newArchive = try? device.makeBinaryArchive(descriptor: writeDesc) {
                    let addDesc = MTLComputePipelineDescriptor()
                    addDesc.computeFunction = function
                    if (try? newArchive.addComputePipelineFunctions(descriptor: addDesc)) != nil {
                        try? newArchive.serialize(to: archiveURL)
                        state.binaryArchive = newArchive
                    }
                }
            }
            return pipeline
        }
    }

    public func currentTelemetry() -> PipelineTelemetry {
        lock.withLock { state in
            PipelineTelemetry(
                deviceName: device?.name,
                hasUnifiedMemory: device?.hasUnifiedMemory ?? false,
                loadedFromBundledMetallib: state.loadedFromBundledMetallib,
                loadedFromBinaryArchive: state.loadedFromBinaryArchive,
                libraryCompileMs: state.libraryCompileMs,
                pipelineCreateMs: state.pipelineCreateMs
            )
        }
    }

    public func runFloat16Passthrough(
        width: Int,
        height: Int,
        sourceBytes: UnsafeRawPointer,
        sourceBytesPerRow: Int
    ) -> (data: Data, gpuMs: Double)? {
        guard width > 0, height > 0, sourceBytesPerRow >= width * 8,
              let device,
              let commandQueue,
              let pipeline = computePipeline(named: "aircap_passthrough_half") else {
            return nil
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .shared
        guard let inTex = device.makeTexture(descriptor: desc),
              let outTex = device.makeTexture(descriptor: desc) else {
            return nil
        }

        let t0 = ContinuousClock.now
        let region = MTLRegionMake2D(0, 0, width, height)
        inTex.replace(region: region, mipmapLevel: 0, withBytes: sourceBytes, bytesPerRow: sourceBytesPerRow)

        guard let cmdBuffer = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuffer.makeComputeCommandEncoder() else {
            return nil
        }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(inTex, index: 0)
        encoder.setTexture(outTex, index: 1)
        let tgW = max(1, min(16, pipeline.threadExecutionWidth))
        let tgH = max(1, min(16, pipeline.maxTotalThreadsPerThreadgroup / tgW))
        let tgSize = MTLSize(width: tgW, height: tgH, depth: 1)
        let gridSize = MTLSize(width: width, height: height, depth: 1)
        encoder.dispatchThreads(gridSize, threadsPerThreadgroup: tgSize)
        encoder.endEncoding()
        cmdBuffer.commit()
        cmdBuffer.waitUntilCompleted()
        guard cmdBuffer.status == .completed else { return nil }

        let dstBPR = width * 8
        var outputData = Data(count: dstBPR * height)
        outputData.withUnsafeMutableBytes { rawOut in
            guard let base = rawOut.baseAddress else { return }
            outTex.getBytes(base, bytesPerRow: dstBPR, from: region, mipmapLevel: 0)
        }
        return (outputData, Self.elapsedMs(since: t0))
    }
}
