import Foundation
import CryptoKit
import Compression

/// 各平台接口规格来自 LenoMusic 音源仓源码，并经本机实测（见交付说明）。
/// 本机出口在境外：酷我/酷狗官方直链在这里被地区限制，国内网络预期可通；
/// 酷我另有第三方兜底直链（本机实测通），官方失败时自动切换。
final class SourceService {
    static let shared = SourceService()
    static let userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36"

    static func referer(for platform: Platform) -> String? {
        switch platform {
        case .kuwo: return "https://www.kuwo.cn/"
        case .netease: return "https://music.163.com/"
        case .qq: return "https://y.qq.com/"
        case .kugou, .yinyueku: return nil
        }
    }

    private init() {}

    // MARK: - 对外接口

    func searchAll(keyword: String) async throws -> [Song] {
        async let kuwo = try? searchKuwo(keyword)
        async let kugou = try? searchKugou(keyword)
        async let netease = try? searchNetease(keyword)
        async let yinyueku = try? searchYinyueku(keyword)
        let groups = [await kuwo ?? [], await kugou ?? [], await netease ?? [], await yinyueku ?? []]
        var merged: [Song] = []
        var i = 0
        while groups.contains(where: { i < $0.count }) {
            for g in groups where i < g.count { merged.append(g[i]) }
            i += 1
        }
        if merged.isEmpty {
            throw MusicError.message("各平台都没搜到结果，检查网络后再试")
        }
        return merged
    }

    func streamURL(for song: Song) async throws -> URL {
        switch song.platform {
        case .kuwo: return try await kuwoStream(song)
        case .kugou: return try await kugouStream(song)
        case .netease: return try await neteaseStream(song)
        case .yinyueku: return try await yinyuekuStream(song)
        case .qq: throw MusicError.message("QQ音乐暂未接入")
        }
    }

    func lyrics(for song: Song) async throws -> [LyricLine] {
        switch song.platform {
        case .kuwo: return try await kuwoLyrics(song)
        case .kugou: return try await kugouLyrics(song)
        case .netease: return try await neteaseLyrics(song)
        case .yinyueku: return try await yinyuekuLyrics(song)
        case .qq: return []
        }
    }

    // MARK: - HTTP 基础

    private func request(_ urlString: String, method: String = "GET",
                         headers: [String: String] = [:], body: Data? = nil,
                         timeout: TimeInterval = 12) async throws -> Data {
        guard let url = URL(string: urlString) else {
            throw MusicError.message("请求地址不对")
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = body
        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw MusicError.message("服务器返回 HTTP \(http.statusCode)")
        }
        return data
    }

    private func json(_ data: Data) throws -> Any {
        try JSONSerialization.jsonObject(with: data)
    }

    private func enc(_ s: String) -> String {
        var set = CharacterSet.urlQueryAllowed
        set.remove(charactersIn: "+&=?#")
        return s.addingPercentEncoding(withAllowedCharacters: set) ?? s
    }

    private func str(_ dict: [String: Any], _ key: String) -> String {
        if let s = dict[key] as? String { return s }
        if let n = dict[key] as? NSNumber { return n.stringValue }
        return ""
    }

    // MARK: - 酷我

    private func searchKuwo(_ keyword: String) async throws -> [Song] {
        let url = "https://www.kuwo.cn/search/searchMusicBykeyWord?vipver=1&client=kt&ft=music&cluster=0&strategy=2012&encoding=utf8&rformat=json&mobi=1&issubtitle=1&show_copyright_off=1&pn=0&rn=15&all=\(enc(keyword))"
        let data = try await request(url)
        guard let root = try json(data) as? [String: Any],
              let list = root["abslist"] as? [[String: Any]] else {
            throw MusicError.message("酷我搜索结果解析失败")
        }
        return list.compactMap { item in
            let rid = str(item, "MUSICRID").replacingOccurrences(of: "MUSIC_", with: "")
            guard !rid.isEmpty else { return nil }
            var cover = ""
            let short = str(item, "web_albumpic_short")
            if !short.isEmpty {
                let path = short.hasPrefix("120/") ? "500/" + short.dropFirst(4) : short
                cover = "https://img2.kuwo.cn/star/albumcover/" + path
            }
            return Song(platform: .kuwo, platformId: rid,
                        title: str(item, "SONGNAME"), artist: str(item, "ARTIST"),
                        album: str(item, "ALBUM"), duration: Int(str(item, "DURATION")) ?? 0,
                        coverURL: cover, extra: "")
        }
    }

