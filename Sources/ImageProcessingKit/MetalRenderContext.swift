import CoreFoundationKit
import CoreGraphics
import CoreImage
import Darwin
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

    struct BackdropMetalParams {
        var topColor: SIMD4<Float>
        var bottomColor: SIMD4<Float>
        var glowColor0: SIMD4<Float>
        var glowColor1: SIMD4<Float>
        var glowColor2: SIMD4<Float>
        var glowColor3: SIMD4<Float>
        var glowGeo0: SIMD4<Float>
        var glowGeo1: SIMD4<Float>
        var glowGeo2: SIMD4<Float>
        var glowGeo3: SIMD4<Float>
        var contentRect: SIMD4<Float>
        var radiiAndShadow: SIMD4<Float>
        var opacitiesAndGrad: SIMD4<Float>
        var gradVecAndFlags: SIMD4<Float>
        var dims: SIMD4<UInt32>
    }

    static let embeddedShaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct BackdropMetalParams {
        float4 topColor;
        float4 bottomColor;
        float4 glowColor0;
        float4 glowColor1;
        float4 glowColor2;
        float4 glowColor3;
        float4 glowGeo0;
        float4 glowGeo1;
        float4 glowGeo2;
        float4 glowGeo3;
        float4 contentRect;
        float4 radiiAndShadow;
        float4 opacitiesAndGrad;
        float4 gradVecAndFlags;
        uint4 dims;
    };

    inline float aircap_sd_rounded_box(float2 p, float2 b, float r) {
        float2 q = abs(p) - b + float2(r);
        return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
    }

    inline float aircap_erf_approx(float x) {
        float s = x < 0.0 ? -1.0 : 1.0;
        float a = fabs(x);
        float t = 1.0 / (1.0 + 0.3275911 * a);
        float y = 1.0 - (((((1.061405429 * t - 1.453152027) * t) + 1.421413741) * t - 0.284496736) * t + 0.254829592) * t * exp(-a * a);
        return s * y;
    }

    inline float4 aircap_apply_glow(float4 col, float4 gCol, float4 gGeo, float2 uv, float2 size) {
        float maxSide = max(1.0, max(size.x, size.y));
        float d = length((uv - gGeo.xy) * size) / max(1.0, gGeo.z * maxSide);
        float a = gCol.a * clamp(1.0 - d, 0.0, 1.0);
        col.rgb = gCol.rgb * a + col.rgb * (1.0 - a);
        col.a = a + col.a * (1.0 - a);
        return col;
    }

    inline float4 aircap_source_over_rgb(float4 dst, float3 rgb, float a) {
        dst.rgb = rgb * a + dst.rgb * (1.0 - a);
        dst.a = a + dst.a * (1.0 - a);
        return dst;
    }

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

    kernel void aircap_backdrop_composite(
        texture2d<half, access::sample> srcTex [[texture(0)]],
        texture2d<half, access::write> outTex [[texture(1)]],
        constant BackdropMetalParams &P [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint outW = P.dims.x;
        uint outH = P.dims.y;
        if (gid.x >= outW || gid.y >= outH) {
            return;
        }

        float2 pos = float2(float(gid.x) + 0.5, float(gid.y) + 0.5);
        float2 size = float2(float(outW), float(outH));

        float outerR = P.radiiAndShadow.y;
        float outerCov = 1.0;
        if (outerR > 0.5) {
            float dOut = aircap_sd_rounded_box(pos - size * 0.5, size * 0.5, outerR);
            outerCov = clamp(0.5 - dOut, 0.0, 1.0);
            if (outerCov <= 0.0) {
                outTex.write(half4(0.0), gid);
                return;
            }
        }

        float2 contentOrigin = P.contentRect.xy;
        float2 contentSize = P.contentRect.zw;
        float2 cCenter = contentOrigin + contentSize * 0.5;
        float innerR = P.radiiAndShadow.x;
        float dContent = aircap_sd_rounded_box(pos - cCenter, contentSize * 0.5, innerR);
        float hw = P.opacitiesAndGrad.w;

        // Interior early-out for verified-opaque foreground pixels (skips gradient, glows, SDF shadow, and borders).
        if (P.gradVecAndFlags.w > 0.5 && outerCov >= 1.0 && dContent < -(hw * 1.5 + 1.0)) {
            constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
            float2 suv = (pos - contentOrigin) / max(float2(1.0), contentSize);
            float4 fg = float4(srcTex.sample(s, suv));
            fg.a = 1.0;
            if (P.dims.w == 0u) {
                fg.rgb = clamp(fg.rgb, 0.0, 1.0);
            } else {
                fg.rgb = max(fg.rgb, float3(0.0));
            }
            outTex.write(half4(fg), gid);
            return;
        }

        // Linear gradient in CG Y-up centered coordinates
        float2 pc = float2(pos.x - size.x * 0.5, (size.y - pos.y) - size.y * 0.5);
        float t = clamp(0.5 + (pc.x * P.gradVecAndFlags.x + pc.y * P.gradVecAndFlags.y) * P.gradVecAndFlags.z, 0.0, 1.0);
        float4 col = mix(P.topColor, P.bottomColor, t);
        col.rgb *= col.a;

        // Radial glows in CG Y-up normalized UV space
        uint glowCount = min(P.dims.z, 4u);
        if (glowCount > 0u) {
            float2 uv = float2(pos.x / size.x, 1.0 - pos.y / size.y);
            col = aircap_apply_glow(col, P.glowColor0, P.glowGeo0, uv, size);
            if (glowCount > 1u) { col = aircap_apply_glow(col, P.glowColor1, P.glowGeo1, uv, size); }
            if (glowCount > 2u) { col = aircap_apply_glow(col, P.glowColor2, P.glowGeo2, uv, size); }
            if (glowCount > 3u) { col = aircap_apply_glow(col, P.glowColor3, P.glowGeo3, uv, size); }
        }

        // Analytical SDF rounded-box shadow
        float shadowBlur = P.radiiAndShadow.z;
        float shadowOffDown = P.radiiAndShadow.w;
        float shadowAlpha = P.opacitiesAndGrad.x;
        if (shadowAlpha > 0.001 && shadowBlur > 0.5 && dContent > -1.0) {
            float2 sPos = pos - float2(cCenter.x, cCenter.y + shadowOffDown);
            float dShad = aircap_sd_rounded_box(sPos, contentSize * 0.5, innerR);
            float sigma = max(1.0, shadowBlur * 0.5);
            float sh = 0.5 * (1.0 - aircap_erf_approx(dShad / (sigma * 1.41421356)));
            float sa = clamp(shadowAlpha * sh, 0.0, 1.0);
            col.rgb *= (1.0 - sa);
            col.a = sa + col.a * (1.0 - sa);
        }

        // Rounded-rect foreground blit
        float fgCov = clamp(0.5 - dContent, 0.0, 1.0);
        if (fgCov > 0.0) {
            constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
            float2 suv = (pos - contentOrigin) / max(float2(1.0), contentSize);
            float4 fg = float4(srcTex.sample(s, suv));
            if (P.gradVecAndFlags.w > 0.5) {
                fg.a = 1.0;
            }
            float effA = fg.a * fgCov;
            col.rgb = fg.rgb * fgCov + col.rgb * (1.0 - effA);
            col.a = effA + col.a * (1.0 - effA);
        }

        // Outer dark hairline and inner white border
        float outerHairlineAlpha = P.opacitiesAndGrad.z;
        if (outerHairlineAlpha > 0.0) {
            float cov = clamp(hw * 0.5 + 0.5 - fabs(dContent), 0.0, 1.0);
            float a = outerHairlineAlpha * cov;
            if (a > 0.0) {
                col = aircap_source_over_rgb(col, float3(0.0), a);
            }
        }
        float borderAlpha = P.opacitiesAndGrad.y;
        if (borderAlpha > 0.0) {
            float cov = clamp(hw * 0.5 + 0.5 - fabs(dContent + hw), 0.0, 1.0);
            float a = borderAlpha * cov;
            if (a > 0.0) {
                col = aircap_source_over_rgb(col, float3(1.0), a);
            }
        }

        if (P.dims.w == 0u) {
            col = clamp(col, 0.0, 1.0);
        } else {
            col.rgb = max(col.rgb, float3(0.0));
            col.a = clamp(col.a, 0.0, 1.0);
        }
        col *= outerCov;
        outTex.write(half4(col), gid);
    }
    """

    private static let knownKernelNames = ["aircap_passthrough_half", "aircap_backdrop_composite"]
    private static let maxStagingBufferBytes = 64 * 1024 * 1024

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
    private let stagingLock = NSLock()
    private var stagingBuffer: MTLBuffer?
    private var stagingCapacity: Int = 0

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
            for name in Self.knownKernelNames {
                _ = self.computePipeline(named: name)
            }
        }
    }

    public func clearTransientBuffers() {
        stagingLock.lock()
        stagingBuffer = nil
        stagingCapacity = 0
        stagingLock.unlock()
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

            let pipeline: MTLComputePipelineState
            if let compiled = try? device.makeComputePipelineState(
                descriptor: descriptor,
                options: [],
                reflection: nil
            ) {
                pipeline = compiled
            } else {
                descriptor.binaryArchives = nil
                guard let compiled = try? device.makeComputePipelineState(
                    descriptor: descriptor,
                    options: [],
                    reflection: nil
                ) else {
                    return nil
                }
                pipeline = compiled
                loadedArchive = false
            }
            let elapsed = Self.elapsedMs(since: t0)
            state.pipelines[name] = pipeline
            state.loadedFromBinaryArchive = loadedArchive
            state.pipelineCreateMs = elapsed

            if !loadedArchive, let archiveURL {
                let writeDesc = MTLBinaryArchiveDescriptor()
                if let newArchive = try? device.makeBinaryArchive(descriptor: writeDesc) {
                    var addedAny = false
                    var namesToArchive = Set(Self.knownKernelNames)
                    namesToArchive.insert(name)
                    for kernelName in namesToArchive {
                        guard let fn = library.makeFunction(name: kernelName) else { continue }
                        let addDesc = MTLComputePipelineDescriptor()
                        addDesc.computeFunction = fn
                        if (try? newArchive.addComputePipelineFunctions(descriptor: addDesc)) != nil {
                            addedAny = true
                        }
                    }
                    if addedAny {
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

    private static func parallelMemcpy(dst: UnsafeMutableRawPointer, src: UnsafeRawPointer, count: Int) {
        if count >= 2_000_000 {
            let dAddr = UInt(bitPattern: dst)
            let sAddr = UInt(bitPattern: src)
            DispatchQueue.concurrentPerform(iterations: 8) { stripe in
                let o0 = (stripe * count) / 8
                let o1 = ((stripe + 1) * count) / 8
                memcpy(
                    UnsafeMutableRawPointer(bitPattern: dAddr)!.advanced(by: o0),
                    UnsafeRawPointer(bitPattern: sAddr)!.advanced(by: o0),
                    o1 - o0
                )
            }
        } else {
            memcpy(dst, src, count)
        }
    }

    public func runFloat16Passthrough(
        width: Int,
        height: Int,
        sourceBytes: UnsafeRawPointer,
        sourceBytesPerRow: Int
    ) -> (data: Data, gpuMs: Double)? {
        let rowBytes = width * 8
        guard width > 0, height > 0, sourceBytesPerRow >= rowBytes,
              let device,
              let commandQueue,
              let pipeline = computePipeline(named: "aircap_passthrough_half") else {
            return nil
        }

        let pageSize = max(4096, Int(getpagesize()))
        let align = max(16, device.minimumLinearTextureAlignment(for: .rgba16Float))
        let alignedBPR = ((rowBytes + align - 1) / align) * align
        let outRawSize = alignedBPR * height
        let outAllocSize = ((outRawSize + pageSize - 1) / pageSize) * pageSize

        var outPtrRaw: UnsafeMutableRawPointer?
        guard posix_memalign(&outPtrRaw, pageSize, outAllocSize) == 0, let outPtr = outPtrRaw else {
            return nil
        }
        var outOwnershipTransferred = false
        defer {
            if !outOwnershipTransferred {
                free(outPtr)
            }
        }

        let inDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: width,
            height: height,
            mipmapped: false
        )
        inDesc.usage = [.shaderRead]
        inDesc.storageMode = .shared

        let outDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: width,
            height: height,
            mipmapped: false
        )
        outDesc.usage = [.shaderWrite]
        outDesc.storageMode = .shared

        guard let outBuf = device.makeBuffer(
            bytesNoCopy: outPtr,
            length: outAllocSize,
            options: .storageModeShared,
            deallocator: nil
        ),
        let outTex = outBuf.makeTexture(descriptor: outDesc, offset: 0, bytesPerRow: alignedBPR) else {
            return nil
        }

        let t0 = ContinuousClock.now
        let srcLen = (height - 1) * sourceBytesPerRow + rowBytes
        let isZeroCopySrc = (Int(bitPattern: sourceBytes) % pageSize == 0)
            && (sourceBytesPerRow % align == 0)
            && (srcLen % pageSize == 0)

        let dispatch: (MTLTexture) -> Bool = { inTex in
            guard let cmdBuffer = commandQueue.makeCommandBuffer(),
                  let encoder = cmdBuffer.makeComputeCommandEncoder() else {
                return false
            }
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(inTex, index: 0)
            encoder.setTexture(outTex, index: 1)
            let tgW = max(1, min(16, pipeline.threadExecutionWidth))
            let tgH = max(1, min(16, pipeline.maxTotalThreadsPerThreadgroup / tgW))
            encoder.dispatchThreads(
                MTLSize(width: width, height: height, depth: 1),
                threadsPerThreadgroup: MTLSize(width: tgW, height: tgH, depth: 1)
            )
            encoder.endEncoding()
            cmdBuffer.commit()
            cmdBuffer.waitUntilCompleted()
            return cmdBuffer.status == .completed
        }

        let ok: Bool
        if isZeroCopySrc,
           let srcBuf = device.makeBuffer(
               bytesNoCopy: UnsafeMutableRawPointer(mutating: sourceBytes),
               length: srcLen,
               options: .storageModeShared,
               deallocator: nil
           ),
           let inTex = srcBuf.makeTexture(descriptor: inDesc, offset: 0, bytesPerRow: sourceBytesPerRow) {
            ok = dispatch(inTex)
        } else {
            let neededBytes = alignedBPR * height
            stagingLock.lock()
            defer { stagingLock.unlock() }
            let stagingBuf: MTLBuffer
            if let existing = stagingBuffer, stagingCapacity >= neededBytes {
                stagingBuf = existing
            } else {
                let allocLen = ((neededBytes + pageSize - 1) / pageSize) * pageSize
                guard let created = device.makeBuffer(length: allocLen, options: .storageModeShared) else {
                    return nil
                }
                stagingBuf = created
                if allocLen <= Self.maxStagingBufferBytes {
                    stagingBuffer = created
                    stagingCapacity = allocLen
                }
            }
            let dstBase = stagingBuf.contents()
            if sourceBytesPerRow == alignedBPR {
                Self.parallelMemcpy(dst: dstBase, src: sourceBytes, count: neededBytes)
            } else {
                for row in 0..<height {
                    memcpy(dstBase.advanced(by: row * alignedBPR), sourceBytes.advanced(by: row * sourceBytesPerRow), rowBytes)
                }
            }
            guard let inTex = stagingBuf.makeTexture(descriptor: inDesc, offset: 0, bytesPerRow: alignedBPR) else {
                return nil
            }
            ok = dispatch(inTex)
        }
        guard ok else { return nil }

        let resultData: Data
        if alignedBPR == rowBytes {
            resultData = Data(bytesNoCopy: outPtr, count: outRawSize, deallocator: .free)
            outOwnershipTransferred = true
        } else {
            let packedSize = rowBytes * height
            guard let packed = malloc(packedSize) else { return nil }
            let pDst = packed.assumingMemoryBound(to: UInt8.self)
            let pSrc = outPtr.assumingMemoryBound(to: UInt8.self)
            for row in 0..<height {
                memcpy(pDst.advanced(by: row * rowBytes), pSrc.advanced(by: row * alignedBPR), rowBytes)
            }
            resultData = Data(bytesNoCopy: packed, count: packedSize, deallocator: .free)
        }
        return (resultData, Self.elapsedMs(since: t0))
    }

    private static func convertColor(_ color: BackdropColor, to space: CGColorSpace) -> SIMD4<Float> {
        let converted = color.cgColor.converted(to: space, intent: .defaultIntent, options: nil)
        guard let comps = converted?.components else {
            return SIMD4<Float>(Float(color.red), Float(color.green), Float(color.blue), Float(color.alpha))
        }
        if comps.count >= 4 {
            return SIMD4<Float>(Float(comps[0]), Float(comps[1]), Float(comps[2]), Float(comps[3]))
        }
        if comps.count == 2 {
            let g = Float(comps[0])
            return SIMD4<Float>(g, g, g, Float(comps[1]))
        }
        return SIMD4<Float>(Float(color.red), Float(color.green), Float(color.blue), Float(color.alpha))
    }

    public func renderBackdrop(
        image: CGImage,
        config: BackdropConfig,
        pixelWidth: Int,
        pixelHeight: Int,
        zoom: Double,
        precision: BitmapPixelPrecision,
        outputColorSpace: CGColorSpace,
        sourceKnownOpaque: Bool = false
    ) -> CGImage? {
        guard pixelWidth > 0, pixelHeight > 0,
              config.glows.count <= 4,
              let device,
              let commandQueue,
              let pipeline = computePipeline(named: "aircap_backdrop_composite") else {
            return nil
        }

        let srcW = image.width
        let srcH = image.height
        let srcBPR = image.bytesPerRow
        guard srcW > 0, srcH > 0 else { return nil }

        let srcPixelFormat: MTLPixelFormat
        let outPixelFormat: MTLPixelFormat
        let srcBytesPerPixel: Int
        let outBytesPerPixel: Int
        var forceOpaqueSource: Float = sourceKnownOpaque ? 1.0 : 0.0
        let isLinearOutput: UInt32
        let order = image.bitmapInfo.intersection(.byteOrderMask)
        let alphaInfo = image.alphaInfo

        switch precision {
        case .hdrFloat16:
            guard image.bitsPerComponent == 16,
                  image.bitsPerPixel == 64,
                  image.bitmapInfo.contains(.floatComponents),
                  (order == .byteOrder16Little || order.isEmpty),
                  (image.colorSpace?.name as String?) == (CGColorSpace.extendedLinearDisplayP3 as String) else {
                return nil
            }
            if alphaInfo == .none || alphaInfo == .noneSkipLast || alphaInfo == .noneSkipFirst {
                forceOpaqueSource = 1.0
            } else if alphaInfo != .premultipliedLast {
                return nil
            }
            srcPixelFormat = .rgba16Float
            outPixelFormat = .rgba16Float
            srcBytesPerPixel = 8
            outBytesPerPixel = 8
            isLinearOutput = 1

        case .sdr8Bit:
            guard image.bitsPerComponent == 8,
                  image.bitsPerPixel == 32,
                  image.colorSpace?.name == outputColorSpace.name else {
                return nil
            }
            if order == .byteOrder32Little && (alphaInfo == .premultipliedFirst || alphaInfo == .noneSkipFirst) {
                srcPixelFormat = .bgra8Unorm
                if alphaInfo == .noneSkipFirst { forceOpaqueSource = 1.0 }
            } else if (order == .byteOrder32Big || order.isEmpty) && (alphaInfo == .premultipliedLast || alphaInfo == .noneSkipLast || alphaInfo == .none) {
                srcPixelFormat = .rgba8Unorm
                if alphaInfo == .noneSkipLast || alphaInfo == .none { forceOpaqueSource = 1.0 }
            } else {
                return nil
            }
            outPixelFormat = .rgba8Unorm
            srcBytesPerPixel = 4
            outBytesPerPixel = 4
            isLinearOutput = 0
        }

        let srcRowBytes = srcW * srcBytesPerPixel
        guard srcBPR >= srcRowBytes,
              let srcCFData = image.dataProvider?.data,
              let srcPtr = CFDataGetBytePtr(srcCFData) else {
            return nil
        }
        let (srcSpan, ov1) = (srcH - 1).multipliedReportingOverflow(by: srcBPR)
        let (srcMinLen, ov2) = srcSpan.addingReportingOverflow(srcRowBytes)
        guard !ov1, !ov2, CFDataGetLength(srcCFData) >= srcMinLen else {
            return nil
        }

        let pageSize = max(4096, Int(getpagesize()))
        let srcAlign = max(16, device.minimumLinearTextureAlignment(for: srcPixelFormat))
        let outAlign = max(16, device.minimumLinearTextureAlignment(for: outPixelFormat))

        let outBPR = ((pixelWidth * outBytesPerPixel + outAlign - 1) / outAlign) * outAlign
        let outRawSize = outBPR * pixelHeight
        let outAllocSize = ((outRawSize + pageSize - 1) / pageSize) * pageSize

        var outPtrRaw: UnsafeMutableRawPointer?
        guard posix_memalign(&outPtrRaw, pageSize, outAllocSize) == 0, let outPtr = outPtrRaw else {
            return nil
        }
        var outOwnershipTransferred = false
        defer {
            if !outOwnershipTransferred {
                free(outPtr)
            }
        }

        let outDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: outPixelFormat,
            width: pixelWidth,
            height: pixelHeight,
            mipmapped: false
        )
        outDesc.usage = [.shaderWrite]
        outDesc.storageMode = .shared
        guard let outBuf = device.makeBuffer(
            bytesNoCopy: outPtr,
            length: outAllocSize,
            options: .storageModeShared,
            deallocator: nil
        ),
        let outTex = outBuf.makeTexture(descriptor: outDesc, offset: 0, bytesPerRow: outBPR) else {
            return nil
        }

        let rectW = Double(pixelWidth)
        let rectH = Double(pixelHeight)
        let pad = config.padding * zoom
        let contentW = max(0.0, rectW - pad * 2.0)
        let contentH = max(0.0, rectH - pad * 2.0)
        let hasContent = contentW > 0 && contentH > 0
        let innerR = hasContent ? min(config.cornerRadius * zoom, min(contentW, contentH) * 0.45) : 0.0
        let outerR = config.outerCornerRadius > 0.5
            ? min(config.outerCornerRadius * zoom, min(rectW, rectH) * 0.45)
            : 0.0
        let shadowBlur = config.shadowRadius * zoom * 1.15
        let shadowOffDown = config.shadowRadius * zoom * 0.28
        let hw = max(0.75, 1.0 * zoom)

        let radians = config.gradientAngle * .pi / 180.0
        let gradHalfX = cos(radians) * rectW * 0.5
        let gradHalfY = sin(radians) * rectH * 0.5
        let gradInvLenSq = 1.0 / max(1e-6, 2.0 * (gradHalfX * gradHalfX + gradHalfY * gradHalfY))

        let topCol = Self.convertColor(config.topColor, to: outputColorSpace)
        let botCol = Self.convertColor(config.bottomColor, to: outputColorSpace)
        var glowColors = [SIMD4<Float>](repeating: .zero, count: 4)
        var glowGeos = [SIMD4<Float>](repeating: .zero, count: 4)
        for (idx, glow) in config.glows.prefix(4).enumerated() {
            glowColors[idx] = Self.convertColor(glow.color, to: outputColorSpace)
            glowGeos[idx] = SIMD4<Float>(Float(glow.center.x), Float(glow.center.y), Float(glow.radius), 0)
        }

        var params = BackdropMetalParams(
            topColor: topCol,
            bottomColor: botCol,
            glowColor0: glowColors[0],
            glowColor1: glowColors[1],
            glowColor2: glowColors[2],
            glowColor3: glowColors[3],
            glowGeo0: glowGeos[0],
            glowGeo1: glowGeos[1],
            glowGeo2: glowGeos[2],
            glowGeo3: glowGeos[3],
            contentRect: SIMD4<Float>(Float(pad), Float(pad), Float(contentW), Float(contentH)),
            radiiAndShadow: SIMD4<Float>(Float(innerR), Float(outerR), Float(shadowBlur), Float(shadowOffDown)),
            opacitiesAndGrad: SIMD4<Float>(
                Float(config.shadowOpacity),
                Float(config.borderOpacity),
                Float(config.outerHairlineOpacity),
                Float(hw)
            ),
            gradVecAndFlags: SIMD4<Float>(Float(gradHalfX), Float(gradHalfY), Float(gradInvLenSq), forceOpaqueSource),
            dims: SIMD4<UInt32>(UInt32(pixelWidth), UInt32(pixelHeight), UInt32(config.glows.count), isLinearOutput)
        )

        let srcDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: srcPixelFormat,
            width: srcW,
            height: srcH,
            mipmapped: false
        )
        srcDesc.usage = [.shaderRead]
        srcDesc.storageMode = .shared

        let srcLength = CFDataGetLength(srcCFData)
        let isZeroCopySrc = (Int(bitPattern: srcPtr) % pageSize == 0)
            && (srcBPR % srcAlign == 0)
            && (srcLength % pageSize == 0)

        let dispatchWithSrcTexture: (MTLTexture) -> Bool = { srcTex in
            guard let cmdBuffer = commandQueue.makeCommandBuffer(),
                  let encoder = cmdBuffer.makeComputeCommandEncoder() else {
                return false
            }
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(srcTex, index: 0)
            encoder.setTexture(outTex, index: 1)
            encoder.setBytes(&params, length: MemoryLayout<BackdropMetalParams>.stride, index: 0)
            let tgW = max(1, min(16, pipeline.threadExecutionWidth))
            let tgH = max(1, min(16, pipeline.maxTotalThreadsPerThreadgroup / tgW))
            encoder.dispatchThreads(
                MTLSize(width: pixelWidth, height: pixelHeight, depth: 1),
                threadsPerThreadgroup: MTLSize(width: tgW, height: tgH, depth: 1)
            )
            encoder.endEncoding()
            cmdBuffer.commit()
            cmdBuffer.waitUntilCompleted()
            return cmdBuffer.status == .completed
        }

        let succeeded: Bool
        if isZeroCopySrc,
           let srcBuf = device.makeBuffer(
               bytesNoCopy: UnsafeMutableRawPointer(mutating: srcPtr),
               length: srcLength,
               options: .storageModeShared,
               deallocator: nil
           ),
           let srcTex = srcBuf.makeTexture(descriptor: srcDesc, offset: 0, bytesPerRow: srcBPR) {
            succeeded = dispatchWithSrcTexture(srcTex)
            _ = srcCFData
        } else {
            let alignedSrcBPR = ((srcRowBytes + srcAlign - 1) / srcAlign) * srcAlign
            let neededBytes = alignedSrcBPR * srcH
            stagingLock.lock()
            defer { stagingLock.unlock() }
            let stagingBuf: MTLBuffer
            if let existing = stagingBuffer, stagingCapacity >= neededBytes {
                stagingBuf = existing
            } else {
                let allocLen = ((neededBytes + pageSize - 1) / pageSize) * pageSize
                guard let created = device.makeBuffer(length: allocLen, options: .storageModeShared) else {
                    return nil
                }
                stagingBuf = created
                if allocLen <= Self.maxStagingBufferBytes {
                    stagingBuffer = created
                    stagingCapacity = allocLen
                }
            }
            let dstBase = stagingBuf.contents()
            if srcBPR == alignedSrcBPR {
                Self.parallelMemcpy(dst: dstBase, src: srcPtr, count: srcBPR * srcH)
            } else {
                for row in 0..<srcH {
                    memcpy(dstBase.advanced(by: row * alignedSrcBPR), srcPtr.advanced(by: row * srcBPR), srcRowBytes)
                }
            }
            _ = srcCFData
            guard let srcTex = stagingBuf.makeTexture(descriptor: srcDesc, offset: 0, bytesPerRow: alignedSrcBPR) else {
                return nil
            }
            succeeded = dispatchWithSrcTexture(srcTex)
        }

        guard succeeded else { return nil }

        guard let provider = CGDataProvider(
            dataInfo: outPtr,
            data: outPtr,
            size: outRawSize,
            releaseData: { info, _, _ in free(info) }
        ) else {
            return nil
        }
        outOwnershipTransferred = true

        let outBitmapInfo: CGBitmapInfo
        let outBPC: Int
        let outBPP: Int
        switch precision {
        case .hdrFloat16:
            outBitmapInfo = CGBitmapInfo(
                rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
                    | CGBitmapInfo.floatComponents.rawValue
                    | CGBitmapInfo.byteOrder16Little.rawValue
            )
            outBPC = 16
            outBPP = 64
        case .sdr8Bit:
            outBitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
            outBPC = 8
            outBPP = 32
        }

        guard let outImage = CGImage(
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: outBPC,
            bitsPerPixel: outBPP,
            bytesPerRow: outBPR,
            space: outputColorSpace,
            bitmapInfo: outBitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else {
            return nil
        }

        if precision == .hdrFloat16, image.contentHeadroom > 1.001 {
            return BitmapContextFactory.attachingHeadroom(image.contentHeadroom, to: outImage)
        }
        return outImage
    }
}
