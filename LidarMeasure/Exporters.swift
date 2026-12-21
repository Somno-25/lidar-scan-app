import Foundation
import simd

/// 导出处理信息（分类过滤 / 区域裁剪 / 碎片清理），写入 measurements.json
struct ExportCropInfo {
    var cropped: Bool = false
    var faceCountBefore: Int = 0
    var faceCountAfter: Int = 0
    var vertexCountBefore: Int = 0
    var vertexCountAfter: Int = 0
    var environmentFiltered: Bool = false
    var faceCountBeforeFilter: Int = 0
    var faceCountAfterFilter: Int = 0
    var fragmentsCleaned: Bool = false
    var removedFragmentCount: Int = 0
    var faceCountBeforeCleanup: Int = 0
    var faceCountAfterCleanup: Int = 0
}

enum MeshExporter {

    /// 通用选面重建：只保留 keep(faceIndex) 为 true 的三角形，重映射顶点并保留分类
    static func selecting(mesh: MergedMesh, keep: (Int) -> Bool) -> MergedMesh {
        var out = MergedMesh()
        var remap: [UInt32: UInt32] = [:]
        func mappedIndex(_ old: UInt32) -> UInt32 {
            if let existing = remap[old] { return existing }
            let v = mesh.vertex(at: Int(old))
            let newIndex = UInt32(out.vertexCount)
            out.vertices.append(contentsOf: [v.x, v.y, v.z])
            remap[old] = newIndex
            return newIndex
        }
        let hasClass = mesh.faceClassifications.count == mesh.faceCount
        for f in 0..<mesh.faceCount where keep(f) {
            out.indices.append(contentsOf: [
                mappedIndex(mesh.indices[f * 3]),
                mappedIndex(mesh.indices[f * 3 + 1]),
                mappedIndex(mesh.indices[f * 3 + 2])
            ])
            if hasClass { out.faceClassifications.append(mesh.faceClassifications[f]) }
        }
        return out
    }

    /// 按区域包围盒（毫米）裁剪：三角形质心在框内才保留
    static func crop(mesh: MergedMesh, region: BoundingBoxMM) -> MergedMesh {
        selecting(mesh: mesh) { f in
            let a = mesh.vertex(at: Int(mesh.indices[f * 3]))
            let b = mesh.vertex(at: Int(mesh.indices[f * 3 + 1]))
            let c = mesh.vertex(at: Int(mesh.indices[f * 3 + 2]))
            let centroidMM = (a + b + c) / 3 * 1000
            return Double(centroidMM.x) >= region.minX && Double(centroidMM.x) <= region.maxX
                && Double(centroidMM.y) >= region.minY && Double(centroidMM.y) <= region.maxY
                && Double(centroidMM.z) >= region.minZ && Double(centroidMM.z) <= region.maxZ
        }
    }

    /// 环境面分类（ARMeshClassification）：wall/floor/ceiling/table/seat/window/door
    static let environmentClasses: Set<UInt8> = [1, 2, 3, 4, 5, 6, 7]

    /// 过滤环境面：只留 none(0) 及未知分类；无分类数据时原样返回
    static func filterEnvironment(mesh: MergedMesh) -> MergedMesh {
        guard mesh.faceClassifications.count == mesh.faceCount, mesh.faceCount > 0 else {
            return mesh
        }
        return selecting(mesh: mesh) { f in
            !environmentClasses.contains(mesh.faceClassifications[f])
        }
    }