    private func kuwoStream(_ song: Song) async throws -> URL {
        // 官方接口（国内预期可通），依次试 source 与音质
        let sources = [
            "kwplayerhd_ar_4.3.0.8_tianbao_T1A_qirui.apk",
            "kwplayercar_ar_6.0.0.9_B_jiakong_vh.apk",
            "kwplayer_ar_4.4.2.7_B_nuoweida_vh.apk",
        ]
        for br in ["320kmp3", "2000kflac", "128kmp3"] {
            for source in sources {
                let url = "http://nmobi.kuwo.cn/mobi.s?f=web&type=convert_url_with_sign&br=\(br)&rid=\(song.platformId)&source=\(source)&user=0"
                guard let data = try? await request(url, timeout: 8),
                      let root = try? json(data) as? [String: Any],
                      (root["code"] as? NSNumber)?.intValue == 200,
                      let d = root["data"] as? [String: Any] else { continue }
                let link = str(d, "url")
                let format = str(d, "format").lowercased()
                let bitrate = (d["bitrate"] as? NSNumber)?.intValue ?? Int(str(d, "bitrate")) ?? 0
                guard link.hasPrefix("http"), link != "None",
                      ["mp3", "flac", "m4a", "ogg", "wav"].contains(format),
                      bitrate > 1,
                      let u = URL(string: link) else { continue }
                return u
            }
        }
        // 第三方兜底（本机实测通）
        for base in ["https://musicapi.haitangw.net/music/kw.php",
                     "https://music.nxinxz.com/kw.php"] {
            for level in ["exhigh", "lossless", "standard"] {
                let url = "\(base)?id=\(song.platformId)&level=\(level)&type=json"
                guard let data = try? await request(url, timeout: 8),
                      let root = try? json(data) as? [String: Any],
                      let d = root["data"] as? [String: Any] else { continue }
                let link = str(d, "url")
                if link.hasPrefix("http"), let u = URL(string: link) { return u }
            }
        }
        throw MusicError.message("酷我这首歌拿不到播放地址，可能要会员或接口暂时失效")
    }

