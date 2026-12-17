import AVFoundation
import AVKit
import CoreMotion
import SwiftUI

/// 取景预览层。把 layer 交给 CameraManager 做坐标换算（点按对焦所见即所得）。
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let isFrontCamera: Bool
    let onLayerReady: (AVCaptureVideoPreviewLayer) -> Void
    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.videoPreviewLayer.session = session
        view.videoPreviewLayer.videoGravity = .resizeAspectFill
        onLayerReady(view.videoPreviewLayer)
        return view
    }
    func updateUIView(_ uiView: PreviewView, context: Context) {
        // 换镜头会重建连接，每次更新都重新套竖屏方向与前置镜像
        if let connection = uiView.videoPreviewLayer.connection {
            CameraManager.configure(connection, mirrored: isFrontCamera)
        }
    }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var videoPreviewLayer: AVCaptureVideoPreviewLayer {
            layer as! AVCaptureVideoPreviewLayer
        }
    }
}

/// 水平仪（原生相机同款：接近水平时变黄）
final class LevelMonitor: ObservableObject {
    @Published var rollDegrees: Double = 0
    private let motion = CMMotionManager()
    func start() {
        guard motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 30.0
        motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let data else { return }
            // 竖屏握持时用重力 x/y 算横滚角
            let g = data.gravity
            self?.rollDegrees = atan2(g.x, -g.y) * 180 / .pi
        }
    }
    func stop() { motion.stopDeviceMotionUpdates() }
}

private enum ParamKind: String, CaseIterable {
    case shutter = "快门"
    case iso = "ISO"
    case whiteBalance = "色温"
}

