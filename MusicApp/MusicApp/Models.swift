import Foundation

enum Platform: String, Codable, CaseIterable {
    case kuwo = "酷我"
    case kugou = "酷狗"
    case netease = "网易云"
    case qq = "QQ音乐"
    case yinyueku = "音乐库"
}

struct Song: Identifiable, Codable, Equatable, Hashable {
    var id: String { platform.rawValue + "|" + platformId }
    let platform: Platform
    let platformId: String   // 酷我 rid / 酷狗 hash / 网易云 id / QQ mid / 音乐库 id
    let title: String
    let artist: String
    let album: String
    let duration: Int        // 秒，0 = 未知
    let coverURL: String
    let extra: String        // 平台附加字段（如酷狗 album_id、QQ media_mid），可为空

    var durationText: String {
        guard duration > 0 else { return "" }
        return String(format: "%d:%02d", duration / 60, duration % 60)
    }
}

struct LyricLine: Identifiable, Equatable {
    let id = UUID()
    let time: Double
    let text: String
}

enum MusicError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let s): return s }
    }
}

func parseLRC(_ raw: String) -> [LyricLine] {
    var lines: [LyricLine] = []
    let pattern = #"\[(\d+):(\d+(?:\.\d+)?)\]"#
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
    for rawLine in raw.components(separatedBy: .newlines) {
        let ns = rawLine as NSString
        let matches = regex.matches(in: rawLine, range: NSRange(location: 0, length: ns.length))
        guard let last = matches.last else { continue }
        let text = ns.substring(from: last.range.location + last.range.length)
            .trimmingCharacters(in: .whitespaces)
        if text.isEmpty { continue }
        for m in matches {
            let min = Double(ns.substring(with: m.range(at: 1))) ?? 0
            let sec = Double(ns.substring(with: m.range(at: 2))) ?? 0
            lines.append(LyricLine(time: min * 60 + sec, text: text))
        }
    }
    return lines.sorted { $0.time < $1.time }
}