    /// 碎片清理：删除面数 < max(50, 最大连通域 2%) 的孤立连通域。
    /// 连通性按量化到毫米的顶点位置判定（跨 chunk 的相邻面也能连通）。
    /// 返回 (清理后网格, 删除的碎片数)；只有一个连通域时原样返回。
    static func removeFragments(mesh: MergedMesh) -> (mesh: MergedMesh, removedCount: Int) {
        let faceCount = mesh.faceCount
        guard faceCount > 0 else { return (mesh, 0) }
        // 并查集
        var parent = Array(0..<faceCount)
        func find(_ x: Int) -> Int {
            var root = x
            while parent[root] != root { root = parent[root] }
            var cur = x
            while parent[cur] != root { let next = parent[cur]; parent[cur] = root; cur = next }
            return root
        }
        func union(_ a: Int, _ b: Int) {
            let ra = find(a), rb = find(b)
            if ra != rb { parent[rb] = ra }
        }
        // 量化顶点位置（毫米取整）→ 首个使用该位置的面
        struct PosKey: Hashable { var x: Int32; var y: Int32; var z: Int32 }
        var firstFaceAtPos: [PosKey: Int] = [:]
        firstFaceAtPos.reserveCapacity(mesh.vertexCount)
        for f in 0..<faceCount {
            for k in 0..<3 {
                let v = mesh.vertex(at: Int(mesh.indices[f * 3 + k])) * 1000
                let key = PosKey(x: Int32(v.x.rounded()), y: Int32(v.y.rounded()),
                                 z: Int32(v.z.rounded()))
                if let other = firstFaceAtPos[key] {
                    union(f, other)
                } else {
                    firstFaceAtPos[key] = f
                }
            }
        }
        var componentSizes: [Int: Int] = [:]
        for f in 0..<faceCount { componentSizes[find(f), default: 0] += 1 }
        guard componentSizes.count > 1,
              let largest = componentSizes.values.max() else { return (mesh, 0) }
        let threshold = max(50, Int(Double(largest) * 0.02))
        let smallRoots = Set(componentSizes.filter { $0.value < threshold }.keys)
        guard !smallRoots.isEmpty else { return (mesh, 0) }
        let cleaned = selecting(mesh: mesh) { f in !smallRoots.contains(find(f)) }
        // 清理后为空（理论上不会，最大域必保留）则放弃清理
        guard cleaned.faceCount > 0 else { return (mesh, 0) }
        return (cleaned, smallRoots.count)
    }

    /// 导出流水线：分类过滤 → 区域裁剪 → 碎片清理。
    /// 任一步把网格清零时返回 emptyStage 说明（调用方提示用户关对应开关），mesh 为空。
    static func processExport(mesh: MergedMesh,
                              region: BoundingBoxMM?,
                              cropToRegion: Bool,
                              filterEnvironment: Bool,
                              removeFragments: Bool)
        -> (mesh: MergedMesh, info: ExportCropInfo, emptyStage: String?) {
        var info = ExportCropInfo(
            cropped: false,
            faceCountBefore: mesh.faceCount, faceCountAfter: mesh.faceCount,
            vertexCountBefore: mesh.vertexCount, vertexCountAfter: mesh.vertexCount,
            environmentFiltered: false,
            faceCountBeforeFilter: mesh.faceCount, faceCountAfterFilter: mesh.faceCount,
            fragmentsCleaned: false, removedFragmentCount: 0,
            faceCountBeforeCleanup: mesh.faceCount, faceCountAfterCleanup: mesh.faceCount)
        var current = mesh
        if filterEnvironment, !current.isEmpty {
            let filtered = Self.filterEnvironment(mesh: current)
            info.environmentFiltered = filtered.faceCount != current.faceCount
            info.faceCountAfterFilter = filtered.faceCount
            guard filtered.faceCount > 0 else {
                return (MergedMesh(), info, "过滤环境面后没有剩余网格（扫到的可能全是墙面/桌面），请关闭「过滤环境面」后重试")
            }
            current = filtered
        }
        if cropToRegion, let region = region, !current.isEmpty {
            let croppedMesh = crop(mesh: current, region: region)
            info.cropped = true
            info.faceCountBefore = current.faceCount
            info.vertexCountBefore = current.vertexCount
            info.faceCountAfter = croppedMesh.faceCount
            info.vertexCountAfter = croppedMesh.vertexCount
            guard croppedMesh.faceCount > 0 else {
                return (MergedMesh(), info, "区域框内没有网格，请调整区域或关闭「仅导出区域内」")
            }
            current = croppedMesh
        }
        if removeFragments, !current.isEmpty {
            info.faceCountBeforeCleanup = current.faceCount
            let result = Self.removeFragments(mesh: current)
            info.fragmentsCleaned = result.removedCount > 0
            info.removedFragmentCount = result.removedCount
            info.faceCountAfterCleanup = result.mesh.faceCount
            current = result.mesh
        }
        return (current, info, nil)
    }

    // MARK: STL 二进制（单位：毫米）
    static func stlData(mesh: MergedMesh) -> Data {
        var data = Data()
        var header = [UInt8](repeating: 0, count: 80)
        let title = Array("LidarMeasure STL, units: mm".utf8)
        for i in 0..<min(title.count, 80) { header[i] = title[i] }
        data.append(contentsOf: header)
        appendUInt32LE(&data, UInt32(mesh.faceCount))
        for f in 0..<mesh.faceCount {
            let a = mesh.vertex(at: Int(mesh.indices[f * 3])) * 1000
            let b = mesh.vertex(at: Int(mesh.indices[f * 3 + 1])) * 1000
            let c = mesh.vertex(at: Int(mesh.indices[f * 3 + 2])) * 1000
            var n = simd_cross(b - a, c - a)
            let len = simd_length(n)
            n = len > 0 ? n / len : SIMD3<Float>(0, 0, 0)
            for v in [n, a, b, c] {
                appendFloatLE(&data, v.x); appendFloatLE(&data, v.y); appendFloatLE(&data, v.z)
            }
            appendUInt16LE(&data, 0)
        }
        return data
    }

