import Foundation
import CoreGraphics
import ModelIO
import simd

/// Errors thrown by Witness 3D mesh readers and exporters.
enum MeshExportError: Error, LocalizedError, Equatable {
    case emptyMesh
    case invalidFormat(String)
    case unsupportedFormat(String)
    case truncatedData
    case indexOutOfBounds
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyMesh: "Mesh contains no exportable geometry."
        case .invalidFormat(let msg): "Invalid mesh format: \(msg)"
        case .unsupportedFormat(let msg): "Unsupported mesh format: \(msg)"
        case .truncatedData: "Mesh file ended unexpectedly."
        case .indexOutOfBounds: "Mesh face references a vertex index outside bounds."
        case .exportFailed(let msg): "Mesh export failed: \(msg)"
        }
    }
}

// MARK: - Shared Geometry & Binary Helpers

private enum MeshExportSupport {
    static let maxElementCount = 100_000_000

    @inline(__always)
    static func cleanFloat(_ v: Float) -> Float {
        guard v.isFinite else { return 0 }
        return v == 0 ? 0 : v // collapse -0.0 to +0.0
    }

    @inline(__always)
    static func sanitizeVec3(_ v: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3<Float>(cleanFloat(v.x), cleanFloat(v.y), cleanFloat(v.z))
    }

    static func sanitizeVertices(_ vertices: [SIMD3<Float>]) -> [SIMD3<Float>] {
        vertices.map(sanitizeVec3)
    }

    /// Filters triangle indices to complete in-bounds triplets, optionally dropping degenerate triangles.
    static func sanitizeTriangles(
        indices: [UInt32],
        vertexCount: Int,
        faceClasses: [UInt8],
        dropDegenerate: Bool = false
    ) -> (indices: [UInt32], faceClasses: [UInt8]) {
        guard vertexCount > 0 else { return ([], []) }
        let triCount = indices.count / 3
        let hasClasses = faceClasses.count == triCount && triCount > 0
        let limit = UInt32(min(vertexCount, Int(UInt32.max)))

        var outIdx: [UInt32] = []
        outIdx.reserveCapacity(triCount * 3)
        var outCls: [UInt8] = []
        if hasClasses { outCls.reserveCapacity(triCount) }

        for t in 0..<triCount {
            let base = t * 3
            let i0 = indices[base]
            let i1 = indices[base + 1]
            let i2 = indices[base + 2]
            guard i0 < limit, i1 < limit, i2 < limit else { continue }
            if dropDegenerate, i0 == i1 || i1 == i2 || i2 == i0 { continue }
            outIdx.append(i0)
            outIdx.append(i1)
            outIdx.append(i2)
            if hasClasses { outCls.append(faceClasses[t]) }
        }
        return (outIdx, outCls)
    }

    /// Computes area-weighted smooth unit vertex normals (falling back to +Y for isolated/degenerate vertices).
    static func computeSmoothNormals(vertices: [SIMD3<Float>], indices: [UInt32]) -> [SIMD3<Float>] {
        let count = vertices.count
        guard count > 0 else { return [] }
        var acc = [SIMD3<Float>](repeating: .zero, count: count)
        let triCount = indices.count / 3
        for t in 0..<triCount {
            let i0 = Int(indices[t * 3])
            let i1 = Int(indices[t * 3 + 1])
            let i2 = Int(indices[t * 3 + 2])
            guard i0 < count, i1 < count, i2 < count else { continue }
            let p0 = vertices[i0]
            let p1 = vertices[i1]
            let p2 = vertices[i2]
            let c = simd_cross(p1 - p0, p2 - p0)
            if c.x.isFinite && c.y.isFinite && c.z.isFinite && simd_length_squared(c) > 1e-20 {
                acc[i0] += c
                acc[i1] += c
                acc[i2] += c
            }
        }
        let up = SIMD3<Float>(0, 1, 0)
        for i in 0..<count {
            let n = acc[i]
            let lenSq = simd_length_squared(n)
            if lenSq.isFinite && lenSq > 1e-20 {
                acc[i] = sanitizeVec3(n / sqrtf(lenSq))
            } else {
                acc[i] = up
            }
        }
        return acc
    }

    /// Returns unit-length, finite per-vertex normals, computing smooth normals when absent or invalid.
    static func resolvedNormals(
        vertices: [SIMD3<Float>],
        normals: [SIMD3<Float>],
        indices: [UInt32]
    ) -> [SIMD3<Float>] {
        guard !vertices.isEmpty else { return [] }
        guard normals.count == vertices.count else {
            return computeSmoothNormals(vertices: vertices, indices: indices)
        }
        var out = [SIMD3<Float>](repeating: SIMD3<Float>(0, 1, 0), count: vertices.count)
        var fallback: [SIMD3<Float>]?
        for i in 0..<vertices.count {
            let n = normals[i]
            if n.x.isFinite && n.y.isFinite && n.z.isFinite {
                let lenSq = simd_length_squared(n)
                if lenSq.isFinite && lenSq > 1e-12 {
                    out[i] = sanitizeVec3(n / sqrtf(lenSq))
                    continue
                }
            }
            if fallback == nil {
                fallback = computeSmoothNormals(vertices: vertices, indices: indices)
            }
            out[i] = fallback?[i] ?? SIMD3<Float>(0, 1, 0)
        }
        return out
    }

    /// ARMeshClassification raw value (0..7) to stable OBJ group suffix.
    static func className(for id: UInt8) -> String {
        switch id {
        case 0: "none"
        case 1: "wall"
        case 2: "floor"
        case 3: "ceiling"
        case 4: "table"
        case 5: "seat"
        case 6: "window"
        case 7: "door"
        default: "unknown_\(id)"
        }
    }

    static func classID(forGroupName name: String) -> UInt8? {
        guard name.hasPrefix("class_") else { return nil }
        let suffix = String(name.dropFirst(6)).lowercased()
        switch suffix {
        case "none": return 0
        case "wall": return 1
        case "floor": return 2
        case "ceiling": return 3
        case "table": return 4
        case "seat": return 5
        case "window": return 6
        case "door": return 7
        default:
            if suffix.hasPrefix("unknown_"), let v = UInt8(suffix.dropFirst(8)) {
                return v
            }
            return UInt8(suffix)
        }
    }

    /// Assigns each vertex the majority `class_id` of its adjacent faces (preferring non-zero on ties with 0).
    static func vertexClasses(vertexCount: Int, indices: [UInt32], faceClasses: [UInt8]) -> [UInt8] {
        guard vertexCount > 0 else { return [] }
        let triCount = min(indices.count / 3, faceClasses.count)
        guard triCount > 0 else { return [UInt8](repeating: 0, count: vertexCount) }

        var counts = [UInt32](repeating: 0, count: vertexCount * 8)
        var extra: [Int: [UInt8: UInt32]] = [:]

        for t in 0..<triCount {
            let cls = faceClasses[t]
            let base = t * 3
            for k in 0..<3 {
                let vi = Int(indices[base + k])
                guard vi < vertexCount else { continue }
                if cls < 8 {
                    counts[vi * 8 + Int(cls)] &+= 1
                } else {
                    extra[vi, default: [:]][cls, default: 0] &+= 1
                }
            }
        }

        var out = [UInt8](repeating: 0, count: vertexCount)
        for vi in 0..<vertexCount {
            var bestClass: UInt8 = 0
            var bestCount: UInt32 = counts[vi * 8]
            for c in 1..<8 {
                let cnt = counts[vi * 8 + c]
                if cnt > bestCount || (cnt == bestCount && cnt > 0 && bestClass == 0) {
                    bestCount = cnt
                    bestClass = UInt8(c)
                }
            }
            if let map = extra[vi] {
                for (c, cnt) in map.sorted(by: { $0.key < $1.key }) {
                    if cnt > bestCount || (cnt == bestCount && cnt > 0 && bestClass == 0) {
                        bestCount = cnt
                        bestClass = c
                    }
                }
            }
            out[vi] = bestClass
        }
        return out
    }

