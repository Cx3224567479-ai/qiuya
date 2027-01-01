import SwiftUI

let brandGreen = Color(red: 0.06, green: 0.72, blue: 0.50)

struct ContentView: View {
    @StateObject private var player = PlayerManager.shared
    @StateObject private var downloads = DownloadManager.shared
    @State private var showPlayer = false

    var body: some View {
        ZStack(alignment: .bottom) {
            TabView {
                SearchView(showPlayer: $showPlayer)
                    .tabItem { Label("搜索", systemImage: "magnifyingglass") }
                DownloadsView(showPlayer: $showPlayer)
                    .tabItem { Label("已下载", systemImage: "arrow.down.circle") }
            }
            .tint(brandGreen)
            if player.currentSong != nil {
                MiniPlayerBar { showPlayer = true }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 58)
            }
        }
        .sheet(isPresented: $showPlayer) {
            PlayerView()
        }
        .alert("提示", isPresented: Binding(
            get: { downloads.errorText != nil },
            set: { if !$0 { downloads.errorText = nil } }
        )) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(downloads.errorText ?? "")
        }
    }
}

// MARK: - 搜索页

struct SearchView: View {
    @Binding var showPlayer: Bool
    @State private var keyword = ""
    @State private var results: [Song] = []
    @State private var searching = false
    @State private var errorText: String?
    @State private var searchedOnce = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                        TextField("搜歌名、歌手", text: $keyword)
                            .submitLabel(.search)
                            .onSubmit { search() }
                        if !keyword.isEmpty {
                            Button { keyword = "" } label: {
                                Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
                            }
                        }
                    }
                    .padding(10)
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(10)
                    Button("搜索") { search() }
                        .font(.body.weight(.semibold))
                        .foregroundColor(brandGreen)
                        .disabled(keyword.trimmingCharacters(in: .whitespaces).isEmpty || searching)
                }
                .padding(.horizontal)
                .padding(.vertical, 10)

                if searching {
                    Spacer()
                    ProgressView("正在各平台搜索…")
                    Spacer()
                } else if let errorText {
                    Spacer()
                    VStack(spacing: 12) {
                        Text(errorText).multilineTextAlignment(.center).foregroundColor(.secondary)
                        Button("重试") { search() }
                            .buttonStyle(.borderedProminent).tint(brandGreen)
                    }.padding()
                    Spacer()
                } else if results.isEmpty {
                    Spacer()
                    Text(searchedOnce ? "没搜到，换个关键词试试" : "搜一首歌试试，比如「周杰伦 晴天」")
                        .foregroundColor(.secondary)
                    Spacer()
                } else {
                    List(results) { song in
                        SongRow(song: song) {
                            PlayerManager.shared.play(song: song, in: results)
                            showPlayer = true
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("LenoMusic")
        }
    }

    private func search() {
        let kw = keyword.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty, !searching else { return }
        searching = true
        errorText = nil
        Task {
            do {
                let found = try await SourceService.shared.searchAll(keyword: kw)
                results = found
                searchedOnce = true
                if found.isEmpty { errorText = nil }
            } catch {
                errorText = "搜索失败：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)"
            }
            searching = false
        }
    }
}

// MARK: - 已下载页

struct DownloadsView: View {
    @Binding var showPlayer: Bool
    @ObservedObject private var downloads = DownloadManager.shared

    var body: some View {
        NavigationStack {
            Group {
                if downloads.downloads.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 44)).foregroundColor(.secondary)
                        Text("还没有下载的歌\n在搜索结果里点下载按钮")
                            .multilineTextAlignment(.center).foregroundColor(.secondary)
                    }
                } else {
                    List {
                        ForEach(downloads.downloads) { item in
                            SongRow(song: item.song, hideDownload: true) {
                                PlayerManager.shared.play(
                                    song: item.song,
                                    in: downloads.downloads.map(\.song))
                                showPlayer = true
                            }
                        }
                        .onDelete { offsets in
                            for i in offsets { downloads.delete(downloads.downloads[i]) }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("已下载")
        }
    }
}

// MARK: - 歌曲行

struct SongRow: View {
    let song: Song
    var hideDownload = false
    let onTap: () -> Void
    @ObservedObject private var downloads = DownloadManager.shared
    @ObservedObject private var player = PlayerManager.shared

