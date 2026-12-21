import SwiftUI
import RealityKit

// MARK: - Object Capture 精细模式
// 流程（按 Apple 官方 sample 状态机）：
//   ready → detecting（自动框选，可调框）→ capturing（自动拍照）
//   → finishing → completed → PhotogrammetrySession 本机重建（.reduced）→ USDZ 分享
// 原始照片（含深度 HEIC）保留在 Documents/ObjectCapture/<时间戳>/Images，可打包 ZIP
// 导出到 Mac 用更高细节档重建。

/// 镜像 ObjectCaptureSession 的状态（避免在 UI 层直接依赖其枚举类型名）
enum ObjectCapturePhase: Equatable {
    case intro          // 未开始，说明页
    case ready
    case detecting
    case capturing
    case finishing
    case reconstructing
    case done
    case failed(String)
}

@MainActor
final class ObjectCaptureModel: ObservableObject {
    @Published var phase: ObjectCapturePhase = .intro
    @Published var shotsTaken: Int = 0
    @Published var feedbackMessages: [String] = []
    @Published var completedScanPass: Bool = false
    @Published var reconstructionProgress: Double = 0
    @Published var statusMessage: String = ""
    @Published var modelURL: URL? = nil
    @Published var modelSizeText: String? = nil

    static var isSupported: Bool { ObjectCaptureSession.isSupported }

    private var session: ObjectCaptureSession? = nil
    private var photogrammetrySession: PhotogrammetrySession? = nil
    private var listenerTasks: [Task<Void, Never>] = []
    private var reconstructionTask: Task<Void, Never>? = nil

    private(set) var captureDir: URL? = nil
    private var imagesDir: URL? = nil
    private var checkpointDir: URL? = nil

    // MARK: 开始捕获

    func startCapture() {
        guard Self.isSupported else {
            phase = .failed("此设备不支持 Object Capture（需要带 LiDAR 的 iPhone / iPad）")
            return
        }
        // Documents/ObjectCapture/<时间戳>/{Images,Snapshots}
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let base = docs.appendingPathComponent("ObjectCapture", isDirectory: true)
            .appendingPathComponent(fmt.string(from: Date()), isDirectory: true)
        let images = base.appendingPathComponent("Images", isDirectory: true)
        let snapshots = base.appendingPathComponent("Snapshots", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: snapshots, withIntermediateDirectories: true)
        } catch {
            phase = .failed("创建捕获目录失败：\(error.localizedDescription)")
            return
        }
        captureDir = base
        imagesDir = images
        checkpointDir = snapshots
        modelURL = nil
        modelSizeText = nil
        shotsTaken = 0
        feedbackMessages = []
        completedScanPass = false
        reconstructionProgress = 0
        statusMessage = ""