    /// Derives a face class from its 3 vertex classes via majority vote (preferring non-zero).
    @inline(__always)
    static func majorityClass(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> UInt8 {
        if a == b || a == c { return a }
        if b == c { return b }
        if a != 0 { return a }
        if b != 0 { return b }
        return c
    }

    static func ensureParentDirectory(for url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    @inline(__always)
    static func appendUInt16LE(_ value: UInt16, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    @inline(__always)
    static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    @inline(__always)
    static func appendFloat32LE(_ value: Float, to data: inout Data) {
        appendUInt32LE(value.bitPattern, to: &data)
    }

    /// Alignment-safe raw store (unlike `storeBytes(of:toByteOffset:as:)`, which traps on misaligned offsets in Debug).
    @inline(__always)
    static func storeUnaligned<T>(_ value: T, to base: UnsafeMutableRawPointer, offset: Int) {
        var copy = value
        withUnsafeBytes(of: &copy) { src in
            if let sp = src.baseAddress {
                (base + offset).copyMemory(from: sp, byteCount: MemoryLayout<T>.size)
            }
        }
    }
}

// MARK: - OBJ Exporter & Reader

/// Wavefront OBJ writer and reader (metres, Y-up, same space as `path.csv`).
enum OBJExporter {
    static func write(
        _ mesh: MeshData,
        to url: URL,
        includeNormals: Bool = false,
        includeColors: Bool = false,
        includeGroups: Bool = false
    ) throws {
        let verts = MeshExportSupport.sanitizeVertices(mesh.vertices)
        guard !verts.isEmpty else {
            throw MeshExportError.emptyMesh
        }
        try MeshExportSupport.ensureParentDirectory(for: url)
        let (indices, triClasses) = MeshExportSupport.sanitizeTriangles(
            indices: mesh.indices,
            vertexCount: verts.count,
            faceClasses: mesh.faceClasses
        )
        let writeColors = includeColors && mesh.hasColors
        let writeNormals = includeNormals && !verts.isEmpty
        let normals = writeNormals
            ? MeshExportSupport.resolvedNormals(vertices: verts, normals: mesh.normals, indices: indices)
            : []

        let triCount = indices.count / 3
        var out = String()
        out.reserveCapacity(64 + verts.count * (writeColors ? 58 : 34) + normals.count * 34 + triCount * (writeNormals ? 32 : 20))
        out.append("# metres, y up, same space as path.csv\n")

        if writeColors {
            for i in 0..<verts.count {
                let v = verts[i]
                let c = mesh.colors[i]
                out.append(String(
                    format: "v %.6f %.6f %.6f %.5f %.5f %.5f\n",
                    Double(v.x), Double(v.y), Double(v.z),
                    Double(c.x) / 255.0, Double(c.y) / 255.0, Double(c.z) / 255.0
                ))
            }
        } else {
            for v in verts {
                out.append(String(format: "v %.6f %.6f %.6f\n", Double(v.x), Double(v.y), Double(v.z)))
            }
        }

        if writeNormals {
            for n in normals {
                out.append(String(format: "vn %.6f %.6f %.6f\n", Double(n.x), Double(n.y), Double(n.z)))
            }
        }

        func appendFace(_ triIndex: Int) {
            let base = triIndex * 3
            let a = UInt64(indices[base]) + 1
            let b = UInt64(indices[base + 1]) + 1
            let c = UInt64(indices[base + 2]) + 1
            if writeNormals {
                out.append("f \(a)//\(a) \(b)//\(b) \(c)//\(c)\n")
            } else {
                out.append("f \(a) \(b) \(c)\n")
            }
        }

        if includeGroups && !triClasses.isEmpty {
            var buckets: [UInt8: [Int]] = [:]
            for t in 0..<triCount {
                buckets[triClasses[t], default: []].append(t)
            }
            for cls in buckets.keys.sorted() {
                guard let list = buckets[cls], !list.isEmpty else { continue }
                out.append("g class_\(MeshExportSupport.className(for: cls))\n")
                for t in list {
                    appendFace(t)
                }
            }
        } else {
            for t in 0..<triCount {
                appendFace(t)
            }
        }

        if !out.hasSuffix("\n") {
            out.append("\n")
        }
        try Data(out.utf8).write(to: url, options: .atomic)
    }

    /// Reads an OBJ file into `MeshData`.
    /// Strictly matches `"v "` / `"v\t"` (never `"vn"`, `"vt"`, or `"vp"`), parses optional `vn` and
    /// `v x y z r g b` (0..1), supports `f v`, `f v/vt`, `f v/vt/vn`, `f v//vn`, negative relative indices,
    /// fan-triangulates quads/n-gons, skips out-of-bounds faces, and computes smooth normals if absent.
    static func read(from url: URL) throws -> MeshData {
        let data = try Data(contentsOf: url)
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw MeshExportError.invalidFormat("OBJ file is not valid UTF-8 or Latin-1 text.")
        }

        struct RawCorner {
            let v: Int
            let vn: Int?
        }
        struct RawFace {
            let corners: [RawCorner]
            let classID: UInt8
        }

        var vertices: [SIMD3<Float>] = []
        var invalidVertices: Set<Int> = []
        var colors: [SIMD3<UInt8>] = []
        var hasAnyColor = false
        var rawNormals: [SIMD3<Float>] = []
        var invalidNormals: Set<Int> = []
        var rawFaces: [RawFace] = []
        var currentClass: UInt8 = 0
        var sawClassGroup = false
        var droppedFaces = 0

        for rawLine in text.split(whereSeparator: \.isNewline) {
            var slice = rawLine
            if let hash = slice.firstIndex(of: "#") {
                slice = slice[..<hash]
            }
            while let first = slice.first, first == " " || first == "\t" {
                slice = slice.dropFirst()
            }
            guard !slice.isEmpty else { continue }

            if slice.hasPrefix("v ") || slice.hasPrefix("v\t") {
                let tokens = slice.dropFirst(2).split(whereSeparator: { $0 == " " || $0 == "\t" })
                guard tokens.count >= 3,
                      let x = Float(tokens[0]), x.isFinite,
                      let y = Float(tokens[1]), y.isFinite,
                      let z = Float(tokens[2]), z.isFinite else {
                    invalidVertices.insert(vertices.count)
                    vertices.append(.zero)
                    if hasAnyColor { colors.append(SIMD3<UInt8>(255, 255, 255)) }
                    continue
                }
                vertices.append(SIMD3<Float>(
                    MeshExportSupport.cleanFloat(x),
                    MeshExportSupport.cleanFloat(y),
                    MeshExportSupport.cleanFloat(z)
                ))
                if tokens.count >= 6,
                   let r = Float(tokens[3]), r.isFinite,
                   let g = Float(tokens[4]), g.isFinite,
                   let b = Float(tokens[5]), b.isFinite {
                    if !hasAnyColor {
                        colors = [SIMD3<UInt8>](repeating: SIMD3<UInt8>(255, 255, 255), count: vertices.count - 1)
                        hasAnyColor = true
                    }
                    let cr = UInt8(min(255, max(0, Int((min(max(r, 0), 1) * 255.0).rounded()))))
                    let cg = UInt8(min(255, max(0, Int((min(max(g, 0), 1) * 255.0).rounded()))))
                    let cb = UInt8(min(255, max(0, Int((min(max(b, 0), 1) * 255.0).rounded()))))
                    colors.append(SIMD3<UInt8>(cr, cg, cb))
                } else if hasAnyColor {
                    colors.append(SIMD3<UInt8>(255, 255, 255))
                }
            } else if slice.hasPrefix("vn ") || slice.hasPrefix("vn\t") {
                let tokens = slice.dropFirst(3).split(whereSeparator: { $0 == " " || $0 == "\t" })
                guard tokens.count >= 3,
                      let nx = Float(tokens[0]), nx.isFinite,
                      let ny = Float(tokens[1]), ny.isFinite,
                      let nz = Float(tokens[2]), nz.isFinite else {
                    invalidNormals.insert(rawNormals.count)
                    rawNormals.append(.zero)
                    continue
                }
                rawNormals.append(SIMD3<Float>(nx, ny, nz))
            } else if slice == "g" || slice.hasPrefix("g ") || slice.hasPrefix("g\t") {
                let tokens = slice.dropFirst(1).split(whereSeparator: { $0 == " " || $0 == "\t" })
                if let first = tokens.first, let cid = MeshExportSupport.classID(forGroupName: String(first)) {
                    currentClass = cid
                    sawClassGroup = true
                } else {
                    currentClass = 0
                }
            } else if slice.hasPrefix("f ") || slice.hasPrefix("f\t") {
                let tokens = slice.dropFirst(2).split(whereSeparator: { $0 == " " || $0 == "\t" })
                guard tokens.count >= 3 else { continue }
                var corners: [RawCorner] = []
                corners.reserveCapacity(tokens.count)
                var valid = true
                for tok in tokens {
                    let parts = tok.split(separator: "/", omittingEmptySubsequences: false)
                    guard let vRaw = Int(parts[0]), vRaw != 0 else {
                        valid = false
                        break
                    }
                    let vIdx = vRaw < 0 ? vertices.count + vRaw : vRaw - 1
                    guard vIdx >= 0 else {
                        valid = false
                        break
                    }
                    var vnIdx: Int?
                    if parts.count >= 3, !parts[2].isEmpty, let nRaw = Int(parts[2]), nRaw != 0 {
                        let resolved = nRaw < 0 ? rawNormals.count + nRaw : nRaw - 1
                        if resolved >= 0 { vnIdx = resolved }
                    }
                    corners.append(RawCorner(v: vIdx, vn: vnIdx))
                }
                if valid && corners.count >= 3 {
                    rawFaces.append(RawFace(corners: corners, classID: currentClass))
                } else {
                    droppedFaces += 1
                }
            }
        }

        let vCount = vertices.count
        let nCount = rawNormals.count
        var indices: [UInt32] = []
        indices.reserveCapacity(rawFaces.count * 3)
        var faceClasses: [UInt8] = []
        if sawClassGroup { faceClasses.reserveCapacity(rawFaces.count) }

        var normalAcc = [SIMD3<Float>](repeating: .zero, count: vCount)
        var normalRefCount = [Int](repeating: 0, count: vCount)
        var sawFaceNormal = false

        for face in rawFaces {
            guard face.corners.allSatisfy({ $0.v >= 0 && $0.v < vCount && $0.v <= Int(UInt32.max) && !invalidVertices.contains($0.v) }) else {
                droppedFaces += 1
                continue
            }
            for corner in face.corners {
                if let ni = corner.vn, ni >= 0, ni < nCount, !invalidNormals.contains(ni) {
                    let n = rawNormals[ni]
                    if n.x.isFinite && n.y.isFinite && n.z.isFinite && simd_length_squared(n) > 1e-20 {
                        normalAcc[corner.v] += n
                        normalRefCount[corner.v] += 1
                        sawFaceNormal = true
                    }
                }
            }
            let c0 = UInt32(face.corners[0].v)
            for i in 1..<(face.corners.count - 1) {
                indices.append(c0)
                indices.append(UInt32(face.corners[i].v))
                indices.append(UInt32(face.corners[i + 1].v))
                if sawClassGroup { faceClasses.append(face.classID) }
            }
        }

        if droppedFaces > 0 {
            AppLogger.warn("obj", "skipped \(droppedFaces) out-of-bounds or malformed face(s) in \(url.lastPathComponent)")
        }

        let finalNormals: [SIMD3<Float>]
        if vCount == 0 {
            finalNormals = []
        } else if sawFaceNormal {
            var smooth: [SIMD3<Float>]?
            var out = [SIMD3<Float>](repeating: SIMD3<Float>(0, 1, 0), count: vCount)
            for i in 0..<vCount {
                if normalRefCount[i] > 0 {
                    let n = normalAcc[i]
                    let lenSq = simd_length_squared(n)
                    if lenSq.isFinite && lenSq > 1e-12 {
                        out[i] = MeshExportSupport.sanitizeVec3(n / sqrtf(lenSq))
                        continue
                    }
                } else if nCount == vCount {
                    let n = rawNormals[i]
                    let lenSq = simd_length_squared(n)
                    if lenSq.isFinite && lenSq > 1e-12 {
                        out[i] = MeshExportSupport.sanitizeVec3(n / sqrtf(lenSq))
                        continue
                    }
                }
                if smooth == nil {
                    smooth = MeshExportSupport.computeSmoothNormals(vertices: vertices, indices: indices)
                }
                out[i] = smooth?[i] ?? SIMD3<Float>(0, 1, 0)
            }
            finalNormals = out
        } else if nCount == vCount {
            finalNormals = MeshExportSupport.resolvedNormals(vertices: vertices, normals: rawNormals, indices: indices)
        } else {
            finalNormals = MeshExportSupport.computeSmoothNormals(vertices: vertices, indices: indices)
        }

        if !invalidVertices.isEmpty {
            var remap = [UInt32](repeating: 0, count: vCount)
            var compactVerts: [SIMD3<Float>] = []
            var compactNormals: [SIMD3<Float>] = []
            var compactColors: [SIMD3<UInt8>] = []
            let keepCount = max(0, vCount - invalidVertices.count)
            compactVerts.reserveCapacity(keepCount)
            compactNormals.reserveCapacity(keepCount)
            if hasAnyColor { compactColors.reserveCapacity(keepCount) }
            for i in 0..<vCount where !invalidVertices.contains(i) {
                remap[i] = UInt32(compactVerts.count)
                compactVerts.append(vertices[i])
                compactNormals.append(finalNormals[i])
                if hasAnyColor { compactColors.append(colors[i]) }
            }
            let compactIndices = indices.map { remap[Int($0)] }
            return MeshData(
                vertices: compactVerts,
                normals: compactNormals,
                colors: hasAnyColor ? compactColors : [],
                confidence: [],
                faceClasses: sawClassGroup ? faceClasses : [],
                indices: compactIndices
            )
        }

        return MeshData(
            vertices: vertices,
            normals: finalNormals,
            colors: hasAnyColor ? colors : [],
            confidence: [],
            faceClasses: sawClassGroup ? faceClasses : [],
            indices: indices
        )
    }
}

// MARK: - PLY Exporter & Reader

/// Stanford PLY writer and dynamic header-driven reader (`binary_little_endian 1.0` and `ascii 1.0`).
enum PLYExporter {
    private enum Format {
        case ascii
        case binaryLittleEndian
    }

    private enum ScalarType {
        case int8, uint8, int16, uint16, int32, uint32, float32, float64

        init?(plyName: String) {
            switch plyName {
            case "char", "int8": self = .int8
            case "uchar", "uint8": self = .uint8
            case "short", "int16": self = .int16
            case "ushort", "uint16": self = .uint16
            case "int", "int32": self = .int32
            case "uint", "uint32": self = .uint32
            case "float", "float32": self = .float32
            case "double", "float64": self = .float64
            default: return nil
            }
        }

        var byteSize: Int {
            switch self {
            case .int8, .uint8: 1
            case .int16, .uint16: 2
            case .int32, .uint32, .float32: 4
            case .float64: 8
            }
        }

        var isFloatingPoint: Bool {
            self == .float32 || self == .float64
        }

        @inline(__always)
        func readDoubleLE(from base: UnsafeRawPointer, offset: Int) -> Double {
            switch self {
            case .int8: Double(base.loadUnaligned(fromByteOffset: offset, as: Int8.self))
            case .uint8: Double(base.loadUnaligned(fromByteOffset: offset, as: UInt8.self))
            case .int16: Double(Int16(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: Int16.self)))
            case .uint16: Double(UInt16(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt16.self)))
            case .int32: Double(Int32(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: Int32.self)))
            case .uint32: Double(UInt32(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
            case .float32:
                Double(Float(bitPattern: UInt32(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt32.self))))
            case .float64:
                Double(bitPattern: UInt64(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt64.self)))
            }
        }

