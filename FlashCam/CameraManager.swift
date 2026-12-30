import AVFoundation
import ImageIO
import Photos
import UIKit
import UniformTypeIdentifiers

/// 拍摄格式档位
/// 原生相机的限制与本 App 的放宽（详见工程根目录 LIMITS.md）：
/// - 原生：48MP 只有主摄 1x，超广角/长焦/闪光/微距降 12MP。
///   本 App：每个镜头都按它支持的最大尺寸请求（iPhone 17 Pro Max 三摄均为 48MP），
///   开闪光灯也照样请求最大尺寸；系统若仍降级，界面会显示实际保存的像素数，不假装。
/// - 原生：ProRAW 不能实况、不能人像。系统硬限制（AVFoundation 规则写死），改不了。
/// - 原生：HEIF Max / ProRAW 不能实况。实况只在 HEIC 12MP 档提供。
enum CaptureFormat: String, CaseIterable, Identifiable {
    case heic12 = "HEIC 12MP"
    case heic48 = "HEIC 48MP"
    case proRAW12 = "ProRAW 12MP"
    case proRAW48 = "ProRAW 48MP"

    var id: String { rawValue }
    var isProRAW: Bool { self == .proRAW12 || self == .proRAW48 }
    var targetMegapixels: Double {
        switch self {
        case .heic12, .proRAW12: return 12
        case .heic48, .proRAW48: return 48
        }
    }
    /// 实况照片只在 12MP HEIC 档可用（系统限制）
    var livePhotoAllowed: Bool { self == .heic12 }
    /// 顶部胶囊短文案（原生同款：RAW 48 / HEIC 12）
    var pillText: String {
        switch self {
        case .heic12: return "HEIC 12"
        case .heic48: return "HEIC 48"
        case .proRAW12: return "RAW 12"
        case .proRAW48: return "RAW 48"
        }
    }
}

enum LensKind: String, CaseIterable, Identifiable {
    case ultraWide = "0.5x"
    case wide = "1x"
    case telephoto = "4x"
    var id: String { rawValue }
    var deviceType: AVCaptureDevice.DeviceType {
        switch self {
        case .ultraWide: return .builtInUltraWideCamera
        case .wide: return .builtInWideAngleCamera
        case .telephoto: return .builtInTelephotoCamera
        }
    }
}

/// 宽高比（原生同款三档，竖屏取景框比例；HEIC 拍后居中裁切到所选比例）
enum AspectRatio: String, CaseIterable, Identifiable {
    case fourThree = "4:3"
    case square = "1:1"
    case sixteenNine = "16:9"
    var id: String { rawValue }
    /// 竖屏取景框 宽/高
    var portraitRatio: CGFloat {
        switch self {
        case .fourThree: return 3.0 / 4.0
        case .square: return 1.0
        case .sixteenNine: return 9.0 / 16.0
        }
    }
    /// iOS 26 方形前置传感器的动态宽高比（竖置：4:3 即 3x4；横置不用转手机，裁 4x3）
    @available(iOS 26.0, *)
    func dynamicRatio(landscape: Bool) -> AVCaptureDevice.AspectRatio {
        switch self {
        case .fourThree: return landscape ? .ratio4x3 : .ratio3x4
        case .square: return .ratio1x1
        case .sixteenNine: return landscape ? .ratio16x9 : .ratio9x16
        }
    }
    /// 当前构图取景框 宽/高（前置横置时横过来）
    func frameRatio(landscape: Bool) -> CGFloat {
        landscape && self != .square ? 1.0 / portraitRatio : portraitRatio
    }
    var next: AspectRatio {
        switch self {
        case .fourThree: return .square
        case .square: return .sixteenNine
        case .sixteenNine: return .fourThree
        }
    }
}

final class CameraManager: NSObject, ObservableObject {
    // MARK: - 对外状态（界面绑定）
    @Published var isAuthorized = false
    @Published var isRunning = false
    @Published var format: CaptureFormat = .heic12
    @Published var livePhotoOn = false
    @Published var lens: LensKind = .wide
    @Published var flashMode: AVCaptureDevice.FlashMode = .off
    /// 当前镜头是否支持强制闪光（不支持时界面灰显，拍照自动降为关）
    @Published var flashSupported = true
    @Published var statusMessage: String = ""
    @Published var lastSavedInfo: String = ""
    @Published var aspect: AspectRatio = .fourThree
    @Published var timerSeconds: Int = 0
    @Published var exposureBias: Float = 0
    @Published var isFrontCamera = false
    /// 前置横置构图（原生旋转钮：不用转手机，方形传感器裁横幅）
    @Published var frontLandscape = false
    /// 前置广视野（原生扩视野钮：缩到最广；关时是默认窄视野）。
    /// 首次横置自动广角全视野、首次竖置窄档；之后竖/横各自记住手动选择。
    @Published var frontWide = false
    private var frontWidePortrait = false
    private var frontWideLandscape = true
    /// 当前物理镜头变焦倍数与可用范围（界面捏合/倍率显示以此为准，不猜）
    @Published var deviceZoomFactor: CGFloat = 1
    @Published var zoomRange: ClosedRange<CGFloat> = 1...10
    /// 本机实际有的后置镜头（SE 一代只有主摄，0.5/4 钮藏起来，不能用的功能不露面）
    @Published var availableLenses: Set<LensKind> = [.wide]
    @Published var proRAWSupported = true
    @Published var livePhotoSupported = true
    @Published var lastThumbnail: UIImage? = nil
    /// 切镜头/翻转/前置构图变化时递增，界面据此清掉旧对焦框与锁定标记
    @Published var focusResetCounter = 0
    /// 用户长按锁定的状态（设备内部 autoFocus 扫完也会变 locked，不能拿它判断用户意图）
    private var userFocusLocked = false
    private var subjectAreaObserver: NSObjectProtocol?

    /// 预览层（界面赋值，用于点按坐标换算）；赋值后重套方向/镜像，
    /// 否则预览层晚于 session 配置就绪时，前置方向角没人套。
    weak var previewLayer: AVCaptureVideoPreviewLayer? {
        didSet {
            sessionQueue.async { [weak self] in
                self?.refreshRotationCoordinator()
                self?.applyConnectionSettings()
            }
        }
    }

    /// 实况当前是否可用：HEIC 12MP 且 4:3
    var livePhotoAllowedNow: Bool {
        format.livePhotoAllowed && aspect == .fourThree && !(isFrontCamera && frontLandscape)
    }
    /// 当前取景框比例（后置恒竖置，前置可横置）
    var frameRatio: CGFloat { aspect.frameRatio(landscape: isFrontCamera && frontLandscape) }

    // 手动控制（原生相机没有，第三方 App 可以做）
    @Published var manualExposure = false
    @Published var shutterSeconds: Double = 1.0 / 125.0   // 快门秒数
    @Published var iso: Float = 100
    @Published var manualWhiteBalance = false
    @Published var colorTemperature: Float = 5500        // 色温 K
    // 自动模式下设备的实际值，滑杆跟随显示（切回自动后不再停在手动旧值）
    @Published var actualShutterSeconds: Double = 1.0 / 125.0
    @Published var actualISO: Float = 100
    @Published var actualColorTemperature: Float = 5500
    private var actualValueTimer: Timer?

