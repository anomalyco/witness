import Foundation

/// Row-major, top-to-bottom scene-referred linear RGB HDR image (`rgb.count == width * height * 3`).
struct LinearHDRImage: Equatable, Sendable {
    var width: Int
    var height: Int
    var rgb: [Float]
    var chromaticities: ColorScience.Chromaticities

    init(
        width: Int,
        height: Int,
        rgb: [Float],
        chromaticities: ColorScience.Chromaticities = ColorScience.rec709Primaries
    ) {
        self.width = width
        self.height = height
        self.rgb = rgb
        self.chromaticities = chromaticities
    }
}

/// Errors thrown by `EXRExporter` and `EXRReader`.
enum EXRError: Error, LocalizedError, Equatable {
    case invalidDimensions(width: Int, height: Int)
    case pixelCountMismatch(expected: Int, actual: Int)
    case invalidMagic
    case unsupportedVersion(UInt32)
    case unsupportedFlags(UInt32)
    case unsupportedCompression(UInt8)
    case unsupportedFormat(String)
    case invalidHeader(String)
    case invalidScanline(String)
    case truncatedData

    var errorDescription: String? {
        switch self {
        case .invalidDimensions(let w, let h): "Invalid EXR dimensions \(w)x\(h)."
        case .pixelCountMismatch(let e, let a): "EXR RGB buffer mismatch: expected \(e) floats, got \(a)."
        case .invalidMagic: "Not a valid OpenEXR file (bad magic number)."
        case .unsupportedVersion(let v): "Unsupported OpenEXR version \(v)."
        case .unsupportedFlags(let f): "Unsupported OpenEXR version flags 0x\(String(f, radix: 16))."
        case .unsupportedCompression(let c): "Unsupported OpenEXR compression mode \(c) (only NO_COMPRESSION is supported)."
        case .unsupportedFormat(let m): "Unsupported OpenEXR format: \(m)"
        case .invalidHeader(let m): "Invalid OpenEXR header: \(m)"
        case .invalidScanline(let m): "Invalid OpenEXR scanline block: \(m)"
        case .truncatedData: "OpenEXR data ended unexpectedly."
        }
    }
}

/// Pure-Swift OpenEXR v2 single-part uncompressed scanline writer (`HALF` planar `B`, `G`, `R`).
enum EXRExporter {
    private static let maxDimension = 65_536
    private static let maxPixels = 67_108_864 // 64 MP
    private static let maxFiniteHalf = Float(Float16.greatestFiniteMagnitude) // 65504.0