        @inline(__always)
        func readInt64LE(from base: UnsafeRawPointer, offset: Int) -> Int64? {
            switch self {
            case .int8: Int64(base.loadUnaligned(fromByteOffset: offset, as: Int8.self))
            case .uint8: Int64(base.loadUnaligned(fromByteOffset: offset, as: UInt8.self))
            case .int16: Int64(Int16(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: Int16.self)))
            case .uint16: Int64(UInt16(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt16.self)))
            case .int32: Int64(Int32(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: Int32.self)))
            case .uint32: Int64(UInt32(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
            case .float32, .float64: nil
            }
        }
    }

    private enum Property {
        case scalar(name: String, type: ScalarType)
        case list(name: String, countType: ScalarType, itemType: ScalarType)
    }

    private struct Element {
        let name: String
        let count: Int
        var properties: [Property]
    }

    static func write(_ mesh: MeshData, to url: URL, ascii: Bool = false) throws {
        let verts = MeshExportSupport.sanitizeVertices(mesh.vertices)
        guard !verts.isEmpty else {
            throw MeshExportError.emptyMesh
        }
        try MeshExportSupport.ensureParentDirectory(for: url)
        let (indices, triClasses) = MeshExportSupport.sanitizeTriangles(
            indices: mesh.indices,
            vertexCount: verts.count,
            faceClasses: mesh.faceClasses
        )
        let normals = MeshExportSupport.resolvedNormals(vertices: verts, normals: mesh.normals, indices: indices)
        let hasColors = mesh.hasColors
        let hasConf = mesh.confidence.count == verts.count
        let triCount = indices.count / 3
        let writeFaceClass = mesh.hasClasses && triClasses.count == triCount && triCount > 0
        let vClasses = writeFaceClass
            ? MeshExportSupport.vertexClasses(vertexCount: verts.count, indices: indices, faceClasses: triClasses)
            : [UInt8](repeating: 0, count: verts.count)

        var header = "ply\n"
        header += ascii ? "format ascii 1.0\n" : "format binary_little_endian 1.0\n"
        header += "comment Witness v2 - metres, Y-up, same space as path.csv\n"
        header += "element vertex \(verts.count)\n"
        header += "property float x\n"
        header += "property float y\n"
        header += "property float z\n"
        header += "property float nx\n"
        header += "property float ny\n"
        header += "property float nz\n"
        header += "property uchar red\n"
        header += "property uchar green\n"
        header += "property uchar blue\n"
        header += "property uchar confidence\n"
        header += "property uchar class_id\n"
        header += "element face \(triCount)\n"
        header += "property list uchar uint vertex_indices\n"
        if writeFaceClass {
            header += "property uchar class_id\n"
        }
        header += "end_header\n"

        if ascii {
            var text = header
            text.reserveCapacity(header.count + verts.count * 72 + triCount * 24)
            for i in 0..<verts.count {
                let v = verts[i]
                let n = normals[i]
                let c = hasColors ? mesh.colors[i] : SIMD3<UInt8>(200, 200, 200)
                let conf = hasConf ? mesh.confidence[i] : 0
                let cls = vClasses[i]
                text.append(String(
                    format: "%.6f %.6f %.6f %.6f %.6f %.6f %u %u %u %u %u\n",
                    Double(v.x), Double(v.y), Double(v.z),
                    Double(n.x), Double(n.y), Double(n.z),
                    UInt32(c.x), UInt32(c.y), UInt32(c.z),
                    UInt32(conf), UInt32(cls)
                ))
            }
            for t in 0..<triCount {
                let base = t * 3
                if writeFaceClass {
                    text.append("3 \(indices[base]) \(indices[base + 1]) \(indices[base + 2]) \(triClasses[t])\n")
                } else {
                    text.append("3 \(indices[base]) \(indices[base + 1]) \(indices[base + 2])\n")
                }
            }
            try Data(text.utf8).write(to: url, options: .atomic)
        } else {
            let headerData = Data(header.utf8)
            let vertexStride = 29 // 6 * Float32 + 5 * UInt8
            let faceStride = writeFaceClass ? 14 : 13 // 1 + 3 * UInt32 (+ 1)
            let totalBytes = headerData.count + verts.count * vertexStride + triCount * faceStride
            var data = Data(count: totalBytes)
            data.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                headerData.withUnsafeBytes { hb in
                    if let hBase = hb.baseAddress, hb.count > 0 {
                        base.copyMemory(from: hBase, byteCount: hb.count)
                    }
                }
                var off = headerData.count
                for i in 0..<verts.count {
                    let v = verts[i]
                    let n = normals[i]
                    let c = hasColors ? mesh.colors[i] : SIMD3<UInt8>(200, 200, 200)
                    let conf: UInt8 = hasConf ? mesh.confidence[i] : 0
                    let cls: UInt8 = vClasses[i]
                    MeshExportSupport.storeUnaligned(v.x.bitPattern.littleEndian, to: base, offset: off)
                    MeshExportSupport.storeUnaligned(v.y.bitPattern.littleEndian, to: base, offset: off + 4)
                    MeshExportSupport.storeUnaligned(v.z.bitPattern.littleEndian, to: base, offset: off + 8)
                    MeshExportSupport.storeUnaligned(n.x.bitPattern.littleEndian, to: base, offset: off + 12)
                    MeshExportSupport.storeUnaligned(n.y.bitPattern.littleEndian, to: base, offset: off + 16)
                    MeshExportSupport.storeUnaligned(n.z.bitPattern.littleEndian, to: base, offset: off + 20)
                    base.storeBytes(of: c.x, toByteOffset: off + 24, as: UInt8.self)
                    base.storeBytes(of: c.y, toByteOffset: off + 25, as: UInt8.self)
                    base.storeBytes(of: c.z, toByteOffset: off + 26, as: UInt8.self)
                    base.storeBytes(of: conf, toByteOffset: off + 27, as: UInt8.self)
                    base.storeBytes(of: cls, toByteOffset: off + 28, as: UInt8.self)
                    off += vertexStride
                }
                for t in 0..<triCount {
                    let b = t * 3
                    base.storeBytes(of: UInt8(3), toByteOffset: off, as: UInt8.self)
                    MeshExportSupport.storeUnaligned(indices[b].littleEndian, to: base, offset: off + 1)
                    MeshExportSupport.storeUnaligned(indices[b + 1].littleEndian, to: base, offset: off + 5)
                    MeshExportSupport.storeUnaligned(indices[b + 2].littleEndian, to: base, offset: off + 9)
                    if writeFaceClass {
                        base.storeBytes(of: triClasses[t], toByteOffset: off + 13, as: UInt8.self)
                    }
                    off += faceStride
                }
            }
            try data.write(to: url, options: .atomic)
        }
    }

    static func read(from url: URL) throws -> MeshData {
        let data = try Data(contentsOf: url)
        return try data.withUnsafeBytes { raw in
            let total = raw.count
            guard let base = raw.baseAddress, total >= 4 else {
                throw MeshExportError.invalidFormat("PLY file is empty or too small.")
            }
            let bytes = raw.bindMemory(to: UInt8.self)

            // Parse ASCII header byte-by-byte so binary payload is never decoded as UTF-8.
            let maxHeaderBytes = min(total, 1_048_576)
            var cursor = 0
            var headerLines: [String] = []
            var foundEnd = false
            while cursor < maxHeaderBytes {
                let lineStart = cursor
                while cursor < maxHeaderBytes && bytes[cursor] != 0x0A {
                    cursor += 1
                }
                guard cursor < maxHeaderBytes else { break }
                var lineEnd = cursor
                if lineEnd > lineStart && bytes[lineEnd - 1] == 0x0D {
                    lineEnd -= 1
                }
                cursor += 1 // skip '\n'
                let slice = UnsafeBufferPointer(rebasing: bytes[lineStart..<lineEnd])
                guard let line = String(bytes: slice, encoding: .ascii) ?? String(bytes: slice, encoding: .utf8) else {
                    throw MeshExportError.invalidFormat("PLY header contains invalid text.")
                }
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed == "end_header" {
                    foundEnd = true
                    break
                }
                headerLines.append(trimmed)
            }

            guard foundEnd else {
                throw MeshExportError.invalidFormat("Missing PLY end_header.")
            }
            guard headerLines.first == "ply" else {
                throw MeshExportError.invalidFormat("Missing 'ply' magic line.")
            }

            var format: Format?
            var elements: [Element] = []

            for line in headerLines.dropFirst() {
                if line.isEmpty || line.hasPrefix("comment") || line.hasPrefix("obj_info") {
                    continue
                }
                let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                guard let keyword = parts.first else { continue }
                switch keyword {
                case "format":
                    guard parts.count >= 3, parts[2] == "1.0" else {
                        throw MeshExportError.unsupportedFormat("Unsupported PLY format line: \(line)")
                    }
                    switch parts[1] {
                    case "ascii": format = .ascii
                    case "binary_little_endian": format = .binaryLittleEndian
                    default:
                        throw MeshExportError.unsupportedFormat("Unsupported PLY encoding: \(parts[1])")
                    }
                case "element":
                    guard parts.count >= 3, let count = Int(parts[2]), count >= 0, count <= MeshExportSupport.maxElementCount else {
                        throw MeshExportError.invalidFormat("Invalid PLY element line: \(line)")
                    }
                    elements.append(Element(name: parts[1], count: count, properties: []))
                case "property":
                    guard !elements.isEmpty else {
                        throw MeshExportError.invalidFormat("PLY property declared before any element.")
                    }
                    if parts.count >= 5 && parts[1] == "list" {
                        guard let ct = ScalarType(plyName: parts[2]), !ct.isFloatingPoint,
                              let it = ScalarType(plyName: parts[3]) else {
                            throw MeshExportError.unsupportedFormat("Unsupported PLY list property: \(line)")
                        }
                        elements[elements.count - 1].properties.append(.list(name: parts[4], countType: ct, itemType: it))
                    } else if parts.count >= 3 {
                        guard let st = ScalarType(plyName: parts[1]) else {
                            throw MeshExportError.unsupportedFormat("Unsupported PLY scalar property: \(line)")
                        }
                        elements[elements.count - 1].properties.append(.scalar(name: parts[2], type: st))
                    } else {
                        throw MeshExportError.invalidFormat("Malformed PLY property line: \(line)")
                    }
                default:
                    continue
                }
            }

            guard let format else {
                throw MeshExportError.invalidFormat("Missing PLY format declaration.")
            }

            switch format {
            case .binaryLittleEndian:
                return try decodeBinaryLE(base: base, total: total, startOffset: cursor, elements: elements)
            case .ascii:
                let bodySlice = UnsafeBufferPointer(rebasing: bytes[cursor..<total])
                guard let body = String(bytes: bodySlice, encoding: .utf8) ?? String(bytes: bodySlice, encoding: .isoLatin1) else {
                    throw MeshExportError.invalidFormat("PLY ASCII body is not valid text.")
                }
                return try decodeASCII(body: body, elements: elements)
            }
        }
    }

    @inline(__always)
    private static func toColorByte(_ value: Double, isFloat: Bool) -> UInt8 {
        guard value.isFinite else { return 0 }
        let scaled = isFloat ? value * 255.0 : value
        return UInt8(min(255.0, max(0.0, scaled.rounded())))
    }

    @inline(__always)
    private static func toUInt8(_ value: Double) -> UInt8 {
        guard value.isFinite else { return 0 }
        return UInt8(min(255.0, max(0.0, value.rounded())))
    }

    private static func decodeBinaryLE(
        base: UnsafeRawPointer,
        total: Int,
        startOffset: Int,
        elements: [Element]
    ) throws -> MeshData {
        var cursor = startOffset
        var vertices: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var colors: [SIMD3<UInt8>] = []
        var confidence: [UInt8] = []
        var vertexClasses: [UInt8] = []
        var hasNormals = false
        var hasColors = false
        var hasConfidence = false
        var hasVertexClass = false
        var anyNonZeroVertexClass = false

        var indices: [UInt32] = []
        var faceClasses: [UInt8] = []
        var hasFaceClass = false

        func ensure(_ byteCount: Int) throws {
            guard byteCount >= 0, cursor <= total, byteCount <= total - cursor else {
                throw MeshExportError.truncatedData
            }
        }

        for elem in elements {
            if elem.name == "vertex" {
                let propNames = Set(elem.properties.compactMap { p -> String? in
                    if case .scalar(let n, _) = p { return n }
                    return nil
                })
                guard propNames.contains("x"), propNames.contains("y"), propNames.contains("z") else {
                    throw MeshExportError.invalidFormat("PLY vertex element missing x/y/z properties.")
                }
                // Pre-check minimum possible size before reserving memory.
                let minStride = elem.properties.reduce(0) { acc, p in
                    switch p {
                    case .scalar(_, let t): acc + t.byteSize
                    case .list(_, let ct, _): acc + ct.byteSize
                    }
                }
                let (minBytes, ov) = elem.count.multipliedReportingOverflow(by: minStride)
                guard !ov, minBytes <= total - cursor else {
                    throw MeshExportError.truncatedData
                }

                hasNormals = propNames.contains("nx") && propNames.contains("ny") && propNames.contains("nz")
                let hasRGB = (propNames.contains("red") || propNames.contains("r"))
                    && (propNames.contains("green") || propNames.contains("g"))
                    && (propNames.contains("blue") || propNames.contains("b"))
                hasColors = hasRGB
                hasConfidence = propNames.contains("confidence")
                hasVertexClass = propNames.contains("class_id")

                vertices.reserveCapacity(elem.count)
                if hasNormals { normals.reserveCapacity(elem.count) }
                if hasColors { colors.reserveCapacity(elem.count) }
                if hasConfidence { confidence.reserveCapacity(elem.count) }
                if hasVertexClass { vertexClasses.reserveCapacity(elem.count) }

                for _ in 0..<elem.count {
                    var x: Float = 0, y: Float = 0, z: Float = 0
                    var nx: Float = 0, ny: Float = 0, nz: Float = 0
                    var r: UInt8 = 0, g: UInt8 = 0, b: UInt8 = 0
                    var conf: UInt8 = 0, cls: UInt8 = 0

                    for prop in elem.properties {
                        switch prop {
                        case .scalar(let name, let type):
                            try ensure(type.byteSize)
                            let val = type.readDoubleLE(from: base, offset: cursor)
                            cursor += type.byteSize
                            switch name {
                            case "x": x = MeshExportSupport.cleanFloat(Float(val))
                            case "y": y = MeshExportSupport.cleanFloat(Float(val))
                            case "z": z = MeshExportSupport.cleanFloat(Float(val))
                            case "nx": nx = Float(val)
                            case "ny": ny = Float(val)
                            case "nz": nz = Float(val)
                            case "red", "r": r = toColorByte(val, isFloat: type.isFloatingPoint)
                            case "green", "g": g = toColorByte(val, isFloat: type.isFloatingPoint)
                            case "blue", "b": b = toColorByte(val, isFloat: type.isFloatingPoint)
                            case "confidence": conf = toUInt8(val)
                            case "class_id": cls = toUInt8(val)
                            default: break
                            }
                        case .list(_, let ct, let it):
                            try ensure(ct.byteSize)
                            guard let cnt64 = ct.readInt64LE(from: base, offset: cursor), cnt64 >= 0, cnt64 <= 1_000_000 else {
                                throw MeshExportError.invalidFormat("Invalid PLY list count.")
                            }
                            cursor += ct.byteSize
                            let (skip, sov) = Int(cnt64).multipliedReportingOverflow(by: it.byteSize)
                            guard !sov else { throw MeshExportError.truncatedData }
                            try ensure(skip)
                            cursor += skip
                        }
                    }

                    vertices.append(SIMD3<Float>(x, y, z))
                    if hasNormals { normals.append(SIMD3<Float>(nx, ny, nz)) }
                    if hasColors { colors.append(SIMD3<UInt8>(r, g, b)) }
                    if hasConfidence { confidence.append(conf) }
                    if hasVertexClass {
                        vertexClasses.append(cls)
                        if cls != 0 { anyNonZeroVertexClass = true }
                    }
                }
            } else if elem.name == "face" {
                guard !elem.properties.isEmpty else { continue }
                let minStride = elem.properties.reduce(0) { acc, p in
                    switch p {
                    case .scalar(_, let t): acc + t.byteSize
                    case .list(_, let ct, _): acc + ct.byteSize
                    }
                }
                let (minBytes, ov) = elem.count.multipliedReportingOverflow(by: minStride)
                guard !ov, minBytes <= total - cursor else {
                    throw MeshExportError.truncatedData
                }
                hasFaceClass = elem.properties.contains {
                    if case .scalar(let n, _) = $0 { return n == "class_id" }
                    return false
                }
                let vertexIndexItemSize: Int? = elem.properties.compactMap { p -> Int? in
                    if case .list(let n, _, let it) = p, (n == "vertex_indices" || n == "vertex_index") {
                        return it.byteSize
                    }
                    return nil
                }.first
                if let itemSize = vertexIndexItemSize {
                    let minTriangleBytes = max(1, minStride + 3 * itemSize)
                    let maxPossibleTris = min(elem.count, (total - cursor) / minTriangleBytes)
                    indices.reserveCapacity(maxPossibleTris * 3)
                    if hasFaceClass { faceClasses.reserveCapacity(maxPossibleTris) }
                }
                var poly: [UInt32] = []
                let vLimit = Int64(elements.first(where: { $0.name == "vertex" })?.count ?? vertices.count)

                for _ in 0..<elem.count {
                    poly.removeAll(keepingCapacity: true)
                    var fClass: UInt8 = 0
                    for prop in elem.properties {
                        switch prop {
                        case .scalar(let name, let type):
                            try ensure(type.byteSize)
                            if name == "class_id" {
                                fClass = toUInt8(type.readDoubleLE(from: base, offset: cursor))
                            }
                            cursor += type.byteSize
                        case .list(let name, let ct, let it):
                            try ensure(ct.byteSize)
                            guard let cnt64 = ct.readInt64LE(from: base, offset: cursor), cnt64 >= 0, cnt64 <= 1_000_000 else {
                                throw MeshExportError.invalidFormat("Invalid PLY face list count.")
                            }
                            cursor += ct.byteSize
                            let cnt = Int(cnt64)
                            let (byteLen, lov) = cnt.multipliedReportingOverflow(by: it.byteSize)
                            guard !lov else { throw MeshExportError.truncatedData }
                            try ensure(byteLen)
                            if name == "vertex_indices" || name == "vertex_index" {
                                poly.reserveCapacity(cnt)
                                for k in 0..<cnt {
                                    guard let idx = it.readInt64LE(from: base, offset: cursor + k * it.byteSize) else {
                                        throw MeshExportError.invalidFormat("PLY face indices must be integers.")
                                    }
                                    guard idx >= 0, idx < vLimit, idx <= Int64(UInt32.max) else {
                                        throw MeshExportError.indexOutOfBounds
                                    }
                                    poly.append(UInt32(idx))
                                }
                            }
                            cursor += byteLen
                        }
                    }
                    if poly.count >= 3 {
                        let c0 = poly[0]
                        for i in 1..<(poly.count - 1) {
                            indices.append(c0)
                            indices.append(poly[i])
                            indices.append(poly[i + 1])
                            if hasFaceClass { faceClasses.append(fClass) }
                        }
                    }
                }
            } else {
                // Skip unknown element cleanly.
                guard !elem.properties.isEmpty else { continue }
                let minStride = elem.properties.reduce(0) { acc, p in
                    switch p {
                    case .scalar(_, let t): acc + t.byteSize
                    case .list(_, let ct, _): acc + ct.byteSize
                    }
                }
                let (minBytes, ov) = elem.count.multipliedReportingOverflow(by: minStride)
                guard !ov, minBytes <= total - cursor else {
                    throw MeshExportError.truncatedData
                }
                for _ in 0..<elem.count {
                    for prop in elem.properties {
                        switch prop {
                        case .scalar(_, let type):
                            try ensure(type.byteSize)
                            cursor += type.byteSize
                        case .list(_, let ct, let it):
                            try ensure(ct.byteSize)
                            guard let cnt64 = ct.readInt64LE(from: base, offset: cursor), cnt64 >= 0, cnt64 <= 1_000_000 else {
                                throw MeshExportError.invalidFormat("Invalid PLY list count in element '\(elem.name)'.")
                            }
                            cursor += ct.byteSize
                            let (skip, sov) = Int(cnt64).multipliedReportingOverflow(by: it.byteSize)
                            guard !sov else { throw MeshExportError.truncatedData }
                            try ensure(skip)
                            cursor += skip
                        }
                    }
                }
            }
        }

        return finalizeMesh(
            vertices: vertices,
            normals: hasNormals ? normals : [],
            colors: hasColors ? colors : [],
            confidence: hasConfidence ? confidence : [],
            vertexClasses: (hasVertexClass && anyNonZeroVertexClass) ? vertexClasses : [],
            indices: indices,
            faceClasses: hasFaceClass ? faceClasses : []
        )
    }

    private static func decodeASCII(body: String, elements: [Element]) throws -> MeshData {
        var lines: [Substring] = []
        for raw in body.split(whereSeparator: \.isNewline) {
            let trimmed = raw.drop(while: { $0 == " " || $0 == "\t" })
            if !trimmed.isEmpty { lines.append(trimmed) }
        }
        var lineIdx = 0

        var vertices: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var colors: [SIMD3<UInt8>] = []
        var confidence: [UInt8] = []
        var vertexClasses: [UInt8] = []
        var hasNormals = false
        var hasColors = false
        var hasConfidence = false
        var hasVertexClass = false
        var anyNonZeroVertexClass = false

        var indices: [UInt32] = []
        var faceClasses: [UInt8] = []
        var hasFaceClass = false

        for elem in elements {
            guard elem.count <= lines.count - lineIdx else {
                throw MeshExportError.truncatedData
            }
            if elem.name == "vertex" {
                let propNames = Set(elem.properties.compactMap { p -> String? in
                    if case .scalar(let n, _) = p { return n }
                    return nil
                })
                guard propNames.contains("x"), propNames.contains("y"), propNames.contains("z") else {
                    throw MeshExportError.invalidFormat("PLY vertex element missing x/y/z properties.")
                }
                hasNormals = propNames.contains("nx") && propNames.contains("ny") && propNames.contains("nz")
                hasColors = (propNames.contains("red") || propNames.contains("r"))
                    && (propNames.contains("green") || propNames.contains("g"))
                    && (propNames.contains("blue") || propNames.contains("b"))
                hasConfidence = propNames.contains("confidence")
                hasVertexClass = propNames.contains("class_id")

                vertices.reserveCapacity(elem.count)
                if hasNormals { normals.reserveCapacity(elem.count) }
                if hasColors { colors.reserveCapacity(elem.count) }
                if hasConfidence { confidence.reserveCapacity(elem.count) }
                if hasVertexClass { vertexClasses.reserveCapacity(elem.count) }

                for _ in 0..<elem.count {
                    let tokens = lines[lineIdx].split(whereSeparator: { $0 == " " || $0 == "\t" })
                    lineIdx += 1
                    var ti = 0
                    var x: Float = 0, y: Float = 0, z: Float = 0
                    var nx: Float = 0, ny: Float = 0, nz: Float = 0
                    var r: UInt8 = 0, g: UInt8 = 0, b: UInt8 = 0
                    var conf: UInt8 = 0, cls: UInt8 = 0

                    for prop in elem.properties {
                        switch prop {
                        case .scalar(let name, let type):
                            guard ti < tokens.count, let val = Double(tokens[ti]) else {
                                throw MeshExportError.invalidFormat("Malformed PLY ASCII vertex value.")
                            }
                            ti += 1
                            switch name {
                            case "x": x = MeshExportSupport.cleanFloat(Float(val))
                            case "y": y = MeshExportSupport.cleanFloat(Float(val))
                            case "z": z = MeshExportSupport.cleanFloat(Float(val))
                            case "nx": nx = Float(val)
                            case "ny": ny = Float(val)
                            case "nz": nz = Float(val)
                            case "red", "r": r = toColorByte(val, isFloat: type.isFloatingPoint)
                            case "green", "g": g = toColorByte(val, isFloat: type.isFloatingPoint)
                            case "blue", "b": b = toColorByte(val, isFloat: type.isFloatingPoint)
                            case "confidence": conf = toUInt8(val)
                            case "class_id": cls = toUInt8(val)
                            default: break
                            }
                        case .list:
                            guard ti < tokens.count, let cnt = Int(tokens[ti]), cnt >= 0, cnt <= tokens.count - ti - 1 else {
                                throw MeshExportError.invalidFormat("Malformed PLY ASCII list property.")
                            }
                            ti += 1 + cnt
                        }
                    }

                    vertices.append(SIMD3<Float>(x, y, z))
                    if hasNormals { normals.append(SIMD3<Float>(nx, ny, nz)) }
                    if hasColors { colors.append(SIMD3<UInt8>(r, g, b)) }
                    if hasConfidence { confidence.append(conf) }
                    if hasVertexClass {
                        vertexClasses.append(cls)
                        if cls != 0 { anyNonZeroVertexClass = true }
                    }
                }
            } else if elem.name == "face" {
                hasFaceClass = elem.properties.contains {
                    if case .scalar(let n, _) = $0 { return n == "class_id" }
                    return false
                }
                indices.reserveCapacity(elem.count * 3)
                if hasFaceClass { faceClasses.reserveCapacity(elem.count) }
                let vLimit = Int64(elements.first(where: { $0.name == "vertex" })?.count ?? vertices.count)
                var poly: [UInt32] = []

                for _ in 0..<elem.count {
                    let tokens = lines[lineIdx].split(whereSeparator: { $0 == " " || $0 == "\t" })
                    lineIdx += 1
                    var ti = 0
                    poly.removeAll(keepingCapacity: true)
                    var fClass: UInt8 = 0

                    for prop in elem.properties {
                        switch prop {
                        case .scalar(let name, _):
                            guard ti < tokens.count, let val = Double(tokens[ti]) else {
                                throw MeshExportError.invalidFormat("Malformed PLY ASCII face property.")
                            }
                            ti += 1
                            if name == "class_id" { fClass = toUInt8(val) }
                        case .list(let name, _, let it):
                            guard ti < tokens.count, let cnt = Int(tokens[ti]), cnt >= 0, cnt <= tokens.count - ti - 1 else {
                                throw MeshExportError.invalidFormat("Malformed PLY ASCII face index list.")
                            }
                            ti += 1
                            if name == "vertex_indices" || name == "vertex_index" {
                                guard !it.isFloatingPoint else {
                                    throw MeshExportError.invalidFormat("PLY face indices must be integers.")
                                }
                                poly.reserveCapacity(cnt)
                                for k in 0..<cnt {
                                    guard let idx = Int64(tokens[ti + k]) else {
                                        throw MeshExportError.invalidFormat("Malformed PLY ASCII face index.")
                                    }
                                    guard idx >= 0, idx < vLimit, idx <= Int64(UInt32.max) else {
                                        throw MeshExportError.indexOutOfBounds
                                    }
                                    poly.append(UInt32(idx))
                                }
                            }
                            ti += cnt
                        }
                    }

                    if poly.count >= 3 {
                        let c0 = poly[0]
                        for i in 1..<(poly.count - 1) {
                            indices.append(c0)
                            indices.append(poly[i])
                            indices.append(poly[i + 1])
                            if hasFaceClass { faceClasses.append(fClass) }
                        }
                    }
                }
            } else {
                lineIdx += elem.count
            }
        }

        return finalizeMesh(
            vertices: vertices,
            normals: hasNormals ? normals : [],
            colors: hasColors ? colors : [],
            confidence: hasConfidence ? confidence : [],
            vertexClasses: (hasVertexClass && anyNonZeroVertexClass) ? vertexClasses : [],
            indices: indices,
            faceClasses: hasFaceClass ? faceClasses : []
        )
    }

    private static func finalizeMesh(
        vertices: [SIMD3<Float>],
        normals: [SIMD3<Float>],
        colors: [SIMD3<UInt8>],
        confidence: [UInt8],
        vertexClasses: [UInt8],
        indices: [UInt32],
        faceClasses: [UInt8]
    ) -> MeshData {
        let resolvedNormals = MeshExportSupport.resolvedNormals(vertices: vertices, normals: normals, indices: indices)
        let triCount = indices.count / 3
        let resolvedFaceClasses: [UInt8]
        if faceClasses.count == triCount && triCount > 0 {
            resolvedFaceClasses = faceClasses
        } else if vertexClasses.count == vertices.count && triCount > 0 {
            var derived = [UInt8](repeating: 0, count: triCount)
            for t in 0..<triCount {
                let a = vertexClasses[Int(indices[t * 3])]
                let b = vertexClasses[Int(indices[t * 3 + 1])]
                let c = vertexClasses[Int(indices[t * 3 + 2])]
                derived[t] = MeshExportSupport.majorityClass(a, b, c)
            }
            resolvedFaceClasses = derived
        } else {
            resolvedFaceClasses = []
        }

        return MeshData(
            vertices: vertices,
            normals: resolvedNormals,
            colors: colors,
            confidence: confidence,
            faceClasses: resolvedFaceClasses,
            indices: indices
        )
    }
}

