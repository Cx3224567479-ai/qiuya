import AVFoundation
import Photos
import UIKit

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

final class CameraManager: NSObject, ObservableObject {
    // MARK: - 对外状态（界面绑定）
    @Published var isAuthorized = false
    @Published var isRunning = false
    @Published var format: CaptureFormat = .heic12
    @Published var livePhotoOn = false
    @Published var lens: LensKind = .wide
    @Published var flashMode: AVCaptureDevice.FlashMode = .off
    @Published var statusMessage: String = ""
    @Published var lastSavedInfo: String = ""

    // 手动控制（原生相机没有，第三方 App 可以做）
    @Published var manualExposure = false
    @Published var shutterSeconds: Double = 1.0 / 125.0   // 快门秒数
    @Published var iso: Float = 100
    @Published var manualWhiteBalance = false
    @Published var colorTemperature: Float = 5500        // 色温 K

    let flashTrigger: FlashTriggering = PlaceholderFlashTrigger()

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
    }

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
            self.session.beginConfiguration()
            // 24/48MP 高分辨率拍摄必须用 .photo 预设
            self.session.sessionPreset = .photo

            if let device = self.makeDevice(for: .wide),
               let input = try? AVCaptureDeviceInput(device: device),
               self.session.canAddInput(input) {
                self.session.addInput(input)
                self.videoInput = input
            }

            if self.session.canAddOutput(self.photoOutput) {
                self.session.addOutput(self.photoOutput)
            }
            self.configurePhotoOutput()
            self.session.commitConfiguration()
            self.session.startRunning()
            DispatchQueue.main.async { self.isRunning = self.session.isRunning }
        }
    }

    private func makeDevice(for lens: LensKind) -> AVCaptureDevice? {
        AVCaptureDevice.default(lens.deviceType, for: .video, position: .back)
            ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
    }

    /// 配置照片输出：画质开满、ProRAW、实况、深度/人像遮罩（HEIC 档用）
    private func configurePhotoOutput() {
        photoOutput.maxPhotoQualityPrioritization = .quality
        if photoOutput.isAppleProRAWSupported {
            photoOutput.isAppleProRAWEnabled = true
        }
        if photoOutput.isLivePhotoCaptureSupported {
            photoOutput.isLivePhotoCaptureEnabled = true
        }
        if photoOutput.isDepthDataDeliverySupported {
            photoOutput.isDepthDataDeliveryEnabled = true
        }
        if photoOutput.isPortraitEffectsMatteDeliverySupported {
            photoOutput.isPortraitEffectsMatteDeliveryEnabled = true
        }
        // 请求当前镜头支持的最大尺寸（不按原生相机的 1x 限制自我阉割）
        if let device = currentDevice,
           let largest = device.activeFormat.supportedMaxPhotoDimensions.max(by: {
               Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height)
           }) {
            photoOutput.maxPhotoDimensions = largest
        }
    }

    // MARK: - 镜头切换
    func switchLens(to newLens: LensKind) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.makeDevice(for: newLens),
                  let newInput = try? AVCaptureDeviceInput(device: device) else { return }
            self.session.beginConfiguration()
            if let old = self.videoInput { self.session.removeInput(old) }
            if self.session.canAddInput(newInput) {
                self.session.addInput(newInput)
                self.videoInput = newInput
            } else if let old = self.videoInput {
                self.session.addInput(old)
            }
            self.configurePhotoOutput()
            self.session.commitConfiguration()
            self.applyManualSettings()
            DispatchQueue.main.async { self.lens = newLens }
        }
    }

    // MARK: - 点按对焦
    /// point 为取景器坐标系（0~1）的对焦点
    func focus(at point: CGPoint) {
        guard let device = currentDevice else { return }
        sessionQueue.async {
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = point
                    device.focusMode = .autoFocus
                }
                if device.isExposurePointOfInterestSupported, !self.manualExposure {
                    device.exposurePointOfInterest = point
                    device.exposureMode = .continuousAutoExposure
                }
                device.unlockForConfiguration()
            } catch {
                print("[Camera] 对焦设置失败: \(error)")
            }
        }
    }

    // MARK: - 手动参数
    func applyManualSettings() {
        guard let device = currentDevice else { return }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            do {
                try device.lockForConfiguration()
                // 曝光：手动快门 + ISO，或自动
                if self.manualExposure {
                    let duration = CMTime(seconds: self.shutterSeconds, preferredTimescale: 1_000_000)
                    let clampedISO = min(max(self.iso, device.activeFormat.minISO),
                                         device.activeFormat.maxISO)
                    device.setExposureModeCustom(duration: duration, iso: clampedISO,
                                                 completionHandler: nil)
                } else if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                // 白平衡：手动色温，或自动
                if self.manualWhiteBalance {
                    let tempAndTint = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(
                        temperature: self.colorTemperature, tint: 0)
                    var gains = device.deviceWhiteBalanceGains(for: tempAndTint)
                    let maxGain = device.maxWhiteBalanceGain
                    gains.redGain = min(max(gains.redGain, 1), maxGain)
                    gains.greenGain = min(max(gains.greenGain, 1), maxGain)
                    gains.blueGain = min(max(gains.blueGain, 1), maxGain)
                    device.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
                } else if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                device.unlockForConfiguration()
            } catch {
                print("[Camera] 手动参数设置失败: \(error)")
            }
        }
    }

    // MARK: - 变焦
    func setZoom(factor: CGFloat) {
        guard let device = currentDevice else { return }
        sessionQueue.async {
            do {
                try device.lockForConfiguration()
                device.videoZoomFactor = min(max(factor, 1.0), device.maxAvailableVideoZoomFactor)
                device.unlockForConfiguration()
            } catch {
                print("[Camera] 变焦失败: \(error)")
            }
        }
    }

    // MARK: - 拍照（核心时序：等对焦停稳 -> 引闪钩子 -> 曝光）
    func capturePhoto() {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            self.waitForFocusToSettle(device: device) {
                // 对焦已停稳，曝光即将开始：引闪钩子在这里调用
                self.flashTrigger.triggerFlash()
                self.performCapture()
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

    private func performCapture() {
        let settings: AVCapturePhotoSettings
        if format.isProRAW {
            // 找 ProRAW 像素格式
            guard let rawFormat = photoOutput.availableRawPhotoPixelFormatTypes.first(where: {
                AVCapturePhotoOutput.isAppleProRAWPixelFormat($0)
            }) else {
                DispatchQueue.main.async {
                    self.statusMessage = "这颗镜头不支持 ProRAW，已改用 HEIC"
                }
                captureHEIC()
                return
            }
            settings = AVCapturePhotoSettings(rawPixelFormatType: rawFormat)
            // ProRAW 系统规则：不能带实况、人像遮罩会自动关，这里不设置
        } else {
            settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            // HEIC 12MP 档：可带实况 + 深度 + 人像遮罩（原生人像模式才给的，这里普通拍照也给）
            if format == .heic12 {
                if photoOutput.isDepthDataDeliveryEnabled {
                    settings.isDepthDataDeliveryEnabled = true
                    settings.embedsDepthDataInPhoto = true
                }
                if photoOutput.isPortraitEffectsMatteDeliveryEnabled {
                    settings.isPortraitEffectsMatteDeliveryEnabled = true
                    settings.embedsPortraitEffectsMatteInPhoto = true
                }
            }
        }

        settings.flashMode = flashMode
        settings.photoQualityPrioritization = .quality
        settings.maxPhotoDimensions = chosenDimensions(for: format)

        let wantsLive = livePhotoOn && format.livePhotoAllowed
            && photoOutput.isLivePhotoCaptureEnabled
        if wantsLive {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + ".mov")
            settings.livePhotoMovieFileURL = url
        }

        pendingCaptures[settings.uniqueID] = PendingCapture(
            photoData: nil, liveMovieURL: settings.livePhotoMovieFileURL,
            expectsLiveMovie: wantsLive)
        photoOutput.capturePhoto(with: settings, delegate: self)
    }

    private func captureHEIC() {
        let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
        settings.flashMode = flashMode
        settings.photoQualityPrioritization = .quality
        settings.maxPhotoDimensions = chosenDimensions(for: .heic48)
        pendingCaptures[settings.uniqueID] = PendingCapture(
            photoData: nil, liveMovieURL: nil, expectsLiveMovie: false)
        photoOutput.capturePhoto(with: settings, delegate: self)
    }

    /// 按目标像素数从当前镜头支持的尺寸里挑最接近的一档
    private func chosenDimensions(for format: CaptureFormat) -> CMVideoDimensions {
        guard let device = currentDevice else { return photoOutput.maxPhotoDimensions }
        let supported = device.activeFormat.supportedMaxPhotoDimensions
        guard !supported.isEmpty else { return photoOutput.maxPhotoDimensions }
        let target = format.targetMegapixels * 1_000_000
        return supported.min(by: {
            abs(Double($0.width) * Double($0.height) - target)
                < abs(Double($1.width) * Double($1.height) - target)
        }) ?? photoOutput.maxPhotoDimensions
    }

    // MARK: - 保存到相册
    private func saveToLibrary(photoData: Data, liveMovieURL: URL?) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    self?.statusMessage = "没有相册权限，照片没保存"
                }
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
                        self?.statusMessage = "已保存到相册"
                        if let image = UIImage(data: photoData) {
                            let mp = Double(image.size.width * image.size.height) / 1_000_000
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
        saveToLibrary(photoData: data, liveMovieURL: pending.expectsLiveMovie ? pending.liveMovieURL : nil)
    }
}

// MARK: - 拍照回调
extension CameraManager: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingPhoto photo: AVCapturePhoto,
                     error: Error?) {
        let id = photo.resolvedSettings.uniqueID
        if let error {
            DispatchQueue.main.async { self.statusMessage = "拍照失败：\(error.localizedDescription)" }
            pendingCaptures[id] = nil
            return
        }
        guard let data = photo.fileDataRepresentation() else {
            DispatchQueue.main.async { self.statusMessage = "照片数据为空" }
            pendingCaptures[id] = nil
            return
        }
        pendingCaptures[id]?.photoData = data
        finishCaptureIfReady(id: id)
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingLivePhotoToMovieFileAt outputFileURL: URL,
                     duration: CMTime, photoDisplayTime: CMTime,
                     resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        let id = resolvedSettings.uniqueID
        if error != nil {
            // 实况视频失败就只存照片，不丢整张
            pendingCaptures[id]?.expectsLiveMovie = false
        }
        pendingCaptures[id]?.liveMovieDone = true
        finishCaptureIfReady(id: id)
    }
}