    let flashTrigger: FlashTriggering = PlaceholderFlashTrigger()

    override init() {
        super.init()
        // 探测本机后置镜头构成（老设备只有主摄就只露 1x/2x）
        availableLenses = Set(LensKind.allCases.filter {
            AVCaptureDevice.default($0.deviceType, for: .video, position: .back) != nil
        })
        if availableLenses.isEmpty { availableLenses = [.wide] }
        // 设置持久化（原生保留设置同理）：格式/比例/实况/闪光/计时器重启不丢
        let d = UserDefaults.standard
        if let raw = d.string(forKey: "format"), let f = CaptureFormat(rawValue: raw) { format = f }
        if let raw = d.string(forKey: "aspect"), let a = AspectRatio(rawValue: raw) { aspect = a }
        livePhotoOn = d.bool(forKey: "livePhotoOn")
        flashMode = d.bool(forKey: "flashOn") ? .on : .off
        timerSeconds = d.integer(forKey: "timerSeconds")
        if format.isProRAW { aspect = .fourThree }
    }

    func persistSettings() {
        let d = UserDefaults.standard
        d.set(format.rawValue, forKey: "format")
        d.set(aspect.rawValue, forKey: "aspect")
        d.set(livePhotoOn, forKey: "livePhotoOn")
        d.set(flashMode == .on, forKey: "flashOn")
        d.set(timerSeconds, forKey: "timerSeconds")
    }

    // MARK: - 内部
    let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private var videoInput: AVCaptureDeviceInput?
    private let sessionQueue = DispatchQueue(label: "flashcam.session")
    private var pendingCaptures: [Int64: PendingCapture] = [:]

    private struct PendingCapture {
        var photoData: Data?
        var liveMovieURL: URL?
        var expectsLiveMovie: Bool
        var liveMovieDone = false
        var aspect: AspectRatio = .fourThree
        var landscape = false
        var isProRAW = false
        var isFallbackRetry = false
        var flashRequested = false
        var degradedNote = ""
        var snapshot: CaptureSnapshot? = nil
    }

    /// 按下快门瞬间的设置快照：等对焦期间改设置不影响这一张
    struct CaptureSnapshot {
        var format: CaptureFormat
        var aspect: AspectRatio
        var flashMode: AVCaptureDevice.FlashMode
        var livePhotoOn: Bool
        var isFrontCamera: Bool
        var frontLandscape: Bool
        var manualExposure: Bool
    }

    private var isConfigured = false
    private var rotationCoordinator: AnyObject? // iOS 17+ RotationCoordinator，老系统为 nil 用固定角
    private var rotationObservers: [NSKeyValueObservation] = []
    private var previewAngle: CGFloat = 90
    private var captureAngle: CGFloat = 90

    var currentDevice: AVCaptureDevice? { videoInput?.device }

