import Foundation
import ARKit
import SceneKit
import UIKit
import simd

enum ScanState {
    case idle      // 未开始
    case scanning  // 扫描中
    case paused    // 已暂停
}

/// 扫描引导：相机相对物体中心的 8 个方位扇区（0=开始扫描时的正前方，顺时针为右）
enum GuidanceSector: Int, CaseIterable {
    case front = 0, frontRight, right, backRight, back, backLeft, left, frontLeft
    var label: String {
        switch self {
        case .front: return "前"
        case .frontRight: return "右前"
        case .right: return "右"
        case .backRight: return "右后"
        case .back: return "后"
        case .backLeft: return "左后"
        case .left: return "左"
        case .frontLeft: return "左前"
        }
    }
}

/// 俯仰三档：相机在物体上方俯拍 / 平视 / 下方仰拍
enum GuidanceElevation: Int, CaseIterable {
    case top = 0, level, low
    var label: String {
        switch self {
        case .top: return "俯拍"
        case .level: return "平视"
        case .low: return "仰拍"
        }
    }
}

final class ScanViewModel: NSObject, ObservableObject, ARSessionDelegate, ARSCNViewDelegate {

    @Published var state: ScanState = .idle
    @Published var vertexCount: Int = 0
    @Published var faceCount: Int = 0
    @Published var planeCount: Int = 0
    @Published var trackingMessage: String = "点「开始扫描」对准物体缓慢绕行"
    @Published var lidarSupported: Bool = true

    @Published var meta: ScanSessionMeta
    @Published var photos: [UIImage] = []
    @Published var pendingPoint: SIMD3<Float>? = nil   // 测距第一个点
    @Published var lastDistanceMM: Double? = nil
    @Published var boundingBox: BoundingBoxMM? = nil
    @Published var regionBoundingBox: BoundingBoxMM? = nil
    @Published var showPlanes: Bool = true
    /// 导出时仅保留区域框内网格（区域框存在时生效）
    @Published var exportRegionOnly: Bool = true
    /// 导出时过滤环境面（墙/地/天花板/桌/椅/窗/门，靠 meshWithClassification）
    @Published var exportFilterEnvironment: Bool = true
    /// 导出时清理孤立小碎片连通域
    @Published var exportRemoveFragments: Bool = true

    // 扫描引导（frame 回调计算，主线程发布）
    @Published var coveredSectors: Set<Int> = []
    @Published var coveredElevations: Set<Int> = []
    @Published var currentSector: Int? = nil
    @Published var guidanceMessage: String = ""
    @Published var guidanceDistanceM: Double? = nil

    /// 覆盖率：8 方位 + 俯拍 + 平视共 10 项（仰拍受桌面限制不计入必需）
    var coveragePercent: Int {
        let done = coveredSectors.count
            + (coveredElevations.contains(GuidanceElevation.top.rawValue) ? 1 : 0)
            + (coveredElevations.contains(GuidanceElevation.level.rawValue) ? 1 : 0)
        return done * 10
    }
    var coverageComplete: Bool { coveragePercent >= 100 }

    weak var arView: ARSCNView?

    private var chunks: [UUID: MeshChunk] = [:]
    private var meshNodes: [UUID: SCNNode] = [:]
    private var planeNodes: [UUID: SCNNode] = [:]
    private var markerNodes: [SCNNode] = []
    private var lastNodeUpdate: [UUID: Date] = [:]
    private var lastStatsUpdate = Date.distantPast

    // 引导内部状态：frame 回调在非主线程，统一用锁保护；中心点由主线程刷新后写入
    private let guidanceLock = NSLock()
    private var guidanceActive = false
    private var guideCenter: SIMD3<Float>? = nil
    private var referenceAzimuth: Float? = nil
    private var coveredSectorSet: Set<Int> = []
    private var coveredElevationSet: Set<Int> = []
    private var lastGuidanceTime: TimeInterval = 0
    private var lastCameraPosition: SIMD3<Float>? = nil
    private var lastCameraTime: TimeInterval = 0
    private var smoothedSpeed: Float = 0

