import Foundation
import CoreGraphics
import Metal
import UIKit
import simd
import os

/// One linearized bracket exposure ready for Debevec-style HDR merging.
struct HDRBracketFrame: Sendable {
    var width: Int
    var height: Int
    /// Row-major top-to-bottom linear RGB in `[0, 1]`, `count == width * height * 3`.
    var linearRGB: [Float]
    var exposureSeconds: Double
    var iso: Double
    var ev: Double
}

/// One merged HDR sector image with its camera pointing and field of view.
struct HDRSectorCapture: Sendable {
    var sectorID: Int
    var azimuthDeg: Double
    var elevationDeg: Double
    var hFovDeg: Double
    var vFovDeg: Double
    /// Optional camera-to-world rotation matrix (Y-up world; camera `+X` right, `+Y` up, `-Z` forward).
    var rotationMatrix: simd_float3x3?
    var image: LinearHDRImage
}

/// Output of stitching HDR sectors into a 2:1 equirectangular environment map.
struct HDRIStitchResult: Sendable {
    var image: LinearHDRImage
    var coverageFraction: Double
    var dynamicRangeEV: Double
    var dominantLightKelvin: Double
    var dominantLightDirection: SIMD3<Float>
    /// 9 × 3 (L = 0..2) orthonormal real RGB spherical harmonic coefficients.
    var shCoefficientsRGB: [[Float]]
}

/// Pure-Swift + Metal/CoreGraphics HDRI merging, equirectangular stitching, cubemap conversion,
/// spherical-harmonic lighting analysis, temporal median stacking, and preview/sidecar output.
enum HDRIStitcher {
    // MARK: - Bracket Merging

    private static func absoluteExposureFactor(for frame: HDRBracketFrame) -> Double? {
        guard frame.exposureSeconds.isFinite, frame.exposureSeconds > 0,
              frame.iso.isFinite, frame.iso > 0 else { return nil }
        let e = frame.exposureSeconds * (frame.iso / 100.0)
        guard e.isFinite, e > 0 else { return nil }
        return max(e, 1e-12)
    }

    private static func relativeEVFactor(for frame: HDRBracketFrame) -> Double {
        if frame.ev.isFinite {
            let e = pow(2.0, min(max(frame.ev, -40.0), 40.0))
            if e.isFinite, e > 0 { return max(e, 1e-12) }
        }
        return 1.0
    }

    /// Computes linear exposure factor `E = exposureSeconds * (iso / 100)`, falling back to `2^ev`.
    static func exposureFactor(for frame: HDRBracketFrame) -> Double {
        absoluteExposureFactor(for: frame) ?? relativeEVFactor(for: frame)
    }

    /// Computes exposure factors in one consistent unit across the entire bracket.
    /// Uses `exposureSeconds * (iso / 100)` when all frames are valid, scales missing frames
    /// from the median valid `E / 2^ev` ratio when possible, and otherwise falls back to `2^ev` for all frames.
    static func exposureFactors(for frames: [HDRBracketFrame]) -> [Double] {
        guard !frames.isEmpty else { return [] }
        let absFactors = frames.map(absoluteExposureFactor(for:))
        if absFactors.allSatisfy({ $0 != nil }) {
            return absFactors.compactMap { $0 }
        }
        let relFactors = frames.map(relativeEVFactor(for:))
        var baseRatios: [Double] = []
        for i in frames.indices {
            if let a = absFactors[i], frames[i].ev.isFinite {
                let ratio = a / relFactors[i]
                if ratio.isFinite, ratio > 0 {
                    baseRatios.append(ratio)
                }
            }
        }
        if !baseRatios.isEmpty, frames.indices.allSatisfy({ absFactors[$0] != nil || frames[$0].ev.isFinite }) {
            baseRatios.sort()
            let mid = baseRatios.count / 2
            let baseE = (baseRatios.count % 2 == 1)
                ? baseRatios[mid]
                : sqrt(max(baseRatios[mid - 1] * baseRatios[mid], 1e-24))
            return frames.indices.map { i in
                if let a = absFactors[i] { return a }
                let scaled = baseE * relFactors[i]
                return (scaled.isFinite && scaled > 0) ? max(scaled, 1e-12) : max(baseE, 1e-12)
            }
        }
        return relFactors
    }

    /// Chooses the reference exposure factor (unique 0 EV frame when present, else geometric median).
    static func referenceExposure(for frames: [HDRBracketFrame]) -> Double {
        guard !frames.isEmpty else { return 1.0 }
        let factors = exposureFactors(for: frames)
        let nearZero = frames.indices.filter { frames[$0].ev.isFinite && abs(frames[$0].ev) < 0.05 }
        if nearZero.count == 1 {
            return factors[nearZero[0]]
        }
        let sorted = factors.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 1 {
            return sorted[mid]
        }
        return sqrt(max(sorted[mid - 1] * sorted[mid], 1e-24))
    }

    /// Smooth Debevec-style hat weight peaking at mid-tones, strictly 0 at `<= 0.002` and `>= 0.98`.
    @inline(__always)
    static func hatWeight(_ z: Float) -> Float {
        guard z.isFinite, z > 0.002, z < 0.98 else { return 0 }
        let low: Float
        if z < 0.02 {
            let t = (z - 0.002) / 0.018
            low = t * t * (3.0 - 2.0 * t)
        } else {
            low = 1.0
        }
        let high: Float
        if z > 0.92 {
            let t = (z - 0.92) / 0.06
            high = 1.0 - t * t * (3.0 - 2.0 * t)
        } else {
            high = 1.0
        }
        // Gentle mid-tone peak centered near 0.45 in linear [0, 1] while retaining strong weight at 0.02..0.92.
        let dist = min(abs(z - 0.45) / 0.55, 1.0)
        let tent = 0.25 + 0.75 * (1.0 - dist)
        return low * high * tent
    }

    /// Debevec-style hat-weighted linear HDR merge normalized to the 0 EV (or median) exposure.
    static func mergeBrackets(_ frames: [HDRBracketFrame]) -> LinearHDRImage? {
        guard !frames.isEmpty else { return nil }
        let refE = referenceExposure(for: frames)
        return mergeBracketsWithReference(frames, referenceExposure: refE, chromaticities: ColorScience.rec709Primaries)
    }

