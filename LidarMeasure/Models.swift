import Foundation
import simd

// MARK: - 网格数据（世界坐标，单位：米）

struct MeshChunk: Codable {
    var vertices: [Float]   // x,y,z,x,y,z...
    var indices: [UInt32]   // 三角形索引
    /// 每面分类（ARMeshClassification rawValue：0 none,1 wall,2 floor,3 ceiling,
    /// 4 table,5 seat,6 window,7 door）；无分类时为空数组
    var classifications: [UInt8] = []

    enum CodingKeys: String, CodingKey { case vertices, indices, classifications }

    init(vertices: [Float], indices: [UInt32], classifications: [UInt8] = []) {
        self.vertices = vertices
        self.indices = indices
        self.classifications = classifications
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        vertices = try c.decode([Float].self, forKey: .vertices)
        indices = try c.decode([UInt32].self, forKey: .indices)
        // 旧版会话文件没有此字段，缺省为空（导出时全保留）
        classifications = try c.decodeIfPresent([UInt8].self, forKey: .classifications) ?? []
    }

    var vertexCount: Int { vertices.count / 3 }
    var faceCount: Int { indices.count / 3 }

    func vertex(at i: Int) -> SIMD3<Float> {
        guard i >= 0, i * 3 + 2 < vertices.count else { return .zero }
        return SIMD3<Float>(vertices[i * 3], vertices[i * 3 + 1], vertices[i * 3 + 2])
    }
}

struct MergedMesh {
    var vertices: [Float] = []
    var indices: [UInt32] = []
    /// 每面分类，与 indices 的三角形一一对应；为空表示无分类数据
    var faceClassifications: [UInt8] = []
    var vertexCount: Int { vertices.count / 3 }
    var faceCount: Int { indices.count / 3 }
    var isEmpty: Bool { vertices.isEmpty }

    func vertex(at i: Int) -> SIMD3<Float> {
        guard i >= 0, i * 3 + 2 < vertices.count else { return .zero }
        return SIMD3<Float>(vertices[i * 3], vertices[i * 3 + 1], vertices[i * 3 + 2])
    }
}

// MARK: - 包围盒（单位：毫米）

struct BoundingBoxMM: Codable {
    var minX: Double; var minY: Double; var minZ: Double
    var maxX: Double; var maxY: Double; var maxZ: Double
    var sizeX: Double { maxX - minX }
    var sizeY: Double { maxY - minY }
    var sizeZ: Double { maxZ - minZ }
    var isRegion: Bool = false
}

// MARK: - 测量记录

struct Measurement: Codable, Identifiable {
    var id: UUID = UUID()
    var name: String
    var pointA: [Double]  // 米，世界坐标
    var pointB: [Double]
    var distanceMM: Double
    var createdAt: Date = Date()
}

// MARK: - 标定校验

struct Calibration: Codable, Identifiable {
    var id: UUID = UUID()
    var measurementName: String
    var knownMM: Double      // 卡尺实测
    var measuredMM: Double   // App 测距
    var errorPercent: Double // (measured-known)/known*100
    var createdAt: Date = Date()
}

// MARK: - 会话

struct ScanSessionMeta: Codable, Identifiable {
    var id: UUID = UUID()
    var name: String
    var createdAt: Date = Date()
    var deviceModel: String
    var vertexCount: Int = 0
    var faceCount: Int = 0
    var photoCount: Int = 0
    var measurements: [Measurement] = []
    var calibrations: [Calibration] = []
    var boundingBox: BoundingBoxMM? = nil
    var regionBoundingBox: BoundingBoxMM? = nil
}

enum DeviceInfo {
    static var modelIdentifier: String {
        var sysinfo = utsname()
        uname(&sysinfo)
        let mirror = Mirror(reflecting: sysinfo.machine)
        var identifier = ""
        for child in mirror.children {
            if let value = child.value as? Int8, value != 0 {
                identifier.append(Character(UnicodeScalar(UInt8(value))))
            }
        }
        return identifier.isEmpty ? "iPhone" : identifier
    }
}