    // MARK: - 权限与启动
    func requestAuthorizationAndStart() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            isAuthorized = true
            configureAndStart()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    self?.isAuthorized = granted
                    if granted { self?.configureAndStart() }
                    else { self?.statusMessage = "没有相机权限，请到设置里打开" }
                }
            }
        default:
            isAuthorized = false
            statusMessage = "没有相机权限，请到设置里打开"
        }
    }

    private func configureAndStart() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.isConfigured {
                if !self.session.isRunning { self.session.startRunning() }
                DispatchQueue.main.async { self.isRunning = self.session.isRunning }
                return
            }
            self.isConfigured = true
            self.session.beginConfiguration()
            // 24/48MP 高分辨率拍摄必须用 .photo 预设
            self.session.sessionPreset = .photo

            if let device = self.makeDevice(for: .wide, front: false),
               let input = try? AVCaptureDeviceInput(device: device),
               self.session.canAddInput(input) {
                self.session.addInput(input)
                self.videoInput = input
            }
            // 实况照片带声音（原生同款）：加麦克风输入，没权限就无声降级
            self.addAudioInputIfAuthorized()

            if self.session.canAddOutput(self.photoOutput) {
                self.session.addOutput(self.photoOutput)
            }
            self.configurePhotoOutput()
            self.session.commitConfiguration()
            self.refreshFlashSupport()
            self.refreshRotationCoordinator()
            self.applyConnectionSettings()
            if let device = self.currentDevice {
                self.observeSubjectAreaChanges(for: device)
                self.resetFocusToCenterLocked(device: device, notifyUI: false)
            }
            self.session.startRunning()
            DispatchQueue.main.async {
                self.isRunning = self.session.isRunning
                self.startActualValuePolling()
                self.observeSessionInterruptions()
            }
        }
    }

    private func addAudioInputIfAuthorized() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            if let mic = AVCaptureDevice.default(for: .audio),
               let input = try? AVCaptureDeviceInput(device: mic),
               session.canAddInput(input) {
                session.addInput(input)
            }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                guard granted, let self else { return }
                self.sessionQueue.async {
                    self.session.beginConfiguration()
                    self.addAudioInputIfAuthorized()
                    self.session.commitConfiguration()
                }
            }
        default:
            break
        }
    }

    private var interruptionObservers: [NSObjectProtocol] = []
    private func observeSessionInterruptions() {
        guard interruptionObservers.isEmpty else { return }
        let center = NotificationCenter.default
        interruptionObservers.append(center.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification,
            object: session, queue: .main) { [weak self] _ in
            self?.isRunning = false
        })
        interruptionObservers.append(center.addObserver(
            forName: AVCaptureSession.interruptionEndedNotification,
            object: session, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.sessionQueue.async {
                if !self.session.isRunning { self.session.startRunning() }
                self.applyConnectionSettings()
                DispatchQueue.main.async { self.isRunning = self.session.isRunning }
            }
        })
        interruptionObservers.append(center.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: session, queue: .main) { [weak self] note in
            guard let self else { return }
            self.statusMessage = "相机中断，正在恢复"
            self.sessionQueue.asyncAfter(deadline: .now() + 0.5) {
                if !self.session.isRunning { self.session.startRunning() }
                DispatchQueue.main.async { self.isRunning = self.session.isRunning }
            }
        })
    }

    private func makeDevice(for lens: LensKind, front: Bool) -> AVCaptureDevice? {
        if front {
            // iPhone 17 前置是方形传感器，API 里是 .builtInUltraWideCamera；
            // 按旧前置 .builtInWideAngleCamera 取会拿到兼容格式，比例/FOV 都不对。
            return AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .front)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        }
        // 后置不静默回退主摄：目标镜头不存在就失败并明示，不假装切成功
        return AVCaptureDevice.default(lens.deviceType, for: .video, position: .back)
    }

    /// 翻转相机（原生同款）：成功后才发布前后状态，失败不假装切成功
    func toggleFrontCamera() {
        switchLens(to: lens, front: !isFrontCamera, zoom: 1)
    }

    /// 配置照片输出：只开当前格式真正需要的功能，其余明确关掉。
    /// 旧版 ProRAW/实况/深度/人像遮罩全开，超广角+闪光时管线超载，
    /// 真机报 Cannot Record（-11803）；且换镜头后旧功能的 enabled 残留不关，
    /// settings 里再请求当前镜头不支持的深度/遮罩也会失败。
    private func configurePhotoOutput(front: Bool? = nil) {
        let front = front ?? isFrontCamera
        // 手动快门/ISO 时必须用 .speed：.quality/.balanced 多帧融合会覆盖手动值
        // （Apple WWDC26 明说）；自动时 .quality 保画质与 18MP 融合图
        photoOutput.maxPhotoQualityPrioritization = manualExposure ? .speed : .quality
        DispatchQueue.main.async {
            self.proRAWSupported = self.photoOutput.isAppleProRAWSupported
            self.livePhotoSupported = self.photoOutput.isLivePhotoCaptureSupported
        }
        photoOutput.isAppleProRAWEnabled =
            format.isProRAW && photoOutput.isAppleProRAWSupported
        photoOutput.isLivePhotoCaptureEnabled =
            format.livePhotoAllowed && photoOutput.isLivePhotoCaptureSupported
        // 前置输入是方形超广角、不是 TrueDepth，深度/人像遮罩在前置明确关掉，
        // 避免 supported 为真但管线无数据报 Cannot Record
        photoOutput.isDepthDataDeliveryEnabled =
            !front && format == .heic12 && photoOutput.isDepthDataDeliverySupported
        photoOutput.isPortraitEffectsMatteDeliveryEnabled =
            !front && format == .heic12
            && photoOutput.isPortraitEffectsMatteDeliverySupported
        // 请求当前镜头支持的最大尺寸（不按原生相机的 1x 限制自我阉割）
        // maxPhotoDimensions 是 iOS 16+ API；老系统（如 SE 一代 iOS 15）用高分辨率开关降级
        if #available(iOS 16.0, *) {
            if let device = currentDevice,
               let largest = device.activeFormat.supportedMaxPhotoDimensions.max(by: {
                   Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height)
               }) {
                photoOutput.maxPhotoDimensions = largest
            }
        } else {
            photoOutput.isHighResolutionCaptureEnabled = true
        }
    }

    // MARK: - 镜头切换
    /// 目标镜头 + 目标变焦一个串行事务：换输入后再对新设备设变焦，
    /// 不会出现变焦加到旧镜头、界面与实际焦段不一致。成功后才发布状态。
    func switchLens(to newLens: LensKind, front: Bool? = nil, zoom: CGFloat = 1) {
        let targetFront = front ?? isFrontCamera
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard let device = self.makeDevice(for: newLens, front: targetFront),
                  let newInput = try? AVCaptureDeviceInput(device: device) else {
                DispatchQueue.main.async { self.statusMessage = "这颗镜头不可用" }
                return
            }
            self.session.beginConfiguration()
            if let old = self.videoInput { self.session.removeInput(old) }
            guard self.session.canAddInput(newInput) else {
                if let old = self.videoInput { self.session.addInput(old) }
                self.session.commitConfiguration()
                DispatchQueue.main.async { self.statusMessage = "镜头切换失败" }
                return
            }
            self.session.addInput(newInput)
            self.videoInput = newInput
            // 前置设 activeFormat 后 preset 变 inputPriority；回后置必须恢复 .photo，
            // 否则后置格式不再按照片预设配，高清/实况/深度支持悄悄变差
            self.session.sessionPreset = targetFront ? .inputPriority : .photo
            if targetFront { self.applyFrontDynamicAspect(to: device) }
            self.configurePhotoOutput(front: targetFront)
            self.session.commitConfiguration()
            // 对新设备设目标变焦（前置按广/窄档，后置按焦段钮目标）
            if targetFront {
                self.applyFrontZoom(animated: false)
            } else {
                self.applyZoom(to: device, factor: zoom)
            }
            self.refreshFlashSupport()
            self.refreshRotationCoordinator()
            self.applyConnectionSettings()
            // 切镜头（含同镜头换焦段/翻转）必须清旧对焦点与锁定，
            // 重置中心连续对焦，并给新设备重挂场景变化监听；
            // 放在 applyManualSettings 之前，手动曝光随后重新套上不被冲掉
            self.observeSubjectAreaChanges(for: device)
            self.resetFocusToCenterLocked(device: device, notifyUI: true)
            self.applyManualSettings()
            self.publishZoomState()
            DispatchQueue.main.async {
                self.lens = newLens
                self.isFrontCamera = targetFront
            }
        }
    }

    private func applyZoom(to device: AVCaptureDevice, factor: CGFloat) {
        do {
            try device.lockForConfiguration()
            device.videoZoomFactor = min(max(factor, device.minAvailableVideoZoomFactor),
                                         device.maxAvailableVideoZoomFactor)
            device.unlockForConfiguration()
        } catch {
            print("[Camera] 变焦设置失败: \(error)")
        }
    }

    private func publishZoomState() {
        guard let device = currentDevice else { return }
        let factor = device.videoZoomFactor
        let range = device.minAvailableVideoZoomFactor...device.maxAvailableVideoZoomFactor
        DispatchQueue.main.async {
            self.deviceZoomFactor = factor
            self.zoomRange = range
        }
    }

    /// 前置横置/竖置切换（原生旋转钮）
    /// 原生逻辑：横置调用广角全视野，竖置恢复窄档，视野档随横竖自动联动
    func toggleFrontLandscape() {
        guard isFrontCamera else { return }
        frontLandscape.toggle()
        // 竖/横各自记住广窄：首次横置广、竖置窄，手动改过后往返不丢失
        frontWide = frontLandscape ? frontWideLandscape : frontWidePortrait
        aspectDidChange()
        // 与 aspectDidChange 同在 sessionQueue 串行执行，排在其后：
        // 先重配动态宽高比，再平滑变焦到广/窄档
        sessionQueue.async { [weak self] in self?.applyFrontZoom(animated: true) }
    }

    /// 前置放大/缩小视野切换（原生扩视野钮）
    func toggleFrontWide() {
        guard isFrontCamera else { return }
        frontWide.toggle()
        if frontLandscape { frontWideLandscape = frontWide }
        else { frontWidePortrait = frontWide }
        sessionQueue.async { [weak self] in self?.applyFrontZoom(animated: true) }
        // 视野档变了，旧对焦点作废
        resetFocusToCenter()
    }

    /// 广视野 = 设备最小变焦（方形传感器全视野）；窄视野 = 广的 1.25 倍
    /// （原生约 0.8x 与 1x 两档）。最小值若为 1.0，窄档即 1.25，比例不变。
    private func applyFrontZoom(animated: Bool) {
        guard let device = currentDevice else { return }
        let wide = device.minAvailableVideoZoomFactor
        let target = frontWide ? wide : min(wide * 1.25, device.maxAvailableVideoZoomFactor)
        do {
            try device.lockForConfiguration()
            if animated {
                // rate 是每秒 2 的幂次，1.25 倍档位差用 1.2 约 0.27 秒平滑走完
                device.ramp(toVideoZoomFactor: target, withRate: 1.2)
            } else {
                device.videoZoomFactor = target
            }
            device.unlockForConfiguration()
            publishZoomState()
        } catch {
            print("[Camera] 前置视野切换失败: \(error)")
        }
    }

    /// 宽高比变更时（界面 onChange 调用）：前置方形传感器同步裁切比例
    func aspectDidChange() {
        guard isFrontCamera, let device = currentDevice else { return }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.session.beginConfiguration()
            self.applyFrontDynamicAspect(to: device)
            self.configurePhotoOutput()
            self.session.commitConfiguration()
            self.refreshFlashSupport()
            self.applyConnectionSettings()
            // 构图比例变了，旧对焦点位置作废，重置中心连续对焦
            self.resetFocusToCenterLocked(device: device, notifyUI: true)
            self.applyManualSettings()
            // 换 activeFormat 后重套广/窄档，防变焦被系统重置与图标脱节
            self.applyFrontZoom(animated: false)
        }
    }

    /// 格式变更时（界面 onChange 调用）：按新格式重配输出功能开关
    func formatDidChange() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.session.beginConfiguration()
            self.configurePhotoOutput()
            self.session.commitConfiguration()
            self.refreshFlashSupport()
            self.applyConnectionSettings()
        }
    }

    /// 刷新当前镜头闪光支持状态（commit 后 supportedFlashModes 才准）
    private func refreshFlashSupport() {
        let supported = photoOutput.supportedFlashModes.contains(.on)
        DispatchQueue.main.async { self.flashSupported = supported }
    }

    /// 闪光只有强制开/关闭两档；当前镜头不支持时明示，不假装开了
    func toggleFlash() {
        if flashMode == .on {
            flashMode = .off
        } else if flashSupported {
            flashMode = .on
        } else {
            statusMessage = "这颗镜头不支持闪光灯"
        }
    }

    /// 前置方形传感器（iPhone 17）：选支持所选宽高比、照片尺寸最大的格式，
    /// 再用 dynamicAspectRatio 从方形传感器裁出该比例，预览与成片一致、不拉伸。
    /// 旧前置（4:3 传感器）无此 API，跳过，靠取景框 + 拍后裁切。
    private func applyFrontDynamicAspect(to device: AVCaptureDevice) {
        guard #available(iOS 26.0, *) else { return }
        let ratio = aspect.dynamicRatio(landscape: frontLandscape)
        // 只选方形格式（官方：dynamicAspectRatio 只支持方形格式 1280~4032），
        // 且必须有照片尺寸；非方形视频格式混进来会让预览比例错、拍照无数据。
        let candidates = device.formats.filter {
            let d = $0.formatDescription.dimensions
            return d.width == d.height
                && $0.supportedDynamicAspectRatios.contains(ratio)
                && !$0.supportedMaxPhotoDimensions.isEmpty
        }
        guard !candidates.isEmpty else { return }
        // 照片尺寸最大优先（4032 档只支持 3x4/4x3，1:1/9:16 自动落到次档）
        let best = candidates.max(by: {
            let a = $0.supportedMaxPhotoDimensions.map { Int($0.width) * Int($0.height) }.max() ?? 0
            let b = $1.supportedMaxPhotoDimensions.map { Int($0.width) * Int($0.height) }.max() ?? 0
            if a != b { return a < b }
            return Int($0.formatDescription.dimensions.width)
                < Int($1.formatDescription.dimensions.width)
        })
        guard let best else { return }
        do {
            try device.lockForConfiguration()
            if device.activeFormat != best { device.activeFormat = best }
            _ = device.setDynamicAspectRatio(ratio)
            device.unlockForConfiguration()
        } catch {
            print("[Camera] 前置动态宽高比设置失败: \(error)")
        }
    }

    /// 长期持有 RotationCoordinator 并监听角度（Apple AVCam 同款做法）：
    /// 物理旋转手机时预览/成片方向实时跟随，不只在切镜头时算一次。
    /// coordinator 绑定单个设备，换镜头重建；预览角在主队列更新。
    private func refreshRotationCoordinator() {
        // RotationCoordinator 是 iOS 17+ API；老系统固定竖屏角 90°（界面锁竖屏）
        guard #available(iOS 17.0, *) else {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.previewAngle = 90
                self.captureAngle = 90
                if let connection = self.previewLayer?.connection {
                    Self.configure(connection, mirrored: self.isFrontCamera, angle: 90)
                }
            }
            return
        }
        guard let device = currentDevice else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let coordinator = AVCaptureDevice.RotationCoordinator(
                device: device, previewLayer: self.previewLayer)
            self.rotationCoordinator = coordinator
            self.previewAngle = coordinator.videoRotationAngleForHorizonLevelPreview
            self.captureAngle = coordinator.videoRotationAngleForHorizonLevelCapture
            self.rotationObservers = [
                coordinator.observe(\.videoRotationAngleForHorizonLevelPreview,
                                    options: [.new]) { [weak self] _, change in
                    guard let self, let angle = change.newValue else { return }
                    self.previewAngle = angle
                    if let connection = self.previewLayer?.connection {
                        Self.configure(connection, mirrored: self.isFrontCamera, angle: angle)
                    }
                },
                coordinator.observe(\.videoRotationAngleForHorizonLevelCapture,
                                    options: [.new]) { [weak self] _, change in
                    guard let self, let angle = change.newValue else { return }
                    self.captureAngle = angle
                },
            ]
            if let connection = self.previewLayer?.connection {
                Self.configure(connection, mirrored: self.isFrontCamera, angle: self.previewAngle)
            }
        }
    }

    /// 预览与成片方向。预览角用 coordinator；成片角分三种：
    /// - 后置：coordinator 成片角（竖握 90°，横握随重力）。
    /// - 前置 HEIC：系统传感器方向补偿把成片转回旧前置朝向（WWDC26-341：
    ///   保持旧 rotation 值），旧值 = coordinator 角 + 90°。
    /// - 前置 ProRAW：补偿从不用于 ProRAW，直接用 coordinator 成片角。
    /// 预览前置镜像（照镜子），成片不镜像。
    private func applyConnectionSettings(snapshot: CaptureSnapshot? = nil) {
        let front = snapshot?.isFrontCamera ?? isFrontCamera
        let isProRAW = snapshot?.format.isProRAW ?? format.isProRAW
        let angle: CGFloat
        if front && !isProRAW, #available(iOS 26.0, *) {
            angle = (captureAngle + 90).truncatingRemainder(dividingBy: 360)
        } else {
            angle = captureAngle
        }
        if let connection = previewLayer?.connection {
            Self.configure(connection, mirrored: front, angle: previewAngle)
        }
        if let connection = photoOutput.connection(with: .video) {
            Self.configure(connection, mirrored: false, angle: angle)
        }
    }

    static func configure(_ connection: AVCaptureConnection, mirrored: Bool,
                          angle: CGFloat? = nil) {
        if #available(iOS 17.0, *) {
            if let angle, connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
        } else if connection.isVideoOrientationSupported {
            // iOS 15/16 降级：界面锁竖屏，固定竖屏方向
            connection.videoOrientation = .portrait
        }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = mirrored
        }
    }

    // MARK: - 点按对焦
    /// 传感器坐标钳制到 0~1（Apple 规定 focus/exposurePointOfInterest 坐标系）
    private static func clampedDevicePoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(max(point.x, 0), 1), y: min(max(point.y, 0), 1))
    }

    /// 取景框坐标换算成传感器坐标。优先用预览层官方换算（处理方向/镜像/裁切）；
    /// 预览层还没就绪时按竖屏显示与横置传感器的对应关系手动换算，不用直除宽高
    /// （直除会把点映射到错误位置，点哪都不对焦到哪）。
    private func devicePoint(fromLayerPoint point: CGPoint, in size: CGSize) -> CGPoint {
        if let previewLayer {
            return Self.clampedDevicePoint(
                previewLayer.captureDevicePointConverted(fromLayerPoint: point))
        }
        let w = max(size.width, 1), h = max(size.height, 1)
        let displayX = isFrontCamera ? 1 - point.x / w : point.x / w
        return Self.clampedDevicePoint(CGPoint(x: point.y / h, y: 1 - displayX))
    }

    /// 对焦通用配置（调用前必须已 lockForConfiguration）：
    /// - 照片模式关平滑对焦，点按后立刻快速扫描，不慢慢滑过去；
    /// - 对焦范围限制设为 none，微距贴近和长焦远摄都能全程搜焦，不残留旧限制；
    /// - 开场景变化监测，画面大变时系统通知回来恢复中心连续对焦（原生同款）。
    private func configureFocusCommon(_ device: AVCaptureDevice) {
        if device.isSmoothAutoFocusSupported {
            device.isSmoothAutoFocusEnabled = false
        }
        if device.isAutoFocusRangeRestrictionSupported {
            device.autoFocusRangeRestriction = .none
        }
        device.isSubjectAreaChangeMonitoringEnabled = true
    }

    /// 监听当前设备的场景变化：没锁定时画面大变就恢复中心连续对焦/测光。
    /// 换镜头后旧设备的监听必须摘掉、给新设备重挂，否则通知永远不来或来错设备。
    private func observeSubjectAreaChanges(for device: AVCaptureDevice) {
        if let subjectAreaObserver {
            NotificationCenter.default.removeObserver(subjectAreaObserver)
            self.subjectAreaObserver = nil
        }
        subjectAreaObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.subjectAreaDidChangeNotification,
            object: device, queue: nil) { [weak self] _ in
            guard let self, !self.userFocusLocked else { return }
            self.sessionQueue.async { [weak self] in
                // 只在点按扫描已停稳（系统转 locked）后才因场景大变重置，
                // 扫描途中不打断，避免刚点按就被重置回中心
                guard let self, !self.userFocusLocked,
                      self.currentDevice === device,
                      device.focusMode == .locked else { return }
                self.resetFocusToCenterLocked(device: device, notifyUI: true)
            }
        }
    }

    /// 重置到中心连续对焦（必须在 sessionQueue 调用）：
    /// 切镜头/翻转后旧镜头的对焦点、锁定状态、范围限制一律不清会残留，
    /// 表现为每个焦段点按对焦都不灵。手动曝光时只重置对焦，不抢曝光。
    private func resetFocusToCenterLocked(device: AVCaptureDevice, notifyUI: Bool) {
        userFocusLocked = false
        do {
            try device.lockForConfiguration()
            configureFocusCommon(device)
            if device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5)
            }
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if !manualExposure {
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5)
                }
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
            }
            device.unlockForConfiguration()
        } catch {
            print("[Camera] 对焦重置失败: \(error)")
        }
        if notifyUI {
            DispatchQueue.main.async { self.focusResetCounter += 1 }
        }
    }

    /// 界面侧触发的对焦重置（前置横置/广窄切换后构图变了，旧对焦点作废）
    func resetFocusToCenter() {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            self.resetFocusToCenterLocked(device: device, notifyUI: true)
        }
    }

    /// 点按对焦（原生同款）：先设对焦点，再设 .autoFocus 做一次明确扫描
    /// （Apple 文档：只设 focusPointOfInterest 不会触发对焦，必须再设 focusMode）。
    /// 旧版设 .continuousAutoFocus，点按后只是换了个区域继续慢慢找，感知就是不好用。
    /// 扫描完成后系统自动转 locked 保持，场景大变或下次点按再重新扫描。
    /// 手动曝光时只对焦，绝不改曝光模式/测光点。
    func focus(atLayerPoint point: CGPoint, in size: CGSize) {
        let devicePoint = devicePoint(fromLayerPoint: point, in: size)
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            self.userFocusLocked = false
            do {
                try device.lockForConfiguration()
                self.configureFocusCommon(device)
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = devicePoint
                }
                if device.isFocusModeSupported(.autoFocus) {
                    device.focusMode = .autoFocus
                } else if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                if !self.manualExposure {
                    if device.isExposurePointOfInterestSupported {
                        device.exposurePointOfInterest = devicePoint
                    }
                    if device.isExposureModeSupported(.continuousAutoExposure) {
                        device.exposureMode = .continuousAutoExposure
                    }
                }
                device.unlockForConfiguration()
            } catch {
                print("[Camera] 对焦设置失败: \(error)")
            }
        }
    }

    /// 长按锁定对焦与曝光（原生 AE/AF 锁定）：先对长按点做一次 autoFocus/autoExpose
    /// 扫描，扫完系统自动转 locked 保持。旧版直接设 .locked，锁的是当前旧焦距，
    /// 根本没对长按的点对焦。手动曝光时只锁对焦，不动曝光。
    func lockFocusExposure(atLayerPoint point: CGPoint, in size: CGSize) {
        let devicePoint = devicePoint(fromLayerPoint: point, in: size)
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            self.userFocusLocked = true
            do {
                try device.lockForConfiguration()
                self.configureFocusCommon(device)
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = devicePoint
                }
                if device.isFocusModeSupported(.autoFocus) {
                    device.focusMode = .autoFocus
                } else if device.isFocusModeSupported(.locked) {
                    device.focusMode = .locked
                }
                if !self.manualExposure {
                    if device.isExposurePointOfInterestSupported {
                        device.exposurePointOfInterest = devicePoint
                    }
                    if device.isExposureModeSupported(.autoExpose) {
                        device.exposureMode = .autoExpose
                    } else if device.isExposureModeSupported(.locked) {
                        device.exposureMode = .locked
                    }
                }
                device.unlockForConfiguration()
                DispatchQueue.main.async {
                    self.statusMessage = self.manualExposure
                        ? "已锁定对焦，点按取景框解锁"
                        : "已锁定对焦与曝光，点按取景框解锁"
                }
            } catch {
                self.userFocusLocked = false
                print("[Camera] 锁定失败: \(error)")
            }
        }
    }

    /// 曝光补偿小太阳（自动曝光时有效，原生同款）
    func setExposureBias(_ bias: Float) {
        exposureBias = bias
        guard !manualExposure else { return }
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            do {
                try device.lockForConfiguration()
                let clamped = min(max(bias, device.minExposureTargetBias),
                                  device.maxExposureTargetBias)
                device.setExposureTargetBias(clamped, completionHandler: nil)
                device.unlockForConfiguration()
            } catch {
                print("[Camera] 曝光补偿失败: \(error)")
            }
        }
    }

    // MARK: - 手动参数
    func applyManualSettings() {
        // 同步快照当前意图再异步执行：滑杆拖动会连发 apply，
        // 若在队列里才读 @Published，快速切自动时旧任务可能读到新值/新任务读到旧值，状态打架
        // 设备在队列里读当前镜头，切镜头瞬间不会落到旧设备
        let manualExp = manualExposure
        let shutter = shutterSeconds
        let isoValue = iso
        let manualWB = manualWhiteBalance
        let temperature = colorTemperature
        let bias = exposureBias
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            do {
                try device.lockForConfiguration()
                // 曝光：手动快门 + ISO，或连续自动
                if manualExp {
                    if device.isExposureModeSupported(.custom) {
                        // 快门按当前镜头格式范围钳制，越界调用可能抛不可捕获异常
                        let minS = CMTimeGetSeconds(device.activeFormat.minExposureDuration)
                        let maxS = CMTimeGetSeconds(device.activeFormat.maxExposureDuration)
                        let clampedShutter = min(max(shutter, minS.isFinite ? minS : shutter),
                                                 maxS.isFinite && maxS > 0 ? maxS : shutter)
                        let duration = CMTime(seconds: clampedShutter, preferredTimescale: 1_000_000)
                        let clampedISO = min(max(isoValue, device.activeFormat.minISO),
                                             device.activeFormat.maxISO)
                        device.setExposureModeCustom(duration: duration, iso: clampedISO,
                                                     completionHandler: nil)
                        DispatchQueue.main.async {
                            self.shutterSeconds = clampedShutter
                            self.iso = clampedISO
                        }
                    }
                } else if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                    // 切镜头/切回自动后重套曝光补偿，不丢小太阳的值
                    let clampedBias = min(max(bias, device.minExposureTargetBias),
                                          device.maxExposureTargetBias)
                    device.setExposureTargetBias(clampedBias, completionHandler: nil)
                }
                // 白平衡：手动色温锁定，或连续自动
                if manualWB {
                    if device.isWhiteBalanceModeSupported(.locked) {
                        let tempAndTint = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(
                            temperature: temperature, tint: 0)
                        var gains = device.deviceWhiteBalanceGains(for: tempAndTint)
                        let maxGain = device.maxWhiteBalanceGain
                        gains.redGain = min(max(gains.redGain, 1), maxGain)
                        gains.greenGain = min(max(gains.greenGain, 1), maxGain)
                        gains.blueGain = min(max(gains.blueGain, 1), maxGain)
                        device.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
                    }
                } else if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                device.unlockForConfiguration()
            } catch {
                DispatchQueue.main.async {
                    self.statusMessage = "参数设置失败：\(error.localizedDescription)"
                }
            }
        }
    }

    /// 进入手动曝光前用实际值初始化，避免另一个参数跳回旧值
    func seedManualExposureFromActual() {
        if actualShutterSeconds.isFinite, actualShutterSeconds > 0 {
            shutterSeconds = min(max(actualShutterSeconds, 1.0 / 8000.0), 1.0)
        }
        if actualISO.isFinite, actualISO > 0 { iso = actualISO }
    }

    func seedManualWhiteBalanceFromActual() {
        if actualColorTemperature.isFinite, actualColorTemperature > 0 {
            colorTemperature = min(max(actualColorTemperature, 2500), 8000)
        }
    }

    /// 显式切曝光自动/手动（界面按钮用，立即生效）
    func setManualExposure(_ manual: Bool) {
        if manual && !manualExposure { seedManualExposureFromActual() }
        manualExposure = manual
        applyManualSettings()
        formatDidChange() // 质量优先档随手动/自动切换（.speed/.quality）
    }

    /// 显式切白平衡自动/手动（界面按钮用，立即生效）
    func setManualWhiteBalance(_ manual: Bool) {
        if manual && !manualWhiteBalance { seedManualWhiteBalanceFromActual() }
        manualWhiteBalance = manual
        applyManualSettings()
    }

    /// 自动模式下轮询设备实际快门/ISO/色温，滑杆跟随
    private func startActualValuePolling() {
        actualValueTimer?.invalidate()
        actualValueTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, let device = self.currentDevice else { return }
            if !self.manualExposure {
                let s = CMTimeGetSeconds(device.exposureDuration)
                if s.isFinite, s > 0 { self.actualShutterSeconds = s }
                if device.iso.isFinite, device.iso > 0 { self.actualISO = device.iso }
            }
            if !self.manualWhiteBalance {
                // 设备刚启动/切镜头时 gains 可能为 0 或越界，直接换算会抛异常崩溃，先钳制到合法范围
                var gains = device.deviceWhiteBalanceGains
                let maxGain = max(device.maxWhiteBalanceGain, 1)
                gains.redGain = gains.redGain.isFinite ? min(max(gains.redGain, 1), maxGain) : 1
                gains.greenGain = gains.greenGain.isFinite ? min(max(gains.greenGain, 1), maxGain) : 1
                gains.blueGain = gains.blueGain.isFinite ? min(max(gains.blueGain, 1), maxGain) : 1
                let tempAndTint = device.temperatureAndTintValues(for: gains)
                if tempAndTint.temperature > 0 {
                    self.actualColorTemperature = tempAndTint.temperature
                }
            }
        }
    }

    // MARK: - 变焦
    func setZoom(factor: CGFloat) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            self.applyZoom(to: device, factor: factor)
            self.publishZoomState()
            // 前置捏合后同步广/窄图标：接近最小判广，接近 1.25 倍判窄
            if self.isFrontCamera {
                let wide = device.minAvailableVideoZoomFactor
                let actual = device.videoZoomFactor
                DispatchQueue.main.async {
                    if abs(actual - wide) < 0.02 {
                        self.frontWide = true
                        if self.frontLandscape { self.frontWideLandscape = true }
                        else { self.frontWidePortrait = true }
                    } else if abs(actual - wide * 1.25) < 0.02 {
                        self.frontWide = false
                        if self.frontLandscape { self.frontWideLandscape = false }
                        else { self.frontWidePortrait = false }
                    }
                }
            }
        }
    }

    // MARK: - 拍照（核心时序：等对焦停稳 -> 引闪钩子 -> 曝光）
    func capturePhoto() {
        // 按下瞬间快照设置，等对焦期间改设置不影响这一张
        let snapshot = CaptureSnapshot(
            format: format, aspect: aspect, flashMode: flashMode,
            livePhotoOn: livePhotoOn, isFrontCamera: isFrontCamera,
            frontLandscape: frontLandscape, manualExposure: manualExposure)
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else {
                DispatchQueue.main.async { self?.statusMessage = "相机未就绪" }
                return
            }
            self.waitForFocusToSettle(device: device) {
                // 对焦已停稳，曝光即将开始：引闪钩子在这里调用
                self.flashTrigger.triggerFlash()
                self.performCapture(snapshot: snapshot)
            }
        }
    }

    /// 等对焦停稳（adjustingFocus 变 false），最长等 2 秒，超时也拍，不卡死
    private func waitForFocusToSettle(device: AVCaptureDevice, completion: @escaping () -> Void) {
        let deadline = Date().addingTimeInterval(2.0)
        func check() {
            if !device.isAdjustingFocus || Date() > deadline {
                completion()
            } else {
                sessionQueue.asyncAfter(deadline: .now() + 0.02) { check() }
            }
        }
        check()
    }

    /// 拍照前逐项按当前设备能力钳制设置：
    /// 闪光看 supportedFlashModes、深度/遮罩看 supported+enabled、实况看 supported+enabled+未挂起、
    /// 尺寸只从 activeFormat.supportedMaxPhotoDimensions 里挑且不超过输出上限、编码看可用列表。
    /// isFallbackRetry 为安全重拍：HEIC、关闪光、balanced、无实况/深度/遮罩、12MP 尺寸。
    private func performCapture(snapshot: CaptureSnapshot, isFallbackRetry: Bool = false, degradedNote: String = "") {
        // 拍照前再套一次方向/镜像，防止换镜头后连接重建把前置方向冲掉
        applyConnectionSettings(snapshot: snapshot)
        // Cannot Record（-11803）常见于 session 没在跑/管线没数据，先确保在跑
        guard session.isRunning else {
            session.startRunning()
            if !isFallbackRetry {
                sessionQueue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    self?.performCapture(snapshot: snapshot, isFallbackRetry: true, degradedNote: degradedNote)
                }
            } else {
                DispatchQueue.main.async {
                    self.statusMessage = "拍照失败：相机未运行（错误码 -11803），请重开 App 再试"
                }
            }
            return
        }

        let effectiveFormat: CaptureFormat = isFallbackRetry ? .heic12 : snapshot.format
        // 闪光钳制：不支持强制开的镜头自动降为关并明示
        var effectiveFlash = snapshot.flashMode
        if effectiveFlash == .on, !photoOutput.supportedFlashModes.contains(.on) {
            effectiveFlash = .off
            DispatchQueue.main.async {
                self.flashSupported = false
                self.statusMessage = "这颗镜头不支持闪光灯，已关闪光拍摄"
            }
        }
        if isFallbackRetry { effectiveFlash = .off }

        let settings: AVCapturePhotoSettings
        if effectiveFormat.isProRAW {
            guard photoOutput.isAppleProRAWEnabled,
                  let rawFormat = photoOutput.availableRawPhotoPixelFormatTypes.first(where: {
                      AVCapturePhotoOutput.isAppleProRAWPixelFormat($0)
                  }) else {
                DispatchQueue.main.async {
                    self.statusMessage = "这颗镜头不支持 ProRAW，已改用 HEIC 安全设置重拍"
                }
                performCapture(snapshot: snapshot, isFallbackRetry: true, degradedNote: "这颗镜头不支持 ProRAW，已改 HEIC")
                return
            }
            settings = AVCapturePhotoSettings(rawPixelFormatType: rawFormat)
            // ProRAW 系统规则：不能带实况/人像遮罩，这里不设置
        } else if photoOutput.availablePhotoCodecTypes.contains(.hevc) {
            settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
        } else {
            settings = AVCapturePhotoSettings()
        }

        if effectiveFormat == .heic12, !isFallbackRetry {
            // 深度/人像遮罩是附加信息：当前镜头真支持且已启用才请求；
            // 闪光开时不带（超广角微距+闪光+深度是 Cannot Record 的高危组合）
            var depthRequested = false
            if effectiveFlash == .off, !snapshot.isFrontCamera,
               photoOutput.isDepthDataDeliverySupported,
               photoOutput.isDepthDataDeliveryEnabled {
                settings.isDepthDataDeliveryEnabled = true
                settings.embedsDepthDataInPhoto = true
                depthRequested = true
            }
            // 嵌入人像遮罩必须同时嵌入深度
            if depthRequested,
               photoOutput.isPortraitEffectsMatteDeliverySupported,
               photoOutput.isPortraitEffectsMatteDeliveryEnabled {
                settings.isPortraitEffectsMatteDeliveryEnabled = true
                settings.embedsPortraitEffectsMatteInPhoto = true
            }
        }

        settings.flashMode = effectiveFlash
        settings.photoQualityPrioritization = snapshot.manualExposure ? .speed : (isFallbackRetry ? .balanced : .quality)
        if #available(iOS 16.0, *), let dimensions = chosenDimensions(for: effectiveFormat) {
            // 输出上限必须罩得住本次请求尺寸，否则先抬上限再拍
            let outputMax = photoOutput.maxPhotoDimensions
            if Int(dimensions.width) * Int(dimensions.height)
                > Int(outputMax.width) * Int(outputMax.height) {
                session.beginConfiguration()
                photoOutput.maxPhotoDimensions = dimensions
                session.commitConfiguration()
                applyConnectionSettings(snapshot: snapshot)
            }
            settings.maxPhotoDimensions = dimensions
        } else {
            // iOS 15 降级：高分辨率开关
            settings.isHighResolutionPhotoEnabled = photoOutput.isHighResolutionCaptureEnabled
        }

        let liveAllowed = snapshot.format.livePhotoAllowed && snapshot.aspect == .fourThree
            && !(snapshot.isFrontCamera && snapshot.frontLandscape)
        let wantsLive = !isFallbackRetry && snapshot.livePhotoOn && liveAllowed
            && photoOutput.isLivePhotoCaptureSupported
            && photoOutput.isLivePhotoCaptureEnabled
            && !photoOutput.isLivePhotoCaptureSuspended
        if wantsLive {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + ".mov")
            settings.livePhotoMovieFileURL = url
        }

        pendingCaptures[settings.uniqueID] = PendingCapture(
            photoData: nil, liveMovieURL: settings.livePhotoMovieFileURL,
            expectsLiveMovie: wantsLive, aspect: snapshot.aspect,
            landscape: snapshot.isFrontCamera && snapshot.frontLandscape,
            isProRAW: effectiveFormat.isProRAW, isFallbackRetry: isFallbackRetry,
            flashRequested: effectiveFlash == .on, degradedNote: degradedNote, snapshot: snapshot)
        photoOutput.capturePhoto(with: settings, delegate: self)
    }

    /// 错误信息中文化 + 带错误码，方便下次定位
    static func captureErrorText(_ error: Error) -> String {
        let nsError = error as NSError
        let reason: String
        switch nsError.code {
        case -11803: reason = "相机管线无数据（Cannot Record）"
        case -11800: reason = "未知错误"
        case -11801: reason = "系统内存不足"
        case -11819: reason = "相机被其他 App 占用或已中断"
        default: reason = error.localizedDescription
        }
        return "\(reason)（错误码 \(nsError.code)）"
    }

    /// 按档位挑尺寸：12 档选不大于约 14MP 的最大一档（避开 deferred-only 24MP），
    /// 48 档选不大于约 52MP 的最大一档；没有合适档时取最接近的可用档。
    /// 尺寸只是请求，系统可降级，实际像素保存后回显。
    private func chosenDimensions(for format: CaptureFormat) -> CMVideoDimensions? {
        // 尺寸挑选是 iOS 16+ API；老系统返回 nil，走高分辨率开关默认尺寸
        guard #available(iOS 16.0, *) else { return nil }
        guard let device = currentDevice else { return photoOutput.maxPhotoDimensions }
        let supported = device.activeFormat.supportedMaxPhotoDimensions
        guard !supported.isEmpty else { return photoOutput.maxPhotoDimensions }
        func area(_ d: CMVideoDimensions) -> Double { Double(d.width) * Double(d.height) }
        let sorted = supported.sorted { area($0) < area($1) }
        if format.targetMegapixels <= 12 {
            return sorted.last { area($0) <= 14_000_000 } ?? sorted.first!
        }
        return sorted.last { area($0) <= 52_000_000 } ?? sorted.last!
    }

    /// 把 HEIC 数据按竖屏宽高比居中裁切并重新编码（保留元数据，方向归一）
    static func croppedHEICData(_ data: Data, aspect: AspectRatio,
                                landscape: Bool = false) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        // 像素尺寸（含方向），不用 point 尺寸，避免 renderer 按屏幕 scale 放大
        let size = CGSize(width: image.size.width * image.scale,
                          height: image.size.height * image.scale)
        let targetRatio = aspect.frameRatio(landscape: landscape)
        // 已是目标比例（如前置动态宽高比裁好的）直接用原图，不重复裁切重编码
        if abs(size.width / size.height - targetRatio) < 0.01 { return nil }
        var cropSize = size
        if size.width / size.height > targetRatio {
            cropSize.width = size.height * targetRatio
        } else {
            cropSize.height = size.width / targetRatio
        }
        let origin = CGPoint(x: (size.width - cropSize.width) / 2,
                             y: (size.height - cropSize.height) / 2)
        let rendererFormat = UIGraphicsImageRendererFormat()
        rendererFormat.scale = 1
        rendererFormat.opaque = true
        let renderer = UIGraphicsImageRenderer(size: cropSize, format: rendererFormat)
        let cropped = renderer.image { _ in
            image.draw(in: CGRect(x: -origin.x, y: -origin.y,
                                  width: size.width, height: size.height))
        }
        guard let cgImage = cropped.cgImage else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            out, UTType.heic.identifier as CFString, 1, nil) else { return nil }
        var properties: [CFString: Any] = [:]
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            properties = props
            properties[kCGImagePropertyOrientation] = 1
            properties[kCGImagePropertyPixelWidth] = cgImage.width
            properties[kCGImagePropertyPixelHeight] = cgImage.height
        }
        CGImageDestinationAddImage(dest, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    // MARK: - 保存到相册
    private func saveToLibrary(photoData: Data, liveMovieURL: URL?, degradedNote: String = "") {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    self?.statusMessage = "没有相册权限，照片没保存"
                }
                if let liveMovieURL { try? FileManager.default.removeItem(at: liveMovieURL) }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: photoData, options: nil)
                if let liveMovieURL {
                    // 实况视频与照片配对保存
                    request.addResource(with: .pairedVideo, fileURL: liveMovieURL, options: nil)
                }
            } completionHandler: { [weak self] success, error in
                DispatchQueue.main.async {
                    if success {
                        self?.statusMessage = degradedNote.isEmpty
                            ? "已保存到相册" : "已保存到相册（\(degradedNote)）"
                        if let image = UIImage(data: photoData), let cg = image.cgImage {
                            let mp = Double(cg.width * cg.height) / 1_000_000
                            self?.lastSavedInfo = String(format: "实际保存约 %.0fMP", mp)
                        }
                    } else {
                        self?.statusMessage = "保存失败：\(error?.localizedDescription ?? "未知错误")"
                    }
                }
                if let liveMovieURL {
                    try? FileManager.default.removeItem(at: liveMovieURL)
                }
            }
        }
    }

    private func finishCaptureIfReady(id: Int64) {
        guard let pending = pendingCaptures[id], let data = pending.photoData else { return }
        if pending.expectsLiveMovie && !pending.liveMovieDone { return }
        pendingCaptures[id] = nil
        saveToLibrary(photoData: data, liveMovieURL: pending.expectsLiveMovie ? pending.liveMovieURL : nil, degradedNote: pending.degradedNote)
    }
}

