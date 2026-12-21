import SwiftUI
import simd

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

    var body: some View {
        ZStack {
            ARViewContainer(viewModel: vm, measureMode: measureMode) { a, b, mm in
                pendingMeasurement = (a, b, mm)
                measurementName = ""
                showNameAlert = true
            }
            .ignoresSafeArea()

            VStack(spacing: 10) {
                topBar
                Spacer()
                if measureMode { measureHint }
                bottomControls
            }
            .padding()
        }
        .sheet(isPresented: $showDataSheet) {
            DataSheet(vm: vm)
        }
        .sheet(isPresented: $showSessions) {
            SessionsSheet(vm: vm, isPresented: $showSessions)
        }
        .sheet(isPresented: Binding(get: { shareItems != nil },
                                     set: { if !$0 { shareItems = nil } })) {
            if let items = shareItems {
                ShareSheet(items: items)
            }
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
        .onAppear { sessionNameDraft = vm.meta.name }
    }

    // MARK: 顶部状态
    private var topBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField("会话名称", text: $sessionNameDraft)
                    .font(.headline)
                    .foregroundColor(.white)
                    .onSubmit { vm.meta.name = sessionNameDraft }
                Spacer()
                Button {
                    vm.setPlanesVisible(!vm.showPlanes)
                } label: {
                    Image(systemName: vm.showPlanes ? "square.grid.3x3.fill" : "square.grid.3x3")
                        .foregroundColor(.white)
                }
                Button { showSessions = true } label: {
                    Image(systemName: "folder.fill").foregroundColor(.white)
                }
            }
            Text(vm.trackingMessage)
                .font(.subheadline)
                .foregroundColor(.yellow)
            HStack(spacing: 14) {
                Label("\(vm.vertexCount) 点", systemImage: "point.3.connected.trianglepath.dotted")
                Label("\(vm.faceCount) 面", systemImage: "triangle")
                Label("\(vm.planeCount) 平面", systemImage: "rectangle.on.rectangle")
                Label("\(vm.photos.count) 照片", systemImage: "camera")
            }
            .font(.caption)
            .foregroundColor(.white.opacity(0.9))
            if !vm.lidarSupported {
                Text("此设备不支持 LiDAR 网格重建，只能测距/平面检测")
                    .font(.caption).foregroundColor(.red)
            }
            if let box = vm.boundingBox {
                Text(String(format: "包围盒 %.0f × %.0f × %.0f mm", box.sizeX, box.sizeY, box.sizeZ))
                    .font(.caption).foregroundColor(.cyan)
            }
        }
        .padding(12)
        .background(Color.black.opacity(0.55))
        .cornerRadius(14)
    }

    private var measureHint: some View {
        Text(vm.pendingPoint == nil ? "测距模式：点选第一个点" : "已选起点，点选第二个点")
            .font(.subheadline).bold()
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(Color.orange.opacity(0.85))
            .foregroundColor(.black)
            .cornerRadius(20)
    }

    // MARK: 底部大按钮
    private var bottomControls: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                bigButton(title: vm.state == .scanning ? "暂停" : (vm.state == .paused ? "继续" : "开始扫描"),
                          icon: vm.state == .scanning ? "pause.fill" : "play.fill",
                          color: .green) {
                    vm.meta.name = sessionNameDraft
                    switch vm.state {
                    case .idle: vm.startNewScan()
                    case .scanning: vm.pauseScan()
                    case .paused: vm.resumeScan()
                    }
                }
                bigButton(title: "清空", icon: "trash", color: .red) {
                    vm.clearAll()
                }
            }
            HStack(spacing: 10) {
                bigButton(title: measureMode ? "退出测距" : "两点测距",
                          icon: "ruler", color: measureMode ? .orange : .blue) {
                    measureMode.toggle()
                    if !measureMode { vm.clearMarkers() }
                }
                bigButton(title: "拍照", icon: "camera.fill", color: .purple) {
                    vm.capturePhoto()
                }
                bigButton(title: "数据", icon: "list.bullet.rectangle", color: .teal) {
                    vm.updateBoundingBox()
                    showDataSheet = true
                }
            }
            HStack(spacing: 10) {
                bigButton(title: "保存会话", icon: "square.and.arrow.down", color: .indigo) {
                    vm.meta.name = sessionNameDraft
                    vm.saveSession()
                }
                bigButton(title: "导出 ZIP", icon: "square.and.arrow.up", color: .pink) {
                    vm.meta.name = sessionNameDraft
                    if let url = vm.exportZipURL() {
                        shareItems = [url]
                    }
                }
            }
        }
    }

    private func bigButton(title: String, icon: String, color: Color,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                Text(title).bold()
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(color.opacity(0.85))
            .foregroundColor(.white)
            .cornerRadius(14)
        }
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
                Section("整体包围盒（mm）") {
                    if let b = vm.boundingBox {
                        Text(String(format: "长(X) %.1f   高(Y) %.1f   深(Z) %.1f", b.sizeX, b.sizeY, b.sizeZ))
                    } else {
                        Text("暂无网格，先扫描").foregroundColor(.secondary)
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
                        Text(String(format: "区域尺寸 %.1f × %.1f × %.1f mm", b.sizeX, b.sizeY, b.sizeZ))
                            .foregroundColor(.cyan)
                    }
                }

                Section("测量记录") {
                    if vm.meta.measurements.isEmpty {
                        Text("暂无。用「两点测距」点选两点后保存。").foregroundColor(.secondary)
                    }
                    ForEach(vm.meta.measurements) { m in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(m.name)
                                Text(m.createdAt, style: .time)
                                    .font(.caption).foregroundColor(.secondary)
                            }
                            Spacer()
                            Text(String(format: "%.1f mm", m.distanceMM)).bold()
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { selectedMeasurementID = m.id }
                        .listRowBackground(selectedMeasurementID == m.id
                                           ? Color.blue.opacity(0.25) : Color.clear)
                    }
                    .onDelete { offsets in
                        vm.meta.measurements.remove(atOffsets: offsets)
                    }
                }

                Section("标定校验（卡尺实测 vs App 测距）") {
                    Text("先在上方点选一条测量，再输入卡尺量得的真实长度。")
                        .font(.caption).foregroundColor(.secondary)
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
                            Text(c.measurementName).bold()
                            Text(String(format: "卡尺 %.1f mm，App %.1f mm，误差 %+.2f%%",
                                        c.knownMM, c.measuredMM, c.errorPercent))
                                .font(.caption)
                                .foregroundColor(abs(c.errorPercent) < 2 ? .green : .orange)
                        }
                    }
                    .onDelete { offsets in
                        vm.meta.calibrations.remove(atOffsets: offsets)
                    }
                }

                Section("说明") {
                    Text("LiDAR 网格精度约 ±10mm，包围盒包含桌面等环境面时会偏大，建议用区域包围盒或两点测距取关键尺寸，并用卡尺标定校验。导出 ZIP 含 mesh.stl / mesh.obj / mesh.ply（毫米）、measurements.json 与照片。")
                        .font(.caption).foregroundColor(.secondary)
                }
            }
            .navigationTitle("扫描数据")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func rangeRow(title: String, min: Binding<Double>, max: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(title) 轴：\(String(format: "%.2f", min.wrappedValue)) – \(String(format: "%.2f", max.wrappedValue))")
                .font(.caption)
            HStack {
                Text("起").font(.caption)
                Slider(value: min, in: 0...1)
                Text("止").font(.caption)
                Slider(value: max, in: 0...1)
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

    var body: some View {
        NavigationStack {
            List {
                if sessions.isEmpty {
                    Text("暂无保存的会话").foregroundColor(.secondary)
                }
                ForEach(sessions) { s in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(s.name).bold()
                        Text("\(s.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(s.vertexCount) 点 · \(s.faceCount) 面 · \(s.photoCount) 照片 · \(s.measurements.count) 测量")
                            .font(.caption).foregroundColor(.secondary)
                        HStack(spacing: 16) {
                            Button("载入") {
                                vm.loadSession(s)
                                isPresented = false
                            }
                            Button("导出") {
                                let mesh = SessionManager.loadMesh(id: s.id)
                                let photos = SessionManager.loadPhotos(id: s.id)
                                if let url = SessionManager.makeExportZip(meta: s, mesh: mesh, photos: photos) {
                                    shareItems = [url]
                                }
                            }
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
        }
        .preferredColorScheme(.dark)
    }
}