    static func write(_ image: LinearHDRImage, to url: URL) throws {
        let data = try encode(image)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    static func write(
        width: Int,
        height: Int,
        rgb: [Float],
        chromaticities: ColorScience.Chromaticities = ColorScience.rec709Primaries,
        to url: URL
    ) throws {
        try write(LinearHDRImage(width: width, height: height, rgb: rgb, chromaticities: chromaticities), to: url)
    }

    static func encode(_ image: LinearHDRImage) throws -> Data {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0, w <= maxDimension, h <= maxDimension else {
            throw EXRError.invalidDimensions(width: w, height: h)
        }
        let (pixels, ov1) = w.multipliedReportingOverflow(by: h)
        guard !ov1, pixels <= maxPixels else {
            throw EXRError.invalidDimensions(width: w, height: h)
        }
        let (expectedFloats, ov2) = pixels.multipliedReportingOverflow(by: 3)
        guard !ov2, image.rgb.count == expectedFloats else {
            throw EXRError.pixelCountMismatch(expected: ov2 ? -1 : expectedFloats, actual: image.rgb.count)
        }

        var header = Data()
        header.reserveCapacity(512)

        // Magic: 0x76, 0x2f, 0x31, 0x01
        header.append(contentsOf: [0x76, 0x2F, 0x31, 0x01])
        // Version 2, single-part scanline, flags = 0
        appendUInt32LE(2, to: &header)

        // Required attributes (strictly alphabetical; channels B, G, R strictly alphabetical)
        var chlist = Data()
        for ch in ["B", "G", "R"] {
            appendCString(ch, to: &chlist)
            appendInt32LE(1, to: &chlist) // pixelType = 1 (HALF)
            chlist.append(0)              // pLinear = 0
            chlist.append(contentsOf: [0, 0, 0]) // 3 reserved bytes
            appendInt32LE(1, to: &chlist) // xSampling = 1
            appendInt32LE(1, to: &chlist) // ySampling = 1
        }
        chlist.append(0) // chlist terminator
        appendAttribute(name: "channels", type: "chlist", value: chlist, to: &header)

        let chr = image.chromaticities
        var chromaData = Data(capacity: 32)
        for v in [chr.rx, chr.ry, chr.gx, chr.gy, chr.bx, chr.by, chr.wx, chr.wy] {
            appendFloat32LE(SafeJSON.finite(v), to: &chromaData)
        }
        appendAttribute(name: "chromaticities", type: "chromaticities", value: chromaData, to: &header)

        appendAttribute(name: "compression", type: "compression", value: Data([0]), to: &header) // NO_COMPRESSION

        var box = Data(capacity: 16)
        appendInt32LE(0, to: &box)
        appendInt32LE(0, to: &box)
        appendInt32LE(Int32(w - 1), to: &box)
        appendInt32LE(Int32(h - 1), to: &box)
        appendAttribute(name: "dataWindow", type: "box2i", value: box, to: &header)
        appendAttribute(name: "displayWindow", type: "box2i", value: box, to: &header)

        appendAttribute(name: "lineOrder", type: "lineOrder", value: Data([0]), to: &header) // INCREASING_Y

        var par = Data(capacity: 4)
        appendFloat32LE(1.0, to: &par)
        appendAttribute(name: "pixelAspectRatio", type: "float", value: par, to: &header)

        var swc = Data(capacity: 8)
        appendFloat32LE(0.0, to: &swc)
        appendFloat32LE(0.0, to: &swc)
        appendAttribute(name: "screenWindowCenter", type: "v2f", value: swc, to: &header)

        var sww = Data(capacity: 4)
        appendFloat32LE(1.0, to: &sww)
        appendAttribute(name: "screenWindowWidth", type: "float", value: sww, to: &header)

        // End of header
        header.append(0)

        let pixelDataSize = w * 3 * 2
        let blockSize = 8 + pixelDataSize
        let offsetTableBytes = h * 8
        let firstBlockOffset = header.count + offsetTableBytes
        let totalSize = firstBlockOffset + h * blockSize

        var out = Data(count: totalSize)
        out.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            header.withUnsafeBytes { hb in
                if let hBase = hb.baseAddress, hb.count > 0 {
                    base.copyMemory(from: hBase, byteCount: hb.count)
                }
            }

            // Line offset table (UInt64 LE per scanline; alignment-safe because header.count is arbitrary).
            let tableStart = header.count
            for y in 0..<h {
                let offset = UInt64(firstBlockOffset) + UInt64(y) * UInt64(blockSize)
                storeUnaligned(offset.littleEndian, to: base, offset: tableStart + y * 8)
            }

            // Scanline blocks: y (Int32), pixelDataSize (Int32), planar B, G, R (Float16 LE)
            let rowPlaneBytes = w * 2
            let sizeLE = Int32(pixelDataSize).littleEndian
            image.rgb.withUnsafeBufferPointer { src in
                for y in 0..<h {
                    let blockOff = firstBlockOffset + y * blockSize
                    storeUnaligned(Int32(y).littleEndian, to: base, offset: blockOff)
                    storeUnaligned(sizeLE, to: base, offset: blockOff + 4)

                    let bOff = blockOff + 8
                    let gOff = bOff + rowPlaneBytes
                    let rOff = gOff + rowPlaneBytes
                    let srcRow = y * w * 3

                    for x in 0..<w {
                        let si = srcRow + x * 3
                        let dx = x * 2
                        let rBits = sanitizeHalfBits(src[si]).littleEndian
                        let gBits = sanitizeHalfBits(src[si + 1]).littleEndian
                        let bBits = sanitizeHalfBits(src[si + 2]).littleEndian
                        storeUnaligned(bBits, to: base, offset: bOff + dx)
                        storeUnaligned(gBits, to: base, offset: gOff + dx)
                        storeUnaligned(rBits, to: base, offset: rOff + dx)
                    }
                }
            }
        }

        return out
    }