        let newSession = ObjectCaptureSession()
        var configuration = ObjectCaptureSession.Configuration()
        configuration.checkpointDirectory = snapshots
        // 允许超量拍摄：多余照片供 Mac 高档重建，本机重建自动忽略超出部分
        configuration.isOverCaptureEnabled = true
        session = newSession
        attachListeners(to: newSession)
        newSession.start(imagesDirectory: images, configuration: configuration)
        phase = .ready
    }

    private func attachListeners(to session: ObjectCaptureSession) {
        detachListeners()
        listenerTasks.append(Task { [weak self] in
            for await newState in session.stateUpdates {
                guard let self = self else { return }
                switch newState {
                case .initializing, .ready:
                    if self.phase == .intro || self.phase == .ready { self.phase = .ready }
                case .detecting:
                    self.phase = .detecting
                case .capturing:
                    self.phase = .capturing
                case .finishing:
                    self.phase = .finishing
                case .completed:
                    self.startReconstruction()
                case .failed(let error):
                    self.phase = .failed("捕获失败：\(error.localizedDescription)")
                    self.detachListeners()
                @unknown default:
                    break
                }
            }
        })
        listenerTasks.append(Task { [weak self] in
            for await feedback in session.feedbackUpdates {
                guard let self = self else { return }
                self.feedbackMessages = feedback.map { Self.message(for: $0) }
            }
        })
        listenerTasks.append(Task { [weak self] in
            for await count in session.numberOfShotsTakenUpdates {
                self?.shotsTaken = count
            }
        })
        listenerTasks.append(Task { [weak self] in
            for await completed in session.userCompletedScanPassUpdates {
                self?.completedScanPass = completed
            }
        })
    }

    private func detachListeners() {
        for task in listenerTasks { task.cancel() }
        listenerTasks.removeAll()
    }

    private static func message(for feedback: ObjectCaptureSession.Feedback) -> String {
        switch feedback {
        case .environmentLowLight: return "光线偏暗，补光可提高质量"
        case .environmentTooDark: return "太暗了，自动拍摄已暂停，请补光"
        case .movingTooFast: return "移动太快，放慢速度"
        case .objectNotDetected: return "未自动识别物体，请手动调整选框"
        case .objectNotFlippable: return "不建议翻面续拍，改为不同高度多绕几圈"
        case .objectTooClose: return "太近了，退后一点"
        case .objectTooFar: return "太远了，靠近一点"
        case .outOfFieldOfView: return "物体不在画面内，对准选框"
        case .overCapturing: return "已超过本机重建照片上限，多余照片仅供 Mac 重建"
        @unknown default: return "拍摄提示"
        }
    }

    // MARK: 捕获控制（转发给 session）

    var captureSession: ObjectCaptureSession? { session }

    func startDetecting() { _ = session?.startDetecting() }
    func resetDetection() { _ = session?.resetDetection() }
    func startCapturing() { session?.startCapturing() }
    func beginNewScanPass() { session?.beginNewScanPass() }
    func beginNewScanPassAfterFlip() { session?.beginNewScanPassAfterFlip() }
    func finishCapture() { session?.finish() }

    /// 取消并清理本次捕获数据
    func cancelAndCleanup() {
        session?.cancel()
        teardownSession()
        if let dir = captureDir {
            try? FileManager.default.removeItem(at: dir)
        }
        captureDir = nil
        phase = .intro
    }

    /// 离开页面时调用：未完成的捕获直接取消，避免与 LiDAR ARSession 抢相机
    func handleDisappear() {
        switch phase {
        case .ready, .detecting, .capturing, .finishing:
            session?.cancel()
            teardownSession()
            phase = .intro
        case .reconstructing:
            // 重建中离开：取消重建，照片保留在 Documents 可日后处理
            reconstructionTask?.cancel()
            photogrammetrySession?.cancel()
            photogrammetrySession = nil
            phase = .intro
        case .intro, .done, .failed:
            break
        }
    }

    private func teardownSession() {
        detachListeners()
        session = nil
    }

    // MARK: 本机重建

    private func startReconstruction() {
        // 先释放捕获 session（官方 sample 同款做法，腾 GPU/内存给重建）
        teardownSession()
        guard let images = imagesDir, let base = captureDir else {
            phase = .failed("捕获目录丢失，无法重建")
            return
        }
        phase = .reconstructing
        reconstructionProgress = 0
        statusMessage = "正在本机重建模型（reduced 档），请保持 App 在前台…"
        let outputURL = base.appendingPathComponent("model.usdz")
        try? FileManager.default.removeItem(at: outputURL)

        reconstructionTask = Task { [weak self] in
            guard let self = self else { return }
            do {
                var configuration = PhotogrammetrySession.Configuration()
                configuration.checkpointDirectory = self.checkpointDir
                let photoSession = try PhotogrammetrySession(input: images,
                                                             configuration: configuration)
                self.photogrammetrySession = photoSession
                try photoSession.process(requests: [
                    .modelFile(url: outputURL, detail: .reduced),
                    .bounds
                ])
                var modelDone = false
                var lastError: String? = nil
                for try await output in photoSession.outputs {
                    switch output {
                    case .requestProgress(_, let fraction):
                        self.reconstructionProgress = fraction
                    case .requestComplete(_, let result):
                        switch result {
                        case .modelFile(let url):
                            self.modelURL = url
                            modelDone = true
                        case .bounds(let box):
                            let e = box.extents
                            self.modelSizeText = String(
                                format: "模型尺寸约 %.0f × %.0f × %.0f mm",
                                e.x * 1000, e.y * 1000, e.z * 1000)
                        default:
                            break
                        }
                    case .requestError(_, let error):
                        lastError = error.localizedDescription
                    case .stitchingIncomplete:
                        self.statusMessage = "部分照片未能拼接，模型可能不完整；可导出照片到 Mac 重建"
                    case .processingCancelled:
                        if !modelDone {
                            self.phase = .failed("重建已取消，照片保留在 Documents/ObjectCapture")
                        }
                    case .processingComplete:
                        if modelDone || FileManager.default.fileExists(atPath: outputURL.path) {
                            if self.modelURL == nil { self.modelURL = outputURL }
                            self.reconstructionProgress = 1
                            self.phase = .done
                        } else {
                            self.phase = .failed("重建失败：\(lastError ?? "未知错误")。照片已保留，可导出到 Mac 重建")
                        }
                    default:
                        break
                    }
                }
                self.photogrammetrySession = nil
            } catch {
                if !Task.isCancelled {
                    self.phase = .failed("重建失败：\(error.localizedDescription)。照片已保留，可导出到 Mac 重建")
                }
                self.photogrammetrySession = nil
            }
        }
    }

    func cancelReconstruction() {
        reconstructionTask?.cancel()
        photogrammetrySession?.cancel()
        photogrammetrySession = nil
        phase = .failed("重建已取消，照片保留在 Documents/ObjectCapture，可导出到 Mac 重建")
    }

    // MARK: 导出原始照片 ZIP（含深度，供 Mac 高档重建）

    func makePhotosZipURL() -> URL? {
        guard let images = imagesDir, let base = captureDir else { return nil }
        let files = ((try? FileManager.default.contentsOfDirectory(
            at: images, includingPropertiesForKeys: nil)) ?? [])
            .filter { !$0.hasDirectoryPath }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else { return nil }
        var entries: [(name: String, data: Data)] = []
        for file in files {
            if let data = try? Data(contentsOf: file) {
                entries.append(("Images/\(file.lastPathComponent)", data))
            }
        }
        guard !entries.isEmpty else { return nil }
        let note = """
        Object Capture 原始照片（含 LiDAR 深度），共 \(entries.count) 张。
        在 Mac 上用 PhotogrammetrySession / Reality Composer Pro 指向 Images 文件夹，
        可用 medium/full 档重建出比本机 reduced 档更精细的模型。
        """
        entries.append(("README.txt", Data(note.utf8)))
        let zip = ZipWriter.zip(files: entries)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("objectcapture-\(base.lastPathComponent)-photos.zip")
        do {
            try zip.write(to: url)
            return url
        } catch {
            return nil
        }
    }

    /// 删除本次捕获的全部数据（照片 + 模型）
    func deleteCaptureData() {
        if let dir = captureDir {
            try? FileManager.default.removeItem(at: dir)
        }
        captureDir = nil
        imagesDir = nil
        checkpointDir = nil
        modelURL = nil
        modelSizeText = nil
        phase = .intro
    }
}

