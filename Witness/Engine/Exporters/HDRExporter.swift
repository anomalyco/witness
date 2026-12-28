import Foundation

/// Errors thrown by `HDRExporter` and `HDRReader`.
enum HDRError: Error, LocalizedError, Equatable {
    case invalidDimensions(width: Int, height: Int)
    case pixelCountMismatch(expected: Int, actual: Int)
    case invalidHeader(String)
    case unsupportedFormat(String)
    case invalidRLE(String)
    case truncatedData

    var errorDescription: String? {
        switch self {
        case .invalidDimensions(let w, let h): "Invalid Radiance HDR dimensions \(w)x\(h)."
        case .pixelCountMismatch(let e, let a): "HDR RGB buffer mismatch: expected \(e) floats, got \(a)."
        case .invalidHeader(let m): "Invalid Radiance HDR header: \(m)"
        case .unsupportedFormat(let m): "Unsupported Radiance HDR format: \(m)"
        case .invalidRLE(let m): "Corrupt Radiance HDR RLE scanline: \(m)"
        case .truncatedData: "Radiance HDR data ended unexpectedly."
        }
    }
}

/// Pure-Swift Radiance `.hdr` (Greg Ward 32-bit RGBE) writer with new-style adaptive RLE scanlines.
enum HDRExporter {
    private static let maxDimension = 65_536
    private static let maxPixels = 67_108_864 // 64 MP
    private static let minRunLength = 4
    private static let maxRGBEValue: Float = ldexpf(255.0 / 256.0, 127)