    // MARK: OBJ（单位：毫米）
    static func objData(mesh: MergedMesh) -> Data {
        var s = "# LidarMeasure OBJ, units: mm\n"
        for i in 0..<mesh.vertexCount {
            let v = mesh.vertex(at: i) * 1000
            s += String(format: "v %.3f %.3f %.3f\n", v.x, v.y, v.z)
        }
        for f in 0..<mesh.faceCount {
            s += "f \(mesh.indices[f*3]+1) \(mesh.indices[f*3+1]+1) \(mesh.indices[f*3+2]+1)\n"
        }
        return Data(s.utf8)
    }

    // MARK: PLY 二进制小端（单位：毫米）
    static func plyData(mesh: MergedMesh) -> Data {
        var header = "ply\nformat binary_little_endian 1.0\ncomment LidarMeasure, units: mm\n"
        header += "element vertex \(mesh.vertexCount)\nproperty float x\nproperty float y\nproperty float z\n"
        header += "element face \(mesh.faceCount)\nproperty list uchar int vertex_indices\nend_header\n"
        var data = Data(header.utf8)
        for i in 0..<mesh.vertexCount {
            let v = mesh.vertex(at: i) * 1000
            appendFloatLE(&data, v.x); appendFloatLE(&data, v.y); appendFloatLE(&data, v.z)
        }
        for f in 0..<mesh.faceCount {
            data.append(UInt8(3))
            appendInt32LE(&data, Int32(mesh.indices[f * 3]))
            appendInt32LE(&data, Int32(mesh.indices[f * 3 + 1]))
            appendInt32LE(&data, Int32(mesh.indices[f * 3 + 2]))
        }
        return data
    }