// MARK: - GLB (glTF 2.0 Binary) Exporter

/// Spec-compliant glTF 2.0 binary (`.glb`) exporter (metres, Y-up, optional camera trajectory).
enum GLBExporter {
    private static let magic: UInt32 = 0x46546C67       // "glTF"
    private static let version: UInt32 = 2
    private static let jsonChunkType: UInt32 = 0x4E4F534A // "JSON"
    private static let binChunkType: UInt32 = 0x004E4942  // "BIN\0"
    private static let arrayBufferTarget = 34962
    private static let elementArrayBufferTarget = 34963
    private static let componentUnsignedShort = 5123
    private static let componentUnsignedInt = 5125
    private static let componentFloat = 5126
    private static let maxCameraNodes = 200

    static func write(_ mesh: MeshData, to url: URL, includeCameras: Bool = true) throws {
        let verts = MeshExportSupport.sanitizeVertices(mesh.vertices)
        let (indices, _) = MeshExportSupport.sanitizeTriangles(
            indices: mesh.indices,
            vertexCount: verts.count,
            faceClasses: []
        )
        let hasCameras = includeCameras && !mesh.poses.isEmpty
        guard !verts.isEmpty || hasCameras else {
            throw MeshExportError.emptyMesh
        }

        try MeshExportSupport.ensureParentDirectory(for: url)

        var bin = Data()
        var bufferViews: [[String: Any]] = []
        var accessors: [[String: Any]] = []
        var meshes: [[String: Any]] = []
        var materials: [[String: Any]] = []
        var nodes: [[String: Any]] = []
        var cameras: [[String: Any]] = []
        var rootNodes: [Int] = []

        func padBinTo4() {
            let rem = bin.count % 4
            if rem != 0 {
                bin.append(contentsOf: repeatElement(UInt8(0), count: 4 - rem))
            }
        }

        if !verts.isEmpty {
            let normals = MeshExportSupport.resolvedNormals(vertices: verts, normals: mesh.normals, indices: indices)
            let hasColors = mesh.hasColors

            // 1. POSITION (VEC3 FLOAT, exact min/max)
            padBinTo4()
            let posOffset = bin.count
            var minV = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
            var maxV = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
            bin.reserveCapacity(bin.count + verts.count * (hasColors ? 28 : 24) + indices.count * 4)
            for v in verts {
                minV = simd_min(minV, v)
                maxV = simd_max(maxV, v)
                MeshExportSupport.appendFloat32LE(v.x, to: &bin)
                MeshExportSupport.appendFloat32LE(v.y, to: &bin)
                MeshExportSupport.appendFloat32LE(v.z, to: &bin)
            }
            let posViewIdx = bufferViews.count
            bufferViews.append([
                "buffer": 0,
                "byteOffset": posOffset,
                "byteLength": verts.count * 12,
                "target": arrayBufferTarget,
            ])
            let posAccIdx = accessors.count
            accessors.append([
                "bufferView": posViewIdx,
                "componentType": componentFloat,
                "count": verts.count,
                "type": "VEC3",
                "min": [Double(minV.x), Double(minV.y), Double(minV.z)],
                "max": [Double(maxV.x), Double(maxV.y), Double(maxV.z)],
            ])

            // 2. NORMAL (VEC3 FLOAT, unit length)
            padBinTo4()
            let nrmOffset = bin.count
            for n in normals {
                MeshExportSupport.appendFloat32LE(n.x, to: &bin)
                MeshExportSupport.appendFloat32LE(n.y, to: &bin)
                MeshExportSupport.appendFloat32LE(n.z, to: &bin)
            }
            let nrmViewIdx = bufferViews.count
            bufferViews.append([
                "buffer": 0,
                "byteOffset": nrmOffset,
                "byteLength": normals.count * 12,
                "target": arrayBufferTarget,
            ])
            let nrmAccIdx = accessors.count
            accessors.append([
                "bufferView": nrmViewIdx,
                "componentType": componentFloat,
                "count": normals.count,
                "type": "VEC3",
            ])

            var attributes: [String: Int] = [
                "POSITION": posAccIdx,
                "NORMAL": nrmAccIdx,
            ]

            // 3. COLOR_0 (VEC4 UNSIGNED_SHORT normalized, linear RGB per glTF 2.0 §3.9.2, A = 65535, 8 bytes/vertex, 4-byte aligned)
            if hasColors {
                padBinTo4()
                let colOffset = bin.count
                bin.reserveCapacity(bin.count + verts.count * 8)
                for c in mesh.colors {
                    let lr = UInt16(min(65535, max(0, Int((ColorScience.sRGBToLinear(Float(c.x) / 255.0) * 65535.0).rounded()))))
                    let lg = UInt16(min(65535, max(0, Int((ColorScience.sRGBToLinear(Float(c.y) / 255.0) * 65535.0).rounded()))))
                    let lb = UInt16(min(65535, max(0, Int((ColorScience.sRGBToLinear(Float(c.z) / 255.0) * 65535.0).rounded()))))
                    MeshExportSupport.appendUInt16LE(lr, to: &bin)
                    MeshExportSupport.appendUInt16LE(lg, to: &bin)
                    MeshExportSupport.appendUInt16LE(lb, to: &bin)
                    MeshExportSupport.appendUInt16LE(65535, to: &bin)
                }
                let colViewIdx = bufferViews.count
                bufferViews.append([
                    "buffer": 0,
                    "byteOffset": colOffset,
                    "byteLength": verts.count * 8,
                    "target": arrayBufferTarget,
                ])
                let colAccIdx = accessors.count
                accessors.append([
                    "bufferView": colViewIdx,
                    "componentType": componentUnsignedShort,
                    "normalized": true,
                    "count": verts.count,
                    "type": "VEC4",
                ])
                attributes["COLOR_0"] = colAccIdx
            }

            // 4. Material (PBR metallic-roughness)
            let baseColor: [Double] = hasColors ? [1.0, 1.0, 1.0, 1.0] : [0.78, 0.78, 0.78, 1.0]
            materials.append([
                "name": "WitnessRoom",
                "doubleSided": true,
                "pbrMetallicRoughness": [
                    "baseColorFactor": baseColor,
                    "metallicFactor": 0.0,
                    "roughnessFactor": 0.85,
                ] as [String: Any],
            ])

            var primitive: [String: Any] = [
                "attributes": attributes,
                "material": 0,
            ]

            // 5. Indices (SCALAR UNSIGNED_INT, 4-byte aligned)
            if !indices.isEmpty {
                padBinTo4()
                let idxOffset = bin.count
                for idx in indices {
                    MeshExportSupport.appendUInt32LE(idx, to: &bin)
                }
                let idxViewIdx = bufferViews.count
                bufferViews.append([
                    "buffer": 0,
                    "byteOffset": idxOffset,
                    "byteLength": indices.count * 4,
                    "target": elementArrayBufferTarget,
                ])
                let idxAccIdx = accessors.count
                accessors.append([
                    "bufferView": idxViewIdx,
                    "componentType": componentUnsignedInt,
                    "count": indices.count,
                    "type": "SCALAR",
                ])
                primitive["indices"] = idxAccIdx
                primitive["mode"] = 4 // TRIANGLES
            } else {
                primitive["mode"] = 0 // POINTS
            }

            padBinTo4()

            meshes.append([
                "name": "Room",
                "primitives": [primitive],
            ])
            let meshNodeIdx = nodes.count
            nodes.append([
                "name": "Room",
                "mesh": 0,
            ])
            rootNodes.append(meshNodeIdx)
        }

        // Optional camera trajectory nodes (ARKit and glTF both use +X right, +Y up, -Z forward).
        if hasCameras {
            let sampled = downsample(mesh.poses, maxCount: maxCameraNodes)
            var camCache: [(yfov: Double, aspect: Double, index: Int)] = []
            var childIndices: [Int] = []
            childIndices.reserveCapacity(sampled.count)

            for pose in sampled {
                let hasPrincipalPoint = pose.cx.isFinite && pose.cx > 1 && pose.cy.isFinite && pose.cy > 1
                let fallbackW = hasPrincipalPoint ? Double(pose.cx) * 2.0 : 1920.0
                let fallbackH = hasPrincipalPoint ? Double(pose.cy) * 2.0 : 1080.0
                let hasMeshSize = mesh.imageSize.width.isFinite && mesh.imageSize.width > 0
                    && mesh.imageSize.height.isFinite && mesh.imageSize.height > 0
                // Fall back to 2*cx/2*cy when mesh.imageSize disagrees with the pose's principal point
                // (e.g. default 1920x1080 or a 4K take video paired with a 1920x1440 4:3 ARKit scan path).
                let meshSizeMatchesPose: Bool = {
                    guard hasMeshSize else { return false }
                    guard hasPrincipalPoint else { return true }
                    let mw = Double(mesh.imageSize.width)
                    let mh = Double(mesh.imageSize.height)
                    return abs(Double(pose.cx) - mw * 0.5) <= mw * 0.10
                        && abs(Double(pose.cy) - mh * 0.5) <= mh * 0.10
                }()
                let imgW = meshSizeMatchesPose ? Double(mesh.imageSize.width) : fallbackW
                let imgH = meshSizeMatchesPose ? Double(mesh.imageSize.height) : fallbackH
                let fy = (pose.fy.isFinite && pose.fy > 1) ? Double(pose.fy) : imgH
                let yfov = min(max(2.0 * atan(imgH / (2.0 * fy)), 0.05), Double.pi - 0.05)
                let aspect = max(imgW / max(imgH, 1.0), 0.01)

                let camIdx: Int
                if let existing = camCache.first(where: { abs($0.yfov - yfov) < 1e-5 && abs($0.aspect - aspect) < 1e-5 }) {
                    camIdx = existing.index
                } else {
                    camIdx = cameras.count
                    cameras.append([
                        "name": "WitnessCamera_\(camIdx)",
                        "type": "perspective",
                        "perspective": [
                            "aspectRatio": aspect,
                            "yfov": yfov,
                            "znear": 0.01,
                            "zfar": 1000.0,
                        ],
                    ])
                    camCache.append((yfov, aspect, camIdx))
                }

                let nodeIdx = nodes.count
                nodes.append([
                    "name": String(format: "Cam_%04d", pose.frame),
                    "camera": camIdx,
                    "matrix": columnMajorMatrix(pose.transform),
                ])
                childIndices.append(nodeIdx)
            }

            if !childIndices.isEmpty {
                let groupIdx = nodes.count
                nodes.append([
                    "name": "CameraTrajectory",
                    "children": childIndices,
                ])
                rootNodes.append(groupIdx)
            }
        }

        var gltf: [String: Any] = [
            "asset": [
                "version": "2.0",
                "generator": "Witness 2.0",
            ],
            "scene": 0,
            "scenes": [[
                "name": "WitnessScene",
                "nodes": rootNodes,
            ] as [String: Any]],
            "nodes": nodes,
        ]
        if !meshes.isEmpty { gltf["meshes"] = meshes }
        if !materials.isEmpty { gltf["materials"] = materials }
        if !cameras.isEmpty { gltf["cameras"] = cameras }
        if !accessors.isEmpty { gltf["accessors"] = accessors }
        if !bufferViews.isEmpty { gltf["bufferViews"] = bufferViews }
        if !bin.isEmpty {
            gltf["buffers"] = [["byteLength": bin.count]]
        }

        var jsonData = try SafeJSON.data(from: gltf, pretty: false)
        let jsonRem = jsonData.count % 4
        if jsonRem != 0 {
            jsonData.append(contentsOf: repeatElement(UInt8(0x20), count: 4 - jsonRem))
        }

        let total64 = UInt64(12) + UInt64(8 + jsonData.count) + (bin.isEmpty ? 0 : UInt64(8 + bin.count))
        guard total64 <= UInt64(UInt32.max) else {
            throw MeshExportError.exportFailed("GLB exceeds 4 GiB maximum size.")
        }

        var out = Data()
        out.reserveCapacity(Int(total64))
        MeshExportSupport.appendUInt32LE(magic, to: &out)
        MeshExportSupport.appendUInt32LE(version, to: &out)
        MeshExportSupport.appendUInt32LE(UInt32(total64), to: &out)

        MeshExportSupport.appendUInt32LE(UInt32(jsonData.count), to: &out)
        MeshExportSupport.appendUInt32LE(jsonChunkType, to: &out)
        out.append(jsonData)

        if !bin.isEmpty {
            MeshExportSupport.appendUInt32LE(UInt32(bin.count), to: &out)
            MeshExportSupport.appendUInt32LE(binChunkType, to: &out)
            out.append(bin)
        }

        try out.write(to: url, options: .atomic)
    }