    override init() {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmm"
        meta = ScanSessionMeta(name: "扫描-\(fmt.string(from: Date()))",
                               deviceModel: DeviceInfo.modelIdentifier)
        super.init()
        lidarSupported = ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification)
            || ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
    }

    // MARK: - 会话控制

    private func makeConfiguration() -> ARWorldTrackingConfiguration {
        let config = ARWorldTrackingConfiguration()
        config.planeDetection = [.horizontal, .vertical]
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
            config.sceneReconstruction = .meshWithClassification
        } else if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            config.sceneReconstruction = .mesh
        }
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
            config.frameSemantics.insert(.smoothedSceneDepth)
        }
        config.environmentTexturing = .none
        return config
    }

    /// 仅预览（无网格重建）：进界面即启动，避免黑屏；开始扫描时再切全功能配置
    func startPreview() {
        guard state == .idle, let view = arView else { return }
        let config = ARWorldTrackingConfiguration()
        config.planeDetection = [.horizontal, .vertical]
        config.environmentTexturing = .none
        view.session.run(config, options: [.resetTracking, .removeExistingAnchors])
    }

    func startNewScan() {
        clearData()
        meta = ScanSessionMeta(name: meta.name, deviceModel: DeviceInfo.modelIdentifier)
        arView?.session.run(makeConfiguration(), options: [.resetTracking, .removeExistingAnchors])
        state = .scanning
        setGuidanceActive(true)
        trackingMessage = "缓慢绕物体移动，保持 0.3–1.5 米距离"
    }

    func pauseScan() {
        arView?.session.pause()
        state = .paused
        setGuidanceActive(false)
        trackingMessage = "已暂停，可测距/拍照/导出，或继续扫描"
        refreshStats(force: true)
        updateBoundingBox()
    }

    func resumeScan() {
        arView?.session.run(makeConfiguration(), options: [])
        state = .scanning
        setGuidanceActive(true)
        trackingMessage = "继续扫描中"
    }

    /// 进入 Object Capture 精细模式前暂停 LiDAR ARSession，避免相机冲突
    func pauseForObjectCapture() {
        if state == .scanning { pauseScan() }
        arView?.session.pause()
        setGuidanceActive(false)
    }

    /// 从精细模式回来：idle 时恢复相机预览
    func resumeAfterObjectCapture() {
        if state == .idle { startPreview() }
    }

    func clearAll() {
        clearData()
        state = .idle
        trackingMessage = "已清空，点「开始扫描」重新开始"
        startPreview()
    }

    private func clearData() {
        chunks.removeAll()
        for (_, n) in meshNodes { n.removeFromParentNode() }
        meshNodes.removeAll()
        for (_, n) in planeNodes { n.removeFromParentNode() }
        planeNodes.removeAll()
        clearMarkers()
        photos = []
        pendingPoint = nil
        lastDistanceMM = nil
        boundingBox = nil
        regionBoundingBox = nil
        vertexCount = 0; faceCount = 0; planeCount = 0
        meta.measurements = []
        meta.calibrations = []
        meta.boundingBox = nil
        meta.regionBoundingBox = nil
        resetGuidance()
    }

    private func setGuidanceActive(_ active: Bool) {
        guidanceLock.lock()
        guidanceActive = active
        if !active { smoothedSpeed = 0; lastCameraPosition = nil }
        guidanceLock.unlock()
    }

    private func resetGuidance() {
        guidanceLock.lock()
        guidanceActive = false
        guideCenter = nil
        referenceAzimuth = nil
        coveredSectorSet = []
        coveredElevationSet = []
        lastCameraPosition = nil
        smoothedSpeed = 0
        guidanceLock.unlock()
        coveredSectors = []
        coveredElevations = []
        currentSector = nil
        guidanceMessage = ""
        guidanceDistanceM = nil
    }

    /// 主线程调用：刷新引导中心（区域框中心优先，其次网格采样质心）
    private func refreshGuideCenter() {
        var center: SIMD3<Float>? = nil
        if let box = regionBoundingBox {
            center = SIMD3<Float>(Float((box.minX + box.maxX) / 2000),
                                  Float((box.minY + box.maxY) / 2000),
                                  Float((box.minZ + box.maxZ) / 2000))
        } else if !chunks.isEmpty {
            var sum = SIMD3<Float>.zero
            var sampled = 0
            for (_, chunk) in chunks {
                let stride = max(1, chunk.vertexCount / 500)
                var i = 0
                while i < chunk.vertexCount {
                    sum += chunk.vertex(at: i)
                    sampled += 1
                    i += stride
                }
            }
            if sampled > 0 { center = sum / Float(sampled) }
        }
        guidanceLock.lock()
        guideCenter = center
        guidanceLock.unlock()
    }

    func loadSession(_ saved: ScanSessionMeta) {
        arView?.session.pause()
        setGuidanceActive(false)
        clearData()
        meta = saved
        let mesh = SessionManager.loadMesh(id: saved.id)
        if !mesh.isEmpty {
            chunks[UUID()] = MeshChunk(vertices: mesh.vertices, indices: mesh.indices,
                                       classifications: mesh.faceClassifications)
        }
        photos = SessionManager.loadPhotos(id: saved.id)
        boundingBox = saved.boundingBox
        regionBoundingBox = saved.regionBoundingBox
        state = .paused
        trackingMessage = "已载入保存的会话（网格仅供导出/查看，不再叠加 AR）"
        refreshStats(force: true)
    }

    // MARK: - 网格合并与统计

    func mergedMesh() -> MergedMesh {
        var out = MergedMesh()
        for (_, chunk) in chunks {
            let base = UInt32(out.vertexCount)
            out.vertices.append(contentsOf: chunk.vertices)
            out.indices.append(contentsOf: chunk.indices.map { $0 + base })
            if chunk.classifications.count == chunk.faceCount {
                out.faceClassifications.append(contentsOf: chunk.classifications)
            } else {
                out.faceClassifications.append(
                    contentsOf: [UInt8](repeating: 0, count: chunk.faceCount))
            }
        }
        return out
    }

    private func refreshStats(force: Bool = false) {
        let now = Date()
        if !force && now.timeIntervalSince(lastStatsUpdate) < 0.5 { return }
        lastStatsUpdate = now
        var v = 0, f = 0
        for (_, c) in chunks { v += c.vertexCount; f += c.faceCount }
        vertexCount = v
        faceCount = f
        planeCount = planeNodes.count
        refreshGuideCenter()
    }

    // MARK: - 包围盒

    func updateBoundingBox() {
        let mesh = mergedMesh()
        boundingBox = Self.boundingBox(of: mesh, region: nil)
        meta.boundingBox = boundingBox
    }

    /// region: 各轴 0...1 比例范围（相对整体包围盒），手动选区域
    func updateRegionBoundingBox(xRange: ClosedRange<Double>,
                                 yRange: ClosedRange<Double>,
                                 zRange: ClosedRange<Double>) {
        let mesh = mergedMesh()
        guard let full = Self.boundingBox(of: mesh, region: nil) else { return }
        let region = (
            minX: full.minX + xRange.lowerBound * full.sizeX,
            maxX: full.minX + xRange.upperBound * full.sizeX,
            minY: full.minY + yRange.lowerBound * full.sizeY,
            maxY: full.minY + yRange.upperBound * full.sizeY,
            minZ: full.minZ + zRange.lowerBound * full.sizeZ,
            maxZ: full.minZ + zRange.upperBound * full.sizeZ
        )
        var box = Self.boundingBox(of: mesh, region: region)
        box?.isRegion = true
        regionBoundingBox = box
        meta.regionBoundingBox = box
        refreshGuideCenter()
    }

    static func boundingBox(of mesh: MergedMesh,
                            region: (minX: Double, maxX: Double, minY: Double, maxY: Double, minZ: Double, maxZ: Double)?)
        -> BoundingBoxMM? {
        guard !mesh.isEmpty else { return nil }
        var minV = SIMD3<Double>(Double.greatestFiniteMagnitude, Double.greatestFiniteMagnitude, Double.greatestFiniteMagnitude)
        var maxV = SIMD3<Double>(-Double.greatestFiniteMagnitude, -Double.greatestFiniteMagnitude, -Double.greatestFiniteMagnitude)
        var found = false
        for i in 0..<mesh.vertexCount {
            let v = mesh.vertex(at: i)
            let p = SIMD3<Double>(Double(v.x) * 1000, Double(v.y) * 1000, Double(v.z) * 1000)
            if let r = region {
                if p.x < r.minX || p.x > r.maxX || p.y < r.minY || p.y > r.maxY || p.z < r.minZ || p.z > r.maxZ {
                    continue
                }
            }
            found = true
            minV = simd_min(minV, p)
            maxV = simd_max(maxV, p)
        }
        guard found else { return nil }
        return BoundingBoxMM(minX: minV.x, minY: minV.y, minZ: minV.z,
                             maxX: maxV.x, maxY: maxV.y, maxZ: maxV.z)
    }

    // MARK: - 测距

    /// 在屏幕点处拾取世界坐标：优先网格命中，其次平面/特征点射线
    func pickPoint(at screenPoint: CGPoint) -> SIMD3<Float>? {
        guard let view = arView else { return nil }
        // 1) SceneKit 网格命中
        let hits = view.hitTest(screenPoint, options: [
            SCNHitTestOption.searchMode: NSNumber(value: SCNHitTestSearchMode.all.rawValue),
            SCNHitTestOption.ignoreHiddenNodes: true
        ])
        for hit in hits {
            // 只认网格节点（名字以 mesh- 开头）
            var node: SCNNode? = hit.node
            var isMesh = false
            while let n = node {
                if let name = n.name, name.hasPrefix("mesh-") { isMesh = true; break }
                node = n.parent
            }
            if isMesh {
                let w = hit.worldCoordinates
                return SIMD3<Float>(w.x, w.y, w.z)
            }
        }
        // 2) ARKit 射线：平面几何 / 估计平面
        if let query = view.raycastQuery(from: screenPoint, allowing: .existingPlaneGeometry, alignment: .any),
           let result = view.session.raycast(query).first {
            let t = result.worldTransform.columns.3
            return SIMD3<Float>(t.x, t.y, t.z)
        }
        if let query = view.raycastQuery(from: screenPoint, allowing: .estimatedPlane, alignment: .any),
           let result = view.session.raycast(query).first {
            let t = result.worldTransform.columns.3
            return SIMD3<Float>(t.x, t.y, t.z)
        }
        return nil
    }

    /// 点选测距：第一次记起点，第二次算距离并返回（由 UI 命名保存）
    func tapForMeasurement(at screenPoint: CGPoint) -> (a: SIMD3<Float>, b: SIMD3<Float>, mm: Double)? {
        guard let p = pickPoint(at: screenPoint) else {
            trackingMessage = "没拾取到表面，请对准已扫网格再点"
            return nil
        }
        addMarker(at: p)
        if let a = pendingPoint {
            let mm = Double(simd_distance(a, p)) * 1000
            lastDistanceMM = mm
            pendingPoint = nil
            trackingMessage = String(format: "距离 %.1f mm，可命名保存", mm)
            return (a, p, mm)
        } else {
            pendingPoint = p
            lastDistanceMM = nil
            trackingMessage = "已选起点，再点第二个点"
            return nil
        }
    }

    func saveMeasurement(name: String, a: SIMD3<Float>, b: SIMD3<Float>, mm: Double) {
        let m = Measurement(name: name.isEmpty ? "测量\(meta.measurements.count + 1)" : name,
                            pointA: [Double(a.x), Double(a.y), Double(a.z)],
                            pointB: [Double(b.x), Double(b.y), Double(b.z)],
                            distanceMM: mm)
        meta.measurements.append(m)
    }

    func addCalibration(measurement: Measurement, knownMM: Double) {
        guard knownMM > 0 else { return }
        let err = (measurement.distanceMM - knownMM) / knownMM * 100
        meta.calibrations.append(Calibration(measurementName: measurement.name,
                                             knownMM: knownMM,
                                             measuredMM: measurement.distanceMM,
                                             errorPercent: err))
    }

    private func addMarker(at p: SIMD3<Float>) {
        let sphere = SCNSphere(radius: 0.006)
        sphere.firstMaterial?.diffuse.contents = UIColor.systemYellow
        sphere.firstMaterial?.lightingModel = .constant
        let node = SCNNode(geometry: sphere)
        node.position = SCNVector3(p.x, p.y, p.z)
        node.name = "marker"
        arView?.scene.rootNode.addChildNode(node)
        markerNodes.append(node)
    }

    func clearMarkers() {
        for n in markerNodes { n.removeFromParentNode() }
        markerNodes.removeAll()
        pendingPoint = nil
    }

    // MARK: - 拍照

    func capturePhoto() {
        guard let view = arView, view.session.currentFrame != nil else {
            trackingMessage = "相机尚未就绪，稍等再拍照"
            return
        }
        let img = view.snapshot()
        photos.append(img)
        trackingMessage = "已拍第 \(photos.count) 张照片（随导出打包）"
    }

    // MARK: - 保存 / 导出

    var hasExportableData: Bool {
        vertexCount > 0 || !photos.isEmpty || !meta.measurements.isEmpty
    }

    func saveSession() {
        guard hasExportableData else {
            trackingMessage = "暂无数据，先扫描或测距再保存"
            return
        }
        updateBoundingBox()
        SessionManager.save(meta: meta, mesh: mergedMesh(), photos: photos)
        trackingMessage = "会话已保存到本地"
    }

    func exportZipURL() -> URL? {
        guard hasExportableData else {
            trackingMessage = "暂无数据，先扫描或测距再导出"
            return nil
        }
        updateBoundingBox()
        meta.boundingBox = boundingBox
        meta.regionBoundingBox = regionBoundingBox
        let mesh = mergedMesh()
        let processed = MeshExporter.processExport(
            mesh: mesh, region: regionBoundingBox,
            cropToRegion: exportRegionOnly,
            filterEnvironment: exportFilterEnvironment,
            removeFragments: exportRemoveFragments)
        if let stage = processed.emptyStage {
            trackingMessage = "导出失败：\(stage)"
            return nil
        }
        guard let url = SessionManager.makeExportZip(
            meta: meta, mesh: mesh, photos: photos,
            cropToRegion: exportRegionOnly,
            filterEnvironment: exportFilterEnvironment,
            removeFragments: exportRemoveFragments) else {
            trackingMessage = "导出失败，请检查导出开关后重试"
            return nil
        }
        var notes: [String] = []
        if processed.info.environmentFiltered { notes.append("已过滤环境面") }
        if processed.info.cropped { notes.append("仅区域框内") }
        if processed.info.fragmentsCleaned {
            notes.append("清理碎片 \(processed.info.removedFragmentCount) 处")
        }
        trackingMessage = notes.isEmpty ? "已导出" : "已导出（\(notes.joined(separator: "、"))）"
        return url
    }

    // MARK: - ARSessionDelegate（网格锚点）

    func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
        let meshes = anchors.compactMap { $0 as? ARMeshAnchor }
        guard !meshes.isEmpty else { return }
        // 网格提取在回调线程做，共享状态写入统一切主线程，避免与 UI 读/清数据竞态崩溃
        let extracted = meshes.map { ($0.identifier, Self.chunk(from: $0)) }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            for (id, chunk) in extracted { self.storeChunk(id: id, chunk: chunk) }
            self.refreshStats()
        }
    }

    func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        self.session(session, didAdd: anchors)
    }

    func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        let ids = anchors.map { $0.identifier }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            for id in ids {
                self.chunks.removeValue(forKey: id)
                self.meshNodes[id]?.removeFromParentNode()
                self.meshNodes.removeValue(forKey: id)
                self.planeNodes[id]?.removeFromParentNode()
                self.planeNodes.removeValue(forKey: id)
            }
            self.refreshStats()
        }
    }

    /// 扫描引导：约 5Hz 计算相机方位/俯仰/距离/速度，覆盖集合在锁内更新后发布到主线程
    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let now = frame.timestamp
        guidanceLock.lock()
        guard guidanceActive, now - lastGuidanceTime >= 0.2 else {
            guidanceLock.unlock()
            return
        }
        lastGuidanceTime = now

        let camTransform = frame.camera.transform
        let camPos = SIMD3<Float>(camTransform.columns.3.x,
                                  camTransform.columns.3.y,
                                  camTransform.columns.3.z)
        // 移动速度（帧间差，平滑）
        if let lastPos = lastCameraPosition, now > lastCameraTime {
            let instant = simd_distance(camPos, lastPos) / Float(now - lastCameraTime)
            smoothedSpeed = smoothedSpeed * 0.6 + instant * 0.4
        }
        lastCameraPosition = camPos
        lastCameraTime = now
        let speed = smoothedSpeed

        // 中心：已扫网格质心/区域框中心；无数据时取相机前方 0.5m
        let center: SIMD3<Float>
        let hasRealCenter: Bool
        if let c = guideCenter {
            center = c; hasRealCenter = true
        } else {
            let forward = -SIMD3<Float>(camTransform.columns.2.x,
                                        camTransform.columns.2.y,
                                        camTransform.columns.2.z)
            center = camPos + forward * 0.5
            hasRealCenter = false
        }
        let rel = camPos - center
        let distance = simd_length(rel)
        let azimuth = atan2(rel.x, rel.z)
        if referenceAzimuth == nil && hasRealCenter { referenceAzimuth = azimuth }
        let reference = referenceAzimuth ?? azimuth
        var diff = azimuth - reference
        while diff > .pi { diff -= 2 * .pi }
        while diff < -.pi { diff += 2 * .pi }
        let sectorIndex = ((Int((diff / (.pi / 4)).rounded()) % 8) + 8) % 8

        // 俯仰：相机相对中心的高度角
        let elevationAngle = distance > 0.01 ? asin(max(-1, min(1, rel.y / distance))) : 0
        let elevation: GuidanceElevation = elevationAngle > 0.44 ? .top
            : (elevationAngle < -0.26 ? .low : .level)

        if hasRealCenter && distance >= 0.15 && distance <= 2.0 {
            coveredSectorSet.insert(sectorIndex)
            coveredElevationSet.insert(elevation.rawValue)
        }
        let sectorsSnapshot = coveredSectorSet
        let elevationsSnapshot = coveredElevationSet
        guidanceLock.unlock()

        // 动态提示（优先级：太快 > 距离 > 缺失方位 > 缺俯拍 > 完整）
        let message: String
        let missing = GuidanceSector.allCases.filter { !sectorsSnapshot.contains($0.rawValue) }
        let hasTop = elevationsSnapshot.contains(GuidanceElevation.top.rawValue)
        let hasLevel = elevationsSnapshot.contains(GuidanceElevation.level.rawValue)
        if speed > 0.6 {
            message = "移动太快，放慢速度"
        } else if hasRealCenter && distance > 1.2 {
            message = "距离太远，靠近到 0.5 米左右"
        } else if hasRealCenter && distance < 0.25 {
            message = "距离太近，退后一点"
        } else if !hasRealCenter {
            message = "对准物体，缓慢开始绕行"
        } else if missing.isEmpty && hasTop && hasLevel {
            message = "覆盖完整，可以暂停了"
        } else if let nearest = missing.min(by: {
            abs(Self.sectorAngularDistance(from: sectorIndex, to: $0.rawValue))
                < abs(Self.sectorAngularDistance(from: sectorIndex, to: $1.rawValue))
        }) {
            let steps = Self.sectorAngularDistance(from: sectorIndex, to: nearest.rawValue)
            var text = steps == 0 ? "在此方位停留补扫\(nearest.label)方"
                : "\(steps > 0 ? "向右移动" : "向左移动")补扫\(nearest.label)方"
            if !hasTop { text += "，记得再俯拍顶部" }
            message = text
        } else if !hasTop {
            message = "还差顶部：抬高手机俯拍"
        } else if !hasLevel {
            message = "还差平视一圈：降低手机与物体同高"
        } else {
            message = "覆盖完整，可以暂停了"
        }

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.coveredSectors = sectorsSnapshot
            self.coveredElevations = elevationsSnapshot
            self.currentSector = sectorIndex
            self.guidanceDistanceM = hasRealCenter ? Double(distance) : nil
            self.guidanceMessage = message
        }
    }

    /// 扇区最短有向距离（步数，正=顺时针/向右）
    static func sectorAngularDistance(from: Int, to: Int) -> Int {
        var d = (to - from) % 8
        if d > 4 { d -= 8 }
        if d < -4 { d += 8 }
        return d
    }

    func session(_ session: ARSession, cameraDidChangeTrackingState camera: ARCamera) {
        DispatchQueue.main.async {
            switch camera.trackingState {
            case .normal:
                if self.state == .scanning { self.trackingMessage = "扫描中，缓慢绕行覆盖各面" }
            case .limited(let reason):
                switch reason {
                case .initializing: self.trackingMessage = "正在初始化，请缓慢移动手机"
                case .excessiveMotion: self.trackingMessage = "移动太快，请放慢"
                case .insufficientFeatures: self.trackingMessage = "特征不足，对准有纹理的表面"
                case .relocalizing: self.trackingMessage = "正在重定位…"
                @unknown default: self.trackingMessage = "追踪受限"
                }
            case .notAvailable:
                self.trackingMessage = "追踪不可用"
            }
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        DispatchQueue.main.async {
            self.trackingMessage = "AR 出错：\(error.localizedDescription)"
            self.state = .paused
        }
    }

    /// 仅在主线程调用：写入网格数据并节流更新可视化节点
    private func storeChunk(id: UUID, chunk: MeshChunk) {
        chunks[id] = chunk
        let now = Date()
        if let last = lastNodeUpdate[id], now.timeIntervalSince(last) < 0.5,
           meshNodes[id] != nil {
            return
        }
        lastNodeUpdate[id] = now
        guard let view = arView else { return }
        let geometry = Self.scnGeometry(from: chunk)
        if let node = meshNodes[id] {
            node.geometry = geometry
        } else {
            let node = SCNNode(geometry: geometry)
            node.name = "mesh-\(id.uuidString)"
            view.scene.rootNode.addChildNode(node)
            meshNodes[id] = node
        }
    }

    static func chunk(from anchor: ARMeshAnchor) -> MeshChunk {
        let geometry = anchor.geometry
        let vertexSource = geometry.vertices
        let vertexCount = vertexSource.count
        var vertices = [Float](repeating: 0, count: vertexCount * 3)
        let vBuffer = vertexSource.buffer.contents()
        for i in 0..<vertexCount {
            let ptr = vBuffer.advanced(by: vertexSource.offset + i * vertexSource.stride)
            // 逐分量非对齐读取，避免 SIMD3 对齐假设（ARKit 顶点为紧凑 float3）
            let lx = ptr.loadUnaligned(as: Float.self)
            let ly = ptr.advanced(by: 4).loadUnaligned(as: Float.self)
            let lz = ptr.advanced(by: 8).loadUnaligned(as: Float.self)
            let world4 = anchor.transform * SIMD4<Float>(lx, ly, lz, 1)
            vertices[i * 3] = world4.x
            vertices[i * 3 + 1] = world4.y
            vertices[i * 3 + 2] = world4.z
        }
        let faceSource = geometry.faces
        let faceCount = faceSource.count
        var indices = [UInt32](repeating: 0, count: faceCount * 3)
        let fBuffer = faceSource.buffer.contents()
        for f in 0..<faceCount {
            for k in 0..<3 {
                let offset = f * 3 * faceSource.bytesPerIndex
                    + k * faceSource.bytesPerIndex
                let ptr = fBuffer.advanced(by: offset)
                if faceSource.bytesPerIndex == 4 {
                    indices[f * 3 + k] = ptr.loadUnaligned(as: UInt32.self)
                } else {
                    indices[f * 3 + k] = UInt32(ptr.loadUnaligned(as: UInt16.self))
                }
            }
        }
        // 每面分类（meshWithClassification 才有；无则留空，导出时全保留）
        var classifications: [UInt8] = []
        if let classSource = geometry.classification, classSource.count == faceCount {
            classifications.reserveCapacity(faceCount)
            let cBuffer = classSource.buffer.contents()
            for f in 0..<faceCount {
                let ptr = cBuffer.advanced(by: classSource.offset + f * classSource.stride)
                classifications.append(ptr.loadUnaligned(as: UInt8.self))
            }
        }
        return MeshChunk(vertices: vertices, indices: indices,
                         classifications: classifications)
    }

    static func scnGeometry(from chunk: MeshChunk) -> SCNGeometry {
        var scnVertices: [SCNVector3] = []
        scnVertices.reserveCapacity(chunk.vertexCount)
        for i in 0..<chunk.vertexCount {
            let v = chunk.vertex(at: i)
            scnVertices.append(SCNVector3(v.x, v.y, v.z))
        }
        let source = SCNGeometrySource(vertices: scnVertices)
        let idx: [Int32] = chunk.indices.map { Int32($0) }
        let element = SCNGeometryElement(indices: idx, primitiveType: .triangles)
        let geometry = SCNGeometry(sources: [source], elements: [element])
        let material = SCNMaterial()
        material.diffuse.contents = UIColor.systemCyan.withAlphaComponent(0.35)
        material.fillMode = .lines
        material.isDoubleSided = true
        material.lightingModel = .constant
        geometry.materials = [material]
        return geometry
    }

    // MARK: - ARSCNViewDelegate（平面显示）

    func renderer(_ renderer: SCNSceneRenderer, didAdd node: SCNNode, for anchor: ARAnchor) {
        guard let plane = anchor as? ARPlaneAnchor else { return }
        let planeNode = Self.makePlaneNode(plane)
        node.addChildNode(planeNode)
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            planeNode.isHidden = !self.showPlanes
            self.planeNodes[anchor.identifier] = planeNode
            self.refreshStats()
        }
    }

    func renderer(_ renderer: SCNSceneRenderer, didUpdate node: SCNNode, for anchor: ARAnchor) {
        guard let plane = anchor as? ARPlaneAnchor else { return }
        let width = CGFloat(plane.planeExtent.width)
        let height = CGFloat(plane.planeExtent.height)
        let center = plane.center
        DispatchQueue.main.async { [weak self] in
            guard let self = self,
                  let planeNode = self.planeNodes[anchor.identifier],
                  let scnPlane = planeNode.geometry as? SCNPlane else { return }
            scnPlane.width = width
            scnPlane.height = height
            planeNode.position = SCNVector3(center.x, 0, center.z)
            planeNode.isHidden = !self.showPlanes
        }
    }

    func renderer(_ renderer: SCNSceneRenderer, didRemove node: SCNNode, for anchor: ARAnchor) {
        DispatchQueue.main.async { [weak self] in
            self?.planeNodes.removeValue(forKey: anchor.identifier)
            self?.refreshStats()
        }
    }

    static func makePlaneNode(_ plane: ARPlaneAnchor) -> SCNNode {
        let scnPlane = SCNPlane(width: CGFloat(plane.planeExtent.width),
                                height: CGFloat(plane.planeExtent.height))
        let material = SCNMaterial()
        material.diffuse.contents = (plane.alignment == .horizontal
            ? UIColor.systemGreen : UIColor.systemOrange).withAlphaComponent(0.25)
        material.isDoubleSided = true
        material.lightingModel = .constant
        scnPlane.materials = [material]
        let node = SCNNode(geometry: scnPlane)
        node.eulerAngles.x = -.pi / 2
        node.position = SCNVector3(plane.center.x, 0, plane.center.z)
        node.name = "plane"
        return node
    }

    func setPlanesVisible(_ visible: Bool) {
        showPlanes = visible
        for (_, n) in planeNodes { n.isHidden = !visible }
    }
}