    /// Encodes a two-channel 32-bit float map (`rg` holds red then green per pixel, top row first).
    /// STMaps need `FLOAT`: half floats step by up to a pixel across a 4K image.
    static func encodeSTMap(width w: Int, height h: Int, rg: [Float]) throws -> Data {
        guard w > 0, h > 0, w <= maxDimension, h <= maxDimension, w <= maxPixels / h else {
            throw EXRError.invalidDimensions(width: w, height: h)
        }
        guard rg.count == w * h * 2 else {
            throw EXRError.pixelCountMismatch(expected: w * h * 2, actual: rg.count)
        }

        var header = Data([0x76, 0x2F, 0x31, 0x01])
        appendUInt32LE(2, to: &header)

        var channels = Data()
        for name in ["G", "R"] { // alphabetical, as OpenEXR requires
            appendCString(name, to: &channels)
            appendInt32LE(2, to: &channels) // pixelType = 2 (FLOAT)
            channels.append(contentsOf: [0, 0, 0, 0]) // pLinear + reserved
            appendInt32LE(1, to: &channels)
            appendInt32LE(1, to: &channels)
        }
        channels.append(0)
        appendAttribute(name: "channels", type: "chlist", value: channels, to: &header)
        appendAttribute(name: "compression", type: "compression", value: Data([0]), to: &header)

        var box = Data()
        for v in [0, 0, Int32(w - 1), Int32(h - 1)] { appendInt32LE(v, to: &box) }
        appendAttribute(name: "dataWindow", type: "box2i", value: box, to: &header)
        appendAttribute(name: "displayWindow", type: "box2i", value: box, to: &header)
        appendAttribute(name: "lineOrder", type: "lineOrder", value: Data([0]), to: &header)

        var one = Data()
        appendFloat32LE(1, to: &one)
        appendAttribute(name: "pixelAspectRatio", type: "float", value: one, to: &header)
        appendAttribute(name: "screenWindowCenter", type: "v2f", value: Data(count: 8), to: &header)
        appendAttribute(name: "screenWindowWidth", type: "float", value: one, to: &header)
        header.append(0)

        let planeBytes = w * 4
        let blockSize = 8 + planeBytes * 2
        let tableStart = header.count
        let firstBlock = tableStart + h * 8
        var out = Data(count: firstBlock + h * blockSize)
        out.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            header.withUnsafeBytes { raw.copyMemory(from: $0) }
            rg.withUnsafeBufferPointer { src in
                for y in 0..<h {
                    let block = firstBlock + y * blockSize
                    storeUnaligned(UInt64(block).littleEndian, to: base, offset: tableStart + y * 8)
                    storeUnaligned(Int32(y).littleEndian, to: base, offset: block)
                    storeUnaligned(Int32(planeBytes * 2).littleEndian, to: base, offset: block + 4)
                    let green = block + 8
                    let red = green + planeBytes
                    for x in 0..<w {
                        let i = (y * w + x) * 2
                        storeUnaligned(src[i + 1].bitPattern.littleEndian, to: base, offset: green + x * 4)
                        storeUnaligned(src[i].bitPattern.littleEndian, to: base, offset: red + x * 4)
                    }
                }
            }
        }
        return out
    }

    @inline(__always)
    private static func sanitizeHalfBits(_ v: Float) -> UInt16 {
        if v.isNaN { return 0 }
        if v >= maxFiniteHalf { return Float16.greatestFiniteMagnitude.bitPattern }
        if v <= -maxFiniteHalf { return (-Float16.greatestFiniteMagnitude).bitPattern }
        return Float16(v).bitPattern
    }

    private static func appendCString(_ s: String, to data: inout Data) {
        data.append(contentsOf: s.utf8)
        data.append(0)
    }

    private static func appendAttribute(name: String, type: String, value: Data, to data: inout Data) {
        appendCString(name, to: &data)
        appendCString(type, to: &data)
        appendInt32LE(Int32(value.count), to: &data)
        data.append(value)
    }

    @inline(__always)
    private static func appendUInt32LE(_ v: UInt32, to data: inout Data) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    @inline(__always)
    private static func appendInt32LE(_ v: Int32, to data: inout Data) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    @inline(__always)
    private static func appendFloat32LE(_ v: Float, to data: inout Data) {
        appendUInt32LE(v.bitPattern, to: &data)
    }

    @inline(__always)
    private static func storeUnaligned<T>(_ value: T, to base: UnsafeMutableRawPointer, offset: Int) {
        var copy = value
        withUnsafeBytes(of: &copy) { src in
            if let sp = src.baseAddress {
                (base + offset).copyMemory(from: sp, byteCount: MemoryLayout<T>.size)
            }
        }
    }
}

/// Pure-Swift OpenEXR v2 single-part uncompressed scanline reader (`HALF` and `FLOAT` channels).
enum EXRReader {
    private static let maxDimension = 65_536
    private static let maxPixels = 67_108_864 // 64 MP
    private static let longNamesFlag: UInt32 = 0x400