    private static func downsample<T>(_ items: [T], maxCount: Int) -> [T] {
        guard items.count > maxCount, maxCount > 0 else { return items }
        if maxCount == 1 { return [items[0]] }
        var out: [T] = []
        out.reserveCapacity(maxCount)
        let last = Double(items.count - 1)
        let denom = Double(maxCount - 1)
        for i in 0..<maxCount {
            let idx = min(items.count - 1, max(0, Int((Double(i) * last / denom).rounded())))
            out.append(items[idx])
        }
        return out
    }

    private static func columnMajorMatrix(_ m: simd_float4x4) -> [Double] {
        let cols = [m.columns.0, m.columns.1, m.columns.2, m.columns.3]
        let allFinite = cols.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite && $0.w.isFinite }
        guard allFinite else {
            return [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
        }
        return [
            Double(MeshExportSupport.cleanFloat(m.columns.0.x)),
            Double(MeshExportSupport.cleanFloat(m.columns.0.y)),
            Double(MeshExportSupport.cleanFloat(m.columns.0.z)),
            0.0,
            Double(MeshExportSupport.cleanFloat(m.columns.1.x)),
            Double(MeshExportSupport.cleanFloat(m.columns.1.y)),
            Double(MeshExportSupport.cleanFloat(m.columns.1.z)),
            0.0,
            Double(MeshExportSupport.cleanFloat(m.columns.2.x)),
            Double(MeshExportSupport.cleanFloat(m.columns.2.y)),
            Double(MeshExportSupport.cleanFloat(m.columns.2.z)),
            0.0,
            Double(MeshExportSupport.cleanFloat(m.columns.3.x)),
            Double(MeshExportSupport.cleanFloat(m.columns.3.y)),
            Double(MeshExportSupport.cleanFloat(m.columns.3.z)),
            1.0,
        ]
    }
}