    var body: some View {
        HStack(spacing: 12) {
            CoverImage(urlString: song.coverURL, size: 48)
            VStack(alignment: .leading, spacing: 3) {
                Text(song.title)
                    .lineLimit(1)
                    .foregroundColor(player.currentSong?.id == song.id ? brandGreen : .primary)
                Text(song.artist + (song.album.isEmpty ? "" : " · \(song.album)"))
                    .font(.caption).foregroundColor(.secondary).lineLimit(1)
            }
            Spacer()
            Text(song.platform.rawValue)
                .font(.caption2)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(brandGreen.opacity(0.15))
                .foregroundColor(brandGreen)
                .cornerRadius(6)
            if !song.durationText.isEmpty {
                Text(song.durationText).font(.caption).foregroundColor(.secondary)
            }
            if !hideDownload {
                if downloads.isDownloaded(song) {
                    Image(systemName: "checkmark.circle.fill").foregroundColor(brandGreen)
                } else if downloads.downloadingIds.contains(song.id) {
                    ProgressView()
                } else {
                    Button {
                        downloads.download(song)
                    } label: {
                        Image(systemName: "arrow.down.circle")
                            .font(.title3).foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { onTap() }
    }
}

struct CoverImage: View {
    let urlString: String
    let size: CGFloat

    var body: some View {
        Group {
            if let url = URL(string: urlString), !urlString.isEmpty {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        placeholder
                    }
                }
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .cornerRadius(size * 0.16)
        .clipped()
    }

    private var placeholder: some View {
        ZStack {
            brandGreen.opacity(0.18)
            Image(systemName: "music.note").foregroundColor(brandGreen)
        }
    }
}

// MARK: - 迷你播放条

struct MiniPlayerBar: View {
    @ObservedObject private var player = PlayerManager.shared
    let onTap: () -> Void

    var body: some View {
        if let song = player.currentSong {
            HStack(spacing: 10) {
                CoverImage(urlString: song.coverURL, size: 42)
                VStack(alignment: .leading, spacing: 2) {
                    Text(song.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(song.artist).font(.caption).foregroundColor(.secondary).lineLimit(1)
                }
                Spacer()
                if player.isLoading {
                    ProgressView()
                } else {
                    Button { player.togglePlay() } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title2).foregroundColor(brandGreen)
                    }
                }
                Button { player.next() } label: {
                    Image(systemName: "forward.fill")
                        .font(.title3).foregroundColor(.primary)
                }
            }
            .padding(10)
            .background(.ultraThinMaterial)
            .cornerRadius(14)
            .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
            .contentShape(Rectangle())
            .onTapGesture { onTap() }
        }
    }
}

// MARK: - 播放页

struct PlayerView: View {
    @ObservedObject private var player = PlayerManager.shared
    @ObservedObject private var downloads = DownloadManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var scrubbing = false
    @State private var scrubValue: Double = 0
    @State private var showLyrics = false

    var body: some View {
        VStack(spacing: 18) {
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.down").font(.title3)
                }
                Spacer()
                if let song = player.currentSong {
                    Text(song.platform.rawValue).font(.caption).foregroundColor(.secondary)
                }
                Spacer()
                if let song = player.currentSong {
                    if downloads.isDownloaded(song) {
                        Image(systemName: "checkmark.circle.fill").foregroundColor(brandGreen)
                    } else if downloads.downloadingIds.contains(song.id) {
                        ProgressView()
                    } else {
                        Button { downloads.download(song) } label: {
                            Image(systemName: "arrow.down.circle").font(.title3)
                        }
                    }
                }
            }
            .foregroundColor(.primary)

            if let song = player.currentSong {
                if showLyrics && !player.lyrics.isEmpty {
                    LyricsView()
                        .frame(maxHeight: .infinity)
                } else {
                    Spacer()
                    CoverImage(urlString: song.coverURL, size: 280)
                        .shadow(color: .black.opacity(0.2), radius: 16, y: 6)
                    Spacer()
                }

                VStack(spacing: 4) {
                    Text(song.title).font(.title3.weight(.bold)).lineLimit(1)
                    Text(song.artist).foregroundColor(.secondary).lineLimit(1)
                }

                if let error = player.errorText {
                    VStack(spacing: 8) {
                        Text(error).font(.footnote).foregroundColor(.red)
                            .multilineTextAlignment(.center)
                        Button("重试") { player.retry() }
                            .buttonStyle(.borderedProminent).tint(brandGreen)
                    }
                }

                VStack(spacing: 4) {
                    Slider(
                        value: Binding(
                            get: { scrubbing ? scrubValue : player.currentTime },
                            set: { scrubValue = $0 }
                        ),
                        in: 0...max(player.duration, 1),
                        onEditingChanged: { editing in
                            if editing {
                                scrubbing = true
                                scrubValue = player.currentTime
                            } else {
                                player.seek(to: scrubValue)
                                scrubbing = false
                            }
                        }
                    )
                    .tint(brandGreen)
                    HStack {
                        Text(timeText(scrubbing ? scrubValue : player.currentTime))
                        Spacer()
                        Text(timeText(player.duration))
                    }
                    .font(.caption).foregroundColor(.secondary)
                }

                HStack(spacing: 44) {
                    Button { player.previous() } label: {
                        Image(systemName: "backward.fill").font(.title)
                    }
                    ZStack {
                        Circle().fill(brandGreen).frame(width: 72, height: 72)
                        if player.isLoading {
                            ProgressView().tint(.white)
                        } else {
                            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                                .font(.title).foregroundColor(.white)
                        }
                    }
                    .onTapGesture { player.togglePlay() }
                    Button { player.next() } label: {
                        Image(systemName: "forward.fill").font(.title)
                    }
                }
                .foregroundColor(.primary)

                Button {
                    withAnimation { showLyrics.toggle() }
                } label: {
                    Text(showLyrics ? "看封面" : (player.lyrics.isEmpty ? "歌词加载中/暂无歌词" : "看歌词"))
                        .font(.footnote)
                        .foregroundColor(player.lyrics.isEmpty ? .secondary : brandGreen)
                }
                .disabled(player.lyrics.isEmpty && !showLyrics)
            } else {
                Spacer()
                Text("还没有在播的歌").foregroundColor(.secondary)
                Spacer()
            }
        }
        .padding(24)
    }

    private func timeText(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let s = Int(seconds)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

struct LyricsView: View {
    @ObservedObject private var player = PlayerManager.shared

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                VStack(spacing: 14) {
                    ForEach(Array(player.lyrics.enumerated()), id: \.offset) { index, line in
                        Text(line.text)
                            .font(index == player.lyricIndex ? .title3.weight(.bold) : .body)
                            .foregroundColor(index == player.lyricIndex ? brandGreen : .secondary)
                            .multilineTextAlignment(.center)
                            .id(index)
                            .onTapGesture { player.seek(to: line.time) }
                    }
                }
                .padding(.vertical, 40)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: player.lyricIndex) { idx in
                guard idx >= 0 else { return }
                withAnimation { proxy.scrollTo(idx, anchor: .center) }
            }
        }
    }
}