    static func write(_ image: LinearHDRImage, to url: URL) throws {
        let data = try encode(image)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    static func write(width: Int, height: Int, rgb: [Float], to url: URL) throws {
        try write(LinearHDRImage(width: width, height: height, rgb: rgb), to: url)
    }

    static func encode(_ image: LinearHDRImage) throws -> Data {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0, w <= maxDimension, h <= maxDimension else {
            throw HDRError.invalidDimensions(width: w, height: h)
        }
        let (pixels, ov1) = w.multipliedReportingOverflow(by: h)
        guard !ov1, pixels <= maxPixels else {
            throw HDRError.invalidDimensions(width: w, height: h)
        }
        let (expected, ov2) = pixels.multipliedReportingOverflow(by: 3)
        guard !ov2, image.rgb.count == expected else {
            throw HDRError.pixelCountMismatch(expected: ov2 ? -1 : expected, actual: image.rgb.count)
        }

        var header = "#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n"
        let chr = image.chromaticities
        if chr != ColorScience.rec709Primaries {
            let vals = [chr.rx, chr.ry, chr.gx, chr.gy, chr.bx, chr.by, chr.wx, chr.wy]
            if vals.allSatisfy(\.isFinite) {
                header += "PRIMARIES= " + vals.map { String($0) }.joined(separator: " ") + "\n"
            }
        }
        header += "\n-Y \(h) +X \(w)\n"
        var out = Data(header.utf8)
        let useRLE = (w >= 8 && w <= 0x7FFF)

        if !useRLE {
            out.reserveCapacity(out.count + pixels * 4)
            image.rgb.withUnsafeBufferPointer { src in
                for i in 0..<pixels {
                    let si = i * 3
                    let (r, g, b, e) = floatToRGBE(src[si], src[si + 1], src[si + 2])
                    out.append(r)
                    out.append(g)
                    out.append(b)
                    out.append(e)
                }
            }
            return out
        }

        out.reserveCapacity(out.count + pixels * 3)
        var planeR = [UInt8](repeating: 0, count: w)
        var planeG = [UInt8](repeating: 0, count: w)
        var planeB = [UInt8](repeating: 0, count: w)
        var planeE = [UInt8](repeating: 0, count: w)
        let wHi = UInt8((w >> 8) & 0xFF)
        let wLo = UInt8(w & 0xFF)

        image.rgb.withUnsafeBufferPointer { src in
            for y in 0..<h {
                let rowBase = y * w * 3
                for x in 0..<w {
                    let si = rowBase + x * 3
                    let (r, g, b, e) = floatToRGBE(src[si], src[si + 1], src[si + 2])
                    planeR[x] = r
                    planeG[x] = g
                    planeB[x] = b
                    planeE[x] = e
                }
                // New-style adaptive RLE scanline marker.
                out.append(0x02)
                out.append(0x02)
                out.append(wHi)
                out.append(wLo)
                encodeRLEPlane(planeR, into: &out)
                encodeRLEPlane(planeG, into: &out)
                encodeRLEPlane(planeB, into: &out)
                encodeRLEPlane(planeE, into: &out)
            }
        }

        return out
    }

    /// Greg Ward RGBE encoding using `frexpf`; clamps NaN/negatives to 0 and saturates +Inf to max finite RGBE.
    @inline(__always)
    static func floatToRGBE(_ r: Float, _ g: Float, _ b: Float) -> (UInt8, UInt8, UInt8, UInt8) {
        let cr = sanitizeChannel(r)
        let cg = sanitizeChannel(g)
        let cb = sanitizeChannel(b)
        let v = max(cr, max(cg, cb))
        guard v >= 1e-32 else { return (0, 0, 0, 0) }

        var exp: Int32 = 0
        let mant = frexpf(v, &exp) // v = mant * 2^exp, mant in [0.5, 1.0)
        let biased = Int(exp) + 128
        if biased <= 0 {
            return (0, 0, 0, 0)
        }
        if biased > 255 {
            let scale = 255.0 / v
            return (
                UInt8(min(255, max(0, Int(cr * scale)))),
                UInt8(min(255, max(0, Int(cg * scale)))),
                UInt8(min(255, max(0, Int(cb * scale)))),
                255
            )
        }
        let scale = mant * 256.0 / v
        return (
            UInt8(min(255, max(0, Int(cr * scale)))),
            UInt8(min(255, max(0, Int(cg * scale)))),
            UInt8(min(255, max(0, Int(cb * scale)))),
            UInt8(biased)
        )
    }

    @inline(__always)
    private static func sanitizeChannel(_ x: Float) -> Float {
        if x.isNaN || x <= 0 { return 0 }
        if x >= maxRGBEValue { return maxRGBEValue }
        return x
    }

    /// Encodes one component scanline using Radiance adaptive RLE.
    /// Run packets emit `128 + run` in `130...255` (never `128`); literal packets emit `1...128` (never `0`).
    private static func encodeRLEPlane(_ plane: [UInt8], into out: inout Data) {
        let len = plane.count
        var i = 0
        while i < len {
            var begRun = i
            var runCount = 0
            var oldRunCount = 0
            while runCount < minRunLength && begRun < len {
                begRun += runCount
                oldRunCount = runCount
                if begRun >= len {
                    runCount = 0
                    break
                }
                runCount = 1
                let val = plane[begRun]
                while begRun + runCount < len && runCount < 127 && plane[begRun + runCount] == val {
                    runCount += 1
                }
            }
            if oldRunCount > 1 && oldRunCount == begRun - i {
                out.append(UInt8(128 + oldRunCount)) // 130...131
                out.append(plane[i])
                i = begRun
            }
            while i < begRun {
                let nonRun = min(128, begRun - i) // 1...128
                out.append(UInt8(nonRun))
                out.append(contentsOf: plane[i..<(i + nonRun)])
                i += nonRun
            }
            if runCount >= minRunLength {
                out.append(UInt8(128 + runCount)) // 132...255
                out.append(plane[begRun])
                i += runCount
            }
        }
    }
}

/// Pure-Swift Radiance `.hdr` reader supporting both adaptive RLE and flat uncompressed RGBE scanlines.
enum HDRReader {
    private static let maxDimension = 65_536
    private static let maxPixels = 67_108_864 // 64 MP
    private static let maxHeaderBytes = 65_536

    static func read(from url: URL) throws -> LinearHDRImage {
        let data = try Data(contentsOf: url)
        return try decode(data)
    }

