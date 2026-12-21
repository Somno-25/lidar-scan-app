import SwiftUI
import simd

// eroast 风格：灰阶 + 发丝线 + 胶囊按钮 + 系统语义色，单一强调色
enum Theme {
    static let accent = Color(red: 0.16, green: 0.65, blue: 0.70)   // 青，与网格线框呼应
    static let card = Color(.secondarySystemBackground)
    static let hairline = Color.primary.opacity(0.08)
}

struct ContentView: View {
    @StateObject private var vm = ScanViewModel()
    @State private var measureMode = false
    @State private var showDataSheet = false
    @State private var showSessions = false
    @State private var shareItems: [Any]? = nil
    @State private var pendingMeasurement: (a: SIMD3<Float>, b: SIMD3<Float>, mm: Double)? = nil
    @State private var measurementName = ""
    @State private var showNameAlert = false
    @State private var sessionNameDraft = ""
    @State private var showObjectCapture = false

    var body: some View {
        ZStack {
            ARViewContainer(viewModel: vm, measureMode: measureMode) { a, b, mm in
                pendingMeasurement = (a, b, mm)
                measurementName = ""
                showNameAlert = true
            }
            .ignoresSafeArea()

            VStack(spacing: 12) {
                topCard
                Spacer()
                if measureMode { measureHint }
                if vm.state != .idle { guidanceBar }
                bottomBar
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .fullScreenCover(isPresented: $showObjectCapture,
                         onDismiss: { vm.resumeAfterObjectCapture() }) {
            ObjectCaptureScreen()
        }
        .sheet(isPresented: $showDataSheet) { DataSheet(vm: vm) }
        .sheet(isPresented: $showSessions) { SessionsSheet(vm: vm, isPresented: $showSessions) }
        .sheet(isPresented: Binding(get: { shareItems != nil },
                                     set: { if !$0 { shareItems = nil } })) {
            if let items = shareItems { ShareSheet(items: items) }
        }
        .alert("保存测量", isPresented: $showNameAlert) {
            TextField("名称，如：笼子宽度", text: $measurementName)
            Button("保存") {
                if let p = pendingMeasurement {
                    vm.saveMeasurement(name: measurementName, a: p.a, b: p.b, mm: p.mm)
                }
                pendingMeasurement = nil
            }
            Button("不保存", role: .cancel) { pendingMeasurement = nil }
        } message: {
            if let p = pendingMeasurement {
                Text(String(format: "距离 %.1f mm", p.mm))
            }
        }
        .onAppear {
            sessionNameDraft = vm.meta.name
            vm.startPreview()
        }
    }

    // MARK: 顶部信息卡
    private var topCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Circle()
                    .fill(vm.state == .scanning ? Theme.accent
                          : (vm.state == .paused ? Color.orange : Color.secondary))
                    .frame(width: 9, height: 9)
                TextField("会话名称", text: $sessionNameDraft)
                    .font(.headline)
                    .onSubmit { vm.meta.name = sessionNameDraft }
                Spacer()
                iconButton(vm.showPlanes ? "square.grid.3x3.fill" : "square.grid.3x3") {
                    vm.setPlanesVisible(!vm.showPlanes)
                }
                iconButton("folder") { showSessions = true }
            }
            Text(vm.trackingMessage)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 0) {
                stat(value: "\(vm.vertexCount)", label: "顶点")
                stat(value: "\(vm.faceCount)", label: "面")
                stat(value: "\(vm.planeCount)", label: "平面")
                stat(value: "\(vm.photos.count)", label: "照片")
                if let box = vm.boundingBox {
                    stat(value: String(format: "%.0f×%.0f×%.0f", box.sizeX, box.sizeY, box.sizeZ),
                         label: "包围盒 mm")
                }
            }
            if !vm.lidarSupported {
                Label("此设备不支持 LiDAR 网格重建，只能测距 / 平面检测",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
            Button {
                vm.pauseForObjectCapture()
                showObjectCapture = true
            } label: {
                Label(ObjectCaptureModel.isSupported
                      ? "精细扫描（Object Capture）" : "精细扫描（此设备不支持）",
                      systemImage: "cube.transparent")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(Theme.accent.opacity(0.14), in: Capsule())
                    .foregroundStyle(ObjectCaptureModel.isSupported
                                     ? Theme.accent : Color.secondary)
            }
            .buttonStyle(.plain)
            .disabled(!ObjectCaptureModel.isSupported)
        }
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
            .strokeBorder(Theme.hairline, lineWidth: 1))
    }

    private func stat(value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.system(.title3, design: .monospaced).weight(.semibold))
                .lineLimit(1).minimumScaleFactor(0.6)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func iconButton(_ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.body.weight(.medium))
                .frame(width: 36, height: 36)
                .background(Color.primary.opacity(0.06), in: Circle())
        }
        .buttonStyle(.plain)
    }

    private var measureHint: some View {
        Label(vm.pendingPoint == nil ? "测距：点选第一个点" : "已选起点，点选第二个点",
              systemImage: "ruler")
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 16).padding(.vertical, 9)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.accent.opacity(0.5), lineWidth: 1))
    }

    // MARK: 扫描引导条（8 方位环 + 俯仰 + 覆盖率）
    private var guidanceBar: some View {
        HStack(spacing: 14) {
            ZStack {
                ForEach(GuidanceSector.allCases, id: \.rawValue) { sector in
                    let angle = Double(sector.rawValue) * .pi / 4
                    let covered = vm.coveredSectors.contains(sector.rawValue)
                    let isCurrent = vm.currentSector == sector.rawValue
                    Text(sector.label)
                        .font(.caption2.weight(isCurrent ? .bold : .regular))
                        .foregroundStyle(covered ? Color.white : Color.secondary)
                        .frame(width: 30, height: 20)
                        .background(covered ? Theme.accent : Color.primary.opacity(0.07),
                                    in: Capsule())
                        .overlay(Capsule().strokeBorder(
                            isCurrent ? Theme.accent : Color.clear, lineWidth: 1.5))
                        .offset(x: CGFloat(sin(angle)) * 44, y: CGFloat(-cos(angle)) * 30)
                }
                Text("\(vm.coveragePercent)%")
                    .font(.system(.caption, design: .monospaced).weight(.bold))
                    .foregroundStyle(vm.coverageComplete ? Theme.accent : Color.primary)
            }
            .frame(width: 118, height: 82)

            VStack(alignment: .leading, spacing: 6) {
                Text(vm.guidanceMessage.isEmpty ? "缓慢绕物体移动" : vm.guidanceMessage)
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    ForEach(GuidanceElevation.allCases, id: \.rawValue) { elevation in
                        let covered = vm.coveredElevations.contains(elevation.rawValue)
                        Label(elevation.label,
                              systemImage: covered ? "checkmark.circle.fill" : "circle")
                            .font(.caption2)
                            .foregroundStyle(covered ? Theme.accent : Color.secondary)
                    }
                    if let d = vm.guidanceDistanceM {
                        Text(String(format: "距离 %.2f m", d))
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
            .strokeBorder(vm.coverageComplete ? Theme.accent.opacity(0.6) : Theme.hairline,
                          lineWidth: 1))
    }

    // MARK: 底部工具栏
    private var bottomBar: some View {
        VStack(spacing: 10) {
            // 主操作：胶囊大按钮（eroast 烘焙页同款）
            Button {
                vm.meta.name = sessionNameDraft
                switch vm.state {
                case .idle: vm.startNewScan()
                case .scanning: vm.pauseScan()
                case .paused: vm.resumeScan()
                }
            } label: {
                Label(vm.state == .scanning ? "暂停扫描"
                      : (vm.state == .paused ? "继续扫描" : "开始扫描"),
                      systemImage: vm.state == .scanning ? "pause.fill" : "play.fill")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(Theme.accent, in: Capsule())
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)

            HStack(spacing: 8) {
                toolButton(measureMode ? "退出测距" : "测距", icon: "ruler",
                           active: measureMode, enabled: vm.state != .idle) {
                    measureMode.toggle()
                    if !measureMode { vm.clearMarkers() }
                }
                toolButton("拍照", icon: "camera", enabled: vm.state != .idle) {
                    vm.capturePhoto()
                }
                toolButton("数据", icon: "list.bullet") {
                    vm.updateBoundingBox()
                    showDataSheet = true
                }
                toolButton("保存", icon: "square.and.arrow.down",
                           enabled: vm.hasExportableData) {
                    vm.meta.name = sessionNameDraft
                    vm.saveSession()
                }
                toolButton("导出", icon: "square.and.arrow.up",
                           enabled: vm.hasExportableData) {
                    vm.meta.name = sessionNameDraft
                    if let url = vm.exportZipURL() { shareItems = [url] }
                }
                toolButton("清空", icon: "trash", destructive: true,
                           enabled: vm.state != .idle || vm.hasExportableData) {
                    measureMode = false
                    vm.clearAll()
                }
            }
            .padding(10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 1))
        }
    }

    private func toolButton(_ title: String, icon: String,
                            active: Bool = false, destructive: Bool = false,
                            enabled: Bool = true,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.body.weight(.medium))
                Text(title).font(.caption2)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .foregroundStyle(!enabled ? Color.secondary.opacity(0.4)
                             : destructive ? Color.red
                             : active ? Theme.accent : Color.primary)
            .background(active ? Theme.accent.opacity(0.14) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

// MARK: - 数据页：测量 / 包围盒 / 区域 / 标定

struct DataSheet: View {
    @ObservedObject var vm: ScanViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var xMin = 0.0; @State private var xMax = 1.0
    @State private var yMin = 0.0; @State private var yMax = 1.0
    @State private var zMin = 0.0; @State private var zMax = 1.0
    @State private var knownMMText = ""
    @State private var selectedMeasurementID: UUID? = nil

    var body: some View {
        NavigationStack {
            List {
                Section("整体包围盒") {
                    if let b = vm.boundingBox {
                        HStack(spacing: 0) {
                            dimStat("长 X", b.sizeX)
                            dimStat("高 Y", b.sizeY)
                            dimStat("深 Z", b.sizeZ)
                        }
                        .padding(.vertical, 4)
                    } else {
                        Text("暂无网格，先扫描").foregroundStyle(.secondary)
                    }
                    Button("重新计算") { vm.updateBoundingBox() }
                }

                Section("手动选区域包围盒（各轴比例 0–1）") {
                    rangeRow(title: "X", min: $xMin, max: $xMax)
                    rangeRow(title: "Y", min: $yMin, max: $yMax)
                    rangeRow(title: "Z", min: $zMin, max: $zMax)
                    Button("按区域计算") {
                        vm.updateRegionBoundingBox(
                            xRange: min(xMin, xMax)...max(xMin, xMax),
                            yRange: min(yMin, yMax)...max(yMin, yMax),
                            zRange: min(zMin, zMax)...max(zMin, zMax))
                    }
                    if let b = vm.regionBoundingBox {
                        Text(String(format: "区域尺寸 %.1f × %.1f × %.1f mm",
                                    b.sizeX, b.sizeY, b.sizeZ))
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(Theme.accent)
                    }
                }

                Section("测量记录") {
                    if vm.meta.measurements.isEmpty {
                        Text("暂无。用「测距」点选两点后保存。").foregroundStyle(.secondary)
                    }
                    ForEach(vm.meta.measurements) { m in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(m.name)
                                Text(m.createdAt, style: .time)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(String(format: "%.1f mm", m.distanceMM))
                                .font(.system(.body, design: .monospaced).weight(.semibold))
                            if selectedMeasurementID == m.id {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(Theme.accent)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { selectedMeasurementID = m.id }
                    }
                    .onDelete { offsets in vm.meta.measurements.remove(atOffsets: offsets) }
                }

                Section("标定校验（卡尺实测 vs App 测距）") {
                    Text("先在上方点选一条测量，再输入卡尺量得的真实长度。")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        TextField("已知长度 mm", text: $knownMMText)
                            .keyboardType(.decimalPad)
                        Button("对比") {
                            if let id = selectedMeasurementID,
                               let m = vm.meta.measurements.first(where: { $0.id == id }),
                               let known = Double(knownMMText) {
                                vm.addCalibration(measurement: m, knownMM: known)
                                knownMMText = ""
                            }
                        }
                        .disabled(selectedMeasurementID == nil || Double(knownMMText) == nil)
                    }
                    ForEach(vm.meta.calibrations) { c in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(c.measurementName).fontWeight(.semibold)
                            Text(String(format: "卡尺 %.1f mm，App %.1f mm，误差 %+.2f%%",
                                        c.knownMM, c.measuredMM, c.errorPercent))
                                .font(.caption)
                                .foregroundStyle(abs(c.errorPercent) < 2 ? Color.green : Color.orange)
                        }
                    }
                    .onDelete { offsets in vm.meta.calibrations.remove(atOffsets: offsets) }
                }

                Section("导出") {
                    Toggle("过滤环境面", isOn: $vm.exportFilterEnvironment)
                        .tint(Theme.accent)
                    Text("删除分类为墙 / 地面 / 天花板 / 桌面 / 座椅 / 窗 / 门的面，只留物体本身。旧会话无分类数据时自动跳过。")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("清理碎片", isOn: $vm.exportRemoveFragments)
                        .tint(Theme.accent)
                    Text("删除孤立的小碎片连通域（面数不足最大连通域 2% 或 50 面）。")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("仅导出区域内", isOn: $vm.exportRegionOnly)
                        .tint(Theme.accent)
                    Text(vm.regionBoundingBox == nil
                         ? "尚未设置区域包围盒，导出为全量网格。先在上方按区域计算，导出时即可只保留框内部分，桌面等环境面不会进 STL。"
                         : (vm.exportRegionOnly
                            ? "导出 STL/OBJ/PLY 只保留区域框内的三角形，measurements.json 会注明裁剪前后面数。"
                            : "导出全量网格，包含区域框外的桌面等环境面。"))
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section("说明") {
                    Text("LiDAR 网格精度约 ±10mm，包围盒包含桌面等环境面时会偏大，建议用区域包围盒或两点测距取关键尺寸，并用卡尺标定校验。导出 ZIP 含 mesh.stl / mesh.obj / mesh.ply（毫米）、measurements.json 与照片。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("扫描数据")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func dimStat(_ label: String, _ mm: Double) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(String(format: "%.1f", mm))
                .font(.system(.title2, design: .monospaced).weight(.semibold))
            Text("\(label) · mm").font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func rangeRow(title: String, min: Binding<Double>, max: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(title) 轴：\(String(format: "%.2f", min.wrappedValue)) – \(String(format: "%.2f", max.wrappedValue))")
                .font(.caption)
            HStack {
                Text("起").font(.caption).foregroundStyle(.secondary)
                Slider(value: min, in: 0...1).tint(Theme.accent)
                Text("止").font(.caption).foregroundStyle(.secondary)
                Slider(value: max, in: 0...1).tint(Theme.accent)
            }
        }
    }
}

// MARK: - 会话列表

struct SessionsSheet: View {
    @ObservedObject var vm: ScanViewModel
    @Binding var isPresented: Bool
    @State private var sessions: [ScanSessionMeta] = []
    @State private var shareItems: [Any]? = nil
    @State private var exportFailed = false

    var body: some View {
        NavigationStack {
            List {
                if sessions.isEmpty {
                    ContentUnavailableView("暂无保存的会话",
                                           systemImage: "folder",
                                           description: Text("扫描后点「保存」，会话会出现在这里。"))
                }
                ForEach(sessions) { s in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(s.name).fontWeight(.semibold)
                        Text("\(s.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(s.vertexCount) 点 · \(s.faceCount) 面 · \(s.photoCount) 照片 · \(s.measurements.count) 测量")
                            .font(.caption).foregroundStyle(.secondary)
                        HStack(spacing: 20) {
                            Button("载入") {
                                vm.loadSession(s)
                                isPresented = false
                            }
                            Button("导出") {
                                let mesh = SessionManager.loadMesh(id: s.id)
                                let photos = SessionManager.loadPhotos(id: s.id)
                                if let url = SessionManager.makeExportZip(
                                    meta: s, mesh: mesh, photos: photos,
                                    cropToRegion: vm.exportRegionOnly,
                                    filterEnvironment: vm.exportFilterEnvironment,
                                    removeFragments: vm.exportRemoveFragments) {
                                    shareItems = [url]
                                } else {
                                    exportFailed = true
                                }
                            }
                            Spacer()
                            Button("删除", role: .destructive) {
                                SessionManager.delete(id: s.id)
                                sessions = SessionManager.list()
                            }
                        }
                        .font(.subheadline)
                    }
                    .padding(.vertical, 4)
                }
            }
            .navigationTitle("本地会话")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { isPresented = false }
                }
            }
            .onAppear { sessions = SessionManager.list() }
            .sheet(isPresented: Binding(get: { shareItems != nil },
                                         set: { if !$0 { shareItems = nil } })) {
                if let items = shareItems { ShareSheet(items: items) }
            }
            .alert("导出失败", isPresented: $exportFailed) {
                Button("好", role: .cancel) {}
            } message: {
                Text("导出处理后没有剩余网格。载入该会话调整区域，或在「数据」页关闭「过滤环境面 / 仅导出区域内」后重试。")
            }
        }
    }
}
