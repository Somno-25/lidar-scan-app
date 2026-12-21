import Foundation
import simd

/// 导出裁剪信息，写入 measurements.json
struct ExportCropInfo {
    var cropped: Bool = false
    var faceCountBefore: Int = 0
    var faceCountAfter: Int = 0
    var vertexCountBefore: Int = 0
    var vertexCountAfter: Int = 0
}

enum MeshExporter {

    /// 按区域包围盒（毫米）裁剪：三角形质心在框内才保留，并重映射顶点索引
    static func crop(mesh: MergedMesh, region: BoundingBoxMM) -> MergedMesh {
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
        for f in 0..<mesh.faceCount {
            let ia = mesh.indices[f * 3], ib = mesh.indices[f * 3 + 1], ic = mesh.indices[f * 3 + 2]
            let a = mesh.vertex(at: Int(ia)), b = mesh.vertex(at: Int(ib)), c = mesh.vertex(at: Int(ic))
            let centroidMM = (a + b + c) / 3 * 1000
            let inside = Double(centroidMM.x) >= region.minX && Double(centroidMM.x) <= region.maxX
                && Double(centroidMM.y) >= region.minY && Double(centroidMM.y) <= region.maxY
                && Double(centroidMM.z) >= region.minZ && Double(centroidMM.z) <= region.maxZ
            guard inside else { continue }
            out.indices.append(contentsOf: [mappedIndex(ia), mappedIndex(ib), mappedIndex(ic)])
        }
        return out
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