    static func decode(_ data: Data) throws -> LinearHDRImage {
        try data.withUnsafeBytes { raw in
            let total = raw.count
            guard total > 0 else { throw HDRError.truncatedData }
            let bytes = raw.bindMemory(to: UInt8.self)
            var cursor = 0
            let headerLimit = min(total, maxHeaderBytes)

            func readLine() throws -> String {
                let start = cursor
                while cursor < headerLimit && bytes[cursor] != 0x0A {
                    cursor += 1
                }
                guard cursor < headerLimit else {
                    throw cursor >= total ? HDRError.truncatedData : HDRError.invalidHeader("Header exceeds \(maxHeaderBytes) bytes.")
                }
                var end = cursor
                if end > start && bytes[end - 1] == 0x0D {
                    end -= 1
                }
                cursor += 1 // skip '\n'
                let slice = UnsafeBufferPointer(rebasing: bytes[start..<end])
                guard let line = String(bytes: slice, encoding: .ascii) ?? String(bytes: slice, encoding: .utf8) else {
                    throw HDRError.invalidHeader("Header contains non-text bytes.")
                }
                return line
            }

            let magic = try readLine()
            guard magic.hasPrefix("#?RADIANCE") || magic.hasPrefix("#?RGBE") else {
                throw HDRError.invalidHeader("Missing #?RADIANCE signature.")
            }

            var sawFormat = false
            var exposure: Double = 1.0
            var chromaticities = ColorScience.rec709Primaries

            while true {
                let line = try readLine()
                if line.isEmpty { break }
                if line.hasPrefix("#") { continue }
                if let eq = line.firstIndex(of: "=") {
                    let key = line[..<eq].trimmingCharacters(in: .whitespaces)
                    let val = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                    switch key {
                    case "FORMAT":
                        guard val == "32-bit_rle_rgbe" else {
                            throw HDRError.unsupportedFormat("Unsupported FORMAT=\(val).")
                        }
                        sawFormat = true
                    case "EXPOSURE":
                        if let e = Double(val), e.isFinite, e > 0 {
                            exposure *= e
                        }
                    case "PRIMARIES":
                        let nums = val.split(whereSeparator: { $0 == " " || $0 == "\t" }).compactMap { Float($0) }
                        if nums.count == 8, nums.allSatisfy(\.isFinite) {
                            chromaticities = ColorScience.Chromaticities(
                                rx: nums[0], ry: nums[1],
                                gx: nums[2], gy: nums[3],
                                bx: nums[4], by: nums[5],
                                wx: nums[6], wy: nums[7]
                            )
                        }
                    default:
                        break
                    }
                }
            }

            guard sawFormat else {
                throw HDRError.invalidHeader("Missing FORMAT=32-bit_rle_rgbe line.")
            }

            let resLine = try readLine().trimmingCharacters(in: .whitespaces)
            let resParts = resLine.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard resParts.count == 4,
                  (resParts[0] == "-Y" || resParts[0] == "+Y"),
                  (resParts[2] == "+X" || resParts[2] == "-X"),
                  let height = Int(resParts[1]),
                  let width = Int(resParts[3]) else {
                throw HDRError.invalidHeader("Unsupported or malformed resolution line: '\(resLine)'.")
            }
            guard width > 0, height > 0, width <= maxDimension, height <= maxDimension else {
                throw HDRError.invalidDimensions(width: width, height: height)
            }
            let (pixels, ov) = width.multipliedReportingOverflow(by: height)
            guard !ov, pixels <= maxPixels else {
                throw HDRError.invalidDimensions(width: width, height: height)
            }

            let flipY = resParts[0] == "+Y"
            let flipX = resParts[2] == "-X"
            let invExposure = (exposure.isFinite && exposure > 0 && exposure != 1.0) ? Float(1.0 / exposure) : 1.0
            let canRLE = (width >= 8 && width <= 0x7FFF)

            var rgb = [Float](repeating: 0, count: pixels * 3)
            var scanline = [UInt8](repeating: 0, count: width * 4) // planar [R, G, B, E] for RLE

            try rgb.withUnsafeMutableBufferPointer { dst in
                for y in 0..<height {
                    let dstY = flipY ? (height - 1 - y) : y
                    let dstRow = dstY * width * 3

                    if canRLE, total - cursor >= 4,
                       bytes[cursor] == 0x02, bytes[cursor + 1] == 0x02,
                       (bytes[cursor + 2] & 0x80) == 0 {
                        let scanW = (Int(bytes[cursor + 2]) << 8) | Int(bytes[cursor + 3])
                        guard scanW == width else {
                            throw HDRError.invalidRLE("Scanline \(y) width \(scanW) != \(width).")
                        }
                        cursor += 4

                        for c in 0..<4 {
                            let planeBase = c * width
                            var x = 0
                            while x < width {
                                guard cursor < total else { throw HDRError.truncatedData }
                                let code = bytes[cursor]
                                cursor += 1
                                if code > 128 {
                                    let run = Int(code) - 128
                                    guard x + run <= width else {
                                        throw HDRError.invalidRLE("Run overflows scanline \(y) channel \(c).")
                                    }
                                    guard cursor < total else { throw HDRError.truncatedData }
                                    let val = bytes[cursor]
                                    cursor += 1
                                    for k in 0..<run {
                                        scanline[planeBase + x + k] = val
                                    }
                                    x += run
                                } else {
                                    let lit = Int(code)
                                    guard lit > 0 else {
                                        throw HDRError.invalidRLE("Zero-length literal packet on scanline \(y).")
                                    }
                                    guard x + lit <= width else {
                                        throw HDRError.invalidRLE("Literal overflows scanline \(y) channel \(c).")
                                    }
                                    guard total - cursor >= lit else { throw HDRError.truncatedData }
                                    for k in 0..<lit {
                                        scanline[planeBase + x + k] = bytes[cursor + k]
                                    }
                                    cursor += lit
                                    x += lit
                                }
                            }
                        }

                        for x in 0..<width {
                            let (r, g, b) = rgbeToFloat(
                                scanline[x],
                                scanline[width + x],
                                scanline[2 * width + x],
                                scanline[3 * width + x],
                                scale: invExposure
                            )
                            let dstX = flipX ? (width - 1 - x) : x
                            let di = dstRow + dstX * 3
                            dst[di] = r; dst[di + 1] = g; dst[di + 2] = b
                        }
                    } else {
                        // Flat uncompressed RGBE scanline.
                        let rowBytes = width * 4
                        guard total - cursor >= rowBytes else { throw HDRError.truncatedData }
                        for x in 0..<width {
                            let si = cursor + x * 4
                            let (r, g, b) = rgbeToFloat(
                                bytes[si],
                                bytes[si + 1],
                                bytes[si + 2],
                                bytes[si + 3],
                                scale: invExposure
                            )
                            let dstX = flipX ? (width - 1 - x) : x
                            let di = dstRow + dstX * 3
                            dst[di] = r; dst[di + 1] = g; dst[di + 2] = b
                        }
                        cursor += rowBytes
                    }
                }
            }

            return LinearHDRImage(width: width, height: height, rgb: rgb, chromaticities: chromaticities)
        }
    }

    @inline(__always)
    private static func rgbeToFloat(_ r: UInt8, _ g: UInt8, _ b: UInt8, _ e: UInt8, scale: Float) -> (Float, Float, Float) {
        guard e != 0 else { return (0, 0, 0) }
        let f = ldexpf(1.0, Int32(e) - 136) * scale // 128 bias + 8 mantissa bits
        let rf = r == 0 ? 0 : (Float(r) + 0.5) * f
        let gf = g == 0 ? 0 : (Float(g) + 0.5) * f
        let bf = b == 0 ? 0 : (Float(b) + 0.5) * f
        return (rf, gf, bf)
    }
}