    /// Merges linearized brackets normalized to an explicit `referenceExposure` so multiple
    /// independently metered sectors share one consistent scene-referred radiance scale.
    static func mergeBracketsWithReference(
        _ frames: [HDRBracketFrame],
        referenceExposure refE: Double,
        chromaticities: ColorScience.Chromaticities = ColorScience.rec709Primaries
    ) -> LinearHDRImage? {
        guard let first = frames.first else { return nil }
        let w = first.width
        let h = first.height
        guard w > 0, h > 0 else { return nil }
        let sampleCount = w * h * 3
        guard frames.allSatisfy({ $0.width == w && $0.height == h && $0.linearRGB.count == sampleCount }) else {
            return nil
        }

        let safeRef = (refE.isFinite && refE > 0) ? refE : referenceExposure(for: frames)
        let rawFactors = exposureFactors(for: frames)
        // Order shortest (darkest, smallest E) -> longest (brightest, largest E).
        let order = frames.indices.sorted { rawFactors[$0] < rawFactors[$1] }
        let orderedFrames = order.map { frames[$0] }
        let scales = order.map { safeRef / rawFactors[$0] }
        let kCount = orderedFrames.count

        if kCount == 1 {
            let s = Float(scales[0])
            let src = orderedFrames[0].linearRGB
            var out = [Float](repeating: 0, count: sampleCount)
            for i in 0..<sampleCount {
                let v = src[i]
                out[i] = (v.isFinite && v > 0) ? v * s : 0
            }
            return LinearHDRImage(width: w, height: h, rgb: out, chromaticities: chromaticities)
        }

        var out = [Float](repeating: 0, count: sampleCount)
        let lastIdx = kCount - 1

        out.withUnsafeMutableBufferPointer { dst in
            for i in 0..<sampleCount {
                var num = 0.0
                var den = 0.0
                for k in 0..<kCount {
                    let raw = orderedFrames[k].linearRGB[i]
                    guard raw.isFinite else { continue }
                    let z = max(0.0, raw)
                    let wt = Double(hatWeight(z))
                    if wt > 0 {
                        num += wt * Double(z) * scales[k]
                        den += wt
                    }
                }

                let value: Double
                if den > 0 {
                    value = num / den
                } else {
                    let zShortRaw = orderedFrames[0].linearRGB[i]
                    let zLongRaw = orderedFrames[lastIdx].linearRGB[i]
                    let zShort = (zShortRaw.isFinite && zShortRaw > 0) ? zShortRaw : 0
                    let zLong = (zLongRaw.isFinite && zLongRaw > 0) ? zLongRaw : 0
                    if zShort >= 0.98 {
                        // Clipped in all brackets: preserve shortest-exposure lower bound.
                        value = Double(zShort) * scales[0]
                    } else if zLong <= 0.002 {
                        // Crushed/dark in all brackets: preserve longest-exposure shadow signal.
                        value = Double(zLong) * scales[lastIdx]
                    } else {
                        // Wide gap between brackets (shortest crushed, longest clipped):
                        // prefer the longest unclipped frame with positive signal, else the shortest clipped frame.
                        var picked: Double?
                        for k in stride(from: lastIdx, through: 0, by: -1) {
                            let r = orderedFrames[k].linearRGB[i]
                            if r.isFinite, r > 0, r < 0.98 {
                                picked = Double(r) * scales[k]
                                break
                            }
                        }
                        if let picked {
                            value = picked
                        } else {
                            var clipped: Double?
                            for k in 0...lastIdx {
                                let r = orderedFrames[k].linearRGB[i]
                                if r.isFinite, r >= 0.98 {
                                    clipped = Double(r) * scales[k]
                                    break
                                }
                            }
                            value = clipped ?? (Double(zLong) * scales[lastIdx])
                        }
                    }
                }
                dst[i] = (value.isFinite && value > 0) ? Float(min(value, Double(Float.greatestFiniteMagnitude) * 0.5)) : 0
            }
        }

        return LinearHDRImage(width: w, height: h, rgb: out, chromaticities: chromaticities)
    }

    // MARK: - Equirectangular Stitching

    /// Builds a right-handed Y-up camera-to-world rotation matrix (`+X` right, `+Y` up, `-Z` forward).
    /// Azimuth `0°` looks along `-Z`, `+90°` along `+X`; elevation `+90°` is zenith (`+Y`).
    static func cameraToWorldMatrix(azimuthDeg: Double, elevationDeg: Double) -> simd_float3x3 {
        let az = Float(azimuthDeg * .pi / 180.0)
        let el = Float(min(max(elevationDeg, -90.0), 90.0) * .pi / 180.0)
        let cosEl = cosf(el)
        let sinEl = sinf(el)
        let sinAz = sinf(az)
        let cosAz = cosf(az)

        let forward = SIMD3<Float>(sinAz * cosEl, sinEl, -cosAz * cosEl)
        let right = SIMD3<Float>(cosAz, 0, sinAz)
        let up = simd_normalize(simd_cross(right, forward))
        return simd_float3x3(columns: (right, up, -forward))
    }

    private struct PreparedSector: @unchecked Sendable {
        let w2c: simd_float3x3
        let forward: SIMD3<Float>
        let invTanH: Float
        let invTanV: Float
        let cosMaxAngle: Float
        let width: Int
        let height: Int
        let rgb: [Float]
        let toBT709: simd_float3x3?
    }

