import Foundation
import UIKit

/// 本地会话存储：Documents/Sessions/<uuid>/{meta.json, mesh.json, photos/*.jpg}
enum SessionManager {
    static var rootDir: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        let dir = docs.appendingPathComponent("Sessions", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func sessionDir(_ id: UUID) -> URL {
        rootDir.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    static func save(meta: ScanSessionMeta, mesh: MergedMesh, photos: [UIImage]) {
        let dir = sessionDir(meta.id)
        let photoDir = dir.appendingPathComponent("photos", isDirectory: true)
        try? FileManager.default.createDirectory(at: photoDir, withIntermediateDirectories: true)

        var m = meta
        m.vertexCount = mesh.vertexCount
        m.faceCount = mesh.faceCount
        m.photoCount = photos.count

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(m) {
            try? data.write(to: dir.appendingPathComponent("meta.json"))
        }
        // 网格以 chunk 形式存 JSON（顶点 Float 数组 + 索引），量级可接受
        let chunk = MeshChunk(vertices: mesh.vertices, indices: mesh.indices)
        if let data = try? JSONEncoder().encode(chunk) {
            try? data.write(to: dir.appendingPathComponent("mesh.json"))
        }
        // 照片：先清旧再写
        if let old = try? FileManager.default.contentsOfDirectory(at: photoDir, includingPropertiesForKeys: nil) {
            for f in old { try? FileManager.default.removeItem(at: f) }
        }
        for (i, img) in photos.enumerated() {
            if let jpg = img.jpegData(compressionQuality: 0.85) {
                try? jpg.write(to: photoDir.appendingPathComponent(String(format: "photo-%02d.jpg", i + 1)))
            }
        }
    }

    static func list() -> [ScanSessionMeta] {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        var result: [ScanSessionMeta] = []
        let dirs = (try? FileManager.default.contentsOfDirectory(at: rootDir, includingPropertiesForKeys: nil)) ?? []
        for dir in dirs {
            let metaURL = dir.appendingPathComponent("meta.json")
            if let data = try? Data(contentsOf: metaURL),
               let meta = try? dec.decode(ScanSessionMeta.self, from: data) {
                result.append(meta)
            }
        }
        return result.sorted { $0.createdAt > $1.createdAt }
    }

    static func loadMesh(id: UUID) -> MergedMesh {
        let url = sessionDir(id).appendingPathComponent("mesh.json")
        guard let data = try? Data(contentsOf: url),
              let chunk = try? JSONDecoder().decode(MeshChunk.self, from: data) else {
            return MergedMesh()
        }
        return MergedMesh(vertices: chunk.vertices, indices: chunk.indices)
    }

    static func loadPhotos(id: UUID) -> [UIImage] {
        let dir = sessionDir(id).appendingPathComponent("photos", isDirectory: true)
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        return files.compactMap { UIImage(contentsOfFile: $0.path) }
    }

    static func delete(id: UUID) {
        try? FileManager.default.removeItem(at: sessionDir(id))
    }

    /// 生成导出 ZIP（mesh 三格式 + measurements.json + 照片），返回临时文件 URL
    /// cropToRegion 为 true 且 meta 带区域包围盒时，只导出区域框内的三角形；
    /// 裁剪后为空返回 nil（调用方负责提示用户），不生成空文件。
    static func makeExportZip(meta: ScanSessionMeta, mesh: MergedMesh, photos: [UIImage],
                              cropToRegion: Bool = true) -> URL? {
        var exportMesh = mesh
        var crop = ExportCropInfo(cropped: false,
                                  faceCountBefore: mesh.faceCount,
                                  faceCountAfter: mesh.faceCount,
                                  vertexCountBefore: mesh.vertexCount,
                                  vertexCountAfter: mesh.vertexCount)
        if cropToRegion, let region = meta.regionBoundingBox, !mesh.isEmpty {
            let croppedMesh = MeshExporter.crop(mesh: mesh, region: region)
            guard croppedMesh.faceCount > 0 else { return nil }
            exportMesh = croppedMesh
            crop.cropped = true
            crop.faceCountAfter = croppedMesh.faceCount
            crop.vertexCountAfter = croppedMesh.vertexCount
        }
        var m = meta
        m.vertexCount = exportMesh.vertexCount
        m.faceCount = exportMesh.faceCount
        m.photoCount = photos.count
        var files: [(name: String, data: Data)] = [
            ("mesh.stl", MeshExporter.stlData(mesh: exportMesh)),
            ("mesh.obj", MeshExporter.objData(mesh: exportMesh)),
            ("mesh.ply", MeshExporter.plyData(mesh: exportMesh)),
            ("measurements.json", MeshExporter.measurementsJSON(meta: m, crop: crop))
        ]
        for (i, img) in photos.enumerated() {
            if let jpg = img.jpegData(compressionQuality: 0.9) {
                files.append((String(format: "photos/photo-%02d.jpg", i + 1), jpg))
            }
        }
        let zip = ZipWriter.zip(files: files)
        let safeName = meta.name.replacingOccurrences(of: "/", with: "-")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(safeName)-export.zip")
        do {
            try zip.write(to: url)
            return url
        } catch {
            return nil
        }
    }
}
