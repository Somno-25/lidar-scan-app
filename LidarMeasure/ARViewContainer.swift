import SwiftUI
import ARKit
import SceneKit

struct ARViewContainer: UIViewRepresentable {
    @ObservedObject var viewModel: ScanViewModel
    var measureMode: Bool
    var onMeasurement: (SIMD3<Float>, SIMD3<Float>, Double) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(viewModel: viewModel, onMeasurement: onMeasurement)
    }

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView(frame: .zero)
        view.delegate = viewModel
        view.session.delegate = viewModel
        view.automaticallyUpdatesLighting = false
        view.scene = SCNScene()
        viewModel.arView = view

        let tap = UITapGestureRecognizer(target: context.coordinator,
                                         action: #selector(Coordinator.handleTap(_:)))
        view.addGestureRecognizer(tap)
        context.coordinator.arView = view
        // 进界面即启动相机预览，避免黑屏（等视图挂载后再 run）
        DispatchQueue.main.async { [weak viewModel] in viewModel?.startPreview() }
        return view
    }

    func updateUIView(_ uiView: ARSCNView, context: Context) {
        context.coordinator.measureMode = measureMode
        context.coordinator.onMeasurement = onMeasurement
    }

    final class Coordinator: NSObject {
        let viewModel: ScanViewModel
        var measureMode: Bool = false
        var onMeasurement: (SIMD3<Float>, SIMD3<Float>, Double) -> Void
        weak var arView: ARSCNView?

        init(viewModel: ScanViewModel,
             onMeasurement: @escaping (SIMD3<Float>, SIMD3<Float>, Double) -> Void) {
            self.viewModel = viewModel
            self.onMeasurement = onMeasurement
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard measureMode, let view = arView else { return }
            let point = gesture.location(in: view)
            if let result = viewModel.tapForMeasurement(at: point) {
                onMeasurement(result.a, result.b, result.mm)
            }
        }
    }
}

/// 系统分享菜单
struct ShareSheet: UIViewControllerRepresentable {
    var items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
