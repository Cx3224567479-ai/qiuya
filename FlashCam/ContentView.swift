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
    case temperature = "色温"
    case exposure = "曝光"
    case whiteBalance = "白平衡"
}

struct ContentView: View {
    @StateObject private var camera = CameraManager()
    @StateObject private var level = LevelMonitor()
    @State private var focusPoint: CGPoint? = nil
    @State private var focusLocked = false
    @AppStorage("showGrid") private var showGrid = false
    @AppStorage("showLevel") private var showLevel = false
    @State private var selectedParam: ParamKind = .shutter
    @State private var activeDial: ParamKind? = nil
    @State private var lastDialTick: Int = -1
    @State private var pinchBaseZoom: CGFloat? = nil
    @State private var burstCount = 0
    @State private var countdownTask: Task<Void, Never>? = nil
    @State private var dialStartFraction: Double? = nil
    @State private var dialStartAngle: Double? = nil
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
    // 取景框统一手势状态：点按/长按锁定/上下滑共用一个 DragGesture，
    // 不再多个手势互相抢（旧版点按、长按、滑动、捏合四路竞争，点击经常被吞）
    @State private var vfPressActive = false
    @State private var vfPressID = 0
    @State private var vfLongFired = false
    @State private var vfPressCancelled = false
    @State private var vfTimerTask: Task<Void, Never>? = nil
    @State private var pinchActive = false
    // 参数按钮统一手势状态：点按切换、长按出拨盘共用一个 DragGesture
    @State private var paramPressKind: ParamKind? = nil
    @State private var paramPressID = 0
    @State private var paramPressCancelled = false
    @State private var paramTimerTask: Task<Void, Never>? = nil

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    topBar
                        .frame(height: 54)
                    viewfinder(maxWidth: geo.size.width,
                               maxHeight: geo.size.height - 54 - 52 - (showParams ? 56 : 0) - 104)
                    lensBar.frame(height: 52)
                    if showParams {
                        parameterBar.frame(height: 56)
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
            if showLevel { level.start() }
        }
        .onDisappear { level.stop() }
        .onChange(of: showLevel) { on in
            if on { level.start() } else { level.stop() }
        }
        .onChange(of: camera.format) { newFormat in
            camera.formatDidChange()
            // 实况意图保留：切回 HEIC 12 自动恢复，不清掉用户开关
            if newFormat.isProRAW && camera.aspect != .fourThree {
                camera.aspect = .fourThree
                camera.statusMessage = "ProRAW 锁定 4:3（裁切会破坏 RAW 数据）"
            }
            camera.persistSettings()
        }
        .onChange(of: camera.livePhotoOn) { _ in camera.persistSettings() }
        .onChange(of: camera.flashMode) { _ in camera.persistSettings() }
        .onChange(of: camera.timerSeconds) { _ in camera.persistSettings() }
        .onChange(of: camera.statusMessage) { message in
            // 普通提示 3 秒自动消失，不常驻遮挡取景
            guard !message.isEmpty else { return }
            Task {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                await MainActor.run {
                    if camera.statusMessage == message { camera.statusMessage = "" }
                }
            }
        }
        .onChange(of: camera.lastSavedInfo) { _ in
            thumbScale = 0.55
            withAnimation(.spring(response: 0.4, dampingFraction: 0.65)) {
                thumbScale = 1.0
            }
        }
        .onChange(of: camera.aspect) { _ in
            camera.aspectDidChange()
            camera.persistSettings()
        }
        .onChange(of: camera.focusResetCounter) { _ in
            // 切焦段/翻转/前置构图变化后，旧对焦框和锁定标记立即清掉
            focusPoint = nil
            focusLocked = false
            focusFadeTask?.cancel()
        }
    }

    // MARK: - 取景框：按宽高比定框，上下左右黑边放控件，所见即所得
    private func viewfinder(maxWidth: CGFloat, maxHeight: CGFloat) -> some View {
        let ratio = camera.frameRatio // 宽/高（前置横置时横过来）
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
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
                // 统一手势：点按对焦 / 长按 0.6 秒锁定 / 上下滑展开收起参数条，
                // 一个 DragGesture 内按时长和位移分流，不再多手势竞争吞点击
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if !vfPressActive {
                                vfPressActive = true
                                vfLongFired = false
                                vfPressCancelled = pinchActive
                                vfPressID += 1
                                let id = vfPressID
                                let start = value.startLocation
                                vfTimerTask?.cancel()
                                vfTimerTask = Task {
                                    try? await Task.sleep(nanoseconds: 600_000_000)
                                    guard !Task.isCancelled else { return }
                                    await MainActor.run {
                                        guard vfPressActive, vfPressID == id,
                                              !pinchActive, !vfPressCancelled else { return }
                                        vfLongFired = true
                                        lockFocus(at: start, width: width, height: height)
                                    }
                                }
                            }
                            // 手指明显移动说明是滑动，不是长按，取消锁定计时
                            if abs(value.translation.width) > 12
                                || abs(value.translation.height) > 12 {
                                vfTimerTask?.cancel()
                            }
                        }
                        .onEnded { value in
                            vfPressActive = false
                            vfTimerTask?.cancel()
                            // 长按已锁定、或这次按压被捏合接管，松手不再触发点按/滑动
                            guard !vfLongFired, !vfPressCancelled, !pinchActive else { return }
                            if value.translation.height < -40
                                && abs(value.translation.width) < 60 {
                                withAnimation(.easeOut(duration: 0.22)) { showParams = true }
                            } else if value.translation.height > 40
                                && abs(value.translation.width) < 60 {
                                withAnimation(.easeOut(duration: 0.22)) { showParams = false }
                            } else if abs(value.translation.width) < 12
                                && abs(value.translation.height) < 12 {
                                tapFocus(at: value.startLocation,
                                         width: width, height: height)
                            }
                        }
                )
                .simultaneousGesture(
                    MagnificationGesture()
                        .onChanged { value in
                            // 捏合接管后取消这次单指按压，松手不误触对焦/滑动
                            pinchActive = true
                            vfPressCancelled = true
                            vfTimerTask?.cancel()
                            if pinchBaseZoom == nil { pinchBaseZoom = camera.deviceZoomFactor }
                            let target = (pinchBaseZoom ?? 1) * value
                            camera.setZoom(factor: min(max(target, camera.zoomRange.lowerBound),
                                                       camera.zoomRange.upperBound))
                        }
                        .onEnded { _ in
                            pinchActive = false
                            pinchBaseZoom = nil
                        }
                )
                // 对焦框/小太阳和前置两钮叠在手势层之上，按钮点击优先，不被取景手势抢
                .overlay { focusOverlay(width: width) }
                .overlay(alignment: .bottom) {
                    // 原生前置两圆钮在取景框内底部：扩/缩视野、横置/竖置
                    if camera.isFrontCamera {
                        HStack(spacing: 14) {
                            frontButton(camera.frontWide
                                        ? "arrow.down.right.and.arrow.up.left"
                                        : "arrow.up.left.and.arrow.down.right",
                                        active: camera.frontWide) {
                                camera.toggleFrontWide()
                            }
                            .accessibilityLabel(camera.frontWide ? "缩小视野" : "扩大视野")
                            // 1:1 横竖同构图，旋转钮无意义，藏起
                            if camera.aspect != .square {
                                frontButton("rectangle.portrait.rotate",
                                            active: camera.frontLandscape) {
                                    withAnimation(.easeInOut(duration: 0.25)) {
                                        camera.toggleFrontLandscape()
                                    }
                                }
                                .accessibilityLabel(camera.frontLandscape ? "竖置构图" : "横置构图")
                            }
                        }
                        .padding(.bottom, 12)
                    }
                }
            } else {
                VStack(spacing: 12) {
                    Text("需要相机权限").foregroundColor(.white)
                    Text(camera.statusMessage).foregroundColor(.gray).font(.footnote)
                    Button("打开设置") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .foregroundColor(.yellow)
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

    /// 点按对焦：对焦框动画 + 一次性扫描；点按同时解锁长按锁定
    private func tapFocus(at location: CGPoint, width: CGFloat, height: CGFloat) {
        focusPoint = location
        focusLocked = false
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

    /// 长按锁定：对焦框常驻，点按取景框解锁
    private func lockFocus(at location: CGPoint, width: CGFloat, height: CGFloat) {
        focusPoint = location
        focusLocked = true
        focusFadeTask?.cancel()
        focusScale = 1.0
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        camera.lockFocusExposure(atLayerPoint: location,
                                 in: CGSize(width: width, height: height))
    }

    private func clearFocusUI() {
        focusPoint = nil
        focusLocked = false
        focusFadeTask?.cancel()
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
    private func focusOverlay(width: CGFloat) -> some View {
        if let point = focusPoint {
            ZStack {
                RoundedRectangle(cornerRadius: 2)
                    .stroke(Color.yellow, lineWidth: 1.5)
                    .frame(width: 72, height: 72)
                    .scaleEffect(focusScale)
                    .allowsHitTesting(false)
                    .overlay(alignment: .top) {
                        if focusLocked {
                            Text(camera.manualExposure ? "自动对焦锁定" : "自动曝光/自动对焦锁定")
                                .font(.caption2.bold()).foregroundColor(.yellow)
                                .offset(y: -20).fixedSize()
                        }
                    }
                // 曝光小太阳：对焦框旁，靠右边缘时换到左侧，点击区 44 宽
                if !camera.manualExposure {
                    Image(systemName: "sun.max.fill")
                        .font(.body).foregroundColor(.yellow)
                        .frame(width: 44, height: 72)
                        .contentShape(Rectangle())
                        .offset(x: point.x > width - 110 ? -62 : 62,
                                y: CGFloat(-camera.exposureBias) * 14)
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { value in
                                    if biasDragStart == nil { biasDragStart = camera.exposureBias }
                                    let bias = (biasDragStart ?? 0)
                                        - Float(value.translation.height) / 45
                                    camera.setExposureBias(min(max(bias, -2), 2))
                                    focusFadeTask?.cancel()
                                }
                                .onEnded { _ in
                                    biasDragStart = nil
                                    focusFadeTask?.cancel()
                                    focusFadeTask = Task {
                                        try? await Task.sleep(nanoseconds: 1_600_000_000)
                                        guard !Task.isCancelled else { return }
                                        await MainActor.run {
                                            if !focusLocked { focusPoint = nil }
                                        }
                                    }
                                }
                        )
                }
            }
            .position(x: point.x, y: point.y)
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
                .frame(minWidth: 76, minHeight: 54)
                .background(Color.white.opacity(showFormatPicker ? 0.32 : 0.18))
                .cornerRadius(18)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if camera.livePhotoAllowedNow && camera.livePhotoSupported {
                topIcon(camera.livePhotoOn ? "livephoto" : "livephoto.slash",
                        color: camera.livePhotoOn ? .yellow : .white) {
                    camera.livePhotoOn.toggle()
                }
            }
            // 闪光灯只有强制开和关闭两档，不要自动；当前镜头不支持时灰显
            topIcon(camera.flashMode == .on && camera.flashSupported ? "bolt.fill" : "bolt.slash",
                    color: !camera.flashSupported ? .gray
                        : (camera.flashMode == .on ? .yellow : .white)) {
                camera.toggleFlash()
            }
            // 宽高比循环：4:3 -> 1:1 -> 16:9（原生同款）
            if !camera.format.isProRAW {
                Button {
                    clearFocusUI()
                    camera.aspect = camera.aspect.next
                } label: {
                    Text(camera.aspect.rawValue)
                        .font(.footnote.bold()).foregroundColor(.white)
                        .frame(minWidth: 48, minHeight: 54)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            // 计时器循环：关 -> 3s -> 10s（原生同款）
            Button {
                camera.timerSeconds = camera.timerSeconds == 0 ? 3
                    : (camera.timerSeconds == 3 ? 5
                       : (camera.timerSeconds == 5 ? 10 : 0))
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
                .frame(minWidth: 48, minHeight: 54)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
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
                .frame(minWidth: 48, minHeight: 54)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
                            if f.isProRAW && !camera.proRAWSupported {
                                Text("这颗镜头不支持")
                                    .font(.caption).foregroundColor(.gray)
                            } else if camera.isFrontCamera && f.targetMegapixels > 12 {
                                Text("前置最高约18MP")
                                    .font(.caption).foregroundColor(.gray)
                            } else if f.livePhotoAllowed {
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
                    .disabled(f.isProRAW && !camera.proRAWSupported)
                    .opacity(f.isProRAW && !camera.proRAWSupported ? 0.4 : 1)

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
        HStack(spacing: 10) {
            if camera.isFrontCamera {
                // 前置两钮在取景框内（原生同款），这里留空保持布局
                Color.clear.frame(height: 48)
            } else {
                if camera.availableLenses.contains(.ultraWide) {
                    lensButton("0.5", active: camera.lens == .ultraWide) {
                        camera.switchLens(to: .ultraWide, zoom: 1)
                    }
                }
                lensButton("1", active: camera.lens == .wide && camera.deviceZoomFactor < 1.9) {
                    camera.switchLens(to: .wide, zoom: 1)
                }
                lensButton("2", active: camera.lens == .wide && camera.deviceZoomFactor >= 1.9) {
                    camera.switchLens(to: .wide, zoom: 2)
                }
                if camera.availableLenses.contains(.telephoto) {
                    lensButton("4", active: camera.lens == .telephoto && camera.deviceZoomFactor < 1.9) {
                        camera.switchLens(to: .telephoto, zoom: 1)
                    }
                    lensButton("8", active: camera.lens == .telephoto && camera.deviceZoomFactor >= 1.9) {
                        camera.switchLens(to: .telephoto, zoom: 2)
                    }
                }
                // 微距钮（切超广角近拍，无超广角的机型藏起来）
                if camera.availableLenses.contains(.ultraWide) {
                Button {
                    clearFocusUI()
                    camera.switchLens(to: .ultraWide, zoom: 1)
                    camera.statusMessage = "微距：已切超广角，贴近主体拍"
                } label: {
                    Image(systemName: "camera.macro")
                        .foregroundColor(camera.lens == .ultraWide ? .yellow : .white)
                        .frame(width: 52, height: 52)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("微距")
                }
            }
            if !camera.isFrontCamera {
                let base: CGFloat = camera.lens == .ultraWide ? 0.5
                    : (camera.lens == .telephoto ? 4 : 1)
                let equivalent = base * camera.deviceZoomFactor
                if abs(equivalent - round(equivalent)) > 0.05 {
                    Text(String(format: "%.1fx", equivalent))
                        .font(.footnote.bold()).foregroundColor(.yellow)
                }
            }
            if burstCount > 0 {
                Text("连拍 \(burstCount)")
                    .font(.footnote.bold()).foregroundColor(.yellow)
            }
        }
    }

    private func lensButton(_ text: String, active: Bool,
                            action: @escaping () -> Void) -> some View {
        Button {
            clearFocusUI()
            action()
        } label: {
            Text(text)
                .font(active ? .footnote.bold() : .caption.bold())
                .foregroundColor(active ? .yellow : .white)
                .frame(width: 48, height: 48)
                .background(Color.white.opacity(active ? 0.22 : 0.12))
                .clipShape(Circle())
                .frame(width: 52, height: 52)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func frontButton(_ icon: String, active: Bool,
                             action: @escaping () -> Void) -> some View {
        Button {
            clearFocusUI()
            action()
        } label: {
            Image(systemName: icon)
                .font(.body.bold())
                .foregroundColor(active ? .yellow : .white)
                .frame(width: 48, height: 48)
                .background(Color.black.opacity(0.55))
                .clipShape(Circle())
                .frame(width: 56, height: 56)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 手动参数条（五按钮各自长按出半圆拨盘，仿苹果弧形调节）
    private var parameterBar: some View {
        GeometryReader { geo in
            let spacing: CGFloat = 8
            let buttonWidth = (geo.size.width - spacing * 4) / 5
            ZStack(alignment: .topLeading) {
                HStack(spacing: spacing) {
                    ForEach(Array(ParamKind.allCases.enumerated()), id: \.element) { index, kind in
                        paramButton(kind: kind, index: index,
                                    buttonWidth: buttonWidth, barWidth: geo.size.width)
                            .frame(width: buttonWidth, height: 56)
                    }
                }
                .coordinateSpace(name: "paramBar")

                if let kind = activeDial,
                   let index = ParamKind.allCases.firstIndex(of: kind) {
                    let centerX = CGFloat(index) * (buttonWidth + spacing) + buttonWidth / 2
                    // 边缘按钮的半圆盘向内收，不出屏
                    let dialCenterX = min(max(centerX, 98), geo.size.width - 98)
                    dialView(kind: kind)
                        .offset(x: dialCenterX - 96, y: -112)
                        .transition(.scale(scale: 0.85, anchor: .bottom).combined(with: .opacity))
                        .allowsHitTesting(false)
                        .zIndex(10)
                }
            }
            .frame(width: geo.size.width, height: 56, alignment: .top)
        }
        .padding(.horizontal, 14)
    }

    private func paramButton(kind: ParamKind, index: Int,
                             buttonWidth: CGFloat, barWidth: CGFloat) -> some View {
        let isActive = activeDial == kind
        let isManual: Bool = {
            switch kind {
            case .shutter, .iso, .exposure: return camera.manualExposure
            case .temperature, .whiteBalance: return camera.manualWhiteBalance
            }
        }()
        return VStack(spacing: 1) {
            Text(kind.rawValue).font(.caption2).foregroundColor(.gray)
            Text(paramValueText(kind))
                .font(.footnote.bold())
                .foregroundColor(isActive || isManual ? .yellow : .white)
                .lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.white.opacity(isActive ? 0.24 : (selectedParam == kind ? 0.16 : 0.07)))
        .cornerRadius(10)
        .contentShape(Rectangle())
        // 统一手势：点按切换手动/自动，长按 0.35 秒出半圆拨盘拖动调节。
        // 旧版 onTapGesture + simultaneous 长按序列互相抢，点按经常不生效；
        // 快门/ISO/色温点按还只弹提示不切换功能，用户感知就是按钮坏了。
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named("paramBar"))
                .onChanged { value in
                    if activeDial == kind {
                        updateDial(kind: kind, index: index, buttonWidth: buttonWidth,
                                   barWidth: barWidth, location: value.location)
                        return
                    }
                    if paramPressKind != kind {
                        paramPressKind = kind
                        paramPressCancelled = false
                        paramPressID += 1
                        let id = paramPressID
                        paramTimerTask?.cancel()
                        paramTimerTask = Task {
                            try? await Task.sleep(nanoseconds: 350_000_000)
                            guard !Task.isCancelled else { return }
                            await MainActor.run {
                                guard paramPressKind == kind, paramPressID == id,
                                      !paramPressCancelled, activeDial == nil else { return }
                                withAnimation(.easeOut(duration: 0.18)) { activeDial = kind }
                                selectedParam = kind
                                lastDialTick = -1
                                dialStartFraction = nil
                                dialStartAngle = nil
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            }
                        }
                    } else if abs(value.translation.width) > 18
                        || abs(value.translation.height) > 18 {
                        // 还没长按够就明显移动：这次既不算点按也不出拨盘
                        paramPressCancelled = true
                        paramTimerTask?.cancel()
                    }
                }
                .onEnded { value in
                    paramTimerTask?.cancel()
                    if activeDial == kind {
                        // 拨盘松手只关拨盘，绝不顺带触发点按切换
                        withAnimation(.easeIn(duration: 0.15)) { activeDial = nil }
                        dialStartFraction = nil
                        dialStartAngle = nil
                    } else if paramPressKind == kind, !paramPressCancelled,
                              abs(value.translation.width) < 18,
                              abs(value.translation.height) < 18 {
                        tapParam(kind)
                    }
                    if paramPressKind == kind { paramPressKind = nil }
                    paramPressCancelled = false
                }
        )
    }

    /// 参数按钮点按：一致切换对应组的手动/自动，立刻生效并有状态反馈。
    /// 快门/ISO/曝光同属手动曝光组，色温/白平衡同属手动白平衡组；
    /// 调具体数值仍是长按半圆拨盘。
    private func tapParam(_ kind: ParamKind) {
        selectedParam = kind
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        switch kind {
        case .shutter, .iso, .exposure:
            camera.setManualExposure(!camera.manualExposure)
            camera.statusMessage = camera.manualExposure
                ? "手动曝光开，长按快门/ISO 沿半圆调节" : "自动曝光"
        case .temperature, .whiteBalance:
            camera.setManualWhiteBalance(!camera.manualWhiteBalance)
            camera.statusMessage = camera.manualWhiteBalance
                ? "手动白平衡开，长按色温沿半圆调节" : "自动白平衡"
        }
    }

    /// 手指在半圆弧上的角度换算成 0...1（左最小、右最大）
    private func updateDial(kind: ParamKind, index: Int, buttonWidth: CGFloat,
                            barWidth: CGFloat, location: CGPoint) {
        let spacing: CGFloat = 8
        let centerX = CGFloat(index) * (buttonWidth + spacing) + buttonWidth / 2
        let dialCenterX = min(max(centerX, 98), barWidth - 98)
        let dialCenterY: CGFloat = -12 // 半圆圆心在参数条上方
        // 手指还没抬进半圆区域时不改值，避免长按初始位置跳变
        guard location.y < dialCenterY - 6 else { return }
        let dx = Double(location.x - dialCenterX)
        let dy = Double(dialCenterY - location.y)
        // 靠近圆心角度不稳，死区内不改值
        guard hypot(dx, dy) > 28 else { return }
        var angle = atan2(dy, dx) * 180 / .pi // 右 0°、顶 90°、左 180°
        angle = min(max(angle, 0), 180)
        // 增量调节：以进入半圆时的角度和当前值为起点，不跳变
        if dialStartAngle == nil {
            dialStartAngle = angle
            dialStartFraction = dialFraction(kind)
        }
        let fraction = (dialStartFraction ?? 0)
            + ((dialStartAngle ?? angle) - angle) / 180
        setDialFraction(kind: kind, fraction: fraction)
        let tick = Int(fraction * 24)
        if tick != lastDialTick {
            lastDialTick = tick
            UISelectionFeedbackGenerator().selectionChanged()
        }
    }

    private func dialFraction(_ kind: ParamKind) -> Double {
        switch kind {
        case .shutter:
            let current = camera.manualExposure ? camera.shutterSeconds : camera.actualShutterSeconds
            let clamped = min(max(current, 1.0 / 8000.0), 1.0)
            return (log2(clamped) - log2(1.0 / 8000.0)) / (log2(1.0) - log2(1.0 / 8000.0))
        case .iso:
            let current = Double(camera.manualExposure ? camera.iso : camera.actualISO)
            let clamped = min(max(current, 25), 3200)
            return (log2(clamped) - log2(25.0)) / (log2(3200.0) - log2(25.0))
        case .temperature:
            let current = Double(camera.manualWhiteBalance ? camera.colorTemperature
                                                           : camera.actualColorTemperature)
            return (min(max(current, 2500), 8000) - 2500) / 5500
        case .exposure:
            return camera.manualExposure ? 0.75 : 0.25
        case .whiteBalance:
            return camera.manualWhiteBalance ? 0.75 : 0.25
        }
    }

    private func setDialFraction(kind: ParamKind, fraction: Double) {
        let f = min(max(fraction, 0), 1)
        switch kind {
        case .shutter:
            if !camera.manualExposure {
                camera.seedManualExposureFromActual()
                camera.manualExposure = true
                camera.formatDidChange()
            }
            camera.shutterSeconds = pow(2, log2(1.0 / 8000.0) + f * (log2(1.0) - log2(1.0 / 8000.0)))
            camera.applyManualSettings()
        case .iso:
            if !camera.manualExposure {
                camera.seedManualExposureFromActual()
                camera.manualExposure = true
                camera.formatDidChange()
            }
            camera.iso = Float(pow(2, log2(25.0) + f * (log2(3200.0) - log2(25.0))))
            camera.applyManualSettings()
        case .temperature:
            if !camera.manualWhiteBalance {
                camera.seedManualWhiteBalanceFromActual()
                camera.manualWhiteBalance = true
            }
            camera.colorTemperature = Float(2500 + f * 5500)
            camera.applyManualSettings()
        case .exposure:
            // 两档迟滞，中心附近不反复切换
            if f > 0.58 && !camera.manualExposure { camera.setManualExposure(true) }
            else if f < 0.42 && camera.manualExposure { camera.setManualExposure(false) }
        case .whiteBalance:
            if f > 0.58 && !camera.manualWhiteBalance { camera.setManualWhiteBalance(true) }
            else if f < 0.42 && camera.manualWhiteBalance { camera.setManualWhiteBalance(false) }
        }
    }

    private func dialValueText(_ kind: ParamKind) -> String {
        switch kind {
        case .shutter:
            let s = camera.manualExposure ? camera.shutterSeconds : camera.actualShutterSeconds
            if s >= 1 { return String(format: "%.0fs", s) }
            return s > 0 ? "1/\(Int((1.0 / s).rounded()))" : "自动"
        case .iso:
            return "\(Int(camera.manualExposure ? camera.iso : camera.actualISO))"
        case .temperature:
            return "\(Int(camera.manualWhiteBalance ? camera.colorTemperature : camera.actualColorTemperature))K"
        case .exposure:
            return camera.manualExposure ? "M" : "自动"
        case .whiteBalance:
            return camera.manualWhiteBalance ? "M" : "自动"
        }
    }

    /// 半圆弧形拨盘：深色半透明底、弧形刻度、黄色进度与指示点、中央数值
    private func dialView(kind: ParamKind) -> some View {
        let fraction = dialFraction(kind)
        let radius: CGFloat = 84
        let center = CGPoint(x: 96, y: 100)
        let angle = Angle(degrees: 180 - fraction * 180)
        let dot = CGPoint(x: center.x + radius * CGFloat(cos(angle.radians)),
                          y: center.y - radius * CGFloat(sin(angle.radians)))
        return ZStack {
            // 半圆底
            Path { path in
                path.move(to: CGPoint(x: center.x - radius - 10, y: center.y))
                path.addArc(center: center, radius: radius + 10,
                            startAngle: .degrees(180), endAngle: .degrees(0),
                            clockwise: false)
                path.closeSubpath()
            }
            .fill(Color.black.opacity(0.72))
            // 刻度
            ForEach(0...24, id: \.self) { i in
                let a = Angle(degrees: 180 - Double(i) / 24 * 180)
                let inner: CGFloat = i % 6 == 0 ? radius - 14 : radius - 8
                Path { path in
                    path.move(to: CGPoint(x: center.x + inner * CGFloat(cos(a.radians)),
                                          y: center.y - inner * CGFloat(sin(a.radians))))
                    path.addLine(to: CGPoint(x: center.x + radius * CGFloat(cos(a.radians)),
                                             y: center.y - radius * CGFloat(sin(a.radians))))
                }
                .stroke(Double(i) / 24 <= fraction ? Color.yellow : Color.white.opacity(0.45),
                        lineWidth: i % 6 == 0 ? 2.5 : 1.5)
            }
            // 黄色进度弧
            Path { path in
                path.addArc(center: center, radius: radius - 20,
                            startAngle: .degrees(180),
                            endAngle: .degrees(180 - fraction * 180),
                            clockwise: false)
            }
            .stroke(Color.yellow, lineWidth: 3)
            // 指示点
            Circle().fill(Color.yellow)
                .frame(width: 14, height: 14)
                .position(dot)
                .shadow(color: .black.opacity(0.5), radius: 3)
            // 中央数值
            VStack(spacing: 2) {
                Text(kind.rawValue).font(.caption2).foregroundColor(.gray)
                Text(dialValueText(kind)).font(.title3.bold()).foregroundColor(.white)
            }
            .position(x: center.x, y: center.y - 34)
            // 两端标签
            if kind == .exposure || kind == .whiteBalance {
                Text("自动").font(.caption.bold())
                    .foregroundColor(fraction < 0.5 ? .yellow : .gray)
                    .position(x: center.x - 52, y: center.y - 12)
                Text("M").font(.caption.bold())
                    .foregroundColor(fraction > 0.5 ? .yellow : .gray)
                    .position(x: center.x + 52, y: center.y - 12)
            }
        }
        .frame(width: 192, height: 108)
    }

    private func paramValueText(_ kind: ParamKind) -> String {
        switch kind {
        case .shutter: return camera.manualExposure ? shutterText : "自动"
        case .iso: return camera.manualExposure ? "\(Int(camera.iso))" : "自动"
        case .temperature:
            return camera.manualWhiteBalance ? "\(Int(camera.colorTemperature))K" : "自动"
        case .exposure: return camera.manualExposure ? "M" : "自动"
        case .whiteBalance: return camera.manualWhiteBalance ? "M" : "自动"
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
                .frame(width: 72, height: 72)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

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
            .accessibilityLabel("快门")
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        // 手指滑出快门区取消连拍
                        if hypot(value.translation.width, value.translation.height) > 70 {
                            burstTask?.cancel(); burstTask = nil
                            pressStart = nil
                            shutterPressed = false
                            burstCount = 0
                            return
                        }
                        if pressStart == nil {
                            pressStart = Date()
                            shutterPressed = true
                            burstCount = 0
                            burstTask = Task {
                                try? await Task.sleep(nanoseconds: 450_000_000)
                                guard !Task.isCancelled, countdown == nil else { return }
                                // 长按进入连拍，每 0.5 秒一张，显示计数
                                while !Task.isCancelled {
                                    await MainActor.run {
                                        burstCount += 1
                                        triggerShutterFeedback()
                                        camera.capturePhoto()
                                    }
                                    try? await Task.sleep(nanoseconds: 500_000_000)
                                }
                            }
                        }
                    }
                    .onEnded { value in
                        let held = pressStart.map { Date().timeIntervalSince($0) } ?? 0
                        let slidOut = hypot(value.translation.width,
                                            value.translation.height) > 70
                        burstTask?.cancel(); burstTask = nil
                        pressStart = nil
                        shutterPressed = false
                        burstCount = 0
                        if held < 0.45 && !slidOut {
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
                focusPoint = nil; focusLocked = false
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath.camera")
                    .font(.title3).foregroundColor(.white)
                    .rotationEffect(.degrees(flipRotation))
                    .frame(width: 56, height: 56)
                    .background(Color.white.opacity(0.16))
                    .clipShape(Circle())
                    .frame(width: 72, height: 72)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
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
        // 倒数中再点快门取消倒数
        if countdown != nil {
            countdownTask?.cancel(); countdownTask = nil
            countdown = nil
            camera.statusMessage = "计时器已取消"
            return
        }
        if camera.timerSeconds > 0 {
            countdownTask = Task {
                for remaining in stride(from: camera.timerSeconds, through: 1, by: -1) {
                    guard !Task.isCancelled else { return }
                    await MainActor.run { countdown = remaining }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    countdown = nil
                    countdownTask = nil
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
