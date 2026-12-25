import Darwin
import Foundation
import os
import zlib

public enum StreamingPNGEncoder {
    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    private static let idatType: [UInt8] = [0x49, 0x44, 0x41, 0x54]
    private static let idatTypeCRC: uLong = {
        let type: [UInt8] = [0x49, 0x44, 0x41, 0x54]
        return type.withUnsafeBufferPointer {
            zlib.crc32(zlib.crc32(0, nil, 0), $0.baseAddress, 4)
        }
    }()
    private static let deflateBufferSize = 256 * 1024
    private static let iccpCacheLock = OSAllocatedUnfairLock<[Data: [UInt8]]>(initialState: [:])

    private static func cachedICCPPayload(for icc: Data) -> [UInt8]? {
        if let hit = iccpCacheLock.withLock({ $0[icc] }) {
            return hit
        }
        var compLen = zlib.compressBound(uLong(icc.count))
        var compBuf = [UInt8](repeating: 0, count: Int(compLen))
        let rc = icc.withUnsafeBytes { srcRaw -> Int32 in
            guard let srcPtr = srcRaw.bindMemory(to: Bytef.self).baseAddress else { return Z_DATA_ERROR }
            return compBuf.withUnsafeMutableBufferPointer { dstBuf in
                zlib.compress2(dstBuf.baseAddress, &compLen, srcPtr, uLong(icc.count), Z_DEFAULT_COMPRESSION)
            }
        }
        guard rc == Z_OK else { return nil }
        var iccp = [UInt8]([0x49, 0x43, 0x43, 0x00, 0x00]) // "ICC\0" + deflate method 0
        iccp.append(contentsOf: compBuf.prefix(Int(compLen)))
        let immutable = iccp
        iccpCacheLock.withLock { cache in
            if cache.count >= 8 {
                cache.removeAll()
            }
            cache[icc] = immutable
        }
        return immutable
    }

    private static func computeAdler32(_ base: UnsafePointer<UInt8>, count: Int) -> uLong {
        var adler = zlib.adler32(0, nil, 0)
        var offset = 0
        let maxChunk = Int(UInt32.max / 2)
        while offset < count {
            let len = min(count - offset, maxChunk)
            adler = zlib.adler32(adler, base.advanced(by: offset), uInt(len))
            offset += len
        }
        return adler
    }

    @inline(__always)
    private static func writeBE32(_ value: UInt32, into buf: inout [UInt8], at index: Int) {
        buf[index] = UInt8((value >> 24) & 0xFF)
        buf[index + 1] = UInt8((value >> 16) & 0xFF)
        buf[index + 2] = UInt8((value >> 8) & 0xFF)
        buf[index + 3] = UInt8(value & 0xFF)
    }

    private final class OutputSink {
        private let fd: Int32?
        var data: Data?
        var totalBytesWritten = 0

        init(fd: Int32) {
            self.fd = fd
            self.data = nil
        }

        init(reserveCapacity: Int) {
            self.fd = nil
            var buffer = Data()
            buffer.reserveCapacity(reserveCapacity)
            self.data = buffer
        }