    /// Stitches captured HDR sectors into a `2:1` (`width × width/2`) Y-up equirectangular map
    /// using pinhole projection, smooth cosine border feathering, and pull-push hole filling.
    /// `coverageFraction` measures only actually-covered solid-angle-weighted pixels (before hole-fill).
    static func stitchEquirectangular(
        sectors: [HDRSectorCapture],
        width: Int = 2048,
        progress: (@Sendable (Double) -> Void)? = nil
    ) -> HDRIStitchResult? {
        guard width >= 2, !sectors.isEmpty else { return nil }
        let outW = width
        let outH = max(1, width / 2)

        let prepared: [PreparedSector] = sectors.compactMap { s in
            guard s.image.width > 0, s.image.height > 0,
                  s.image.rgb.count == s.image.width * s.image.height * 3,
                  s.hFovDeg.isFinite, s.vFovDeg.isFinite,
                  s.hFovDeg > 1.0, s.hFovDeg < 179.0,
                  s.vFovDeg > 1.0, s.vFovDeg < 179.0 else {
                return nil
            }
            let c2w = s.rotationMatrix.flatMap { isFiniteMatrix($0) ? orthonormalize($0) : nil }
                ?? cameraToWorldMatrix(azimuthDeg: s.azimuthDeg, elevationDeg: s.elevationDeg)
            let w2c = c2w.transpose
            let forward = -c2w.columns.2
            let tanH = tanf(Float(s.hFovDeg * .pi / 360.0))
            let tanV = tanf(Float(s.vFovDeg * .pi / 360.0))
            guard tanH > 1e-4, tanV > 1e-4 else { return nil }
            let cosDiag = 1.0 / sqrtf(1.0 + tanH * tanH + tanV * tanV) - 0.002
            return PreparedSector(
                w2c: w2c,
                forward: forward,
                invTanH: 1.0 / tanH,
                invTanV: 1.0 / tanV,
                cosMaxAngle: cosDiag,
                width: s.image.width,
                height: s.image.height,
                rgb: s.image.rgb,
                toBT709: matrixToBT709(from: s.image.chromaticities)
            )
        }
        guard !prepared.isEmpty else { return nil }

        // Precompute longitude trig table once.
        var sinLon = [Float](repeating: 0, count: outW)
        var negCosLon = [Float](repeating: 0, count: outW)
        for x in 0..<outW {
            let u = (Double(x) + 0.5) / Double(outW)
            let lon = (u * 2.0 - 1.0) * .pi
            sinLon[x] = Float(sin(lon))
            negCosLon[x] = Float(-cos(lon))
        }

        let pixelCount = outW * outH
        var rgb = [Float](repeating: 0, count: pixelCount * 3)
        var covered = [UInt8](repeating: 0, count: pixelCount)

        let bandCount = min(outH, max(1, min(16, ProcessInfo.processInfo.activeProcessorCount * 2)))
        let rowsPerBand = (outH + bandCount - 1) / bandCount

        var bandTotalOmega = [Double](repeating: 0, count: bandCount)
        var bandCoveredOmega = [Double](repeating: 0, count: bandCount)
        var bandAmbientR = [Double](repeating: 0, count: bandCount)
        var bandAmbientG = [Double](repeating: 0, count: bandCount)
        var bandAmbientB = [Double](repeating: 0, count: bandCount)
        let doneBands = OSAllocatedUnfairLock(initialState: 0)

        rgb.withUnsafeMutableBufferPointer { rgbBuf in
            covered.withUnsafeMutableBufferPointer { covBuf in
                bandTotalOmega.withUnsafeMutableBufferPointer { totBuf in
                    bandCoveredOmega.withUnsafeMutableBufferPointer { covOBuf in
                        bandAmbientR.withUnsafeMutableBufferPointer { ambRBuf in
                            bandAmbientG.withUnsafeMutableBufferPointer { ambGBuf in
                                bandAmbientB.withUnsafeMutableBufferPointer { ambBBuf in
                                    let rgbPtr = rgbBuf.baseAddress!
                                    let covPtr = covBuf.baseAddress!
                                    let totPtr = totBuf.baseAddress!
                                    let covOPtr = covOBuf.baseAddress!
                                    let ambRPtr = ambRBuf.baseAddress!
                                    let ambGPtr = ambGBuf.baseAddress!
                                    let ambBPtr = ambBBuf.baseAddress!

                                    DispatchQueue.concurrentPerform(iterations: bandCount) { band in
                                        let yStart = band * rowsPerBand
                                        let yEnd = min(outH, yStart + rowsPerBand)
                                        guard yStart < yEnd else { return }

                                        var localTot = 0.0
                                        var localCov = 0.0
                                        var localR = 0.0
                                        var localG = 0.0
                                        var localB = 0.0
                                        let halfPi: Float = .pi * 0.5

                                        for y in yStart..<yEnd {
                                            let v = (Double(y) + 0.5) / Double(outH)
                                            let lat = (0.5 - v) * .pi
                                            let cosLatD = max(0.0, cos(lat)) // equals sin(theta)
                                            let cosLat = Float(cosLatD)
                                            let sinLat = Float(sin(lat))
                                            let rowBase = y * outW
                                            localTot += cosLatD * Double(outW)

                                            for x in 0..<outW {
                                                let dir = SIMD3<Float>(
                                                    sinLon[x] * cosLat,
                                                    sinLat,
                                                    negCosLon[x] * cosLat
                                                )

                                                var accR: Float = 0
                                                var accG: Float = 0
                                                var accB: Float = 0
                                                var accW: Float = 0

                                                for sec in prepared {
                                                    if simd_dot(dir, sec.forward) < sec.cosMaxAngle { continue }
                                                    let dc = sec.w2c * dir
                                                    let depth = -dc.z
                                                    if depth <= 1e-4 { continue }
                                                    let invDepth = 1.0 / depth
                                                    let nx = dc.x * invDepth * sec.invTanH
                                                    if abs(nx) > 1.0 { continue }
                                                    let ny = -dc.y * invDepth * sec.invTanV
                                                    if abs(ny) > 1.0 { continue }

                                                    // Raised-cosine (cos^2) feathering gives C1-smooth zero-seam borders.
                                                    let cx = max(0.0, cosf(nx * halfPi))
                                                    let cy = max(0.0, cosf(ny * halfPi))
                                                    let wt = max(1e-5, cx * cx * cy * cy)

                                                    let uImg = (nx * 0.5 + 0.5) * Float(sec.width) - 0.5
                                                    let vImg = (ny * 0.5 + 0.5) * Float(sec.height) - 0.5
                                                    var sample = sampleBilinear(sec.rgb, width: sec.width, height: sec.height, x: uImg, y: vImg)
                                                    if let m = sec.toBT709 {
                                                        sample = simd_max(m * sample, .zero)
                                                    }
                                                    accR += sample.x * wt
                                                    accG += sample.y * wt
                                                    accB += sample.z * wt
                                                    accW += wt
                                                }

                                                let pIdx = rowBase + x
                                                if accW > 0 {
                                                    let invW = 1.0 / accW
                                                    let r = accR * invW
                                                    let g = accG * invW
                                                    let b = accB * invW
                                                    let o = pIdx * 3
                                                    rgbPtr[o] = r.isFinite ? max(0, r) : 0
                                                    rgbPtr[o + 1] = g.isFinite ? max(0, g) : 0
                                                    rgbPtr[o + 2] = b.isFinite ? max(0, b) : 0
                                                    covPtr[pIdx] = 1
                                                    localCov += cosLatD
                                                    localR += Double(rgbPtr[o]) * cosLatD
                                                    localG += Double(rgbPtr[o + 1]) * cosLatD
                                                    localB += Double(rgbPtr[o + 2]) * cosLatD
                                                }
                                            }
                                        }

                                        totPtr[band] = localTot
                                        covOPtr[band] = localCov
                                        ambRPtr[band] = localR
                                        ambGPtr[band] = localG
                                        ambBPtr[band] = localB

                                        if let progress {
                                            let n = doneBands.withLock { c -> Int in
                                                c += 1
                                                return c
                                            }
                                            progress(0.82 * Double(n) / Double(bandCount))
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        let totalOmega = bandTotalOmega.reduce(0, +)
        let coveredOmega = bandCoveredOmega.reduce(0, +)
        let coverageFraction = totalOmega > 0 ? min(1.0, max(0.0, coveredOmega / totalOmega)) : 0.0

        let ambient: SIMD3<Float>
        if coveredOmega > 0 {
            ambient = SIMD3<Float>(
                Float(bandAmbientR.reduce(0, +) / coveredOmega),
                Float(bandAmbientG.reduce(0, +) / coveredOmega),
                Float(bandAmbientB.reduce(0, +) / coveredOmega)
            )
        } else {
            ambient = .zero
        }

        if covered.contains(0) {
            fillHolesPullPush(rgb: &rgb, covered: covered, width: outW, height: outH, fallbackAmbient: ambient)
        }
        progress?(0.92)

        let image = LinearHDRImage(
            width: outW,
            height: outH,
            rgb: rgb,
            chromaticities: ColorScience.rec709Primaries
        )
        let stats = computeSHAndStats(image)
        progress?(1.0)

        return HDRIStitchResult(
            image: image,
            coverageFraction: coverageFraction,
            dynamicRangeEV: stats.drEV,
            dominantLightKelvin: stats.cctK,
            dominantLightDirection: stats.dir,
            shCoefficientsRGB: stats.sh
        )
    }

    // MARK: - Cubemap Conversion

    /// Converts a Metal `typeCube` texture (`rgba16Float`, `rgba32Float`, `bgra8Unorm`, `rgba8Unorm`,
    /// and `*_srgb` variants) into a `2:1` linear HDR equirectangular image.
    /// Automatically blits `.private` textures into a shared staging buffer.
    private static let cachedBlitQueue = OSAllocatedUnfairLock<(deviceID: ObjectIdentifier, queue: MTLCommandQueue)?>(uncheckedState: nil)

    private static func blitCommandQueue(for device: MTLDevice) -> MTLCommandQueue? {
        let id = ObjectIdentifier(device)
        if let existing = cachedBlitQueue.withLockUnchecked({ $0 }), existing.deviceID == id {
            return existing.queue
        }
        guard let created = device.makeCommandQueue() else { return nil }
        created.label = "anomaly.witness.hdri.cubemapBlit"
        cachedBlitQueue.withLockUnchecked { $0 = (id, created) }
        return created
    }

    private static func cubemapBytesPerPixel(_ fmt: MTLPixelFormat) -> Int? {
        switch fmt {
        case .rgba16Float: return 8
        case .rgba32Float: return 16
        case .bgra8Unorm, .rgba8Unorm, .bgra8Unorm_srgb, .rgba8Unorm_srgb: return 4
        default:
            AppLogger.warn("hdri", "unsupported cubemap pixelFormat \(fmt.rawValue)")
            return nil
        }
    }

    private static func preparePrivateCubemapBlit(
        texture: MTLTexture,
        bpp: Int
    ) -> (cmd: MTLCommandBuffer, staging: MTLBuffer, alignedBPR: Int, alignedBPI: Int)? {
        guard !AppForegroundGate.isBackgrounded else {
            AppLogger.warn("hdri", "skipping private cubemap Metal blit while backgrounded")
            return nil
        }
        let faceSize = texture.width
        let alignedBPR = ((faceSize * bpp + 255) / 256) * 256
        let alignedBPI = alignedBPR * faceSize
        guard let staging = texture.device.makeBuffer(length: alignedBPI * 6, options: .storageModeShared),
              let queue = blitCommandQueue(for: texture.device),
              let cmd = queue.makeCommandBuffer(),
              let blit = cmd.makeBlitCommandEncoder() else {
            AppLogger.warn("hdri", "failed to allocate Metal staging buffer for private cubemap")
            return nil
        }
        let origin = MTLOrigin(x: 0, y: 0, z: 0)
        let size = MTLSize(width: faceSize, height: faceSize, depth: 1)
        for slice in 0..<6 {
            blit.copy(
                from: texture,
                sourceSlice: slice,
                sourceLevel: 0,
                sourceOrigin: origin,
                sourceSize: size,
                to: staging,
                destinationOffset: slice * alignedBPI,
                destinationBytesPerRow: alignedBPR,
                destinationBytesPerImage: alignedBPI
            )
        }
        blit.endEncoding()
        return (cmd, staging, alignedBPR, alignedBPI)
    }

    private static func readSharedCubemapFaces(texture: MTLTexture, bpp: Int) -> [[Float]]? {
        let faceSize = texture.width
        let fmt = texture.pixelFormat
        let bpr = faceSize * bpp
        let bpi = bpr * faceSize
        var scratch = [UInt8](repeating: 0, count: bpi)
        let region = MTLRegionMake2D(0, 0, faceSize, faceSize)
        var faces: [[Float]] = []
        faces.reserveCapacity(6)
        for slice in 0..<6 {
            scratch.withUnsafeMutableBytes { raw in
                guard let ptr = raw.baseAddress else { return }
                texture.getBytes(ptr, bytesPerRow: bpr, bytesPerImage: bpi, from: region, mipmapLevel: 0, slice: slice)
            }
            let decoded = scratch.withUnsafeBytes { raw -> [Float] in
                guard let ptr = raw.baseAddress else { return [] }
                return decodeCubeFace(base: ptr, size: faceSize, bytesPerRow: bpr, format: fmt)
            }
            guard decoded.count == faceSize * faceSize * 3 else { return nil }
            faces.append(decoded)
        }
        return faces
    }

    /// Async, timeout-bounded counterpart of `cubemapToEquirectangular` that never blocks a
    /// Swift Concurrency cooperative thread on `MTLCommandBuffer.waitUntilCompleted()`.
    static func cubemapToEquirectangularAsync(
        texture: MTLTexture,
        width: Int = 1024,
        timeoutSeconds: Double = 2.0
    ) async -> LinearHDRImage? {
        guard texture.textureType == .typeCube,
              texture.width > 0,
              texture.height == texture.width,
              texture.storageMode != .memoryless,
              width >= 2,
              let bpp = cubemapBytesPerPixel(texture.pixelFormat) else {
            return nil
        }
        let faceSize = texture.width
        let fmt = texture.pixelFormat
        let faces: [[Float]]
        if texture.storageMode == .private {
            guard let prep = preparePrivateCubemapBlit(texture: texture, bpp: bpp) else { return nil }
            let completed: Bool = await withCheckedContinuation { cont in
                let done = OSAllocatedUnfairLock(initialState: false)
                let finish: @Sendable (Bool) -> Void = { ok in
                    if done.withLock({ f in if f { return false }; f = true; return true }) {
                        cont.resume(returning: ok)
                    }
                }
                let timer = DispatchWorkItem {
                    AppLogger.warn("hdri", "cubemap blit timed out after \(String(format: "%.1f", timeoutSeconds))s")
                    finish(false)
                }
                let timerBox = OSAllocatedUnfairLock<DispatchWorkItem?>(uncheckedState: timer)
                prep.cmd.addCompletedHandler { buf in
                    timerBox.withLockUnchecked { $0 }?.cancel()
                    if buf.status != .completed {
                        AppLogger.warn("hdri", "cubemap blit failed: \(buf.error?.localizedDescription ?? "status \(buf.status.rawValue)")")
                        finish(false)
                    } else {
                        finish(true)
                    }
                }
                let committed = AppForegroundGate.withForegroundCommit {
                    prep.cmd.commit()
                    return true
                }
                guard committed == true else {
                    AppLogger.warn("hdri", "aborting private cubemap Metal commit after backgrounding")
                    finish(false)
                    return
                }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(
                    deadline: .now() + max(0.2, timeoutSeconds),
                    execute: timer
                )
            }
            guard completed else { return nil }
            let base = prep.staging.contents()
            faces = (0..<6).map { slice in
                decodeCubeFace(
                    base: base.advanced(by: slice * prep.alignedBPI),
                    size: faceSize,
                    bytesPerRow: prep.alignedBPR,
                    format: fmt
                )
            }
        } else {
            guard let shared = readSharedCubemapFaces(texture: texture, bpp: bpp) else { return nil }
            faces = shared
        }
        return projectCubemapFaces(faces, faceSize: faceSize, width: width)
    }

    static func cubemapToEquirectangular(texture: MTLTexture, width: Int = 1024) -> LinearHDRImage? {
        guard texture.textureType == .typeCube,
              texture.width > 0,
              texture.height == texture.width,
              texture.storageMode != .memoryless,
              width >= 2,
              let bpp = cubemapBytesPerPixel(texture.pixelFormat) else {
            return nil
        }

        let fmt = texture.pixelFormat
        let faceSize = texture.width
        let faces: [[Float]]

        if texture.storageMode == .private {
            guard let prep = preparePrivateCubemapBlit(texture: texture, bpp: bpp) else { return nil }
            let sem = DispatchSemaphore(value: 0)
            prep.cmd.addCompletedHandler { _ in sem.signal() }
            let committed = AppForegroundGate.withForegroundCommit {
                prep.cmd.commit()
                return true
            }
            guard committed == true else {
                AppLogger.warn("hdri", "aborting private cubemap Metal commit after backgrounding")
                return nil
            }
            guard sem.wait(timeout: .now() + 2.0) == .success, prep.cmd.status == .completed else {
                AppLogger.warn("hdri", "cubemap blit failed or timed out: \(prep.cmd.error?.localizedDescription ?? "status \(prep.cmd.status.rawValue)")")
                return nil
            }
            let base = prep.staging.contents()
            faces = (0..<6).map { slice in
                decodeCubeFace(
                    base: base.advanced(by: slice * prep.alignedBPI),
                    size: faceSize,
                    bytesPerRow: prep.alignedBPR,
                    format: fmt
                )
            }
        } else {
            guard let shared = readSharedCubemapFaces(texture: texture, bpp: bpp) else { return nil }
            faces = shared
        }

        return projectCubemapFaces(faces, faceSize: faceSize, width: width)
    }

    private static func projectCubemapFaces(_ faces: [[Float]], faceSize: Int, width: Int) -> LinearHDRImage {
        let outW = width
        let outH = max(1, width / 2)
        var out = [Float](repeating: 0, count: outW * outH * 3)
        let fs = Float(faceSize)

        var sinLon = [Float](repeating: 0, count: outW)
        var negCosLon = [Float](repeating: 0, count: outW)
        for x in 0..<outW {
            let lon = ((Double(x) + 0.5) / Double(outW) * 2.0 - 1.0) * .pi
            sinLon[x] = Float(sin(lon))
            negCosLon[x] = Float(-cos(lon))
        }

        for y in 0..<outH {
            let lat = (0.5 - (Double(y) + 0.5) / Double(outH)) * .pi
            let cosLat = Float(cos(lat))
            let dy = Float(sin(lat))
            let rowOffset = y * outW

            for x in 0..<outW {
                let dx = sinLon[x] * cosLat
                let dz = negCosLon[x] * cosLat
                let ax = abs(dx), ay = abs(dy), az = abs(dz)

                let face: Int
                let sc: Float
                let tc: Float
                let ma: Float
                if ax >= ay && ax >= az {
                    ma = max(ax, 1e-8)
                    if dx >= 0 { face = 0; sc = -dz; tc = -dy } // +X
                    else       { face = 1; sc =  dz; tc = -dy } // -X
                } else if ay >= ax && ay >= az {
                    ma = max(ay, 1e-8)
                    if dy >= 0 { face = 2; sc =  dx; tc =  dz } // +Y
                    else       { face = 3; sc =  dx; tc = -dz } // -Y
                } else {
                    ma = max(az, 1e-8)
                    if dz >= 0 { face = 4; sc =  dx; tc = -dy } // +Z
                    else       { face = 5; sc = -dx; tc = -dy } // -Z
                }

                let u = 0.5 * (sc / ma + 1.0) * fs - 0.5
                let v = 0.5 * (tc / ma + 1.0) * fs - 0.5
                let c = sampleBilinear(faces[face], width: faceSize, height: faceSize, x: u, y: v)
                let o = (rowOffset + x) * 3
                out[o] = c.x
                out[o + 1] = c.y
                out[o + 2] = c.z
            }
        }

        return LinearHDRImage(
            width: outW,
            height: outH,
            rgb: out,
            chromaticities: ColorScience.rec709Primaries
        )
    }

    // MARK: - Spherical Harmonics & Lighting Stats

    /// Computes solid-angle-weighted 9-coefficient (L=2) orthonormal real RGB spherical harmonics,
    /// dynamic range in EV (`log2(p99.9 / max(p0.5, 1e-5))`), dominant light direction, and
    /// dominant light CCT in Kelvin (McCamy's formula, clamped to `1800...15000 K`).
    static func computeSHAndStats(
        _ image: LinearHDRImage
    ) -> (sh: [[Float]], drEV: Double, cctK: Double, dir: SIMD3<Float>) {
        let zeroSH = Array(repeating: [Float](repeating: 0, count: 3), count: 9)
        let w = image.width
        let h = image.height
        guard w > 0, h > 0, image.rgb.count == w * h * 3 else {
            return (zeroSH, 0, 5600, SIMD3<Float>(0, 1, 0))
        }

        let to709 = matrixToBT709(from: image.chromaticities)
        let dTheta = Double.pi / Double(h)
        let dPhi = (2.0 * Double.pi) / Double(w)

        var sinLon = [Double](repeating: 0, count: w)
        var negCosLon = [Double](repeating: 0, count: w)
        for x in 0..<w {
            let lon = ((Double(x) + 0.5) / Double(w) * 2.0 - 1.0) * .pi
            sinLon[x] = sin(lon)
            negCosLon[x] = -cos(lon)
        }

        var shR = [Double](repeating: 0, count: 9)
        var shG = [Double](repeating: 0, count: 9)
        var shB = [Double](repeating: 0, count: 9)
        var totalOmega = 0.0

        // Equal-area spherical bins (16 lon × 8 cos(theta) bands) for unbiased dominant-light detection.
        let nLonBins = min(w, 16)
        let nLatBins = min(h, 8)
        let binCount = nLonBins * nLatBins
        var binFlux = [Double](repeating: 0, count: binCount)
        var binDir = [SIMD3<Double>](repeating: .zero, count: binCount)
        var binRGB = [SIMD3<Double>](repeating: .zero, count: binCount)

        // Exact sort for <= 262k pixels; 8192-bin log2 histogram (~0.006 EV resolution) for large maps.
        let pixelCount = w * h
        let useExactSort = pixelCount <= 262_144
        var lumSamples = useExactSort ? [Float](repeating: 0, count: pixelCount) : []
        let histBins = 8192
        let histMinEV = -24.0
        let histMaxEV = 24.0
        let histScale = Double(histBins - 1) / (histMaxEV - histMinEV)
        var hist = useExactSort ? [] : [Int](repeating: 0, count: histBins)
        var histUnderflow = 0
        var maxLum = 0.0

        let c0 = 0.28209479177387814
        let c1 = 0.4886025119029199
        let c2 = 1.0925484305920792
        let c3 = 0.31539156525252005
        let c4 = 0.5462742152960396

        image.rgb.withUnsafeBufferPointer { src in
            for y in 0..<h {
                let theta = (Double(y) + 0.5) * dTheta
                let sinT = max(0.0, sin(theta))
                let dy = cos(theta)
                let dOmega = sinT * dTheta * dPhi
                totalOmega += dOmega * Double(w)

                // Equal-area band in [0, nLatBins - 1] from cos(theta) in [1, -1].
                let latBin = min(nLatBins - 1, max(0, Int((1.0 - dy) * 0.5 * Double(nLatBins))))
                let rowBase = y * w

                for x in 0..<w {
                    let pIdx = rowBase + x
                    let o = pIdx * 3
                    let rf = src[o], gf = src[o + 1], bf = src[o + 2]
                    let r = (rf.isFinite && rf > 0) ? Double(rf) : 0.0
                    let g = (gf.isFinite && gf > 0) ? Double(gf) : 0.0
                    let b = (bf.isFinite && bf > 0) ? Double(bf) : 0.0

                    let dx = sinLon[x] * sinT
                    let dz = negCosLon[x] * sinT

                    let y0 = c0 * dOmega
                    let y1 = (c1 * dy) * dOmega
                    let y2 = (c1 * dz) * dOmega
                    let y3 = (c1 * dx) * dOmega
                    let y4 = (c2 * dx * dy) * dOmega
                    let y5 = (c2 * dy * dz) * dOmega
                    let y6 = (c3 * (3.0 * dz * dz - 1.0)) * dOmega
                    let y7 = (c2 * dx * dz) * dOmega
                    let y8 = (c4 * (dx * dx - dy * dy)) * dOmega

                    shR[0] += r * y0; shG[0] += g * y0; shB[0] += b * y0
                    shR[1] += r * y1; shG[1] += g * y1; shB[1] += b * y1
                    shR[2] += r * y2; shG[2] += g * y2; shB[2] += b * y2
                    shR[3] += r * y3; shG[3] += g * y3; shB[3] += b * y3
                    shR[4] += r * y4; shG[4] += g * y4; shB[4] += b * y4
                    shR[5] += r * y5; shG[5] += g * y5; shB[5] += b * y5
                    shR[6] += r * y6; shG[6] += g * y6; shB[6] += b * y6
                    shR[7] += r * y7; shG[7] += g * y7; shB[7] += b * y7
                    shR[8] += r * y8; shG[8] += g * y8; shB[8] += b * y8

                    let r7: Double
                    let g7: Double
                    let b7: Double
                    if let m = to709 {
                        let c = simd_max(m * SIMD3<Float>(Float(r), Float(g), Float(b)), .zero)
                        r7 = Double(c.x); g7 = Double(c.y); b7 = Double(c.z)
                    } else {
                        r7 = r; g7 = g; b7 = b
                    }
                    let lum = 0.2126729 * r7 + 0.7151522 * g7 + 0.0721750 * b7
                    if lum > maxLum { maxLum = lum }

                    if useExactSort {
                        lumSamples[pIdx] = Float(lum)
                    } else if lum <= 5.96e-8 { // 2^-24
                        histUnderflow += 1
                    } else {
                        let ev = log2(lum)
                        let bi = min(histBins - 1, max(0, Int(((ev - histMinEV) * histScale).rounded())))
                        hist[bi] += 1
                    }

                    if lum > 0, dOmega > 0 {
                        let lonBin = min(nLonBins - 1, (x * nLonBins) / w)
                        let bIdx = latBin * nLonBins + lonBin
                        let flux = lum * dOmega
                        binFlux[bIdx] += flux
                        binDir[bIdx] += SIMD3<Double>(dx, dy, dz) * flux
                        // Weight RGB by flux so a small bright lamp's chromaticity dominates dim ambient in the bin.
                        binRGB[bIdx] += SIMD3<Double>(r7, g7, b7) * flux
                    }
                }
            }
        }

        // Normalize discrete midpoint quadrature to exact 4π steradians.
        let omegaNorm = totalOmega > 0 ? (4.0 * Double.pi) / totalOmega : 1.0
        var shOut: [[Float]] = []
        shOut.reserveCapacity(9)
        for k in 0..<9 {
            shOut.append([
                SafeJSON.finite(Float(shR[k] * omegaNorm)),
                SafeJSON.finite(Float(shG[k] * omegaNorm)),
                SafeJSON.finite(Float(shB[k] * omegaNorm)),
            ])
        }

        // Percentiles p0.5 and p99.9.
        let p005: Double
        let p999: Double
        if useExactSort {
            lumSamples.sort()
            let iLo = min(pixelCount - 1, max(0, Int((Double(pixelCount - 1) * 0.005).rounded())))
            let iHi = min(pixelCount - 1, max(0, Int((Double(pixelCount - 1) * 0.999).rounded())))
            p005 = Double(lumSamples[iLo])
            p999 = Double(lumSamples[iHi])
        } else {
            func quantile(_ q: Double) -> Double {
                let target = max(1, Int((Double(pixelCount) * q).rounded(.up)))
                var cum = histUnderflow
                if cum >= target { return 0.0 }
                for i in 0..<histBins {
                    cum += hist[i]
                    if cum >= target {
                        let ev = histMinEV + Double(i) / histScale
                        return pow(2.0, ev)
                    }
                }
                return maxLum
            }
            p005 = quantile(0.005)
            p999 = quantile(0.999)
        }
        let drEV: Double
        if p999 <= 1e-5 {
            drEV = 0.0
        } else {
            drEV = max(0.0, log2(p999 / max(p005, 1e-5)))
        }

        // Dominant light bin (brightest solid-angle-weighted equal-area region).
        var bestIdx = 0
        var bestFlux = -1.0
        for i in 0..<binCount where binFlux[i] > bestFlux {
            bestFlux = binFlux[i]
            bestIdx = i
        }

        let domDir: SIMD3<Float>
        let domCCT: Double
        if bestFlux > 0 {
            let d = binDir[bestIdx]
            let len = simd_length(d)
            domDir = len > 1e-12 ? SIMD3<Float>(Float(d.x / len), Float(d.y / len), Float(d.z / len)) : SIMD3<Float>(0, 1, 0)
            domCCT = cctKelvin(linearBT709: binRGB[bestIdx])
        } else {
            domDir = SIMD3<Float>(0, 1, 0)
            domCCT = 5600.0
        }

        return (shOut, SafeJSON.finite(drEV), SafeJSON.finite(domCCT, fallback: 5600.0), domDir)
    }

    /// McCamy's CCT approximation from linear BT.709 (D65) RGB, clamped to `1800...15000 K`.
    static func cctKelvin(linearBT709 rgb: SIMD3<Double>) -> Double {
        let r = max(0.0, rgb.x.isFinite ? rgb.x : 0.0)
        let g = max(0.0, rgb.y.isFinite ? rgb.y : 0.0)
        let b = max(0.0, rgb.z.isFinite ? rgb.z : 0.0)
        let xXYZ = 0.4124564 * r + 0.3575761 * g + 0.1804375 * b
        let yXYZ = 0.2126729 * r + 0.7151522 * g + 0.0721750 * b
        let zXYZ = 0.0193339 * r + 0.1191920 * g + 0.9503041 * b
        let sum = xXYZ + yXYZ + zXYZ
        guard sum > 1e-12, sum.isFinite else { return 5600.0 }
        let x = xXYZ / sum
        let y = yXYZ / sum
        let denom = 0.1858 - y
        if y <= 0.1858 || abs(denom) < 1e-6 {
            return x < 0.3320 ? 15_000.0 : 1_800.0
        }
        let n = (x - 0.3320) / denom
        // McCamy's cubic turns back upward below its local minimum at n ≈ -1.282.
        if n <= -1.282 {
            return 1_800.0
        }
        let cct = 449.0 * n * n * n + 3525.0 * n * n + 6823.3 * n + 5520.33
        guard cct.isFinite else { return 5600.0 }
        return min(15_000.0, max(1_800.0, cct))
    }

    // MARK: - Temporal Median (Clean Plates)

    /// Per-pixel, per-channel temporal median stack (removes transient motion/noise for clean plates).
    static func temporalMedian(_ frames: [LinearHDRImage]) -> LinearHDRImage? {
        guard let first = frames.first else { return nil }
        let w = first.width
        let h = first.height
        guard w > 0, h > 0 else { return nil }
        let count = w * h * 3
        guard frames.allSatisfy({ $0.width == w && $0.height == h && $0.rgb.count == count }) else {
            return nil
        }

        let n = frames.count
        if n == 1 {
            let cleaned = first.rgb.map { $0.isFinite ? max(0, $0) : 0 }
            return LinearHDRImage(width: w, height: h, rgb: cleaned, chromaticities: first.chromaticities)
        }

        var out = [Float](repeating: 0, count: count)
        @inline(__always) func clean(_ v: Float) -> Float { v.isFinite ? max(0, v) : 0 }

        if n == 3 {
            let a = frames[0].rgb, b = frames[1].rgb, c = frames[2].rgb
            for i in 0..<count {
                let x = clean(a[i]), y = clean(b[i]), z = clean(c[i])
                out[i] = max(min(x, y), min(max(x, y), z))
            }
        } else if n == 5 {
            let f0 = frames[0].rgb, f1 = frames[1].rgb, f2 = frames[2].rgb, f3 = frames[3].rgb, f4 = frames[4].rgb
            for i in 0..<count {
                var a = clean(f0[i]), b = clean(f1[i]), c = clean(f2[i]), d = clean(f3[i]), e = clean(f4[i])
                if a > b { swap(&a, &b) }
                if c > d { swap(&c, &d) }
                if a > c { swap(&a, &c); swap(&b, &d) }
                // `a` is smallest of {a,b,c,d}; drop it and insert `e`.
                a = e
                if a > b { swap(&a, &b) }
                if a > c { swap(&a, &c); swap(&b, &d) }
                out[i] = min(b, c)
            }
        } else {
            var scratch = [Float](repeating: 0, count: n)
            let mid = n / 2
            let isOdd = (n & 1) == 1
            for i in 0..<count {
                for k in 0..<n { scratch[k] = clean(frames[k].rgb[i]) }
                if n <= 32 {
                    for j in 1..<n {
                        let key = scratch[j]
                        var m = j - 1
                        while m >= 0 && scratch[m] > key {
                            scratch[m + 1] = scratch[m]
                            m -= 1
                        }
                        scratch[m + 1] = key
                    }
                } else {
                    scratch.sort()
                }
                out[i] = isOdd ? scratch[mid] : 0.5 * (scratch[mid - 1] + scratch[mid])
            }
        }

        return LinearHDRImage(width: w, height: h, rgb: out, chromaticities: first.chromaticities)
    }

    // MARK: - Preview Rendering & File Output

    /// Tone-maps a linear HDR image with AgX and encodes an sRGB PNG preview.
    static func renderPreviewPNG(_ image: LinearHDRImage, maxWidth: Int = 1024) -> Data? {
        guard image.width > 0, image.height > 0, maxWidth > 0,
              image.rgb.count == image.width * image.height * 3 else {
            return nil
        }

        let outW = min(image.width, maxWidth)
        let outH = max(1, Int((Double(image.height) * Double(outW) / Double(image.width)).rounded()))
        let to709 = matrixToBT709(from: image.chromaticities)

        // Measure coarse log-average luminance to gently normalize extreme uncalibrated probes,
        // while keeping properly exposed 0 EV images (log-avg in 0.06...0.50) at gain 1.0.
        let stepX = max(1, image.width / 128)
        let stepY = max(1, image.height / 64)
        var logSum = 0.0
        var logCount = 0
        for y in stride(from: 0, to: image.height, by: stepY) {
            for x in stride(from: 0, to: image.width, by: stepX) {
                let o = (y * image.width + x) * 3
                var c = SIMD3<Float>(
                    image.rgb[o].isFinite ? max(0, image.rgb[o]) : 0,
                    image.rgb[o + 1].isFinite ? max(0, image.rgb[o + 1]) : 0,
                    image.rgb[o + 2].isFinite ? max(0, image.rgb[o + 2]) : 0
                )
                if let m = to709 { c = simd_max(m * c, .zero) }
                let lum = Double(0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z)
                if lum > 1e-6 {
                    logSum += log(lum + 1e-4)
                    logCount += 1
                }
            }
        }
        let gain: Float
        if logCount > 0 {
            let logAvg = exp(logSum / Double(logCount))
            if logAvg < 0.06 {
                gain = Float(min(16.0, 0.06 / max(logAvg, 1e-4)))
            } else if logAvg > 0.50 {
                gain = Float(max(0.005, 0.50 / logAvg))
            } else {
                gain = 1.0
            }
        } else {
            gain = 1.0
        }

        var rgba = [UInt8](repeating: 255, count: outW * outH * 4)
        let scaleX = Float(image.width) / Float(outW)
        let scaleY = Float(image.height) / Float(outH)

        for y in 0..<outH {
            let sy = (Float(y) + 0.5) * scaleY - 0.5
            for x in 0..<outW {
                let sx = (Float(x) + 0.5) * scaleX - 0.5
                var c = sampleBilinear(image.rgb, width: image.width, height: image.height, x: sx, y: sy)
                if let m = to709 { c = simd_max(m * c, .zero) }
                let mapped = ColorScience.applyAgX(c * gain, punchy: false)
                let r = ColorScience.linearToSRGB(mapped.x)
                let g = ColorScience.linearToSRGB(mapped.y)
                let b = ColorScience.linearToSRGB(mapped.z)
                let o = (y * outW + x) * 4
                rgba[o] = UInt8(min(255, max(0, Int((r * 255.0).rounded()))))
                rgba[o + 1] = UInt8(min(255, max(0, Int((g * 255.0).rounded()))))
                rgba[o + 2] = UInt8(min(255, max(0, Int((b * 255.0).rounded()))))
                rgba[o + 3] = 255
            }
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let cgImage: CGImage? = rgba.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress,
                  let ctx = CGContext(
                    data: ptr,
                    width: outW,
                    height: outH,
                    bitsPerComponent: 8,
                    bytesPerRow: outW * 4,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                  ) else { return nil }
            return ctx.makeImage()
        }
        guard let cgImage else { return nil }
        return UIImage(cgImage: cgImage).pngData()
    }

    /// Writes `env.exr`, `env.hdr`, `env_preview.png`, `coverage.json`, and `sh_lighting.json` into `hdriDir`.
    @discardableResult
    static func writeOutputs(
        _ result: HDRIStitchResult,
        to hdriDir: URL,
        writeEXR: Bool,
        writeHDR: Bool,
        sectors: [HDRISector]
    ) throws -> UIImage? {
        guard writeEXR || writeHDR else {
            throw NSError(domain: "anomaly.witness.hdri", code: 1, userInfo: [NSLocalizedDescriptionKey: "Enable EXR or HDR output before stitching."])
        }
        try FileManager.default.createDirectory(at: hdriDir, withIntermediateDirectories: true)
        var writtenFiles: [String] = []

        if writeEXR {
            try EXRExporter.write(result.image, to: hdriDir.appending(path: "env.exr"))
            writtenFiles.append("env.exr")
        }
        if writeHDR {
            try HDRExporter.write(result.image, to: hdriDir.appending(path: "env.hdr"))
            writtenFiles.append("env.hdr")
        }

        var previewImage: UIImage?
        if let png = renderPreviewPNG(result.image, maxWidth: 1024) {
            try png.write(to: hdriDir.appending(path: "env_preview.png"), options: .atomic)
            writtenFiles.append("env_preview.png")
            previewImage = UIImage(data: png)
        }

        let nowISO = SafeJSON.isoString()
        let dirArray: [Double] = [
            Double(SafeJSON.finite(result.dominantLightDirection.x)),
            Double(SafeJSON.finite(result.dominantLightDirection.y)),
            Double(SafeJSON.finite(result.dominantLightDirection.z)),
        ]
        let capturedCount = sectors.filter(\.captured).count

        let coverage: [String: Any] = [
            "schema": 1,
            "created_at": nowISO,
            "width": result.image.width,
            "height": result.image.height,
            "projection": "equirectangular_2x1_y_up",
            "coverage_fraction": SafeJSON.finite(result.coverageFraction),
            "captured_sectors": capturedCount,
            "total_sectors": sectors.count,
            "dynamic_range_ev": SafeJSON.finite(result.dynamicRangeEV),
            "dominant_light_kelvin": SafeJSON.finite(result.dominantLightKelvin, fallback: 5600),
            "dominant_light_direction": dirArray,
            "files": writtenFiles,
            "sectors": sectors.map { s -> [String: Any] in
                [
                    "id": s.id,
                    "azimuth_deg": SafeJSON.finite(s.azimuthDeg),
                    "elevation_deg": SafeJSON.finite(s.elevationDeg),
                    "captured": s.captured,
                ]
            },
        ]
        try SafeJSON.writeThrowing(coverage, to: hdriDir.appending(path: "coverage.json"))

        let shDict: [String: Any] = [
            "schema": 1,
            "created_at": nowISO,
            "order": 2,
            "basis": "real_orthonormal_y_up",
            "convention": "Y-up direction: lon in [-pi, pi], theta in [0, pi], x=sin(lon)*sin(theta), y=cos(theta), z=-cos(lon)*sin(theta); coefficients_rgb are raw radiance projections (no cosine convolution); indices 0..8 use Z-polar Cartesian real orthonormal SH (Ramamoorthi-Hanrahan, no Condon-Shortley phase): 0: c0, 1: c1*y, 2: c1*z, 3: c1*x, 4: c2*x*y, 5: c2*y*z, 6: c3*(3*z^2-1), 7: c2*x*z, 8: c4*(x^2-y^2)",
            "color_space": colorSpaceLabel(for: result.image.chromaticities),
            "coefficients_rgb": result.shCoefficientsRGB.map { row in row.map { Double(SafeJSON.finite($0)) } },
            "dynamic_range_ev": SafeJSON.finite(result.dynamicRangeEV),
            "dominant_light_kelvin": SafeJSON.finite(result.dominantLightKelvin, fallback: 5600),
            "dominant_light_direction": dirArray,
            "coverage_fraction": SafeJSON.finite(result.coverageFraction),
        ]
        try SafeJSON.writeThrowing(shDict, to: hdriDir.appending(path: "sh_lighting.json"))

        return previewImage
    }

    // MARK: - Private Helpers

    @inline(__always)
    private static func sampleBilinear(_ rgb: [Float], width: Int, height: Int, x: Float, y: Float) -> SIMD3<Float> {
        let cx = min(max(x, 0), Float(width - 1))
        let cy = min(max(y, 0), Float(height - 1))
        let x0 = Int(cx)
        let y0 = Int(cy)
        let x1 = min(x0 + 1, width - 1)
        let y1 = min(y0 + 1, height - 1)
        let fx = cx - Float(x0)
        let fy = cy - Float(y0)
        let i00 = (y0 * width + x0) * 3
        let i10 = (y0 * width + x1) * 3
        let i01 = (y1 * width + x0) * 3
        let i11 = (y1 * width + x1) * 3

        let w00 = (1 - fx) * (1 - fy)
        let w10 = fx * (1 - fy)
        let w01 = (1 - fx) * fy
        let w11 = fx * fy

        let r = rgb[i00] * w00 + rgb[i10] * w10 + rgb[i01] * w01 + rgb[i11] * w11
        let g = rgb[i00 + 1] * w00 + rgb[i10 + 1] * w10 + rgb[i01 + 1] * w01 + rgb[i11 + 1] * w11
        let b = rgb[i00 + 2] * w00 + rgb[i10 + 2] * w10 + rgb[i01 + 2] * w01 + rgb[i11 + 2] * w11
        return SIMD3<Float>(
            r.isFinite ? max(0, r) : 0,
            g.isFinite ? max(0, g) : 0,
            b.isFinite ? max(0, b) : 0
        )
    }

    /// Multi-scale pull-push hole fill (periodic in longitude `x`, clamped in latitude `y`).
    /// Leaves every originally-covered pixel untouched.
    private static func fillHolesPullPush(
        rgb: inout [Float],
        covered: [UInt8],
        width: Int,
        height: Int,
        fallbackAmbient: SIMD3<Float>
    ) {
        struct Level {
            let w: Int
            let h: Int
            var rgb: [Float]
            var weight: [Float]
        }

        var levels: [Level] = []
        let w0 = covered.map { $0 != 0 ? Float(1.0) : Float(0.0) }
        levels.append(Level(w: width, h: height, rgb: rgb, weight: w0))

        // Pull: downsample by 2× until 1×1.
        while let cur = levels.last, cur.w > 1 || cur.h > 1 {
            let nw = max(1, (cur.w + 1) / 2)
            let nh = max(1, (cur.h + 1) / 2)
            var nRGB = [Float](repeating: 0, count: nw * nh * 3)
            var nW = [Float](repeating: 0, count: nw * nh)

            for y in 0..<nh {
                let y0 = y * 2
                let y1 = min(y0 + 1, cur.h - 1)
                for x in 0..<nw {
                    let x0 = x * 2
                    let x1 = (x0 + 1) % cur.w
                    var sr: Float = 0, sg: Float = 0, sb: Float = 0, sw: Float = 0
                    let coords = [(x0, y0), (x1, y0), (x0, y1), (x1, y1)]
                    for (sx, sy) in coords {
                        let pi = sy * cur.w + sx
                        let wt = cur.weight[pi]
                        if wt > 0 {
                            let o = pi * 3
                            sr += cur.rgb[o] * wt
                            sg += cur.rgb[o + 1] * wt
                            sb += cur.rgb[o + 2] * wt
                            sw += wt
                        }
                    }
                    let di = y * nw + x
                    if sw > 0 {
                        let inv = 1.0 / sw
                        let o = di * 3
                        nRGB[o] = sr * inv
                        nRGB[o + 1] = sg * inv
                        nRGB[o + 2] = sb * inv
                        nW[di] = min(1.0, sw * 0.25)
                    }
                }
            }
            levels.append(Level(w: nw, h: nh, rgb: nRGB, weight: nW))
        }

        // Seed coarsest level with mean ambient if completely uncovered.
        if let topIdx = levels.indices.last, levels[topIdx].weight[0] <= 0 {
            levels[topIdx].rgb = [fallbackAmbient.x, fallbackAmbient.y, fallbackAmbient.z]
            levels[topIdx].weight[0] = 1.0
        }

        // Push: bilinearly upsample (wrapping X) into holes from coarsest back to level 0.
        if levels.count >= 2 {
            for li in stride(from: levels.count - 2, through: 0, by: -1) {
                let parent = levels[li + 1]
                let cw = levels[li].w
                let ch = levels[li].h
                let sxScale = Float(parent.w) / Float(cw)
                let syScale = Float(parent.h) / Float(ch)

                for y in 0..<ch {
                    let py = min(max((Float(y) + 0.5) * syScale - 0.5, 0), Float(parent.h - 1))
                    let py0 = Int(py)
                    let py1 = min(py0 + 1, parent.h - 1)
                    let fy = py - Float(py0)

                    for x in 0..<cw {
                        let pi = y * cw + x
                        let wt = levels[li].weight[pi]
                        if wt >= 0.9999 { continue }

                        let px = (Float(x) + 0.5) * sxScale - 0.5
                        let pxFloor = floorf(px)
                        let fx = px - pxFloor
                        let px0 = ((Int(pxFloor) % parent.w) + parent.w) % parent.w
                        let px1 = (px0 + 1) % parent.w

                        let i00 = (py0 * parent.w + px0) * 3
                        let i10 = (py0 * parent.w + px1) * 3
                        let i01 = (py1 * parent.w + px0) * 3
                        let i11 = (py1 * parent.w + px1) * 3
                        let w00 = (1 - fx) * (1 - fy)
                        let w10 = fx * (1 - fy)
                        let w01 = (1 - fx) * fy
                        let w11 = fx * fy

                        let pr = parent.rgb[i00] * w00 + parent.rgb[i10] * w10 + parent.rgb[i01] * w01 + parent.rgb[i11] * w11
                        let pg = parent.rgb[i00 + 1] * w00 + parent.rgb[i10 + 1] * w10 + parent.rgb[i01 + 1] * w01 + parent.rgb[i11 + 1] * w11
                        let pb = parent.rgb[i00 + 2] * w00 + parent.rgb[i10 + 2] * w10 + parent.rgb[i01 + 2] * w01 + parent.rgb[i11 + 2] * w11

                        let o = pi * 3
                        if li == 0 {
                            levels[0].rgb[o] = pr
                            levels[0].rgb[o + 1] = pg
                            levels[0].rgb[o + 2] = pb
                        } else {
                            let inv = 1.0 - wt
                            levels[li].rgb[o] = levels[li].rgb[o] * wt + pr * inv
                            levels[li].rgb[o + 1] = levels[li].rgb[o + 1] * wt + pg * inv
                            levels[li].rgb[o + 2] = levels[li].rgb[o + 2] * wt + pb * inv
                        }
                        levels[li].weight[pi] = 1.0
                    }
                }
            }
        }

        rgb = levels[0].rgb
    }

    private static func decodeCubeFace(
        base: UnsafeRawPointer,
        size: Int,
        bytesPerRow: Int,
        format: MTLPixelFormat
    ) -> [Float] {
        var out = [Float](repeating: 0, count: size * size * 3)
        @inline(__always) func safe(_ v: Float) -> Float { v.isFinite ? max(0, v) : 0 }

        switch format {
        case .rgba16Float:
            for y in 0..<size {
                let row = base.advanced(by: y * bytesPerRow)
                for x in 0..<size {
                    let off = x * 8
                    let r = Float(Float16(bitPattern: row.loadUnaligned(fromByteOffset: off, as: UInt16.self)))
                    let g = Float(Float16(bitPattern: row.loadUnaligned(fromByteOffset: off + 2, as: UInt16.self)))
                    let b = Float(Float16(bitPattern: row.loadUnaligned(fromByteOffset: off + 4, as: UInt16.self)))
                    let o = (y * size + x) * 3
                    out[o] = safe(r); out[o + 1] = safe(g); out[o + 2] = safe(b)
                }
            }
        case .rgba32Float:
            for y in 0..<size {
                let row = base.advanced(by: y * bytesPerRow)
                for x in 0..<size {
                    let off = x * 16
                    let r = row.loadUnaligned(fromByteOffset: off, as: Float.self)
                    let g = row.loadUnaligned(fromByteOffset: off + 4, as: Float.self)
                    let b = row.loadUnaligned(fromByteOffset: off + 8, as: Float.self)
                    let o = (y * size + x) * 3
                    out[o] = safe(r); out[o + 1] = safe(g); out[o + 2] = safe(b)
                }
            }
        case .bgra8Unorm, .bgra8Unorm_srgb:
            let isSRGB = (format == .bgra8Unorm_srgb)
            for y in 0..<size {
                let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
                for x in 0..<size {
                    let off = x * 4
                    let b = Float(row[off]) / 255.0
                    let g = Float(row[off + 1]) / 255.0
                    let r = Float(row[off + 2]) / 255.0
                    let o = (y * size + x) * 3
                    out[o] = isSRGB ? ColorScience.sRGBToLinear(r) : r
                    out[o + 1] = isSRGB ? ColorScience.sRGBToLinear(g) : g
                    out[o + 2] = isSRGB ? ColorScience.sRGBToLinear(b) : b
                }
            }
        case .rgba8Unorm, .rgba8Unorm_srgb:
            let isSRGB = (format == .rgba8Unorm_srgb)
            for y in 0..<size {
                let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
                for x in 0..<size {
                    let off = x * 4
                    let r = Float(row[off]) / 255.0
                    let g = Float(row[off + 1]) / 255.0
                    let b = Float(row[off + 2]) / 255.0
                    let o = (y * size + x) * 3
                    out[o] = isSRGB ? ColorScience.sRGBToLinear(r) : r
                    out[o + 1] = isSRGB ? ColorScience.sRGBToLinear(g) : g
                    out[o + 2] = isSRGB ? ColorScience.sRGBToLinear(b) : b
                }
            }
        default:
            break
        }
        return out
    }

    private static func isFiniteMatrix(_ m: simd_float3x3) -> Bool {
        let cols = [m.columns.0, m.columns.1, m.columns.2]
        for c in cols {
            if !c.x.isFinite || !c.y.isFinite || !c.z.isFinite { return false }
            if simd_length_squared(c) < 1e-6 { return false }
        }
        return abs(simd_determinant(m)) > 1e-3
    }

    private static func orthonormalize(_ m: simd_float3x3) -> simd_float3x3 {
        let z = simd_normalize(m.columns.2)
        var x = m.columns.0 - simd_dot(m.columns.0, z) * z
        if simd_length_squared(x) < 1e-6 {
            let ref = abs(z.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
            x = simd_cross(ref, z)
        }
        x = simd_normalize(x)
        let y = simd_normalize(simd_cross(z, x))
        return simd_float3x3(columns: (x, y, z))
    }

    private static func matrixToBT709(from c: ColorScience.Chromaticities) -> simd_float3x3? {
        if c == ColorScience.rec709Primaries { return nil }
        if c == ColorScience.p3D65Primaries { return ColorScience.p3ToBT709 }
        if c == ColorScience.bt2020Primaries { return ColorScience.bt2020ToBT709 }
        if c == ColorScience.appleWideGamutPrimaries { return ColorScience.appleWideGamutToBT709 }
        return nil
    }

    private static func colorSpaceLabel(for c: ColorScience.Chromaticities) -> String {
        if c == ColorScience.p3D65Primaries { return "linear_p3_d65" }
        if c == ColorScience.bt2020Primaries { return "linear_bt2020" }
        if c == ColorScience.appleWideGamutPrimaries { return "linear_apple_wide_gamut" }
        return "linear_rec709"
    }
}