// MARK: - USDZ Exporter (ModelIO)

/// Exports a `MeshData` triangle mesh to `.usdz` via ModelIO with tightly packed 12-byte `float3` attributes.
enum USDZExporter {
    static func write(_ mesh: MeshData, to url: URL) throws {
        let verts = MeshExportSupport.sanitizeVertices(mesh.vertices)
        let (indices, _) = MeshExportSupport.sanitizeTriangles(
            indices: mesh.indices,
            vertexCount: verts.count,
            faceClasses: [],
            dropDegenerate: true
        )
        guard !verts.isEmpty, !indices.isEmpty else {
            throw MeshExportError.emptyMesh
        }
        let normals = MeshExportSupport.resolvedNormals(vertices: verts, normals: mesh.normals, indices: indices)
        let hasColors = mesh.hasColors

        // Pack tightly as (Float, Float, Float) = 12 bytes per attribute (SIMD3<Float> has stride 16 in Swift).
        let floatsPerVertex = hasColors ? 9 : 6
        let strideBytes = floatsPerVertex * MemoryLayout<Float>.size // 24 or 36
        var packed = [Float]()
        packed.reserveCapacity(verts.count * floatsPerVertex)
        for i in 0..<verts.count {
            let v = verts[i]
            let n = normals[i]
            packed.append(v.x); packed.append(v.y); packed.append(v.z)
            packed.append(n.x); packed.append(n.y); packed.append(n.z)
            if hasColors {
                let c = mesh.colors[i]
                packed.append(ColorScience.sRGBToLinear(Float(c.x) / 255.0))
                packed.append(ColorScience.sRGBToLinear(Float(c.y) / 255.0))
                packed.append(ColorScience.sRGBToLinear(Float(c.z) / 255.0))
            }
        }

        let vertexData = packed.withUnsafeBufferPointer { Data(buffer: $0) }
        let indexData = indices.withUnsafeBufferPointer { Data(buffer: $0) }

        let allocator = MDLMeshBufferDataAllocator()
        let vertexBuffer = allocator.newBuffer(with: vertexData, type: .vertex)
        let indexBuffer = allocator.newBuffer(with: indexData, type: .index)

        let descriptor = MDLVertexDescriptor()
        var vertexAttrs: [MDLVertexAttribute] = [
            MDLVertexAttribute(name: MDLVertexAttributePosition, format: .float3, offset: 0, bufferIndex: 0),
            MDLVertexAttribute(name: MDLVertexAttributeNormal, format: .float3, offset: 12, bufferIndex: 0),
        ]
        if hasColors {
            vertexAttrs.append(MDLVertexAttribute(name: MDLVertexAttributeColor, format: .float3, offset: 24, bufferIndex: 0))
        }
        for (i, attr) in vertexAttrs.enumerated() {
            if i < descriptor.attributes.count {
                descriptor.attributes[i] = attr
            } else {
                descriptor.attributes.add(attr)
            }
        }
        let layout = MDLVertexBufferLayout(stride: strideBytes)
        if descriptor.layouts.count > 0 {
            descriptor.layouts[0] = layout
        } else {
            descriptor.layouts.add(layout)
        }

        // Unlike glTF 2.0, USD UsdPreviewSurface replaces primvars:displayColor with a constant baseColor
        // rather than multiplying it. Pass nil when vertex colors exist so primvars:displayColor renders.
        let material: MDLMaterial?
        if hasColors {
            material = nil
        } else {
            let scattering = MDLPhysicallyPlausibleScatteringFunction()
            let mat = MDLMaterial(name: "WitnessRoom", scatteringFunction: scattering)
            mat.setProperty(MDLMaterialProperty(name: "baseColor", semantic: .baseColor, float3: SIMD3<Float>(0.78, 0.78, 0.78)))
            mat.setProperty(MDLMaterialProperty(name: "metallic", semantic: .metallic, float: 0.0))
            mat.setProperty(MDLMaterialProperty(name: "roughness", semantic: .roughness, float: 0.85))
            material = mat
        }

        let submesh = MDLSubmesh(
            indexBuffer: indexBuffer,
            indexCount: indices.count,
            indexType: .uInt32,
            geometryType: .triangles,
            material: material
        )
        submesh.name = "RoomSubmesh"

        let mdlMesh = MDLMesh(
            vertexBuffer: vertexBuffer,
            vertexCount: verts.count,
            descriptor: descriptor,
            submeshes: [submesh]
        )
        mdlMesh.name = "Room"

        let asset = MDLAsset(bufferAllocator: allocator)
        asset.upAxis = SIMD3<Float>(0, 1, 0)
        asset.add(mdlMesh)

        try MeshExportSupport.ensureParentDirectory(for: url)
        let fm = FileManager.default
        let rawStem = url.deletingPathExtension().lastPathComponent
        let sanitizedStem = String(rawStem.unicodeScalars.map { scalar -> Character in
            let v = scalar.value
            let isSafe = (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || (v >= 0x30 && v <= 0x39)
                || v == 0x2E || v == 0x5F || v == 0x2D
            return isSafe ? Character(scalar) : "_"
        })
        let cleanStem = sanitizedStem.isEmpty || sanitizedStem.hasPrefix(".") ? "room" : sanitizedStem
        let tempDir = url.deletingLastPathComponent()
            .appending(path: ".witness-usdz-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }
        let tempURL = tempDir.appending(path: "\(cleanStem).usdz")
        var exportedDirect = false
        if MDLAsset.canExportFileExtension("usdz") {
            if (try? asset.export(to: tempURL)) != nil,
               ((try? fm.attributesOfItem(atPath: tempURL.path)[.size] as? NSNumber)?.int64Value ?? 0) > 0 {
                exportedDirect = true
            }
        }

        if !exportedDirect {
            // On iOS / Simulator, ModelIO reports `canExportFileExtension("usdz") == false` while
            // supporting `.usdc` / `.usda` (or `.usd`). Export via `MDLAsset` and wrap in a
            // Pixar-spec 64-byte-aligned uncompressed (STORE) `.usdz` ZIP archive.
            var entryName: String?
            var entryData: Data?
            for ext in ["usdc", "usda", "usd"] where MDLAsset.canExportFileExtension(ext) {
                let candidate = tempDir.appending(path: "\(cleanStem).\(ext)")
                if (try? asset.export(to: candidate)) != nil,
                   let d = try? Data(contentsOf: candidate), !d.isEmpty {
                    entryName = "\(cleanStem).\(ext)"
                    entryData = d
                    break
                }
            }
            if entryData == nil {
                // Fallback: emit spec-compliant `#usda 1.0` directly (Y-up, metres, normals, linear displayColor).
                entryName = "\(cleanStem).usda"
                entryData = makeFallbackUSDA(
                    vertices: verts,
                    normals: normals,
                    colors: hasColors ? mesh.colors : [],
                    indices: indices
                )
            }
            guard let name = entryName, let payload = entryData, !payload.isEmpty else {
                throw MeshExportError.exportFailed("Could not serialize USD stage for USDZ export.")
            }
            let archive = try packageUSDZ(entryName: name, payload: payload)
            try archive.write(to: tempURL, options: .atomic)
        }

        let attrs = try? fm.attributesOfItem(atPath: tempURL.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else {
            throw MeshExportError.exportFailed("USDZ exporter produced an empty file.")
        }

        if fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: tempURL)
        } else {
            try fm.moveItem(at: tempURL, to: url)
        }
    }

    /// Wraps a single USD layer (`.usdc` or `.usda`) into a Pixar-spec uncompressed `.usdz` ZIP
    /// whose payload starts on an exact 64-byte boundary (extra field tag `0x1986`).
    private static func packageUSDZ(entryName: String, payload: Data) throws -> Data {
        let nameBytes = Array(entryName.utf8)
        guard !nameBytes.isEmpty, nameBytes.count <= 1024 else {
            throw MeshExportError.exportFailed("USDZ entry exceeds ZIP32 bounds.")
        }
        let localFixed = 30 + nameBytes.count
        let rem = localFixed % 64
        var extraLen = (64 - rem) % 64
        if extraLen > 0 && extraLen < 4 { extraLen += 64 }
        let zipOverhead = UInt64(localFixed + extraLen + 46 + nameBytes.count + 22)
        guard UInt64(payload.count) <= UInt64(UInt32.max) - zipOverhead else {
            throw MeshExportError.exportFailed("USDZ entry exceeds ZIP32 bounds.")
        }
        var extra = Data()
        if extraLen >= 4 {
            let tag = UInt16(0x1986).littleEndian
            let bodyLen = UInt16(extraLen - 4).littleEndian
            withUnsafeBytes(of: tag) { extra.append(contentsOf: $0) }
            withUnsafeBytes(of: bodyLen) { extra.append(contentsOf: $0) }
            extra.append(Data(count: extraLen - 4))
        }

        let crc = crc32(payload)
        let sz = UInt32(payload.count)
        let flags: UInt16 = nameBytes.contains(where: { $0 >= 0x80 }) ? 0x0800 : 0
        var out = Data()
        out.reserveCapacity(localFixed + extra.count + payload.count + 46 + nameBytes.count + 22)

        func put16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { out.append(contentsOf: $0) } }
        func put32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { out.append(contentsOf: $0) } }