        func write(_ ptr: UnsafeRawPointer, count: Int) throws {
            guard count > 0 else { return }
            if let fd {
                var offset = 0
                while offset < count {
                    let n = Darwin.write(fd, ptr.advanced(by: offset), count - offset)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw StripStagingError.diskWriteFailed
                    }
                    if n == 0 {
                        throw StripStagingError.diskWriteFailed
                    }
                    offset += n
                }
            } else {
                data?.append(ptr.assumingMemoryBound(to: UInt8.self), count: count)
            }
            totalBytesWritten += count
        }
    }

    private final class CompressedBand: @unchecked Sendable {
        var payload: UnsafeMutablePointer<UInt8>?
        var capacity: Int
        var length: Int
        var adler: uLong
        var uncompressedLen: Int
        var crc: uLong
        var isFinal: Bool

        init(
            payload: UnsafeMutablePointer<UInt8>? = nil,
            capacity: Int = 0,
            length: Int = 0,
            adler: uLong = 0,
            uncompressedLen: Int = 0,
            crc: uLong = 0,
            isFinal: Bool = false
        ) {
            self.payload = payload
            self.capacity = capacity
            self.length = length
            self.adler = adler
            self.uncompressedLen = uncompressedLen
            self.crc = crc
            self.isFinal = isFinal
        }

        deinit {
            payload?.deallocate()
        }
    }

    private final class ParallelState: @unchecked Sendable {
        let condition = NSCondition()
        var completed: [Int: CompressedBand] = [:]
        var inFlight = 0
        var workerError: Error?
    }

    public static func writePNG(
        to url: URL,
        width: Int,
        height: Int,
        scale: Double,
        bandHeight: Int = 256,
        iccProfileData: Data? = nil,
        streamBands: (Int, (Int, Int, UnsafeBufferPointer<UInt8>) throws -> Void) throws -> Void
    ) throws -> Int {
        guard width > 0, height > 0 else {
            throw StripStagingError.invalidDimensions
        }
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else {
            throw StripStagingError.diskWriteFailed
        }
        var succeeded = false
        defer {
            _ = Darwin.close(fd)
            if !succeeded {
                _ = Darwin.unlink(url.path)
            }
        }

        let sink = OutputSink(fd: fd)
        try encode(
            width: width,
            height: height,
            scale: scale,
            bandHeight: bandHeight,
            iccProfileData: iccProfileData,
            sink: sink,
            streamBands: streamBands
        )
        succeeded = true
        return sink.totalBytesWritten
    }

    public static func encodePNGData(
        width: Int,
        height: Int,
        scale: Double,
        bandHeight: Int = 256,
        iccProfileData: Data? = nil,
        streamBands: (Int, (Int, Int, UnsafeBufferPointer<UInt8>) throws -> Void) throws -> Void
    ) throws -> Data {
        guard width > 0, height > 0 else {
            throw StripStagingError.invalidDimensions
        }
        let sink = OutputSink(reserveCapacity: min(8 * 1024 * 1024, max(64 * 1024, width * height)))
        try encode(
            width: width,
            height: height,
            scale: scale,
            bandHeight: bandHeight,
            iccProfileData: iccProfileData,
            sink: sink,
            streamBands: streamBands
        )
        return sink.data ?? Data()
    }

    private static func filterBandSub(
        src: UnsafePointer<UInt8>,
        srcBytesPerRow: Int? = nil,
        rowCount: Int,
        width: Int,
        into dst: UnsafeMutablePointer<UInt8>
    ) {
        let rowBytes = width &* 4
        let srcStride = srcBytesPerRow ?? rowBytes
        let dstStride = 1 &+ rowBytes

        for r in 0..<rowCount {
            let srcRow = src.advanced(by: r &* srcStride)
            let dstRow = dst.advanced(by: r &* dstStride)
            dstRow[0] = 1 // PNG Sub filter

            // Fast check whether the entire row is opaque (alpha == 255 for every pixel).
            var allOpaque = true
            var p = 0
            #if _endian(little)
            let srcRaw = UnsafeRawPointer(srcRow)
            while p &+ 1 < width {
                let pair = srcRaw.loadUnaligned(fromByteOffset: p &* 4, as: UInt64.self)
                if (pair & 0xFF00_0000_FF00_0000) != 0xFF00_0000_FF00_0000 {
                    allOpaque = false
                    break
                }
                p &+= 2
            }
            if allOpaque, p < width, srcRow[p &* 4 &+ 3] != 255 {
                allOpaque = false
            }
            #else
            while p < width {
                if srcRow[p &* 4 &+ 3] != 255 {
                    allOpaque = false
                    break
                }
                p &+= 1
            }
            #endif

            if allOpaque {
                // First pixel has prev = (0, 0, 0, 0).
                dstRow[1] = srcRow[0]
                dstRow[2] = srcRow[1]
                dstRow[3] = srcRow[2]
                dstRow[4] = srcRow[3]

                let srcRawPtr = UnsafeRawPointer(srcRow)
                let dstRawPtr = UnsafeMutableRawPointer(dstRow)
                var i = 4
                while i &+ 16 <= rowBytes {
                    let cur = srcRawPtr.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
                    let prev = srcRawPtr.loadUnaligned(fromByteOffset: i &- 4, as: SIMD16<UInt8>.self)
                    dstRawPtr.storeBytes(of: cur &- prev, toByteOffset: 1 &+ i, as: SIMD16<UInt8>.self)
                    i &+= 16
                }
                while i < rowBytes {
                    dstRow[1 &+ i] = srcRow[i] &- srcRow[i &- 4]
                    i &+= 1
                }
            } else {
                var prevR: UInt8 = 0
                var prevG: UInt8 = 0
                var prevB: UInt8 = 0
                var prevA: UInt8 = 0
                var di = 1
                var si = 0
                for _ in 0..<width {
                    let rawR = srcRow[si]
                    let rawG = srcRow[si &+ 1]
                    let rawB = srcRow[si &+ 2]
                    let a = srcRow[si &+ 3]
                    let ur: UInt8
                    let ug: UInt8
                    let ub: UInt8
                    if a == 255 {
                        ur = rawR; ug = rawG; ub = rawB
                    } else if a == 0 {
                        ur = 0; ug = 0; ub = 0
                    } else {
                        let ai = Int(a)
                        let half = ai >> 1
                        ur = UInt8(min(255, (Int(rawR) * 255 + half) / ai))
                        ug = UInt8(min(255, (Int(rawG) * 255 + half) / ai))
                        ub = UInt8(min(255, (Int(rawB) * 255 + half) / ai))
                    }
                    dstRow[di] = ur &- prevR
                    dstRow[di &+ 1] = ug &- prevG
                    dstRow[di &+ 2] = ub &- prevB
                    dstRow[di &+ 3] = a &- prevA
                    prevR = ur; prevG = ug; prevB = ub; prevA = a
                    di &+= 4
                    si &+= 4
                }
            }
        }
    }

    private static func compressDeflateBuffer(
        filtered: UnsafeMutablePointer<UInt8>,
        filteredCount: Int,
        bandIndex: Int,
        isFinal: Bool
    ) throws -> CompressedBand {
        let bandAdler = computeAdler32(filtered, count: filteredCount)

        var zs = z_stream()
        let initStatus = deflateInit2_(
            &zs,
            Z_BEST_SPEED,
            Z_DEFLATED,
            -15,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else {
            throw StripStagingError.imageAssemblyFailed
        }
        defer { deflateEnd(&zs) }

        let headerSize = (bandIndex == 0) ? 2 : 0
        let trailerReserve = isFinal ? 4 : 0
        var capacity = headerSize + Int(deflateBound(&zs, uLong(filteredCount))) + 64 + trailerReserve
        var payload = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        var transferred = false
        defer {
            if !transferred {
                payload.deallocate()
            }
        }
        if bandIndex == 0 {
            payload[0] = 0x78
            payload[1] = 0x01
        }
        var outLen = headerSize
        let flushMode: Int32 = isFinal ? Z_FINISH : Z_SYNC_FLUSH

        zs.next_in = filtered
        zs.avail_in = uInt(filteredCount)
        while true {
            if capacity - outLen - trailerReserve < 1024 {
                let extra = max(4096, capacity / 2)
                let newCapacity = capacity + extra
                let newPayload = UnsafeMutablePointer<UInt8>.allocate(capacity: newCapacity)
                newPayload.initialize(from: payload, count: outLen)
                payload.deallocate()
                payload = newPayload
                capacity = newCapacity
            }
            let avail = capacity - outLen - trailerReserve
            zs.next_out = payload.advanced(by: outLen)
            zs.avail_out = uInt(avail)
            let rc = deflate(&zs, flushMode)
            outLen = capacity - trailerReserve - Int(zs.avail_out)
            if isFinal {
                if rc == Z_STREAM_END { break }
                guard rc == Z_OK else { throw StripStagingError.imageAssemblyFailed }
            } else {
                guard rc == Z_OK else { throw StripStagingError.imageAssemblyFailed }
                if zs.avail_in == 0 && zs.avail_out > 0 { break }
            }
        }

        let crc: uLong = isFinal ? 0 : zlib.crc32(idatTypeCRC, payload, uInt(outLen))
        transferred = true
        return CompressedBand(
            payload: payload,
            capacity: capacity,
            length: outLen,
            adler: bandAdler,
            uncompressedLen: filteredCount,
            crc: crc,
            isFinal: isFinal
        )
    }

    private static func compressBandRaw(
        rgba: [UInt8],
        rowCount: Int,
        width: Int,
        bandIndex: Int,
        isFinal: Bool
    ) throws -> CompressedBand {
        let rowBytes = width &* 4
        let filteredCount = rowCount &* (1 &+ rowBytes)
        let filtered = UnsafeMutablePointer<UInt8>.allocate(capacity: filteredCount)
        defer { filtered.deallocate() }
        rgba.withUnsafeBufferPointer { srcBuf in
            guard let srcBase = srcBuf.baseAddress else { return }
            filterBandSub(src: srcBase, rowCount: rowCount, width: width, into: filtered)
        }
        return try compressDeflateBuffer(
            filtered: filtered,
            filteredCount: filteredCount,
            bandIndex: bandIndex,
            isFinal: isFinal
        )
    }

    public static func encodeContiguousRGBA8Data(
        width: Int,
        height: Int,
        scale: Double,
        bytesPerRow: Int,
        iccProfileData: Data?,
        sourcePointer: UnsafePointer<UInt8>
    ) throws -> Data {
        let rowBytes = width &* 4
        guard width > 0, height > 0, bytesPerRow >= rowBytes else {
            throw StripStagingError.invalidDimensions
        }

        let bands = min(8, max(1, height))
        let results = (0..<bands).map { _ in CompressedBand() }
        let srcAddr = UInt(bitPattern: sourcePointer)
        let failed = OSAllocatedUnfairLock<Error?>(initialState: nil)

        DispatchQueue.concurrentPerform(iterations: bands) { b in
            let y0 = (b * height) / bands
            let y1 = ((b + 1) * height) / bands
            let rows = y1 - y0
            guard rows > 0 else { return }
            let filteredCount = rows &* (1 &+ rowBytes)
            let filtered = UnsafeMutablePointer<UInt8>.allocate(capacity: filteredCount)
            defer { filtered.deallocate() }
            let base = UnsafePointer<UInt8>(bitPattern: srcAddr)!.advanced(by: y0 &* bytesPerRow)
            filterBandSub(src: base, srcBytesPerRow: bytesPerRow, rowCount: rows, width: width, into: filtered)
            do {
                let band = try compressDeflateBuffer(
                    filtered: filtered,
                    filteredCount: filteredCount,
                    bandIndex: b,
                    isFinal: (b == bands - 1)
                )
                let slot = results[b]
                slot.payload = band.payload
                slot.capacity = band.capacity
                slot.length = band.length
                slot.adler = band.adler
                slot.uncompressedLen = band.uncompressedLen
                slot.crc = band.crc
                slot.isFinal = band.isFinal
                band.payload = nil
            } catch {
                failed.withLock { if $0 == nil { $0 = error } }
            }
        }
        if let err = failed.withLock({ $0 }) {
            throw err
        }

        return try assemblePNGData(
            width: width,
            height: height,
            bitDepth: 8,
            scale: scale,
            iccProfileData: iccProfileData,
            cicp: nil,
            bands: results
        )
    }

    public static func encodePNG16Data(
        width: Int,
        height: Int,
        scale: Double,
        bytesPerRow: Int,
        isBigEndian: Bool,
        isPremultiplied: Bool,
        iccProfileData: Data?,
        cicp: (UInt8, UInt8, UInt8, UInt8)?,
        sourcePointer: UnsafePointer<UInt8>
    ) throws -> Data {
        let rowBytes = width &* 8
        guard width > 0, height > 0, bytesPerRow >= rowBytes else {
            throw StripStagingError.invalidDimensions
        }

        let bands = min(8, max(1, height))
        let results = (0..<bands).map { _ in CompressedBand() }
        let srcAddr = UInt(bitPattern: sourcePointer)
        let fStride = 1 &+ rowBytes
        let failed = OSAllocatedUnfairLock<Error?>(initialState: nil)

        DispatchQueue.concurrentPerform(iterations: bands) { b in
            let y0 = (b * height) / bands
            let y1 = ((b + 1) * height) / bands
            let rows = y1 - y0
            guard rows > 0 else { return }
            let filteredCount = rows &* fStride
            let filtered = UnsafeMutablePointer<UInt8>.allocate(capacity: filteredCount)
            defer { filtered.deallocate() }
            let base = UnsafePointer<UInt8>(bitPattern: srcAddr)!

            for r in 0..<rows {
                let sRow = UnsafeRawPointer(base.advanced(by: (y0 &+ r) &* bytesPerRow))
                let dRow = filtered.advanced(by: r &* fStride)
                dRow[0] = 1 // PNG Sub filter (bpp = 8 bytes)
                let s16 = sRow.assumingMemoryBound(to: UInt16.self)

                var allOpaque = true
                var px = 0
                while px < width {
                    if s16[px &* 4 &+ 3] != 0xFFFF {
                        allOpaque = false
                        break
                    }
                    px &+= 1
                }

                let dRaw = UnsafeMutableRawPointer(dRow.advanced(by: 1))
                if allOpaque && isBigEndian {
                    dRaw.storeBytes(of: sRow.loadUnaligned(as: UInt64.self), as: UInt64.self)
                    var off = 8
                    while off &+ 16 <= rowBytes {
                        let cur = sRow.loadUnaligned(fromByteOffset: off, as: SIMD16<UInt8>.self)
                        let prev = sRow.loadUnaligned(fromByteOffset: off &- 8, as: SIMD16<UInt8>.self)
                        dRaw.storeBytes(of: cur &- prev, toByteOffset: off, as: SIMD16<UInt8>.self)
                        off &+= 16
                    }
                    while off < rowBytes {
                        dRow[1 &+ off] = sRow.load(fromByteOffset: off, as: UInt8.self) &- sRow.load(fromByteOffset: off &- 8, as: UInt8.self)
                        off &+= 1
                    }
                } else {
                    var prev = SIMD8<UInt8>.zero
                    for i in 0..<width {
                        let rawR = isBigEndian ? UInt16(bigEndian: s16[i &* 4]) : s16[i &* 4]
                        let rawG = isBigEndian ? UInt16(bigEndian: s16[i &* 4 &+ 1]) : s16[i &* 4 &+ 1]
                        let rawB = isBigEndian ? UInt16(bigEndian: s16[i &* 4 &+ 2]) : s16[i &* 4 &+ 2]
                        let a = isBigEndian ? UInt16(bigEndian: s16[i &* 4 &+ 3]) : s16[i &* 4 &+ 3]
                        let ur: UInt16
                        let ug: UInt16
                        let ub: UInt16
                        if !isPremultiplied || a == 65_535 {
                            ur = rawR; ug = rawG; ub = rawB
                        } else if a == 0 {
                            ur = 0; ug = 0; ub = 0
                        } else {
                            let ai = UInt64(a)
                            let half = ai >> 1
                            ur = UInt16(min(65_535, (UInt64(rawR) * 65_535 + half) / ai))
                            ug = UInt16(min(65_535, (UInt64(rawG) * 65_535 + half) / ai))
                            ub = UInt16(min(65_535, (UInt64(rawB) * 65_535 + half) / ai))
                        }
                        let curBE = SIMD4<UInt16>(ur.bigEndian, ug.bigEndian, ub.bigEndian, a.bigEndian)
                        let cur8 = unsafeBitCast(curBE, to: SIMD8<UInt8>.self)
                        dRaw.storeBytes(of: cur8 &- prev, toByteOffset: i &* 8, as: SIMD8<UInt8>.self)
                        prev = cur8
                    }
                }
            }

            do {
                let band = try compressDeflateBuffer(
                    filtered: filtered,
                    filteredCount: filteredCount,
                    bandIndex: b,
                    isFinal: (b == bands - 1)
                )
                let slot = results[b]
                slot.payload = band.payload
                slot.capacity = band.capacity
                slot.length = band.length
                slot.adler = band.adler
                slot.uncompressedLen = band.uncompressedLen
                slot.crc = band.crc
                slot.isFinal = band.isFinal
                band.payload = nil
            } catch {
                failed.withLock { if $0 == nil { $0 = error } }
            }
        }
        if let err = failed.withLock({ $0 }) {
            throw err
        }

        return try assemblePNGData(
            width: width,
            height: height,
            bitDepth: 16,
            scale: scale,
            iccProfileData: iccProfileData,
            cicp: cicp,
            bands: results
        )
    }

    private static func assemblePNGData(
        width: Int,
        height: Int,
        bitDepth: UInt8,
        scale: Double,
        iccProfileData: Data?,
        cicp: (UInt8, UInt8, UInt8, UInt8)?,
        bands: [CompressedBand]
    ) throws -> Data {
        let estSize = bands.reduce(4096) { $0 + $1.length + 16 }
        let sink = OutputSink(reserveCapacity: estSize)
        var lenBuf = [UInt8](repeating: 0, count: 4)
        var crcBuf = [UInt8](repeating: 0, count: 4)

        func writeChunk(type: [UInt8], payload: UnsafeRawPointer?, length: Int, precomputedCRC: uLong? = nil) throws {
            writeBE32(UInt32(length), into: &lenBuf, at: 0)
            try lenBuf.withUnsafeBytes { try sink.write($0.baseAddress!, count: 4) }
            try type.withUnsafeBytes { try sink.write($0.baseAddress!, count: 4) }
            let crc: uLong
            if let precomputedCRC {
                if length > 0, let payload {
                    try sink.write(payload, count: length)
                }
                crc = precomputedCRC
            } else {
                var computed = type.withUnsafeBufferPointer {
                    zlib.crc32(zlib.crc32(0, nil, 0), $0.baseAddress, 4)
                }
                if length > 0, let payload {
                    try sink.write(payload, count: length)
                    computed = zlib.crc32(computed, payload.assumingMemoryBound(to: Bytef.self), uInt(length))
                }
                crc = computed
            }
            writeBE32(UInt32(crc & 0xFFFF_FFFF), into: &crcBuf, at: 0)
            try crcBuf.withUnsafeBytes { try sink.write($0.baseAddress!, count: 4) }
        }

        try pngSignature.withUnsafeBytes { try sink.write($0.baseAddress!, count: $0.count) }

        var ihdr = [UInt8](repeating: 0, count: 13)
        writeBE32(UInt32(width), into: &ihdr, at: 0)
        writeBE32(UInt32(height), into: &ihdr, at: 4)
        ihdr[8] = bitDepth
        ihdr[9] = 6  // RGBA
        ihdr[10] = 0
        ihdr[11] = 0
        ihdr[12] = 0
        try ihdr.withUnsafeBytes { try writeChunk(type: [0x49, 0x48, 0x44, 0x52], payload: $0.baseAddress, length: 13) }

        if let icc = iccProfileData, !icc.isEmpty, let iccp = cachedICCPPayload(for: icc) {
            try iccp.withUnsafeBytes { try writeChunk(type: [0x69, 0x43, 0x43, 0x50], payload: $0.baseAddress, length: iccp.count) }
        } else if cicp == nil {
            let srgb: [UInt8] = [0]
            try srgb.withUnsafeBytes { try writeChunk(type: [0x73, 0x52, 0x47, 0x42], payload: $0.baseAddress, length: 1) }
        }

        if let cicp {
            let payload: [UInt8] = [cicp.0, cicp.1, cicp.2, cicp.3]
            try payload.withUnsafeBytes { try writeChunk(type: [0x63, 0x49, 0x43, 0x50], payload: $0.baseAddress, length: 4) }
        }

        let ppm = UInt32(clamping: Int64((72.0 * max(1.0, scale) / 0.0254).rounded()))
        var phys = [UInt8](repeating: 0, count: 9)
        writeBE32(ppm, into: &phys, at: 0)
        writeBE32(ppm, into: &phys, at: 4)
        phys[8] = 1
        try phys.withUnsafeBytes { try writeChunk(type: [0x70, 0x48, 0x59, 0x73], payload: $0.baseAddress, length: 9) }

        var combinedAdler = zlib.adler32(0, nil, 0)
        for (idx, band) in bands.enumerated() where band.uncompressedLen > 0 {
            combinedAdler = (idx == 0)
                ? band.adler
                : zlib.adler32_combine(combinedAdler, band.adler, CLong(band.uncompressedLen))
            guard let ptr = band.payload else { continue }
            if band.isFinal {
                let totalLen = band.length + 4
                let a = UInt32(combinedAdler & 0xFFFF_FFFF)
                ptr[band.length] = UInt8((a >> 24) & 0xFF)
                ptr[band.length + 1] = UInt8((a >> 16) & 0xFF)
                ptr[band.length + 2] = UInt8((a >> 8) & 0xFF)
                ptr[band.length + 3] = UInt8(a & 0xFF)
                let finalCRC = zlib.crc32(idatTypeCRC, ptr, uInt(totalLen))
                try writeChunk(type: idatType, payload: ptr, length: totalLen, precomputedCRC: finalCRC)
            } else if band.length > 0 {
                try writeChunk(type: idatType, payload: ptr, length: band.length, precomputedCRC: band.crc)
            }
        }

        try writeChunk(type: [0x49, 0x45, 0x4E, 0x44], payload: nil, length: 0)
        return sink.data ?? Data()
    }

    private static func encode(
        width: Int,
        height: Int,
        scale: Double,
        bandHeight: Int,
        iccProfileData: Data?,
        sink: OutputSink,
        streamBands: (Int, (Int, Int, UnsafeBufferPointer<UInt8>) throws -> Void) throws -> Void
    ) throws {
        var lenBuf = [UInt8](repeating: 0, count: 4)
        var crcBuf = [UInt8](repeating: 0, count: 4)

        func writeChunk(type: [UInt8], payload: UnsafeRawPointer?, length: Int, precomputedCRC: uLong? = nil) throws {
            writeBE32(UInt32(length), into: &lenBuf, at: 0)
            try lenBuf.withUnsafeBytes { try sink.write($0.baseAddress!, count: 4) }
            try type.withUnsafeBytes { try sink.write($0.baseAddress!, count: 4) }
            let crc: uLong
            if let precomputedCRC {
                if length > 0, let payload {
                    try sink.write(payload, count: length)
                }
                crc = precomputedCRC
            } else {
                var computed = type.withUnsafeBufferPointer {
                    zlib.crc32(zlib.crc32(0, nil, 0), $0.baseAddress, 4)
                }
                if length > 0, let payload {
                    try sink.write(payload, count: length)
                    computed = zlib.crc32(computed, payload.assumingMemoryBound(to: Bytef.self), uInt(length))
                }
                crc = computed
            }
            writeBE32(UInt32(crc & 0xFFFF_FFFF), into: &crcBuf, at: 0)
            try crcBuf.withUnsafeBytes { try sink.write($0.baseAddress!, count: 4) }
        }

        // Signature
        try pngSignature.withUnsafeBytes { try sink.write($0.baseAddress!, count: $0.count) }

        // IHDR: 8-bit RGBA, non-interlaced
        var ihdr = [UInt8](repeating: 0, count: 13)
        writeBE32(UInt32(width), into: &ihdr, at: 0)
        writeBE32(UInt32(height), into: &ihdr, at: 4)
        ihdr[8] = 8  // bit depth
        ihdr[9] = 6  // color type RGBA
        ihdr[10] = 0 // compression deflate
        ihdr[11] = 0 // filter method 0
        ihdr[12] = 0 // interlace none
        try ihdr.withUnsafeBytes { try writeChunk(type: [0x49, 0x48, 0x44, 0x52], payload: $0.baseAddress, length: 13) }

        if let icc = iccProfileData, !icc.isEmpty {
            if let iccp = cachedICCPPayload(for: icc) {
                try iccp.withUnsafeBytes { try writeChunk(type: [0x69, 0x43, 0x43, 0x50], payload: $0.baseAddress, length: iccp.count) }
            } else {
                let srgb: [UInt8] = [0]
                try srgb.withUnsafeBytes { try writeChunk(type: [0x73, 0x52, 0x47, 0x42], payload: $0.baseAddress, length: 1) }
            }
        } else {
            // sRGB perceptual intent
            let srgb: [UInt8] = [0]
            try srgb.withUnsafeBytes { try writeChunk(type: [0x73, 0x52, 0x47, 0x42], payload: $0.baseAddress, length: 1) }
        }

        // pHYs (pixels per meter matching 72 * scale DPI)
        let ppm = UInt32(clamping: Int64((72.0 * max(1.0, scale) / 0.0254).rounded()))
        var phys = [UInt8](repeating: 0, count: 9)
        writeBE32(ppm, into: &phys, at: 0)
        writeBE32(ppm, into: &phys, at: 4)
        phys[8] = 1 // meter
        try phys.withUnsafeBytes { try writeChunk(type: [0x70, 0x48, 0x59, 0x73], payload: $0.baseAddress, length: 9) }

        let rowBytes = width &* 4
        let effectiveBandHeight = max(32, min(max(1, bandHeight), max(64, (1024 * 1024) / max(1, rowBytes))))

        if height <= effectiveBandHeight * 2 {
            // Small-image synchronous fast path: feed each SIMD-filtered band in a single deflate call.
            var zstream = z_stream()
            let initStatus = deflateInit_(&zstream, Z_BEST_SPEED, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
            guard initStatus == Z_OK else {
                throw StripStagingError.imageAssemblyFailed
            }
            defer { deflateEnd(&zstream) }

            var filteredBand: [UInt8] = []
            var deflateOut = [UInt8](repeating: 0, count: deflateBufferSize)
            var idatBuffered = 0

            func flushIDAT() throws {
                guard idatBuffered > 0 else { return }
                let count = idatBuffered
                try deflateOut.withUnsafeBytes {
                    try writeChunk(type: idatType, payload: $0.baseAddress, length: count)
                }
                idatBuffered = 0
            }

            var totalRowsWritten = 0
            try streamBands(effectiveBandHeight) { _, rowCount, rgbaBuf in
                guard rowCount > 0, let base = rgbaBuf.baseAddress, rgbaBuf.count >= rowCount * rowBytes else {
                    throw StripStagingError.imageAssemblyFailed
                }
                guard totalRowsWritten + rowCount <= height else {
                    throw StripStagingError.imageAssemblyFailed
                }
                let needed = rowCount &* (1 &+ rowBytes)
                if filteredBand.count < needed {
                    filteredBand = [UInt8](repeating: 0, count: needed)
                }
                filteredBand.withUnsafeMutableBufferPointer { dstBuf in
                    guard let dstBase = dstBuf.baseAddress else { return }
                    filterBandSub(src: base, rowCount: rowCount, width: width, into: dstBase)
                }
                try filteredBand.withUnsafeMutableBufferPointer { inBuf in
                    zstream.next_in = inBuf.baseAddress
                    zstream.avail_in = uInt(needed)
                    while zstream.avail_in > 0 {
                        let rc: Int32 = deflateOut.withUnsafeMutableBufferPointer { outBuf in
                            let avail = outBuf.count - idatBuffered
                            zstream.next_out = outBuf.baseAddress?.advanced(by: idatBuffered)
                            zstream.avail_out = uInt(avail)
                            let res = deflate(&zstream, Z_NO_FLUSH)
                            idatBuffered = outBuf.count - Int(zstream.avail_out)
                            return res
                        }
                        guard rc == Z_OK else {
                            throw StripStagingError.imageAssemblyFailed
                        }
                        if idatBuffered == deflateBufferSize {
                            try flushIDAT()
                        }
                    }
                }
                totalRowsWritten += rowCount
            }

            guard totalRowsWritten == height else {
                throw StripStagingError.imageAssemblyFailed
            }

            zstream.next_in = nil
            zstream.avail_in = 0
            while true {
                let rc: Int32 = deflateOut.withUnsafeMutableBufferPointer { outBuf in
                    let avail = outBuf.count - idatBuffered
                    zstream.next_out = outBuf.baseAddress?.advanced(by: idatBuffered)
                    zstream.avail_out = uInt(avail)
                    let res = deflate(&zstream, Z_FINISH)
                    idatBuffered = outBuf.count - Int(zstream.avail_out)
                    return res
                }
                if rc == Z_STREAM_END {
                    try flushIDAT()
                    break
                }
                guard rc == Z_OK else {
                    throw StripStagingError.imageAssemblyFailed
                }
                if idatBuffered == deflateBufferSize {
                    try flushIDAT()
                }
            }
        } else {
            // Tall-image bounded parallel path: SIMD Sub filter + raw deflate + adler32_combine.
            let maxInFlight = min(8, max(2, ProcessInfo.processInfo.activeProcessorCount))
            let queue = DispatchQueue.global(qos: .userInitiated)
            let group = DispatchGroup()
            let state = ParallelState()
            defer { group.wait() }

            var nextBandIndex = 0
            var nextWriteIndex = 0
            var totalRowsSeen = 0
            var combinedAdler = zlib.adler32(0, nil, 0)

            func writeReadyBands(waitForAll: Bool) throws {
                while true {
                    let ready: CompressedBand?
                    let err: Error?
                    state.condition.lock()
                    if let band = state.completed.removeValue(forKey: nextWriteIndex) {
                        ready = band
                        err = nil
                    } else if let e = state.workerError {
                        ready = nil
                        err = e
                    } else if waitForAll && nextWriteIndex < nextBandIndex {
                        state.condition.wait()
                        state.condition.unlock()
                        continue
                    } else {
                        ready = nil
                        err = nil
                    }
                    state.condition.unlock()

                    if let err {
                        throw err
                    }
                    guard let band = ready, let ptr = band.payload else {
                        return
                    }

                    let bandIndex = nextWriteIndex
                    nextWriteIndex += 1
                    combinedAdler = (bandIndex == 0)
                        ? band.adler
                        : zlib.adler32_combine(combinedAdler, band.adler, CLong(band.uncompressedLen))

                    if band.isFinal {
                        let totalLen = band.length + 4
                        let a = UInt32(combinedAdler & 0xFFFF_FFFF)
                        ptr[band.length] = UInt8((a >> 24) & 0xFF)
                        ptr[band.length + 1] = UInt8((a >> 16) & 0xFF)
                        ptr[band.length + 2] = UInt8((a >> 8) & 0xFF)
                        ptr[band.length + 3] = UInt8(a & 0xFF)
                        let finalCRC = zlib.crc32(idatTypeCRC, ptr, uInt(totalLen))
                        try writeChunk(type: idatType, payload: ptr, length: totalLen, precomputedCRC: finalCRC)
                    } else if band.length > 0 {
                        try writeChunk(type: idatType, payload: ptr, length: band.length, precomputedCRC: band.crc)
                    }

                    state.condition.lock()
                    state.inFlight -= 1
                    state.condition.broadcast()
                    state.condition.unlock()
                }
            }

            try streamBands(effectiveBandHeight) { _, rowCount, rgbaBuf in
                guard rowCount > 0, let base = rgbaBuf.baseAddress, rgbaBuf.count >= rowCount * rowBytes else {
                    throw StripStagingError.imageAssemblyFailed
                }
                guard totalRowsSeen + rowCount <= height else {
                    throw StripStagingError.imageAssemblyFailed
                }

                // Backpressure: drain contiguous finished bands before dispatching more than maxInFlight.
                while true {
                    try writeReadyBands(waitForAll: false)
                    state.condition.lock()
                    if let err = state.workerError {
                        state.condition.unlock()
                        throw err
                    }
                    if state.inFlight < maxInFlight {
                        state.inFlight += 1
                        state.condition.unlock()
                        break
                    }
                    if state.completed[nextWriteIndex] != nil {
                        state.condition.unlock()
                        continue
                    }
                    state.condition.wait()
                    state.condition.unlock()
                }

                let bandIndex = nextBandIndex
                nextBandIndex += 1
                totalRowsSeen += rowCount
                let isFinal = (totalRowsSeen == height)
                let byteCount = rowCount &* rowBytes
                let bandCopy = Array(UnsafeBufferPointer(start: base, count: byteCount))

                group.enter()
                queue.async {
                    defer { group.leave() }
                    do {
                        let compressed = try compressBandRaw(
                            rgba: bandCopy,
                            rowCount: rowCount,
                            width: width,
                            bandIndex: bandIndex,
                            isFinal: isFinal
                        )
                        state.condition.lock()
                        state.completed[bandIndex] = compressed
                        state.condition.broadcast()
                        state.condition.unlock()
                    } catch {
                        state.condition.lock()
                        if state.workerError == nil {
                            state.workerError = error
                        }
                        state.condition.broadcast()
                        state.condition.unlock()
                    }
                }
            }

            guard totalRowsSeen == height else {
                throw StripStagingError.imageAssemblyFailed
            }
            try writeReadyBands(waitForAll: true)
        }

        // IEND
        try writeChunk(type: [0x49, 0x45, 0x4E, 0x44], payload: nil, length: 0)
    }
}