struct ContentView: View {
    @StateObject private var camera = CameraManager()
    @StateObject private var level = LevelMonitor()
    @State private var focusPoint: CGPoint? = nil
    @State private var focusLocked = false
    @State private var showGrid = false
    @State private var showLevel = false
    @State private var selectedParam: ParamKind = .shutter
    @State private var zoomFactor: CGFloat = 1.0
    @State private var lastZoomFactor: CGFloat = 1.0
    @State private var countdown: Int? = nil
    @State private var shutterPressed = false
    @State private var burstTask: Task<Void, Never>? = nil
    @State private var pressStart: Date? = nil
    @State private var showFormatPicker = false
    @State private var shutterBlink = false
    @State private var focusScale: CGFloat = 1.0
    @State private var focusFadeTask: Task<Void, Never>? = nil
    @State private var biasDragStart: Float? = nil
    @State private var showParams = true
    @State private var thumbScale: CGFloat = 1.0
    @State private var flipRotation: Double = 0

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    topBar
                        .frame(height: 54)
                    viewfinder(maxWidth: geo.size.width,
                               maxHeight: geo.size.height - 54 - 52 - (showParams ? 100 : 0) - 104)
                    lensBar.frame(height: 52)
                    if showParams {
                        parameterBar.frame(height: 100)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    shutterBar.frame(height: 104)
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .background(Color.black)

                if showFormatPicker {
                    formatPickerOverlay(width: geo.size.width)
                }
            }
        }
        .ignoresSafeArea(.container, edges: .bottom)
        .statusBarHidden(true)
        // 实体键拍照：Camera Control / 音量下 / 操作按钮走 primary，音量上走 secondary，
        // 两边都触发同一拍照流程；只在相机已授权运行时启用
        .hardwareCapture(enabled: camera.isAuthorized && camera.isRunning) {
            hardwareShutter()
        }
        .onAppear {
            camera.requestAuthorizationAndStart()
            level.start()
        }
        .onDisappear { level.stop() }
        .onChange(of: camera.format) { _, newFormat in
            if !newFormat.livePhotoAllowed { camera.livePhotoOn = false }
            if newFormat.isProRAW && camera.aspect != .fourThree {
                camera.aspect = .fourThree
                camera.statusMessage = "ProRAW 锁定 4:3（裁切会破坏 RAW 数据）"
            }
        }
        .onChange(of: camera.lastSavedInfo) { _, _ in
            thumbScale = 0.55
            withAnimation(.spring(response: 0.4, dampingFraction: 0.65)) {
                thumbScale = 1.0
            }
        }
        .onChange(of: camera.aspect) { _, newAspect in
            camera.aspectDidChange()
            if newAspect != .fourThree && camera.livePhotoOn {
                camera.livePhotoOn = false
                camera.statusMessage = "实况只在 4:3 下可用，已关闭"
            }
        }
    }

    // MARK: - 取景框：按宽高比定框，上下左右黑边放控件，所见即所得
    private func viewfinder(maxWidth: CGFloat, maxHeight: CGFloat) -> some View {
        let ratio = camera.aspect.portraitRatio // 宽/高
        let width = min(maxWidth, maxHeight * ratio)
        let height = width / ratio
        return ZStack {
            Color.black
            if camera.isAuthorized {
                CameraPreview(session: camera.session,
                              isFrontCamera: camera.isFrontCamera) { layer in
                    camera.previewLayer = layer
                }
                .frame(width: width, height: height)
                .clipped()
                .overlay { gridOverlay(width: width, height: height) }
                .overlay { levelOverlay(width: width) }
                .overlay { focusOverlay }
                .overlay {
                    // 快门帘幕感：按快门瞬间取景框黑闪一下（原生同款）
                    Color.black.opacity(shutterBlink ? 1 : 0)
                        .allowsHitTesting(false)
                }
                .overlay {
                    if let countdown {
                        Text("\(countdown)")
                            .font(.system(size: 96, weight: .thin))
                            .foregroundColor(.white)
                            .shadow(radius: 8)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { location in
                    focusPoint = location
                    focusLocked = false
                    // 原生对焦框动画：大框收缩定格，停留后淡出
                    focusScale = 1.45
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.72)) {
                        focusScale = 1.0
                    }
                    focusFadeTask?.cancel()
                    focusFadeTask = Task {
                        try? await Task.sleep(nanoseconds: 1_600_000_000)
                        guard !Task.isCancelled else { return }
                        await MainActor.run {
                            if !focusLocked { focusPoint = nil }
                        }
                    }
                    camera.focus(atLayerPoint: location, in: CGSize(width: width, height: height))
                }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 40)
                        .onEnded { value in
                            // 原生：上滑展开控制栏，下滑收起
                            if value.translation.height < -40 && abs(value.translation.width) < 60 {
                                withAnimation(.easeOut(duration: 0.22)) { showParams = true }
                            } else if value.translation.height > 40 && abs(value.translation.width) < 60 {
                                withAnimation(.easeOut(duration: 0.22)) { showParams = false }
                            }
                        }
                )
                .gesture(
                    LongPressGesture(minimumDuration: 0.6)
                        .sequenced(before: DragGesture(minimumDistance: 0))
                        .onEnded { value in
                            if case .second(true, let drag) = value, let drag {
                                focusPoint = drag.location
                                focusLocked = true
                                focusFadeTask?.cancel()
                                focusScale = 1.0
                                camera.lockFocusExposure(
                                    atLayerPoint: drag.location,
                                    in: CGSize(width: width, height: height))
                            }
                        }
                )
                .gesture(
                    MagnificationGesture()
                        .onChanged { value in
                            zoomFactor = min(max(lastZoomFactor * value, 1), 10)
                            camera.setZoom(factor: zoomFactor)
                        }
                        .onEnded { _ in lastZoomFactor = zoomFactor }
                )
            } else {
                VStack(spacing: 12) {
                    Text("需要相机权限").foregroundColor(.white)
                    Text(camera.statusMessage).foregroundColor(.gray).font(.footnote)
                }
                .frame(width: width, height: height)
            }
            // 状态提示贴在取景框底部，不挤控件
            VStack {
                Spacer()
                if !camera.statusMessage.isEmpty {
                    Text(camera.statusMessage)
                        .font(.footnote).foregroundColor(.white)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Color.black.opacity(0.55))
                        .cornerRadius(12)
                        .padding(.bottom, 8)
                }
            }
            .frame(width: width, height: height)
            .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func gridOverlay(width: CGFloat, height: CGFloat) -> some View {
        if showGrid {
            Path { path in
                for i in 1...2 {
                    let x = width * CGFloat(i) / 3
                    path.move(to: CGPoint(x: x, y: 0)); path.addLine(to: CGPoint(x: x, y: height))
                    let y = height * CGFloat(i) / 3
                    path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: width, y: y))
                }
            }
            .stroke(Color.white.opacity(0.35), lineWidth: 0.5)
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func levelOverlay(width: CGFloat) -> some View {
        if showLevel {
            let isLevel = abs(level.rollDegrees) < 1.0
            HStack(spacing: 6) {
                Rectangle().fill(isLevel ? Color.yellow : Color.white)
                    .frame(width: 36, height: 1.5)
                Rectangle().fill(isLevel ? Color.yellow : Color.white)
                    .frame(width: 36, height: 1.5)
            }
            .rotationEffect(.degrees(-level.rollDegrees))
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var focusOverlay: some View {
        if let focusPoint {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 2)
                    .stroke(Color.yellow, lineWidth: 1.5)
                    .frame(width: 72, height: 72)
                    .scaleEffect(focusScale)
                    .overlay(alignment: .top) {
                        if focusLocked {
                            Text("自动曝光/自动对焦锁定")
                                .font(.caption2.bold()).foregroundColor(.yellow)
                                .offset(y: -20).fixedSize()
                        }
                    }
                // 曝光小太阳（原生同款：对焦框旁竖滑杆）
                if !camera.manualExposure {
                    // 原生小太阳：上下拖动调曝光补偿，太阳随之移动
                    Image(systemName: "sun.max.fill")
                        .font(.body).foregroundColor(.yellow)
                        .frame(width: 36, height: 72)
                        .contentShape(Rectangle())
                        .offset(y: CGFloat(-camera.exposureBias) * 14)
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { value in
                                    if biasDragStart == nil { biasDragStart = camera.exposureBias }
                                    let bias = (biasDragStart ?? 0)
                                        - Float(value.translation.height) / 45
                                    camera.setExposureBias(min(max(bias, -2), 2))
                                    focusFadeTask?.cancel()
                                }
                                .onEnded { _ in biasDragStart = nil }
                        )
                }
            }
            .position(x: focusPoint.x + 20, y: focusPoint.y)
        }
    }

    // MARK: - 顶部控制栏（原生：格式胶囊 + 一排小图标，全部 44pt 点击区）
    private var topBar: some View {
        HStack(spacing: 2) {
            // 格式胶囊：点击区放大，点开自定义大面板（不用系统 Menu，行太小易误触）
            Button {
                withAnimation(.easeOut(duration: 0.18)) {
                    showFormatPicker.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Text(camera.format.pillText)
                        .font(.subheadline.bold()).foregroundColor(.white)
                    Image(systemName: showFormatPicker ? "chevron.up" : "chevron.down")
                        .font(.caption.bold()).foregroundColor(.white)
                }
                .padding(.horizontal, 14)
                .frame(minWidth: 76, minHeight: 48)
                .background(Color.white.opacity(showFormatPicker ? 0.32 : 0.18))
                .cornerRadius(18)
                .contentShape(Rectangle())
            }

            if camera.livePhotoAllowedNow {
                topIcon(camera.livePhotoOn ? "livephoto" : "livephoto.slash",
                        color: camera.livePhotoOn ? .yellow : .white) {
                    camera.livePhotoOn.toggle()
                }
            }
            topIcon(camera.flashMode == .off ? "bolt.slash" : "bolt.fill",
                    color: camera.flashMode == .off ? .white : .yellow) {
                switch camera.flashMode {
                case .off: camera.flashMode = .on
                case .on: camera.flashMode = .auto
                default: camera.flashMode = .off
                }
            }
            // 宽高比循环：4:3 -> 1:1 -> 16:9（原生同款）
            if !camera.format.isProRAW {
                Button {
                    camera.aspect = camera.aspect.next
                } label: {
                    Text(camera.aspect.rawValue)
                        .font(.footnote.bold()).foregroundColor(.white)
                        .frame(minWidth: 48, minHeight: 48)
                        .contentShape(Rectangle())
                }
            }
            // 计时器循环：关 -> 3s -> 10s（原生同款）
            Button {
                camera.timerSeconds = camera.timerSeconds == 0 ? 3
                    : (camera.timerSeconds == 3 ? 10 : 0)
            } label: {
                ZStack {
                    Image(systemName: "timer")
                        .foregroundColor(camera.timerSeconds == 0 ? .white : .yellow)
                    if camera.timerSeconds > 0 {
                        Text("\(camera.timerSeconds)s")
                            .font(.caption2.bold()).foregroundColor(.yellow)
                            .offset(y: 14)
                    }
                }
                .frame(minWidth: 48, minHeight: 48)
                .contentShape(Rectangle())
            }
            topIcon("grid", color: showGrid ? .yellow : .white) { showGrid.toggle() }
            topIcon("level", color: showLevel ? .yellow : .white) { showLevel.toggle() }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
    }

    private func topIcon(_ name: String, color: Color,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.body)
                .foregroundColor(color)
                .frame(minWidth: 48, minHeight: 48)
                .contentShape(Rectangle())
        }
    }

    // MARK: - 格式选择面板（自定义大按钮，整行可点，替代系统 Menu）
    private func formatPickerOverlay(width: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            // 半透明遮罩：点面板外任意处收起
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeOut(duration: 0.18)) {
                        showFormatPicker = false
                    }
                }

            VStack(spacing: 0) {
                ForEach(Array(CaptureFormat.allCases.enumerated()), id: \.element.id) { index, f in
                    let selected = camera.format == f
                    Button {
                        camera.format = f
                        withAnimation(.easeOut(duration: 0.18)) {
                            showFormatPicker = false
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "checkmark")
                                .font(.body.bold())
                                .foregroundColor(.yellow)
                                .opacity(selected ? 1 : 0)
                                .frame(width: 24)
                            Text(f.rawValue)
                                .font(.title3.weight(selected ? .bold : .regular))
                                .foregroundColor(selected ? .yellow : .white)
                            Spacer()
                            if f.livePhotoAllowed {
                                Text("可实况")
                                    .font(.caption).foregroundColor(.gray)
                            }
                        }
                        .padding(.horizontal, 18)
                        .frame(maxWidth: .infinity, minHeight: 60)
                        .background(selected ? Color.white.opacity(0.14) : Color.clear)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if index < CaptureFormat.allCases.count - 1 {
                        Divider()
                            .background(Color.white.opacity(0.15))
                            .padding(.leading, 54)
                    }
                }
            }
            .frame(width: min(width - 24, 320))
            .background(Color(white: 0.16).opacity(0.97))
            .cornerRadius(18)
            .overlay(RoundedRectangle(cornerRadius: 18)
                .stroke(Color.white.opacity(0.18), lineWidth: 1))
            .shadow(color: .black.opacity(0.5), radius: 16, y: 6)
            .padding(.leading, 12)
            .padding(.top, 58)
        }
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    // MARK: - 焦段钮（原生：取景框下方圆钮，选中变黄放大）
    private var lensBar: some View {
        HStack(spacing: 14) {
            if camera.isFrontCamera {
                Text("前置")
                    .font(.footnote.bold()).foregroundColor(.yellow)
                    .frame(width: 48, height: 48)
                    .background(Color.white.opacity(0.18)).clipShape(Circle())
            } else {
                lensButton("0.5", active: camera.lens == .ultraWide) {
                    zoomFactor = 1; lastZoomFactor = 1
                    camera.switchLens(to: .ultraWide)
                }
                lensButton("1", active: camera.lens == .wide && zoomFactor < 1.9) {
                    zoomFactor = 1; lastZoomFactor = 1
                    camera.switchLens(to: .wide)
                    camera.setZoom(factor: 1)
                }
                lensButton("2", active: camera.lens == .wide && zoomFactor >= 1.9) {
                    if camera.lens != .wide { camera.switchLens(to: .wide) }
                    zoomFactor = 2; lastZoomFactor = 2
                    camera.setZoom(factor: 2)
                }
                lensButton("4", active: camera.lens == .telephoto) {
                    zoomFactor = 1; lastZoomFactor = 1
                    camera.switchLens(to: .telephoto)
                }
                // 微距钮（原生自动微距的等效手动入口：切超广角近拍）
                Button {
                    zoomFactor = 1; lastZoomFactor = 1
                    camera.switchLens(to: .ultraWide)
                    camera.statusMessage = "微距：已切超广角，贴近主体拍"
                } label: {
                    Image(systemName: "camera.macro")
                        .foregroundColor(camera.lens == .ultraWide ? .yellow : .white)
                        .frame(width: 48, height: 48)
                        .contentShape(Rectangle())
                }
            }
            if zoomFactor > 1.05 {
                Text(String(format: "%.1fx", zoomFactor))
                    .font(.footnote.bold()).foregroundColor(.yellow)
            }
        }
    }

    private func lensButton(_ text: String, active: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text)
                .font(active ? .footnote.bold() : .caption.bold())
                .foregroundColor(active ? .yellow : .white)
                .frame(width: 48, height: 48)
                .background(Color.white.opacity(active ? 0.22 : 0.12))
                .clipShape(Circle())
                .contentShape(Circle())
        }
    }

    // MARK: - 手动参数条（我们的特色：点选参数，横滑调节）
    private var parameterBar: some View {
        VStack(spacing: 4) {
            HStack(spacing: 10) {
                ForEach(ParamKind.allCases, id: \.self) { kind in
                    Button {
                        selectedParam = kind
                    } label: {
                        VStack(spacing: 1) {
                            Text(kind.rawValue).font(.caption2).foregroundColor(.gray)
                            Text(paramValueText(kind))
                                .font(.footnote.bold())
                                .foregroundColor(selectedParam == kind ? .yellow : .white)
                        }
                        .frame(minWidth: 64, minHeight: 44)
                        .background(Color.white.opacity(selectedParam == kind ? 0.16 : 0.07))
                        .cornerRadius(10)
                        .contentShape(Rectangle())
                    }
                }
                Spacer()
                Button {
                    camera.setManualExposure(!camera.manualExposure)
                } label: {
                    VStack(spacing: 1) {
                        Text("曝光").font(.caption2).foregroundColor(.gray)
                        Text(camera.manualExposure ? "M" : "自动")
                            .font(.footnote.bold())
                            .foregroundColor(camera.manualExposure ? .yellow : .white)
                    }
                    .frame(minWidth: 56, minHeight: 44)
                    .background(Color.white.opacity(camera.manualExposure ? 0.16 : 0.07))
                    .cornerRadius(10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Button {
                    camera.setManualWhiteBalance(!camera.manualWhiteBalance)
                } label: {
                    VStack(spacing: 1) {
                        Text("白平衡").font(.caption2).foregroundColor(.gray)
                        Text(camera.manualWhiteBalance ? "M" : "自动")
                            .font(.footnote.bold())
                            .foregroundColor(camera.manualWhiteBalance ? .yellow : .white)
                    }
                    .frame(minWidth: 56, minHeight: 44)
                    .background(Color.white.opacity(camera.manualWhiteBalance ? 0.16 : 0.07))
                    .cornerRadius(10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            paramSlider.frame(height: 44).tint(.yellow)
        }
        .padding(.horizontal, 14)
    }

    private func paramValueText(_ kind: ParamKind) -> String {
        switch kind {
        case .shutter: return camera.manualExposure ? shutterText : "自动"
        case .iso: return camera.manualExposure ? "\(Int(camera.iso))" : "自动"
        case .whiteBalance:
            return camera.manualWhiteBalance ? "\(Int(camera.colorTemperature))K" : "自动"
        }
    }

    @ViewBuilder
    private var paramSlider: some View {
        switch selectedParam {
        case .shutter:
            HStack {
                Text("快门").font(.footnote).foregroundColor(.gray)
                Slider(value: Binding(
                    get: { log2(camera.manualExposure ? camera.shutterSeconds : camera.actualShutterSeconds) },
                    set: {
                        camera.shutterSeconds = pow(2, $0)
                        if !camera.manualExposure { camera.manualExposure = true }
                        camera.applyManualSettings()
                    }
                ), in: log2(1.0 / 8000.0)...log2(1.0))
                Text(shutterText).font(.footnote.bold()).foregroundColor(.white)
                    .frame(width: 56, alignment: .trailing)
            }
        case .iso:
            HStack {
                Text("ISO").font(.footnote).foregroundColor(.gray)
                Slider(value: Binding(
                    get: { log2(Double(camera.manualExposure ? camera.iso : camera.actualISO)) },
                    set: {
                        camera.iso = Float(pow(2, $0))
                        if !camera.manualExposure { camera.manualExposure = true }
                        camera.applyManualSettings()
                    }
                ), in: log2(25.0)...log2(3200.0))
                Text("\(Int(camera.iso))").font(.footnote.bold()).foregroundColor(.white)
                    .frame(width: 56, alignment: .trailing)
            }
        case .whiteBalance:
            HStack {
                Text("色温").font(.footnote).foregroundColor(.gray)
                Slider(value: Binding(
                    get: { Double(camera.manualWhiteBalance ? camera.colorTemperature : camera.actualColorTemperature) },
                    set: {
                        camera.colorTemperature = Float($0)
                        if !camera.manualWhiteBalance { camera.manualWhiteBalance = true }
                        camera.applyManualSettings()
                    }
                ), in: 2500...8000)
                Text("\(Int(camera.manualWhiteBalance ? camera.colorTemperature : camera.actualColorTemperature))K").font(.footnote.bold())
                    .foregroundColor(.white).frame(width: 56, alignment: .trailing)
            }
        }
    }

    private var shutterText: String {
        if camera.shutterSeconds >= 1 {
            return String(format: "%.0fs", camera.shutterSeconds)
        }
        return "1/\(Int((1.0 / camera.shutterSeconds).rounded()))"
    }

    // MARK: - 底部：相册缩略图 / 大快门 / 翻转相机（原生同款）
    private var shutterBar: some View {
        HStack {
            // 相册缩略图，点开系统相册
            Button {
                if let url = URL(string: "photos-redirect://") {
                    UIApplication.shared.open(url)
                }
            } label: {
                Group {
                    if let thumb = camera.lastThumbnail {
                        Image(uiImage: thumb).resizable().scaledToFill()
                    } else {
                        Image(systemName: "photo.on.rectangle")
                            .foregroundColor(.white)
                    }
                }
                .frame(width: 48, height: 48)
                .scaleEffect(thumbScale)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.white.opacity(0.6), lineWidth: 1))
                .contentShape(Rectangle())
            }
            .frame(width: 72, height: 72)

            Spacer()
            // 快门：点按拍一张，长按连拍（原生同款手势）
            ZStack {
                Circle().stroke(Color.white, lineWidth: 5).frame(width: 76, height: 76)
                Circle().fill(Color.white)
                    .frame(width: shutterPressed ? 52 : 62,
                           height: shutterPressed ? 52 : 62)
            }
            .frame(width: 88, height: 88)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if pressStart == nil {
                            pressStart = Date()
                            shutterPressed = true
                            burstTask = Task {
                                try? await Task.sleep(nanoseconds: 450_000_000)
                                guard !Task.isCancelled else { return }
                                // 长按进入连拍，每 0.5 秒一张
                                while !Task.isCancelled {
                                    await MainActor.run { triggerShutterFeedback(); camera.capturePhoto() }
                                    try? await Task.sleep(nanoseconds: 500_000_000)
                                }
                            }
                        }
                    }
                    .onEnded { _ in
                        let held = pressStart.map { Date().timeIntervalSince($0) } ?? 0
                        burstTask?.cancel(); burstTask = nil
                        pressStart = nil
                        shutterPressed = false
                        if held < 0.45 {
                            shutterTapped()
                        }
                    }
            )
            Spacer()

            // 翻转相机
            Button {
                withAnimation(.spring(response: 0.45, dampingFraction: 0.75)) {
                    flipRotation += 180
                }
                camera.toggleFrontCamera()
                zoomFactor = 1; lastZoomFactor = 1
                focusPoint = nil; focusLocked = false
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath.camera")
                    .font(.title3).foregroundColor(.white)
                    .rotationEffect(.degrees(flipRotation))
                    .frame(width: 56, height: 56)
                    .background(Color.white.opacity(0.16))
                    .clipShape(Circle())
                    .contentShape(Circle())
            }
            .frame(width: 72, height: 72)
        }
        .padding(.horizontal, 26)
        .overlay(alignment: .bottom) {
            if !camera.lastSavedInfo.isEmpty {
                Text(camera.lastSavedInfo)
                    .font(.caption2).foregroundColor(.gray)
                    .offset(y: 2)
            }
        }
    }

    private func shutterTapped() {
        guard countdown == nil else { return }
        if camera.timerSeconds > 0 {
            Task {
                for remaining in stride(from: camera.timerSeconds, through: 1, by: -1) {
                    await MainActor.run { countdown = remaining }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
                await MainActor.run {
                    countdown = nil
                    triggerShutterFeedback()
                    camera.capturePhoto()
                }
            }
        } else {
            triggerShutterFeedback()
            camera.capturePhoto()
        }
    }

    /// 实体键拍照：与屏幕快门同一流程（黑闪震动、等对焦停稳、引闪钩子），
    /// 不走计时器，按下即拍（原生实体键也是直接触发）
    private func hardwareShutter() {
        guard countdown == nil else { return }
        triggerShutterFeedback()
        camera.capturePhoto()
    }

    /// 快门反馈：取景框黑闪约 120 毫秒 + 触感震动（原生同款）
    private func triggerShutterFeedback() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        withAnimation(.easeOut(duration: 0.05)) { shutterBlink = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.07) {
            withAnimation(.easeIn(duration: 0.12)) { shutterBlink = false }
        }
    }
}


/// SwiftUI 实体键接口（iOS 18+ onCameraCaptureEvent，底层 AVCaptureEventInteraction）：
/// primary = Camera Control / 音量下 / 操作按钮，secondary = 音量上。
/// 松开（.ended）才触发，与原生一致；低版本系统无此接口，静默跳过。
private extension View {
    @ViewBuilder
    func hardwareCapture(enabled: Bool, action: @escaping () -> Void) -> some View {
        if #available(iOS 18.0, *) {
            self.onCameraCaptureEvent(isEnabled: enabled,
                primaryAction: { event in
                    if event.phase == .ended { action() }
                },
                secondaryAction: { event in
                    if event.phase == .ended { action() }
                })
        } else {
            self
        }
    }
}
