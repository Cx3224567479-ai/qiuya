import AVFoundation
import SwiftUI

/// 取景预览层
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.videoPreviewLayer.session = session
        view.videoPreviewLayer.videoGravity = .resizeAspectFill
        return view
    }
    func updateUIView(_ uiView: PreviewView, context: Context) {}

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var videoPreviewLayer: AVCaptureVideoPreviewLayer {
            layer as! AVCaptureVideoPreviewLayer
        }
    }
}

struct ContentView: View {
    @StateObject private var camera = CameraManager()
    @State private var focusPoint: CGPoint? = nil
    @State private var zoomFactor: CGFloat = 1.0
    @State private var lastZoomFactor: CGFloat = 1.0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if camera.isAuthorized {
                CameraPreview(session: camera.session)
                    .ignoresSafeArea()
                    .onTapGesture { location in
                        // 点按对焦：屏幕坐标换算成 0~1
                        let size = UIScreen.main.bounds.size
                        let point = CGPoint(x: location.x / size.width,
                                            y: location.y / size.height)
                        focusPoint = location
                        camera.focus(at: point)
                    }
                    .gesture(
                        MagnificationGesture()
                            .onChanged { value in
                                zoomFactor = min(max(lastZoomFactor * value, 1), 10)
                                camera.setZoom(factor: zoomFactor)
                            }
                            .onEnded { _ in lastZoomFactor = zoomFactor }
                    )
                if let focusPoint {
                    RoundedRectangle(cornerRadius: 2)
                        .stroke(Color.yellow, lineWidth: 1.5)
                        .frame(width: 70, height: 70)
                        .position(focusPoint)
                        .allowsHitTesting(false)
                }
            } else {
                VStack(spacing: 12) {
                    Text("需要相机权限").foregroundColor(.white)
                    Text(camera.statusMessage).foregroundColor(.gray).font(.footnote)
                }
            }

            VStack {
                topBar
                Spacer()
                if !camera.statusMessage.isEmpty {
                    Text(camera.statusMessage)
                        .font(.footnote).foregroundColor(.white)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Color.black.opacity(0.55))
                        .cornerRadius(12)
                }
                if !camera.lastSavedInfo.isEmpty {
                    Text(camera.lastSavedInfo)
                        .font(.caption2).foregroundColor(.gray)
                }
                parameterBar
                lensBar
                shutterBar
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .onAppear { camera.requestAuthorizationAndStart() }
        .onChange(of: camera.format) { _, newFormat in
            // ProRAW / 48MP 档自动关实况（系统限制，界面明示）
            if !newFormat.livePhotoAllowed { camera.livePhotoOn = false }
        }
    }

    // MARK: - 顶部栏：格式 / 实况 / 闪光灯 / 引闪状态
    private var topBar: some View {
        HStack(spacing: 14) {
            Menu {
                ForEach(CaptureFormat.allCases) { f in
                    Button(f.rawValue) { camera.format = f }
                }
            } label: {
                Text(camera.format.rawValue)
                    .font(.footnote.bold()).foregroundColor(.white)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Color.black.opacity(0.5)).cornerRadius(14)
            }

            Button {
                if camera.format.livePhotoAllowed {
                    camera.livePhotoOn.toggle()
                } else {
                    camera.statusMessage = "实况只在 HEIC 12MP 档可用（系统限制）"
                }
            } label: {
                Image(systemName: camera.livePhotoOn ? "livephoto" : "livephoto.slash")
                    .foregroundColor(camera.format.livePhotoAllowed
                                     ? (camera.livePhotoOn ? .yellow : .white)
                                     : .gray)
            }

            Button {
                switch camera.flashMode {
                case .off: camera.flashMode = .on
                case .on: camera.flashMode = .auto
                default: camera.flashMode = .off
                }
            } label: {
                Image(systemName: camera.flashMode == .off ? "bolt.slash" : "bolt.fill")
                    .foregroundColor(camera.flashMode == .off ? .white : .yellow)
            }

            Spacer()
            // 引闪占位状态（第一版未连接 ESP32）
            Text(camera.flashTrigger.statusText)
                .font(.caption2).foregroundColor(.gray)
        }
        .padding(.top, 8)
    }

    // MARK: - 参数栏：手动快门 / ISO / 色温
    private var parameterBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 16) {
                Toggle("手动曝光", isOn: $camera.manualExposure)
                    .toggleStyle(.button).font(.footnote)
                    .onChange(of: camera.manualExposure) { _, _ in camera.applyManualSettings() }
                Toggle("手动白平衡", isOn: $camera.manualWhiteBalance)
                    .toggleStyle(.button).font(.footnote)
                    .onChange(of: camera.manualWhiteBalance) { _, _ in camera.applyManualSettings() }
                Spacer()
            }
            if camera.manualExposure {
                HStack {
                    Text("快门 \(shutterText)").font(.footnote).foregroundColor(.white)
                        .frame(width: 110, alignment: .leading)
                    Slider(value: Binding(
                        get: { log2(camera.shutterSeconds) },
                        set: { camera.shutterSeconds = pow(2, $0); camera.applyManualSettings() }
                    ), in: log2(1.0 / 8000.0)...log2(1.0))
                }
                HStack {
                    Text("ISO \(Int(camera.iso))").font(.footnote).foregroundColor(.white)
                        .frame(width: 110, alignment: .leading)
                    Slider(value: Binding(
                        get: { Double(camera.iso) },
                        set: { camera.iso = Float($0); camera.applyManualSettings() }
                    ), in: 25...3200)
                }
            }
            if camera.manualWhiteBalance {
                HStack {
                    Text("色温 \(Int(camera.colorTemperature))K").font(.footnote)
                        .foregroundColor(.white).frame(width: 110, alignment: .leading)
                    Slider(value: Binding(
                        get: { Double(camera.colorTemperature) },
                        set: { camera.colorTemperature = Float($0); camera.applyManualSettings() }
                    ), in: 2500...8000)
                }
            }
        }
        .padding(10)
        .background(Color.black.opacity(0.45))
        .cornerRadius(14)
    }

    private var shutterText: String {
        if camera.shutterSeconds >= 1 {
            return String(format: "%.0fs", camera.shutterSeconds)
        }
        return "1/\(Int((1.0 / camera.shutterSeconds).rounded()))"
    }

    // MARK: - 镜头切换
    private var lensBar: some View {
        HStack(spacing: 10) {
            ForEach(LensKind.allCases) { lens in
                Button(lens.rawValue) {
                    zoomFactor = 1; lastZoomFactor = 1
                    camera.switchLens(to: lens)
                }
                .font(.footnote.bold())
                .foregroundColor(camera.lens == lens ? .yellow : .white)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(Color.black.opacity(0.5)).cornerRadius(16)
            }
            if zoomFactor > 1.05 {
                Text(String(format: "%.1fx", zoomFactor))
                    .font(.footnote).foregroundColor(.white)
            }
        }
    }

    // MARK: - 快门钮
    private var shutterBar: some View {
        HStack {
            Spacer()
            Button {
                camera.capturePhoto()
            } label: {
                ZStack {
                    Circle().stroke(Color.white, lineWidth: 4).frame(width: 72, height: 72)
                    Circle().fill(Color.white).frame(width: 60, height: 60)
                }
            }
            Spacer()
        }
        .padding(.top, 6)
    }
}
