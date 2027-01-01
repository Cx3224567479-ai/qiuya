import Foundation
import AVFoundation
import MediaPlayer
import UIKit

@MainActor
final class PlayerManager: ObservableObject {
    static let shared = PlayerManager()

    @Published var queue: [Song] = []
    @Published var currentIndex: Int = -1
    @Published var isPlaying = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var isLoading = false
    @Published var errorText: String?
    @Published var lyrics: [LyricLine] = []
    @Published var lyricIndex: Int = -1

    var currentSong: Song? {
        guard queue.indices.contains(currentIndex) else { return nil }
        return queue[currentIndex]
    }

    private var player: AVPlayer?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var playToken = 0

    private init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        setupRemoteCommands()
    }

    // MARK: - 播放控制

    func play(song: Song, in list: [Song]) {
        if let idx = list.firstIndex(of: song) {
            queue = list
            start(index: idx)
        } else {
            queue = [song]
            start(index: 0)
        }
    }

    func start(index: Int) {
        guard queue.indices.contains(index) else { return }
        currentIndex = index
        let song = queue[index]
        playToken += 1
        let token = playToken
        // 清旧状态
        stopPlayer()
        currentTime = 0
        duration = Double(song.duration)
        lyrics = []
        lyricIndex = -1
        errorText = nil
        isLoading = true
        isPlaying = false
        updateNowPlaying()

        Task {
            do {
                let url: URL
                if let local = DownloadManager.shared.localFileURL(for: song) {
                    url = local
                } else {
                    url = try await SourceService.shared.streamURL(for: song)
                }
                guard token == playToken else { return }
                let item = AVPlayerItem(url: url)
                let p = AVPlayer(playerItem: item)
                player = p
                addObservers(item: item)
                try? AVAudioSession.sharedInstance().setActive(true)
                p.play()
                isPlaying = true
                isLoading = false
                updateNowPlaying()
                loadLyrics(song: song, token: token)
                loadArtwork(song: song, token: token)
            } catch {
                guard token == playToken else { return }
                isLoading = false
                isPlaying = false
                errorText = "播放失败：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)，点重试再试一次"
                updateNowPlaying()
            }
        }
    }

    func retry() {
        guard currentIndex >= 0 else { return }
        start(index: currentIndex)
    }

    func togglePlay() {
        guard let p = player else {
            if currentIndex >= 0 { retry() }
            return
        }
        if isPlaying {
            p.pause()
            isPlaying = false
        } else {
            try? AVAudioSession.sharedInstance().setActive(true)
            p.play()
            isPlaying = true
        }
        updateNowPlaying()
    }

    func next() {
        guard !queue.isEmpty else { return }
        start(index: (currentIndex + 1) % queue.count)
    }

    func previous() {
        guard !queue.isEmpty else { return }
        if currentTime > 3 {
            seek(to: 0)
            return
        }
        start(index: (currentIndex - 1 + queue.count) % queue.count)
    }

    func seek(to seconds: Double) {
        guard let p = player else { return }
        let target = max(0, min(seconds, duration > 0 ? duration : seconds))
        p.seek(to: CMTime(seconds: target, preferredTimescale: 600)) { [weak self] _ in
            Task { @MainActor in
                self?.currentTime = target
                self?.updateLyricIndex()
                self?.updateNowPlaying()
            }
        }
    }

    // MARK: - 内部

    private func stopPlayer() {
        if let obs = timeObserver, let p = player {
            p.removeTimeObserver(obs)
        }
        timeObserver = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil
        player?.pause()
        player = nil
    }

    private func addObservers(item: AVPlayerItem) {
        guard let p = player else { return }
        timeObserver = p.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                self.currentTime = time.seconds.isFinite ? time.seconds : 0
                if let d = self.player?.currentItem?.duration.seconds, d.isFinite, d > 0 {
                    self.duration = d
                }
                self.updateLyricIndex()
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.next() }
        }
    }

    private func updateLyricIndex() {
        guard !lyrics.isEmpty else { lyricIndex = -1; return }
        var idx = -1
        for (i, line) in lyrics.enumerated() {
            if line.time <= currentTime { idx = i } else { break }
        }
        if idx != lyricIndex { lyricIndex = idx }
    }

    private func loadLyrics(song: Song, token: Int) {
        Task {
            if let lines = try? await SourceService.shared.lyrics(for: song), !lines.isEmpty {
                guard token == playToken else { return }
                lyrics = lines
                updateLyricIndex()
            }
        }
    }

    private var artwork: MPMediaItemArtwork?
    private func loadArtwork(song: Song, token: Int) {
        artwork = nil
        guard let url = URL(string: song.coverURL), !song.coverURL.isEmpty else { return }
        Task {
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  let image = UIImage(data: data),
                  token == playToken else { return }
            artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            updateNowPlaying()
        }
    }

    private func updateNowPlaying() {
        guard let song = currentSong else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: song.title,
            MPMediaItemPropertyArtist: song.artist,
            MPMediaItemPropertyAlbumTitle: song.album,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in if self?.isPlaying == false { self?.togglePlay() } }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in if self?.isPlaying == true { self?.togglePlay() } }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlay() }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.next() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previous() }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.seek(to: e.positionTime) }
            return .success
        }
    }
}