    // MARK: measurements.json
    static func measurementsJSON(meta: ScanSessionMeta, crop: ExportCropInfo = ExportCropInfo()) -> Data {
        struct BBox: Codable {
            var minMM: [Double]; var maxMM: [Double]; var sizeMM: [Double]; var isRegion: Bool
        }
        struct Payload: Codable {
            var app: String
            var sessionName: String
            var createdAt: String
            var exportedAt: String
            var deviceModel: String
            var units: String
            var vertexCount: Int
            var faceCount: Int
            var photoCount: Int
            var boundingBox: BBox?
            var regionBoundingBox: BBox?
            var measurements: [Measurement]
            var calibrations: [Calibration]
            var cropped: Bool
            var faceCountBeforeCrop: Int
            var faceCountAfterCrop: Int
            var vertexCountBeforeCrop: Int
            var vertexCountAfterCrop: Int
            var environmentFiltered: Bool
            var faceCountBeforeFilter: Int
            var faceCountAfterFilter: Int
            var fragmentsCleaned: Bool
            var removedFragmentCount: Int
            var faceCountBeforeCleanup: Int
            var faceCountAfterCleanup: Int
            var note: String
        }
        func box(_ b: BoundingBoxMM?) -> BBox? {
            guard let b = b else { return nil }
            return BBox(minMM: [b.minX, b.minY, b.minZ],
                        maxMM: [b.maxX, b.maxY, b.maxZ],
                        sizeMM: [b.sizeX, b.sizeY, b.sizeZ],
                        isRegion: b.isRegion)
        }
        let fmt = ISO8601DateFormatter()
        let payload = Payload(
            app: "LidarMeasure 量尺扫描",
            sessionName: meta.name,
            createdAt: fmt.string(from: meta.createdAt),
            exportedAt: fmt.string(from: Date()),
            deviceModel: meta.deviceModel,
            units: "mm (mesh files), m (measurement points)",
            vertexCount: meta.vertexCount,
            faceCount: meta.faceCount,
            photoCount: meta.photoCount,
            boundingBox: box(meta.boundingBox),
            regionBoundingBox: box(meta.regionBoundingBox),
            measurements: meta.measurements,
            calibrations: meta.calibrations,
            cropped: crop.cropped,
            faceCountBeforeCrop: crop.faceCountBefore,
            faceCountAfterCrop: crop.faceCountAfter,
            vertexCountBeforeCrop: crop.vertexCountBefore,
            vertexCountAfterCrop: crop.vertexCountAfter,
            environmentFiltered: crop.environmentFiltered,
            faceCountBeforeFilter: crop.faceCountBeforeFilter,
            faceCountAfterFilter: crop.faceCountAfterFilter,
            fragmentsCleaned: crop.fragmentsCleaned,
            removedFragmentCount: crop.removedFragmentCount,
            faceCountBeforeCleanup: crop.faceCountBeforeCleanup,
            faceCountAfterCleanup: crop.faceCountAfterCleanup,
            note: "LiDAR mesh accuracy approx +/-10mm. Verify critical dimensions with calipers."
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        return (try? enc.encode(payload)) ?? Data("{}".utf8)
    }

    // MARK: 小端写入辅助
    static func appendUInt16LE(_ d: inout Data, _ v: UInt16) {
        var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
    }
    static func appendUInt32LE(_ d: inout Data, _ v: UInt32) {
        var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
    }
    static func appendInt32LE(_ d: inout Data, _ v: Int32) {
        var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
    }
    static func appendFloatLE(_ d: inout Data, _ v: Float) {
        appendUInt32LE(&d, v.bitPattern)
    }
}

// MARK: - ZIP 打包（store 无压缩，够用且可靠）

enum ZipWriter {
    static func zip(files: [(name: String, data: Data)]) -> Data {
        var out = Data()
        var central = Data()
        for file in files {
            let nameBytes = Array(file.name.utf8)
            let crc = crc32(file.data)
            let size = UInt32(file.data.count)
            let offset = UInt32(out.count)
            // local file header
            MeshExporter.appendUInt32LE(&out, 0x04034b50)
            MeshExporter.appendUInt16LE(&out, 20)      // version needed
            MeshExporter.appendUInt16LE(&out, 0x0800)  // UTF-8 flag
            MeshExporter.appendUInt16LE(&out, 0)       // store
            MeshExporter.appendUInt16LE(&out, 0)       // time
            MeshExporter.appendUInt16LE(&out, 0x21)    // date 1980-01-01
            MeshExporter.appendUInt32LE(&out, crc)
            MeshExporter.appendUInt32LE(&out, size)
            MeshExporter.appendUInt32LE(&out, size)
            MeshExporter.appendUInt16LE(&out, UInt16(nameBytes.count))
            MeshExporter.appendUInt16LE(&out, 0)
            out.append(contentsOf: nameBytes)
            out.append(file.data)
            // central directory entry
            MeshExporter.appendUInt32LE(&central, 0x02014b50)
            MeshExporter.appendUInt16LE(&central, 20)
            MeshExporter.appendUInt16LE(&central, 20)
            MeshExporter.appendUInt16LE(&central, 0x0800)
            MeshExporter.appendUInt16LE(&central, 0)
            MeshExporter.appendUInt16LE(&central, 0)
            MeshExporter.appendUInt16LE(&central, 0x21)
            MeshExporter.appendUInt32LE(&central, crc)
            MeshExporter.appendUInt32LE(&central, size)
            MeshExporter.appendUInt32LE(&central, size)
            MeshExporter.appendUInt16LE(&central, UInt16(nameBytes.count))
            MeshExporter.appendUInt16LE(&central, 0) // extra
            MeshExporter.appendUInt16LE(&central, 0) // comment
            MeshExporter.appendUInt16LE(&central, 0) // disk
            MeshExporter.appendUInt16LE(&central, 0) // internal attrs
            MeshExporter.appendUInt32LE(&central, 0) // external attrs
            MeshExporter.appendUInt32LE(&central, offset)
            central.append(contentsOf: nameBytes)
        }
        let centralOffset = UInt32(out.count)
        out.append(central)
        MeshExporter.appendUInt32LE(&out, 0x06054b50)
        MeshExporter.appendUInt16LE(&out, 0)
        MeshExporter.appendUInt16LE(&out, 0)
        MeshExporter.appendUInt16LE(&out, UInt16(files.count))
        MeshExporter.appendUInt16LE(&out, UInt16(files.count))
        MeshExporter.appendUInt32LE(&out, UInt32(central.count))
        MeshExporter.appendUInt32LE(&out, centralOffset)
        MeshExporter.appendUInt16LE(&out, 0)
        return out
    }

    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1) }
        return c
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFFFFFF
    }
}