// MARK: - 拍照回调
extension CameraManager: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingPhoto photo: AVCapturePhoto,
                     error: Error?) {
        let id = photo.resolvedSettings.uniqueID
        let flashEnabled = photo.resolvedSettings.isFlashEnabled
        // pendingCaptures 只在 sessionQueue 上读写，回调先入队
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if let error {
                let pending = self.pendingCaptures[id]
                self.pendingCaptures[id] = nil
                if let url = pending?.liveMovieURL {
                    try? FileManager.default.removeItem(at: url)
                }
                if let pending, !pending.isFallbackRetry, let snapshot = pending.snapshot {
                    DispatchQueue.main.async {
                        self.statusMessage = "原设置拍照失败：\(Self.captureErrorText(error))，已自动用安全设置重拍"
                    }
                    self.performCapture(snapshot: snapshot, isFallbackRetry: true,
                                        degradedNote: "原设置失败，已用安全设置重拍")
                } else {
                    DispatchQueue.main.async {
                        self.statusMessage = "拍照失败：\(Self.captureErrorText(error))"
                    }
                }
                return
            }
            guard let data = photo.fileDataRepresentation() else {
                if let url = self.pendingCaptures[id]?.liveMovieURL {
                    try? FileManager.default.removeItem(at: url)
                }
                self.pendingCaptures[id] = nil
                DispatchQueue.main.async { self.statusMessage = "照片数据为空" }
                return
            }
            var finalData = data
            if let pending = self.pendingCaptures[id], !pending.isProRAW,
               pending.aspect != .fourThree || pending.landscape {
                finalData = Self.croppedHEICData(data, aspect: pending.aspect,
                                                 landscape: pending.landscape) ?? data
            }
            if let pending = self.pendingCaptures[id], pending.flashRequested, !flashEnabled {
                self.pendingCaptures[id]?.degradedNote = "闪光未实际触发"
            }
            self.pendingCaptures[id]?.photoData = finalData
            DispatchQueue.main.async {
                if let image = UIImage(data: finalData) {
                    self.lastThumbnail = image
                }
            }
            self.finishCaptureIfReady(id: id)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingLivePhotoToMovieFileAt outputFileURL: URL,
                     duration: CMTime, photoDisplayTime: CMTime,
                     resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        let id = resolvedSettings.uniqueID
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard self.pendingCaptures[id] != nil else {
                try? FileManager.default.removeItem(at: outputFileURL)
                return
            }
            if error != nil {
                self.pendingCaptures[id]?.expectsLiveMovie = false
                try? FileManager.default.removeItem(at: outputFileURL)
            }
            self.pendingCaptures[id]?.liveMovieDone = true
            self.finishCaptureIfReady(id: id)
        }
    }
}
