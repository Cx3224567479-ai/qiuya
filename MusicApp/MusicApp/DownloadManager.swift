import Foundation

struct DownloadedSong: Codable, Identifiable, Equatable {
    var id: String { song.id }
    let song: Song
    let fileName: String
}

@MainActor
final class DownloadManager: ObservableObject {
    static let shared = DownloadManager()

    @Published var downloads: [DownloadedSong] = []
    @Published var downloadingIds: Set<String> = []
    @Published var errorText: String?

    private let dir: URL
    private let indexURL: URL

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        dir = docs.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        indexURL = dir.appendingPathComponent("index.json")
        if let data = try? Data(contentsOf: indexURL),
           let list = try? JSONDecoder().decode([DownloadedSong].self, from: data) {
            downloads = list.filter {
                FileManager.default.fileExists(atPath: dir.appendingPathComponent($0.fileName).path)
            }
        }
    }

    func isDownloaded(_ song: Song) -> Bool {
        downloads.contains { $0.song.id == song.id }
    }

    func localFileURL(for song: Song) -> URL? {
        guard let item = downloads.first(where: { $0.song.id == song.id }) else { return nil }
        let url = dir.appendingPathComponent(item.fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func download(_ song: Song) {
        guard !isDownloaded(song), !downloadingIds.contains(song.id) else { return }
        downloadingIds.insert(song.id)
        errorText = nil
        Task {
            do {
                let remote = try await SourceService.shared.streamURL(for: song)
                var request = URLRequest(url: remote)
                request.setValue(SourceService.userAgent, forHTTPHeaderField: "User-Agent")
                if let referer = SourceService.referer(for: song.platform) {
                    request.setValue(referer, forHTTPHeaderField: "Referer")
                }
                let (tempURL, response) = try await URLSession.shared.download(for: request)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    throw MusicError.message("下载失败（HTTP \(http.statusCode)）")
                }
                let ext = Self.fileExtension(from: remote, response: response)
                let safe = song.id.replacingOccurrences(of: "/", with: "_")
                    .replacingOccurrences(of: "|", with: "_")
                let fileName = safe + "." + ext
                let dest = dir.appendingPathComponent(fileName)
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: tempURL, to: dest)
                downloads.insert(DownloadedSong(song: song, fileName: fileName), at: 0)
                saveIndex()
            } catch {
                errorText = "下载失败：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)"
            }
            downloadingIds.remove(song.id)
        }
    }

    func delete(_ item: DownloadedSong) {
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(item.fileName))
        downloads.removeAll { $0.id == item.id }
        saveIndex()
    }

    private func saveIndex() {
        if let data = try? JSONEncoder().encode(downloads) {
            try? data.write(to: indexURL)
        }
    }

    private static func fileExtension(from url: URL, response: URLResponse) -> String {
        let known = ["mp3", "m4a", "flac", "aac", "ogg", "wav"]
        let ext = url.pathExtension.lowercased()
        if known.contains(ext) { return ext }
        if let mime = response.mimeType {
            if mime.contains("flac") { return "flac" }
            if mime.contains("mp4") || mime.contains("m4a") { return "m4a" }
            if mime.contains("ogg") { return "ogg" }
        }
        return "mp3"
    }
}