    private func kuwoLyrics(_ song: Song) async throws -> [LyricLine] {
        let plain = "user=12345,web,web,web&requester=localhost&req=1&rid=MUSIC_\(song.platformId)"
        let key = Array("yeelion".utf8)
        var bytes = Array(plain.utf8)
        for i in bytes.indices { bytes[i] ^= key[i % key.count] }
        let b64 = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "%2B")
        let data = try await request(
            "http://newlyric.kuwo.cn/newlyric.lrc?\(b64)",
            headers: ["Referer": "http://www.kuwo.cn/"])
        // 头体以 \r\n\r\n 分隔，体为 zlib 压缩、GB18030 编码
        let sep = Data("\r\n\r\n".utf8)
        guard let range = data.range(of: sep) else { return [] }
        let body = data.subdata(in: range.upperBound..<data.count)
        guard body.count > 2 else { return [] }
        let deflate = body.subdata(in: 2..<body.count) // 去 zlib 头
        guard let inflated = Self.inflate(deflate) else { return [] }
        let gb = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        let text = String(data: inflated, encoding: String.Encoding(rawValue: gb)) ?? ""
        return parseLRC(text)
    }

    private static func inflate(_ data: Data) -> Data? {
        let capacity = max(data.count * 6, 65536)
        var dst = Data(count: capacity)
        let written = dst.withUnsafeMutableBytes { dstPtr -> Int in
            data.withUnsafeBytes { srcPtr -> Int in
                compression_decode_buffer(
                    dstPtr.bindMemory(to: UInt8.self).baseAddress!, capacity,
                    srcPtr.bindMemory(to: UInt8.self).baseAddress!, data.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { return nil }
        dst.count = written
        return dst
    }

    // MARK: - 酷狗

    private func searchKugou(_ keyword: String) async throws -> [Song] {
        var lastError: Error?
        for scheme in ["https", "http"] {
            do {
                let url = "\(scheme)://mobilecdn.kugou.com/api/v3/search/song?format=json&keyword=\(enc(keyword))&page=1&pagesize=15&showtype=1"
                let data = try await request(url, timeout: 10)
                guard let root = try json(data) as? [String: Any],
                      let d = root["data"] as? [String: Any],
                      let list = d["info"] as? [[String: Any]] else {
                    throw MusicError.message("酷狗搜索结果解析失败")
                }
                var songs: [Song] = list.compactMap { item in
                    let hash = str(item, "hash")
                    guard !hash.isEmpty else { return nil }
                    // extra: 320hash|sqhash
                    let extra = str(item, "320hash") + "|" + str(item, "sqhash")
                    return Song(platform: .kugou, platformId: hash,
                                title: str(item, "songname"), artist: str(item, "singername"),
                                album: str(item, "album_name"),
                                duration: (item["duration"] as? NSNumber)?.intValue ?? 0,
                                coverURL: "", extra: extra)
                }
                // 补封面（并发，失败留空）
                songs = await withTaskGroup(of: (Int, String).self) { group in
                    for (i, s) in songs.enumerated() {
                        group.addTask { (i, await self.kugouCover(hash: s.platformId)) }
                    }
                    var covers = [Int: String]()
                    for await (i, c) in group { covers[i] = c }
                    return songs.enumerated().map { i, s in
                        var copy = s
                        copy = Song(platform: s.platform, platformId: s.platformId, title: s.title,
                                    artist: s.artist, album: s.album, duration: s.duration,
                                    coverURL: covers[i] ?? "", extra: s.extra)
                        return copy
                    }
                }
                return songs
            } catch {
                lastError = error
            }
        }
        throw lastError ?? MusicError.message("酷狗搜索失败")
    }

    private func kugouCover(hash: String) async -> String {
        let url = "http://m.kugou.com/app/i/getSongInfo.php?cmd=playInfo&hash=\(hash)"
        guard let data = try? await request(url, timeout: 6),
              let root = try? json(data) as? [String: Any] else { return "" }
        var img = str(root, "album_img")
        if img.isEmpty { return "" }
        img = img.replacingOccurrences(of: "{size}", with: "480")
        if img.hasPrefix("http://") { img = "https://" + img.dropFirst(7) }
        return img
    }

    private func kugouStream(_ song: Song) async throws -> URL {
        let parts = song.extra.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        var hashes: [String] = []
        if parts.count > 0, !parts[0].isEmpty { hashes.append(parts[0]) } // 320k
        if parts.count > 1, !parts[1].isEmpty { hashes.append(parts[1]) } // flac
        hashes.append(song.platformId) // 128k
        for hash in hashes {
            let key = Insecure.MD5.hash(data: Data((hash + "kgcloudv2").utf8))
                .map { String(format: "%02x", $0) }.joined()
            let url = "https://trackercdn.kugou.com/i/v2/?cdnBackup=1&behavior=download&pid=1&cmd=21&appid=1001&hash=\(hash)&key=\(key)"
            guard let data = try? await request(url, timeout: 8),
                  let root = try? json(data) as? [String: Any],
                  (root["status"] as? NSNumber)?.intValue == 1,
                  let urls = root["mp3Url"] as? [String],
                  let link = urls.first(where: { $0.hasPrefix("http") }),
                  let u = URL(string: link) else { continue }
            return u
        }
        throw MusicError.message("酷狗这首歌拿不到播放地址，可能要会员或接口暂时失效")
    }

    private func kugouLyrics(_ song: Song) async throws -> [LyricLine] {
        let kw = enc("\(song.title) - \(song.artist)")
        let searchURL = "https://krcs.kugou.com/search?ver=1&man=yes&client=mobi&keyword=\(kw)&duration=\(song.duration)&hash=\(song.platformId)"
        let data = try await request(searchURL)
        guard let root = try json(data) as? [String: Any],
              let candidates = root["candidates"] as? [[String: Any]],
              let first = candidates.first else { return [] }
        let id = str(first, "id")
        let accesskey = str(first, "accesskey")
        guard !id.isEmpty, !accesskey.isEmpty else { return [] }
        let dlURL = "https://lyrics.kugou.com/download?ver=1&client=pc&id=\(id)&accesskey=\(accesskey)&fmt=lrc&charset=utf8"
        let dlData = try await request(dlURL)
        guard let dl = try json(dlData) as? [String: Any] else { return [] }
        let b64 = str(dl, "content")
        guard let raw = Data(base64Encoded: b64),
              let text = String(data: raw, encoding: .utf8) else { return [] }
        return parseLRC(text.replacingOccurrences(of: "\u{FEFF}", with: ""))
    }

    // MARK: - 网易云（GET 等价接口，本机实测通）

    private func searchNetease(_ keyword: String) async throws -> [Song] {
        let url = "https://music.163.com/api/cloudsearch/pc?s=\(enc(keyword))&type=1&offset=0&limit=15"
        let data = try await request(url, headers: ["Referer": "https://music.163.com/"])
        guard let root = try json(data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let list = result["songs"] as? [[String: Any]] else {
            throw MusicError.message("网易云搜索结果解析失败")
        }
        return list.compactMap { item in
            let id = str(item, "id")
            guard !id.isEmpty else { return nil }
            let artists = (item["ar"] as? [[String: Any]] ?? [])
                .map { str($0, "name") }.filter { !$0.isEmpty }.joined(separator: "/")
            let al = item["al"] as? [String: Any] ?? [:]
            var cover = str(al, "picUrl")
            if cover.hasPrefix("http://") { cover = "https://" + cover.dropFirst(7) }
            if !cover.isEmpty {
                cover = cover.components(separatedBy: "?")[0] + "?param=500y500"
            }
            let dt = (item["dt"] as? NSNumber)?.intValue ?? 0
            return Song(platform: .netease, platformId: id,
                        title: str(item, "name"), artist: artists,
                        album: str(al, "name"), duration: dt / 1000,
                        coverURL: cover, extra: "")
        }
    }

    private func neteaseStream(_ song: Song) async throws -> URL {
        for level in ["exhigh", "standard"] {
            let ids = enc("[\(song.platformId)]")
            let url = "https://music.163.com/api/song/enhance/player/url/v1?ids=\(ids)&level=\(level)&encodeType=mp3"
            guard let data = try? await request(url, headers: ["Referer": "https://music.163.com/"], timeout: 8),
                  let root = try? json(data) as? [String: Any],
                  let list = root["data"] as? [[String: Any]],
                  let item = list.first(where: { str($0, "id") == song.platformId }) ?? list.first
            else { continue }
            let link = str(item, "url")
            if link.hasPrefix("http"), let u = URL(string: link) { return u }
        }
        throw MusicError.message("网易云这首歌免登录拿不到播放地址（多半要会员），换酷我/酷狗那条结果试试")
    }

    private func neteaseLyrics(_ song: Song) async throws -> [LyricLine] {
        let url = "https://music.163.com/api/song/lyric?id=\(song.platformId)&lv=-1&kv=-1&tv=-1"
        let data = try await request(url, headers: ["Referer": "https://music.163.com/"])
        guard let root = try json(data) as? [String: Any],
              let lrc = root["lrc"] as? [String: Any] else { return [] }
        return parseLRC(str(lrc, "lyric"))
    }

    // MARK: - 音乐库（聚合站，规格来自源码；本机 POST 超时未验证，失败自动跳过）

    private func yinyuekuPost(_ form: [String: String]) async throws -> Data {
        let body = form.map { "\($0.key)=\(enc($0.value))" }.joined(separator: "&")
        return try await request(
            "http://yinyueku.cn/api.php", method: "POST",
            headers: ["Content-Type": "application/x-www-form-urlencoded"],
            body: Data(body.utf8), timeout: 10)
    }

    private func searchYinyueku(_ keyword: String) async throws -> [Song] {
        let data = try await yinyuekuPost(
            ["types": "search", "count": "15", "pages": "1", "name": keyword])
        guard let list = try json(data) as? [[String: Any]] else {
            throw MusicError.message("音乐库搜索结果解析失败")
        }
        return list.compactMap { item in
            let id = str(item, "id")
            guard !id.isEmpty else { return nil }
            let artists = (item["artist"] as? [String] ?? []).joined(separator: "/")
            // extra: source|sign|lyric_id|pic_id
            let extra = [str(item, "source"), str(item, "sign"),
                         str(item, "lyric_id"), str(item, "pic_id")].joined(separator: "|")
            return Song(platform: .yinyueku, platformId: id,
                        title: str(item, "name"), artist: artists,
                        album: str(item, "album"), duration: 0,
                        coverURL: "", extra: extra)
        }
    }

    private func yinyuekuParts(_ song: Song) -> [String] {
        var parts = song.extra.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        while parts.count < 4 { parts.append("") }
        return parts
    }

    private func yinyuekuStream(_ song: Song) async throws -> URL {
        let p = yinyuekuParts(song)
        let data = try await yinyuekuPost(
            ["types": "url", "id": song.platformId, "source": p[0], "sign": p[1]])
        guard let root = try json(data) as? [String: Any] else {
            throw MusicError.message("音乐库取播放地址失败")
        }
        let link = str(root, "url")
        guard link.hasPrefix("http"), let u = URL(string: link) else {
            throw MusicError.message("音乐库这首歌拿不到播放地址")
        }
        return u
    }

    private func yinyuekuLyrics(_ song: Song) async throws -> [LyricLine] {
        let p = yinyuekuParts(song)
        let data = try await yinyuekuPost(
            ["types": "lyric", "id": p[2], "source": p[0], "song": song.platformId, "sign": p[1]])
        guard let root = try json(data) as? [String: Any] else { return [] }
        return parseLRC(str(root, "lyric"))
    }
}