        // Local file header (offset 0)
        put32(0x04034B50)
        put16(20)    // version needed
        put16(flags) // flags (bit 11 = UTF-8 filename when non-ASCII)
        put16(0)  // compression method 0 = STORE (required by USDZ)
        put16(0)  // mod time
        put16(0)  // mod date
        put32(crc)
        put32(sz)
        put32(sz)
        put16(UInt16(nameBytes.count))
        put16(UInt16(extra.count))
        out.append(contentsOf: nameBytes)
        out.append(extra)
        // Payload is now guaranteed 64-byte aligned!
        out.append(payload)

        // Central directory header
        let cdOffset = UInt32(out.count)
        put32(0x02014B50)
        put16(20)    // version made by
        put16(20)    // version needed
        put16(flags) // flags
        put16(0)  // STORE
        put16(0)
        put16(0)
        put32(crc)
        put32(sz)
        put32(sz)
        put16(UInt16(nameBytes.count))
        put16(0)  // extra len
        put16(0)  // comment len
        put16(0)  // disk start
        put16(0)  // internal attrs
        put32(0)  // external attrs
        put32(0)  // local header offset
        out.append(contentsOf: nameBytes)
        let cdSize = UInt32(out.count) - cdOffset

        // End of central directory
        put32(0x06054B50)
        put16(0)
        put16(0)
        put16(1)
        put16(1)
        put32(cdSize)
        put32(cdOffset)
        put16(0)
        return out
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        data.withUnsafeBytes { raw in
            for b in raw {
                let idx = Int((crc ^ UInt32(b)) & 0xFF)
                crc = (crc >> 8) ^ crcTable[idx]
            }
        }
        return crc ^ 0xFFFF_FFFF
    }

    private static let crcTable: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
        }
        return c
    }

    private static func makeFallbackUSDA(
        vertices: [SIMD3<Float>],
        normals: [SIMD3<Float>],
        colors: [SIMD3<UInt8>],
        indices: [UInt32]
    ) -> Data {
        let triCount = indices.count / 3
        var s = """
        #usda 1.0
        (
            defaultPrim = "Room"
            metersPerUnit = 1
            upAxis = "Y"
        )

        def Mesh "Room"
        {
            uniform bool doubleSided = 1
            uniform token subdivisionScheme = "none"
            int[] faceVertexCounts = [
        """
        s += Array(repeating: "3", count: triCount).joined(separator: ", ")
        s += "]\n    int[] faceVertexIndices = ["
        s += indices.map(String.init).joined(separator: ", ")
        s += "]\n    point3f[] points = ["
        s += vertices.map { "(\($0.x), \($0.y), \($0.z))" }.joined(separator: ", ")
        s += "]\n    normal3f[] normals = ["
        s += normals.map { "(\($0.x), \($0.y), \($0.z))" }.joined(separator: ", ")
        s += "] (\n        interpolation = \"vertex\"\n    )\n"
        if colors.count == vertices.count {
            s += "    color3f[] primvars:displayColor = ["
            s += colors.map { c in
                let r = ColorScience.sRGBToLinear(Float(c.x) / 255.0)
                let g = ColorScience.sRGBToLinear(Float(c.y) / 255.0)
                let b = ColorScience.sRGBToLinear(Float(c.z) / 255.0)
                return "(\(r), \(g), \(b))"
            }.joined(separator: ", ")
            s += "] (\n        interpolation = \"vertex\"\n    )\n"
        }
        s += "}\n"
        return Data(s.utf8)
    }
}