    private enum PixelType: Int32 {
        case uint = 0
        case half = 1
        case float = 2

        var byteSize: Int {
            switch self {
            case .uint, .float: 4
            case .half: 2
            }
        }
    }

    private struct Channel {
        let name: String
        let pixelType: PixelType
        let xSampling: Int32
        let ySampling: Int32
    }

    private struct Box2i {
        let xMin: Int32
        let yMin: Int32
        let xMax: Int32
        let yMax: Int32
    }

    static func read(from url: URL) throws -> LinearHDRImage {
        let data = try Data(contentsOf: url)
        return try decode(data)
    }

    static func decode(_ data: Data) throws -> LinearHDRImage {
        try data.withUnsafeBytes { raw in
            let total = raw.count
            guard let base = raw.baseAddress, total >= 8 else {
                throw EXRError.truncatedData
            }
            let bytes = raw.bindMemory(to: UInt8.self)

            guard bytes[0] == 0x76, bytes[1] == 0x2F, bytes[2] == 0x31, bytes[3] == 0x01 else {
                throw EXRError.invalidMagic
            }

            let versionField = UInt32(littleEndian: base.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
            let version = versionField & 0xFF
            guard version == 2 else {
                throw EXRError.unsupportedVersion(version)
            }
            let flags = versionField & ~UInt32(0xFF)
            guard (flags & ~longNamesFlag) == 0 else {
                throw EXRError.unsupportedFlags(flags)
            }
            let maxNameLen = (flags & longNamesFlag) != 0 ? 255 : 31

            var cursor = 8

            func readCString(limit: Int, maxLen: Int) throws -> String {
                let start = cursor
                while cursor < limit && bytes[cursor] != 0 {
                    cursor += 1
                    if cursor - start > maxLen {
                        throw EXRError.invalidHeader("Header string exceeds \(maxLen) bytes.")
                    }
                }
                guard cursor < limit else { throw EXRError.truncatedData }
                let slice = UnsafeBufferPointer(rebasing: bytes[start..<cursor])
                cursor += 1 // consume NUL
                guard let s = String(bytes: slice, encoding: .utf8) else {
                    throw EXRError.invalidHeader("Header string is not valid UTF-8.")
                }
                return s
            }

            func readInt32(at offset: Int) -> Int32 {
                Int32(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: Int32.self))
            }

            func readFloat32(at offset: Int) -> Float {
                Float(bitPattern: UInt32(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
            }

            var channels: [Channel]?
            var compression: UInt8?
            var dataWindow: Box2i?
            var chromaticities = ColorScience.rec709Primaries

            // Parse header attributes until terminating 0x00 byte.
            while true {
                guard cursor < total else { throw EXRError.truncatedData }
                if bytes[cursor] == 0 {
                    cursor += 1
                    break
                }
                let name = try readCString(limit: total, maxLen: maxNameLen)
                guard !name.isEmpty else {
                    throw EXRError.invalidHeader("Empty attribute name.")
                }
                let type = try readCString(limit: total, maxLen: maxNameLen)
                guard !type.isEmpty else {
                    throw EXRError.invalidHeader("Empty attribute type for '\(name)'.")
                }
                guard total - cursor >= 4 else { throw EXRError.truncatedData }
                let attrSize32 = readInt32(at: cursor)
                cursor += 4
                guard attrSize32 >= 0 else {
                    throw EXRError.invalidHeader("Negative size for attribute '\(name)'.")
                }
                let attrSize = Int(attrSize32)
                guard attrSize <= total - cursor else { throw EXRError.truncatedData }
                let valStart = cursor
                let valEnd = cursor + attrSize

                switch name {
                case "channels":
                    guard type == "chlist" else {
                        throw EXRError.invalidHeader("Unexpected type '\(type)' for channels.")
                    }
                    var list: [Channel] = []
                    var sawTerminator = false
                    while cursor < valEnd {
                        if bytes[cursor] == 0 {
                            cursor += 1
                            sawTerminator = true
                            break
                        }
                        let chName = try readCString(limit: valEnd, maxLen: maxNameLen)
                        guard !chName.isEmpty, valEnd - cursor >= 16 else {
                            throw EXRError.invalidHeader("Truncated channel entry in chlist.")
                        }
                        let ptRaw = readInt32(at: cursor)
                        guard let pt = PixelType(rawValue: ptRaw) else {
                            throw EXRError.unsupportedFormat("Unknown pixelType \(ptRaw) for channel '\(chName)'.")
                        }
                        // pLinear (1) + reserved (3) at cursor + 4..7
                        let xSamp = readInt32(at: cursor + 8)
                        let ySamp = readInt32(at: cursor + 12)
                        guard xSamp == 1, ySamp == 1 else {
                            throw EXRError.unsupportedFormat("Subsampled channel '\(chName)' (\(xSamp)x\(ySamp)) is not supported.")
                        }
                        cursor += 16
                        list.append(Channel(name: chName, pixelType: pt, xSampling: xSamp, ySampling: ySamp))
                    }
                    guard sawTerminator, cursor == valEnd, !list.isEmpty else {
                        throw EXRError.invalidHeader("Malformed, unterminated, or empty chlist attribute.")
                    }
                    channels = list

                case "chromaticities":
                    guard type == "chromaticities", attrSize == 32 else {
                        throw EXRError.invalidHeader("Invalid chromaticities attribute.")
                    }
                    chromaticities = ColorScience.Chromaticities(
                        rx: readFloat32(at: valStart),
                        ry: readFloat32(at: valStart + 4),
                        gx: readFloat32(at: valStart + 8),
                        gy: readFloat32(at: valStart + 12),
                        bx: readFloat32(at: valStart + 16),
                        by: readFloat32(at: valStart + 20),
                        wx: readFloat32(at: valStart + 24),
                        wy: readFloat32(at: valStart + 28)
                    )

                case "compression":
                    guard type == "compression", attrSize == 1 else {
                        throw EXRError.invalidHeader("Invalid compression attribute.")
                    }
                    compression = bytes[valStart]

                case "dataWindow":
                    guard type == "box2i", attrSize == 16 else {
                        throw EXRError.invalidHeader("Invalid dataWindow attribute.")
                    }
                    let b = Box2i(
                        xMin: readInt32(at: valStart),
                        yMin: readInt32(at: valStart + 4),
                        xMax: readInt32(at: valStart + 8),
                        yMax: readInt32(at: valStart + 12)
                    )
                    guard b.xMax >= b.xMin, b.yMax >= b.yMin else {
                        throw EXRError.invalidHeader("Inverted dataWindow.")
                    }
                    dataWindow = b

                case "displayWindow":
                    guard type == "box2i", attrSize == 16 else {
                        throw EXRError.invalidHeader("Invalid displayWindow attribute.")
                    }
                    let x0 = readInt32(at: valStart)
                    let y0 = readInt32(at: valStart + 4)
                    let x1 = readInt32(at: valStart + 8)
                    let y1 = readInt32(at: valStart + 12)
                    guard x1 >= x0, y1 >= y0 else {
                        throw EXRError.invalidHeader("Inverted displayWindow.")
                    }

                case "lineOrder":
                    guard type == "lineOrder", attrSize == 1, bytes[valStart] <= 2 else {
                        throw EXRError.invalidHeader("Invalid lineOrder attribute.")
                    }

                default:
                    break
                }

                cursor = valEnd
            }

            guard let channels else { throw EXRError.invalidHeader("Missing channels attribute.") }
            guard let compression else { throw EXRError.invalidHeader("Missing compression attribute.") }
            guard compression == 0 else { throw EXRError.unsupportedCompression(compression) }
            guard let dw = dataWindow else { throw EXRError.invalidHeader("Missing dataWindow attribute.") }

            let hasAnyRGB = channels.contains { $0.name == "R" || $0.name == "G" || $0.name == "B" }
            let hasY = channels.contains { $0.name == "Y" }
            guard hasAnyRGB || hasY else {
                throw EXRError.unsupportedFormat("EXR contains no R, G, B, or Y channel.")
            }

            let w64 = Int64(dw.xMax) - Int64(dw.xMin) + 1
            let h64 = Int64(dw.yMax) - Int64(dw.yMin) + 1
            guard w64 > 0, h64 > 0, w64 <= Int64(maxDimension), h64 <= Int64(maxDimension) else {
                throw EXRError.invalidDimensions(width: Int(clamping: w64), height: Int(clamping: h64))
            }
            let width = Int(w64)
            let height = Int(h64)
            let (pixels, pov) = width.multipliedReportingOverflow(by: height)
            guard !pov, pixels <= maxPixels else {
                throw EXRError.invalidDimensions(width: width, height: height)
            }

            let bytesPerPixel = channels.reduce(0) { $0 + $1.pixelType.byteSize }
            let (expectedRowBytes, rov) = width.multipliedReportingOverflow(by: bytesPerPixel)
            guard !rov, expectedRowBytes <= Int(Int32.max) else {
                throw EXRError.invalidDimensions(width: width, height: height)
            }

            // Read line offset table.
            let (tableBytes, tov) = height.multipliedReportingOverflow(by: 8)
            guard !tov, tableBytes <= total - cursor else {
                throw EXRError.truncatedData
            }
            let tableStart = cursor
            let offsetTableEnd = cursor + tableBytes
            cursor = offsetTableEnd

            // Map channels to RGB output slots (preserving exact chlist order).
            let slotForChannel: [Int] = channels.map { ch in
                switch ch.name {
                case "R": return 0
                case "G": return 1
                case "B": return 2
                case "Y" where !hasAnyRGB: return 3 // broadcast luminance to R, G, B
                default: return -1
                }
            }
            for (i, ch) in channels.enumerated() where slotForChannel[i] >= 0 && ch.pixelType == .uint {
                throw EXRError.unsupportedFormat("Channel '\(ch.name)' has unsupported UINT pixel type.")
            }

            var rgb = [Float](repeating: 0, count: pixels * 3)
            var seenRows = [Bool](repeating: false, count: height)
            let total64 = UInt64(total)
            let minOffset64 = UInt64(offsetTableEnd)

            try rgb.withUnsafeMutableBufferPointer { dst in
                for i in 0..<height {
                    let off64 = UInt64(littleEndian: base.loadUnaligned(fromByteOffset: tableStart + i * 8, as: UInt64.self))
                    guard off64 >= minOffset64, off64 <= total64, total64 - off64 >= 8 else {
                        throw EXRError.invalidScanline("Scanline offset \(off64) out of bounds.")
                    }
                    let blockOff = Int(off64)
                    let yCoord = readInt32(at: blockOff)
                    let dataSize = readInt32(at: blockOff + 4)
                    guard yCoord >= dw.yMin, yCoord <= dw.yMax else {
                        throw EXRError.invalidScanline("Scanline y=\(yCoord) outside dataWindow [\(dw.yMin), \(dw.yMax)].")
                    }
                    guard dataSize == Int32(expectedRowBytes) else {
                        throw EXRError.invalidScanline("Scanline y=\(yCoord) size \(dataSize) != expected \(expectedRowBytes).")
                    }
                    guard total64 - (off64 + 8) >= UInt64(expectedRowBytes) else {
                        throw EXRError.truncatedData
                    }
                    let row = Int(Int64(yCoord) - Int64(dw.yMin))
                    guard !seenRows[row] else {
                        throw EXRError.invalidScanline("Duplicate scanline y=\(yCoord).")
                    }
                    seenRows[row] = true

                    var planeOff = blockOff + 8
                    let dstRow = row * width * 3
                    for (ci, ch) in channels.enumerated() {
                        let slot = slotForChannel[ci]
                        let planeBytes = width * ch.pixelType.byteSize
                        if slot >= 0 {
                            switch ch.pixelType {
                            case .half:
                                if slot == 3 {
                                    for x in 0..<width {
                                        let bits = UInt16(littleEndian: base.loadUnaligned(fromByteOffset: planeOff + x * 2, as: UInt16.self))
                                        let v = Float(Float16(bitPattern: bits))
                                        let di = dstRow + x * 3
                                        dst[di] = v; dst[di + 1] = v; dst[di + 2] = v
                                    }
                                } else {
                                    for x in 0..<width {
                                        let bits = UInt16(littleEndian: base.loadUnaligned(fromByteOffset: planeOff + x * 2, as: UInt16.self))
                                        dst[dstRow + x * 3 + slot] = Float(Float16(bitPattern: bits))
                                    }
                                }
                            case .float:
                                if slot == 3 {
                                    for x in 0..<width {
                                        let v = readFloat32(at: planeOff + x * 4)
                                        let di = dstRow + x * 3
                                        dst[di] = v; dst[di + 1] = v; dst[di + 2] = v
                                    }
                                } else {
                                    for x in 0..<width {
                                        dst[dstRow + x * 3 + slot] = readFloat32(at: planeOff + x * 4)
                                    }
                                }
                            case .uint:
                                break
                            }
                        }
                        planeOff += planeBytes
                    }
                }
            }

            return LinearHDRImage(width: width, height: height, rgb: rgb, chromaticities: chromaticities)
        }
    }
}