// MARK: - 精细扫描页面

struct ObjectCaptureScreen: View {
    @StateObject private var model = ObjectCaptureModel()
    @Environment(\.dismiss) private var dismiss
    @State private var shareItems: [Any]? = nil
    @State private var showCancelConfirm = false

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            content
        }
        .sheet(isPresented: Binding(get: { shareItems != nil },
                                     set: { if !$0 { shareItems = nil } })) {
            if let items = shareItems { ShareSheet(items: items) }
        }
        .confirmationDialog("取消本次精细扫描？已拍照片将被删除。",
                            isPresented: $showCancelConfirm, titleVisibility: .visible) {
            Button("取消扫描并删除", role: .destructive) {
                model.cancelAndCleanup()
                dismiss()
            }
            Button("继续扫描", role: .cancel) {}
        }
        .onDisappear { model.handleDisappear() }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .intro:
            introView
        case .ready, .detecting, .capturing, .finishing:
            captureView
        case .reconstructing:
            reconstructingView
        case .done:
            doneView
        case .failed(let message):
            failedView(message)
        }
    }

    // MARK: 说明页
    private var introView: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "cube.transparent")
                .font(.system(size: 56))
                .foregroundStyle(Theme.accent)
            Text("精细扫描").font(.title2.weight(.semibold))
            Text("Object Capture 摄影测量：绕物体缓慢移动，系统自动拍照并在本机重建带纹理模型，细节远高于 LiDAR 网格。原始照片可导出到 Mac 做更高档重建。")
                .font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            VStack(alignment: .leading, spacing: 8) {
                tipRow("1", "物体放桌面，光线均匀，避免强反光")
                tipRow("2", "对准后点开始检测，调整选框贴合物体")
                tipRow("3", "缓慢绕行 2–3 圈，不同高度各一圈")
                tipRow("4", "拍够后完成，本机自动重建 USDZ")
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            Spacer()
            primaryButton("开始精细扫描", icon: "camera.macro") {
                model.startCapture()
            }
            Button("关闭") { dismiss() }
                .foregroundStyle(.secondary)
        }
        .padding(24)
    }

    private func tipRow(_ number: String, _ text: String) -> some View {
        HStack(spacing: 10) {
            Text(number)
                .font(.caption.weight(.bold))
                .frame(width: 20, height: 20)
                .background(Theme.accent.opacity(0.15), in: Circle())
                .foregroundStyle(Theme.accent)
            Text(text).font(.subheadline)
        }
    }

    // MARK: 捕获页
    private var captureView: some View {
        ZStack {
            if let session = model.captureSession {
                ObjectCaptureView(session: session)
                    .ignoresSafeArea()
            } else {
                Color.black.ignoresSafeArea()
            }
            VStack(spacing: 12) {
                captureTopCard
                Spacer()
                captureBottomBar
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    private var captureTopCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Circle().fill(Theme.accent).frame(width: 9, height: 9)
                Text(phaseTitle).font(.headline)
                Spacer()
                Text("已拍 \(model.shotsTaken) 张")
                    .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                Button {
                    showCancelConfirm = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.medium))
                        .frame(width: 36, height: 36)
                        .background(Color.primary.opacity(0.06), in: Circle())
                }
                .buttonStyle(.plain)
            }
            ForEach(model.feedbackMessages, id: \.self) { message in
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.orange)
            }
            if model.phase == .capturing && model.completedScanPass {
                Label("已绕完一圈，可换高度再绕一圈，或翻面续拍底部",
                      systemImage: "checkmark.circle.fill")
                    .font(.caption).foregroundStyle(Theme.accent)
            }
        }
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
            .strokeBorder(Theme.hairline, lineWidth: 1))
    }

    private var phaseTitle: String {
        switch model.phase {
        case .ready: return "对准物体"
        case .detecting: return "调整选框贴合物体"
        case .capturing: return "缓慢绕物体移动"
        case .finishing: return "正在保存照片…"
        default: return "精细扫描"
        }
    }

    @ViewBuilder
    private var captureBottomBar: some View {
        VStack(spacing: 10) {
            switch model.phase {
            case .ready:
                primaryButton("开始检测", icon: "viewfinder") { model.startDetecting() }
            case .detecting:
                primaryButton("开始拍摄", icon: "camera.fill") { model.startCapturing() }
                Button("重新检测") { model.resetDetection() }
                    .foregroundStyle(.secondary)
            case .capturing:
                if model.completedScanPass {
                    HStack(spacing: 10) {
                        secondaryButton("再绕一圈") { model.beginNewScanPass() }
                        secondaryButton("翻面续拍") { model.beginNewScanPassAfterFlip() }
                    }
                }
                primaryButton("完成拍摄（\(model.shotsTaken) 张）", icon: "checkmark") {
                    model.finishCapture()
                }
                .disabled(model.shotsTaken < 10)
                if model.shotsTaken < 10 {
                    Text("至少拍 10 张才能完成，绕物体多走几步")
                        .font(.caption).foregroundStyle(.secondary)
                }
            case .finishing:
                HStack(spacing: 10) {
                    ProgressView()
                    Text("保存中…").font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(.vertical, 16)
            default:
                EmptyView()
            }
        }
    }

    // MARK: 重建页
    private var reconstructingView: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "cube.transparent")
                .font(.system(size: 48)).foregroundStyle(Theme.accent)
            Text("正在重建模型").font(.title3.weight(.semibold))
            ProgressView(value: model.reconstructionProgress)
                .tint(Theme.accent)
                .padding(.horizontal, 32)
            Text("\(Int(model.reconstructionProgress * 100))%")
                .font(.system(.title3, design: .monospaced).weight(.semibold))
            Text(model.statusMessage.isEmpty
                 ? "请保持 App 在前台" : model.statusMessage)
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Spacer()
            Text("照片已保存在 Documents/ObjectCapture，重建失败也可导出到 Mac 处理")
                .font(.caption2).foregroundStyle(.secondary)
            Button("取消重建", role: .destructive) { model.cancelReconstruction() }
                .font(.subheadline)
        }
        .padding(24)
    }

    // MARK: 完成页
    private var doneView: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 52)).foregroundStyle(Theme.accent)
            Text("模型已生成").font(.title3.weight(.semibold))
            if let size = model.modelSizeText {
                Text(size)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Text("共拍摄 \(model.shotsTaken) 张照片。USDZ 为本机 reduced 档；要更高精度，把原始照片 ZIP 发到 Mac 用 medium/full 档重建。")
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Spacer()
            if let url = model.modelURL {
                primaryButton("分享 USDZ 模型", icon: "square.and.arrow.up") {
                    shareItems = [url]
                }
            }
            secondaryButton("导出原始照片 ZIP（Mac 重建）") {
                if let url = model.makePhotosZipURL() { shareItems = [url] }
            }
            HStack(spacing: 24) {
                Button("再扫一个") { model.startCapture() }
                Button("删除本次数据", role: .destructive) { model.deleteCaptureData() }
                Button("关闭") { dismiss() }
            }
            .font(.subheadline)
        }
        .padding(24)
    }

    // MARK: 失败页
    private func failedView(_ message: String) -> some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 48)).foregroundStyle(.orange)
            Text("精细扫描未完成").font(.title3.weight(.semibold))
            Text(message)
                .font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Spacer()
            secondaryButton("导出原始照片 ZIP") {
                if let url = model.makePhotosZipURL() { shareItems = [url] }
            }
            primaryButton("重新开始", icon: "arrow.counterclockwise") {
                model.startCapture()
            }
            Button("关闭") { dismiss() }
                .foregroundStyle(.secondary)
        }
        .padding(24)
    }

    // MARK: 按钮样式（eroast 胶囊）
    private func primaryButton(_ title: String, icon: String,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(Theme.accent, in: Capsule())
                .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
    }

    private func secondaryButton(_ title: String,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))
                .foregroundStyle(Color.primary)
        }
        .buttonStyle(.plain)
    }
}
