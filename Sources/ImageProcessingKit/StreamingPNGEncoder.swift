import Darwin
import Foundation
import zlib

public enum StreamingPNGEncoder {
    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    private static let deflateBufferSize = 256 * 1024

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

    public static func writePNG(
        to url: URL,
        width: Int,
        height: Int,
        scale: Double,
        bandHeight: Int = 256,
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
            sink: sink,
            streamBands: streamBands
        )
        return sink.data ?? Data()
    }

    private static func encode(
        width: Int,
        height: Int,
        scale: Double,
        bandHeight: Int,
        sink: OutputSink,
        streamBands: (Int, (Int, Int, UnsafeBufferPointer<UInt8>) throws -> Void) throws -> Void
    ) throws {
        @inline(__always)
        func writeBE32(_ value: UInt32, into buf: inout [UInt8], at index: Int) {
            buf[index] = UInt8((value >> 24) & 0xFF)
            buf[index + 1] = UInt8((value >> 16) & 0xFF)
            buf[index + 2] = UInt8((value >> 8) & 0xFF)
            buf[index + 3] = UInt8(value & 0xFF)
        }

        var lenBuf = [UInt8](repeating: 0, count: 4)
        var crcBuf = [UInt8](repeating: 0, count: 4)
        func writeChunk(type: [UInt8], payload: UnsafeRawPointer?, length: Int) throws {
            writeBE32(UInt32(length), into: &lenBuf, at: 0)
            try lenBuf.withUnsafeBytes { try sink.write($0.baseAddress!, count: 4) }
            try type.withUnsafeBytes { try sink.write($0.baseAddress!, count: 4) }
            var crc = zlib.crc32(0, nil, 0)
            crc = type.withUnsafeBufferPointer { zlib.crc32(crc, $0.baseAddress, 4) }
            if length > 0, let payload {
                try sink.write(payload, count: length)
                crc = zlib.crc32(crc, payload.assumingMemoryBound(to: Bytef.self), uInt(length))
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

        // sRGB perceptual intent
        let srgb: [UInt8] = [0]
        try srgb.withUnsafeBytes { try writeChunk(type: [0x73, 0x52, 0x47, 0x42], payload: $0.baseAddress, length: 1) }

        // pHYs (pixels per meter matching 72 * scale DPI)
        let ppm = UInt32(clamping: Int64((72.0 * max(1.0, scale) / 0.0254).rounded()))
        var phys = [UInt8](repeating: 0, count: 9)
        writeBE32(ppm, into: &phys, at: 0)
        writeBE32(ppm, into: &phys, at: 4)
        phys[8] = 1 // meter
        try phys.withUnsafeBytes { try writeChunk(type: [0x70, 0x48, 0x59, 0x73], payload: $0.baseAddress, length: 9) }

        // Streaming zlib IDAT chunks (constant O(1) memory)
        var zstream = z_stream()
        let initStatus = deflateInit_(&zstream, Z_BEST_SPEED, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else {
            throw StripStagingError.imageAssemblyFailed
        }
        defer { deflateEnd(&zstream) }

        let rowBytes = width * 4
        var filteredRow = [UInt8](repeating: 0, count: 1 + rowBytes)
        filteredRow[0] = 1 // PNG Sub filter
        var deflateOut = [UInt8](repeating: 0, count: deflateBufferSize)
        var idatBuffered = 0
        let idatType: [UInt8] = [0x49, 0x44, 0x41, 0x54]

        func flushIDAT() throws {
            guard idatBuffered > 0 else { return }
            let count = idatBuffered
            try deflateOut.withUnsafeBytes {
                try writeChunk(type: idatType, payload: $0.baseAddress, length: count)
            }
            idatBuffered = 0
        }

        func feedFilteredRow() throws {
            try filteredRow.withUnsafeMutableBufferPointer { inBuf in
                zstream.next_in = inBuf.baseAddress
                zstream.avail_in = uInt(inBuf.count)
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
        }

        var totalRowsWritten = 0
        try streamBands(max(1, bandHeight)) { _, rowCount, rgbaBuf in
            guard rowCount > 0, let base = rgbaBuf.baseAddress, rgbaBuf.count >= rowCount * rowBytes else {
                throw StripStagingError.imageAssemblyFailed
            }
            for r in 0..<rowCount {
                let rowSrc = base.advanced(by: r * rowBytes)
                var prevR: UInt8 = 0
                var prevG: UInt8 = 0
                var prevB: UInt8 = 0
                var prevA: UInt8 = 0
                filteredRow.withUnsafeMutableBufferPointer { outBuf in
                    guard let dst = outBuf.baseAddress else { return }
                    var di = 1
                    var si = 0
                    for _ in 0..<width {
                        let rawR = rowSrc[si]
                        let rawG = rowSrc[si + 1]
                        let rawB = rowSrc[si + 2]
                        let a = rowSrc[si + 3]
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
                        dst[di] = ur &- prevR
                        dst[di + 1] = ug &- prevG
                        dst[di + 2] = ub &- prevB
                        dst[di + 3] = a &- prevA
                        prevR = ur; prevG = ug; prevB = ub; prevA = a
                        di += 4
                        si += 4
                    }
                }
                try feedFilteredRow()
                totalRowsWritten += 1
            }
        }

        guard totalRowsWritten == height else {
            throw StripStagingError.imageAssemblyFailed
        }

        // Finish zlib stream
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

        // IEND
        try writeChunk(type: [0x49, 0x45, 0x4E, 0x44], payload: nil, length: 0)
    }
}