// MARK: - path.csv Reader

/// Reads Witness's frozen 28-column `path.csv` into `[CameraPoseSample]`.
/// Columns: `frame,t,m00,m10,m20,m30,m01,m11,m21,m31,m02,m12,m22,m32,m03,m13,m23,m33,fx,fy,cx,cy,exposure,exposure_offset,tracking,light_lumen,light_kelvin,iso`.
enum PathCSVReader {
    static func read(from url: URL) -> [CameraPoseSample] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var out: [CameraPoseSample] = []

        for line in text.split(whereSeparator: \.isNewline) {
            let cols = line.split(separator: ",", omittingEmptySubsequences: false)
            guard cols.count >= 28 else { continue }
            guard let frame = Int(cols[0].trimmingCharacters(in: .whitespaces)),
                  let t = Double(cols[1].trimmingCharacters(in: .whitespaces)), t.isFinite else {
                continue
            }

            var m = [Float](repeating: 0, count: 16)
            var valid = true
            for i in 0..<16 {
                guard let v = Float(cols[2 + i].trimmingCharacters(in: .whitespaces)), v.isFinite else {
                    valid = false
                    break
                }
                m[i] = v
            }
            guard valid,
                  let fx = Float(cols[18].trimmingCharacters(in: .whitespaces)), fx.isFinite,
                  let fy = Float(cols[19].trimmingCharacters(in: .whitespaces)), fy.isFinite,
                  let cx = Float(cols[20].trimmingCharacters(in: .whitespaces)), cx.isFinite,
                  let cy = Float(cols[21].trimmingCharacters(in: .whitespaces)), cy.isFinite else {
                continue
            }

            let trackingRaw = cols[24].trimmingCharacters(in: .whitespaces)
            let tracking: Int
            if let ti = Int(trackingRaw) {
                tracking = ti
            } else if let td = Double(trackingRaw), td.isFinite, let ti = Int(exactly: td.rounded(.towardZero)) {
                tracking = ti
            } else {
                switch trackingRaw.lowercased() {
                case "normal": tracking = 2
                case "limited": tracking = 1
                default: tracking = 0
                }
            }

            let transform = simd_float4x4(columns: (
                SIMD4<Float>(m[0], m[1], m[2], m[3]),
                SIMD4<Float>(m[4], m[5], m[6], m[7]),
                SIMD4<Float>(m[8], m[9], m[10], m[11]),
                SIMD4<Float>(m[12], m[13], m[14], m[15])
            ))

            out.append(CameraPoseSample(
                frame: frame,
                tHost: t,
                transform: transform,
                fx: fx,
                fy: fy,
                cx: cx,
                cy: cy,
                tracking: tracking
            ))
        }
        return out
    }
}
