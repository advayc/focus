import Foundation

struct SyncedLyricLine: Identifiable, Equatable, Sendable {
    let id: Int
    let seconds: Double
    let text: String
}

struct LyricDocument: Equatable, Sendable {
    enum Source: String, Sendable {
        case lrclib = "LRCLIB"
        case musixmatch = "Musixmatch"
        case petitlyrics = "PetitLyrics"
    }

    enum Body: Equatable, Sendable {
        case instrumental
        case plain([String])
        case synced([SyncedLyricLine])
    }

    let source: Source
    let body: Body
}

enum LyricsHold {
    /// A completed lookup belongs to the track that started it and always replaces the panel state.
    static func shouldReplace(existingHasLyrics: Bool, with document: LyricDocument?) -> Bool {
        _ = existingHasLyrics
        _ = document
        return true
    }
}

enum LyricsCatalog {
    static func lookup(title: String, artist: String, album: String, duration: Double) async -> LyricDocument? {
        guard !Task.isCancelled else { return nil }
        let key = [title, artist, album, String(Int(duration.rounded()))].joined(separator: "|").lowercased()
        if let cached = cached(key) { return cached }
        let lrclib = await lrclib(title: title, artist: artist, album: album, duration: duration)
        guard !Task.isCancelled else { return nil }
        if isSynced(lrclib) {
            store(lrclib, for: key)
            return lrclib
        }
        async let musixmatch = musixmatch(title: title, artist: artist, album: album, duration: duration)
        async let petit = petitLyrics(title: title, artist: artist, album: album)
        let match = await musixmatch
        guard !Task.isCancelled else { return nil }
        // A synced Musixmatch result outranks every remaining fallback. Returning cancels PetitLyrics.
        if isSynced(match) {
            store(match, for: key)
            return match
        }
        let found = [lrclib, match, await petit].compactMap { $0 }
        guard !Task.isCancelled else { return nil }
        let best = found.first { isSynced($0) } ?? found.first { isPlain($0) } ?? found.first
        store(best, for: key)
        return best
    }

    private static let timestamp = try! NSRegularExpression(pattern: #"^\s*\[(?:(\d+):)?(\d+)(?:\.(\d+))?\]\s*(.*)$"#)
    private static let lineElement = try! NSRegularExpression(pattern: #"<line(?:\s[^>]*)?>([\s\S]*?)</line>"#)

    static func parseLRC(_ raw: String) -> [SyncedLyricLine] {
        var lines: [SyncedLyricLine] = []
        for (index, entry) in raw.split(whereSeparator: \.isNewline).enumerated() {
            let text = String(entry)
            let range = NSRange(text.startIndex..., in: text)
            guard let match = timestamp.firstMatch(in: text, range: range) else { continue }
            func group(_ index: Int) -> String? {
                let range = match.range(at: index)
                guard range.location != NSNotFound, let swift = Range(range, in: text) else { return nil }
                return String(text[swift])
            }
            let minutes = Double(group(1) ?? "0") ?? 0
            let seconds = Double(group(2) ?? "0") ?? 0
            let fraction: Double
            if let digits = group(3) {
                fraction = (Double(digits) ?? 0) / pow(10, Double(digits.count))
            } else {
                fraction = 0
            }
            lines.append(SyncedLyricLine(id: index, seconds: minutes * 60 + seconds + fraction, text: (group(4) ?? "").trimmingCharacters(in: .whitespaces)))
        }
        return lines
    }

    static func parseMusixmatchSubtitle(_ raw: String) -> [SyncedLyricLine] {
        let lrc = parseLRC(raw)
        if lrc.contains(where: { !$0.text.isEmpty }) { return lrc }
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) else { return lrc }
        let items: [Any]
        if let array = json as? [Any] {
            items = array
        } else if let object = json as? [String: Any], let array = object["subtitle"] as? [Any] {
            items = array
        } else {
            return lrc
        }
        var lines: [SyncedLyricLine] = []
        for (index, item) in items.enumerated() {
            guard let row = item as? [String: Any] else { continue }
            let text = (row["text"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let time: Double
            if let total = (row["time"] as? [String: Any])?["total"] as? Double {
                time = total
            } else if let total = row["time"] as? Double {
                time = total
            } else {
                time = 0
            }
            lines.append(SyncedLyricLine(id: index, seconds: time, text: text))
        }
        return lines
    }

    static func decodePetitLineSync(timing: Data, text: String) -> [SyncedLyricLine] {
        let bytes = [UInt8](timing)
        guard bytes.count >= 0xCE else { return [] }
        var key = Int(bytes[0x1A]) | (Int(bytes[0x1B]) << 8)
        if bytes[0x19] != 0 {
            let shuffled = (key & 0x3)
                | ((key & 0xC) << 2)
                | ((key & 0x30) >> 2)
                | ((key & 0xC0) << 2)
                | ((key & 0x300) >> 2)
                | ((key & 0xC00) << 2)
                | ((key & 0x3000) >> 2)
                | (key & 0xC000)
            key = shuffled & 0xFFFF
        }
        let count = Int(bytes[0x38]) | (Int(bytes[0x39]) << 8) | (Int(bytes[0x3A]) << 16) | (Int(bytes[0x3B]) << 24)
        guard count > 0, count < 5000, bytes.count >= 0xCC + count * 2 else { return [] }
        let lines = text.components(separatedBy: .newlines)
        var elapsed = 0
        var result: [SyncedLyricLine] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            let offset = 0xCC + index * 2
            let raw = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
            let centiseconds = ((raw ^ key) & 0xFFFF) + 65536 * (elapsed / 65536)
            elapsed = centiseconds
            let line = index < lines.count ? lines[index].trimmingCharacters(in: .whitespaces) : ""
            result.append(SyncedLyricLine(id: index, seconds: Double(centiseconds) / 100, text: line))
        }
        return result
    }

    static func parsePetitWordSync(_ xml: String) -> [SyncedLyricLine] {
        var lines: [SyncedLyricLine] = []
        let range = NSRange(xml.startIndex..., in: xml)
        for (index, match) in lineElement.matches(in: xml, range: range).enumerated() {
            guard let body = Range(match.range(at: 1), in: xml) else { continue }
            let part = String(xml[body])
            guard let text = xmlValue(part, tag: "linestring"),
                  let stamp = xmlValue(part, tag: "starttime"),
                  let milliseconds = Double(stamp) else { continue }
            lines.append(SyncedLyricLine(id: index, seconds: milliseconds / 1000, text: decodeXML(text).trimmingCharacters(in: .whitespaces)))
        }
        return lines
    }

    private static var memory: [String: LyricDocument] = [:]
    private static let memoryLock = NSLock()

    private static func cached(_ key: String) -> LyricDocument? {
        memoryLock.lock()
        defer { memoryLock.unlock() }
        return memory[key]
    }

    private static func store(_ document: LyricDocument?, for key: String) {
        guard let document else { return }
        memoryLock.lock()
        if memory.count >= FocusIdle.lyricsCacheLimit, memory[key] == nil {
            if let oldest = memory.keys.first { memory.removeValue(forKey: oldest) }
        }
        memory[key] = document
        memoryLock.unlock()
    }

    private static func isSynced(_ document: LyricDocument?) -> Bool {
        if case .synced = document?.body { return true }
        return false
    }

    private static func isPlain(_ document: LyricDocument?) -> Bool {
        if case .plain = document?.body { return true }
        return false
    }

    private static func lrclib(title: String, artist: String, album: String, duration: Double) async -> LyricDocument? {
        var endpoint = URLComponents(string: "https://lrclib.net/api/get")!
        endpoint.queryItems = [
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "artist_name", value: artist),
            URLQueryItem(name: "album_name", value: album),
        ]
        if duration > 0 && duration <= 3600 {
            endpoint.queryItems?.append(URLQueryItem(name: "duration", value: String(Int(duration.rounded()))))
        }
        guard let url = endpoint.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue("Focus/1.1 (macOS focus timer)", forHTTPHeaderField: "User-Agent")
        guard let (data, status) = try? await data(for: request), status == 200,
              let lyrics = try? JSONDecoder().decode(LRCLIBResponse.self, from: data) else { return nil }
        if lyrics.instrumental { return LyricDocument(source: .lrclib, body: .instrumental) }
        if let synced = nonEmpty(parseLRC(lyrics.syncedLyrics ?? "")) {
            return LyricDocument(source: .lrclib, body: .synced(synced))
        }
        if let plain = plainLines(lyrics.plainLyrics ?? stripTimestamps(lyrics.syncedLyrics)) {
            return LyricDocument(source: .lrclib, body: .plain(plain))
        }
        return nil
    }

    private static func musixmatch(title: String, artist: String, album: String, duration: Double) async -> LyricDocument? {
        guard let token = await MusixmatchSession.shared.token() else { return nil }
        var endpoint = URLComponents(string: "https://apic-appmobile.musixmatch.com/ws/1.1/macro.subtitles.get")!
        var items = [
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "namespace", value: "lyrics_richsynched"),
            URLQueryItem(name: "subtitle_format", value: "lrc"),
            URLQueryItem(name: "app_id", value: "mac-ios-v2.0"),
            URLQueryItem(name: "usertoken", value: token),
            URLQueryItem(name: "q_track", value: title),
            URLQueryItem(name: "q_artist", value: artist),
        ]
        if !album.isEmpty { items.append(URLQueryItem(name: "q_album", value: album)) }
        if duration > 0 && duration <= 3600 {
            let seconds = String(Int(duration.rounded()))
            items.append(URLQueryItem(name: "q_duration", value: seconds))
            items.append(URLQueryItem(name: "f_subtitle_length", value: seconds))
            items.append(URLQueryItem(name: "f_subtitle_length_max_deviation", value: "40"))
        }
        endpoint.queryItems = items
        guard let url = endpoint.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 12)
        musixmatchHeaders(&request)
        guard let (data, status) = try? await data(for: request), status == 200,
              let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let hit = musixmatchHit(json)
        if !hit.trackName.isEmpty && !sameRecording(title: title, artist: artist, foundTitle: hit.trackName, foundArtist: hit.artistName) {
            return nil
        }
        if hit.instrumental && (hit.synced ?? "").isEmpty && (hit.plain ?? "").isEmpty {
            return LyricDocument(source: .musixmatch, body: .instrumental)
        }
        if let synced = hit.synced, let lines = nonEmpty(parseMusixmatchSubtitle(synced)) {
            return LyricDocument(source: .musixmatch, body: .synced(lines))
        }
        if let plain = plainLines(stripMusixmatchNotice(hit.plain)) {
            return LyricDocument(source: .musixmatch, body: .plain(plain))
        }
        return nil
    }

    private static func petitLyrics(title: String, artist: String, album: String) async -> LyricDocument? {
        guard let timed = await petitRequest(title: title, artist: artist, album: album, lyricsType: 3),
              let payload = Data(base64Encoded: timed.data) else { return nil }
        if timed.type == "3", let lines = nonEmpty(parsePetitWordSync(String(decoding: payload, as: UTF8.self))) {
            return LyricDocument(source: .petitlyrics, body: .synced(lines))
        }
        if timed.type == "1", let lines = plainLines(String(decoding: payload, as: UTF8.self)) {
            return LyricDocument(source: .petitlyrics, body: .plain(lines))
        }
        guard !Task.isCancelled,
              let plain = await petitRequest(title: title, artist: artist, album: album, lyricsType: 1),
              let data = Data(base64Encoded: plain.data) else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        if timed.type == "2", let lines = nonEmpty(decodePetitLineSync(timing: payload, text: text)) {
            return LyricDocument(source: .petitlyrics, body: .synced(lines))
        }
        return plainLines(text).map { LyricDocument(source: .petitlyrics, body: .plain($0)) }
    }

    private struct PetitSong {
        let type: String
        let data: String
    }

    private static func petitRequest(title: String, artist: String, album: String, lyricsType: Int) async -> PetitSong? {
        let fields = [
            "lyricsType": String(lyricsType),
            "sdkVer": "1.3.4",
            "userId": "642bbdc6-128a-4b67-a10b-bc09191b0cfe",
            "appName": "HF Player",
            "pkgName": "com.onkyo.jp.musicplayer",
            "clientAppId": "on354007",
            "index": "0",
            "logFlag": "0",
            "verCode": "212",
            "verName": "2.7.0",
            "maxcount": "1",
            "terminalType": "0",
            "key_album": album,
            "key_artist": artist,
            "key_title": title,
        ]
        var request = URLRequest(url: URL(string: "https://on.petitlyrics.com/api/GetPetitLyricsData.php")!, timeoutInterval: 12)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("Dalvik/2.1.0 (Linux; U; Android 5.1.1; LM-G820UM Build/LMY48Z)", forHTTPHeaderField: "User-Agent")
        request.httpBody = formBody(fields)
        guard let (data, status) = try? await data(for: request), status == 200,
              let xml = String(data: data, encoding: .utf8),
              let type = xmlValue(xml, tag: "lyricsType"),
              let payload = xmlValue(xml, tag: "lyricsData"),
              !payload.isEmpty else { return nil }
        return PetitSong(type: type, data: payload)
    }

    private struct MusixmatchHit {
        var synced: String?
        var plain: String?
        var instrumental = false
        var trackName = ""
        var artistName = ""
    }

    private static func musixmatchHit(_ json: Any) -> MusixmatchHit {
        var hit = MusixmatchHit()
        func walk(_ value: Any, key: String?) {
            if let key {
                switch key {
                case "subtitle_body":
                    if hit.synced == nil, let text = value as? String { hit.synced = text }
                case "lyrics_body":
                    if hit.plain == nil, let text = value as? String { hit.plain = text }
                case "instrumental":
                    if (value as? Int) == 1 || (value as? String) == "1" { hit.instrumental = true }
                case "track_name":
                    if hit.trackName.isEmpty, let text = value as? String { hit.trackName = text }
                case "artist_name":
                    if hit.artistName.isEmpty, let text = value as? String { hit.artistName = text }
                default:
                    break
                }
            }
            if let object = value as? [String: Any] {
                for (name, child) in object { walk(child, key: name) }
            } else if let list = value as? [Any] {
                for child in list { walk(child, key: nil) }
            }
        }
        walk(json, key: nil)
        return hit
    }

    private static func musixmatchHeaders(_ request: inout URLRequest) {
        let agent = "Musixmatch/2025120901 CFNetwork/3860.300.31 Darwin/25.2.0"
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
        request.setValue(agent, forHTTPHeaderField: "X-User-Agent")
        request.setValue("x-mxm-token-guid=", forHTTPHeaderField: "X-Cookie")
        request.setValue("10.1.1", forHTTPHeaderField: "x-mxm-app-version")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
    }

    private static func sameRecording(title: String, artist: String, foundTitle: String, foundArtist: String) -> Bool {
        let wantedTitle = normalized(title)
        let found = normalized(foundTitle)
        guard !wantedTitle.isEmpty, !found.isEmpty else { return false }
        let titleMatches = found.contains(wantedTitle) || wantedTitle.contains(found) || sharesWord(wantedTitle, found)
        let wantedArtist = normalized(artist)
        let foundArtist = normalized(foundArtist)
        guard !wantedArtist.isEmpty, !foundArtist.isEmpty else { return titleMatches }
        let artistMatches = foundArtist.contains(wantedArtist) || wantedArtist.contains(foundArtist) || sharesWord(wantedArtist, foundArtist)
        return titleMatches && artistMatches
    }

    private static func normalized(_ value: String) -> String {
        value.lowercased().filter { $0.isLetter || $0.isNumber || $0 == " " }.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
    }

    private static func sharesWord(_ left: String, _ right: String) -> Bool {
        let words = Set(left.split(separator: " ").map(String.init).filter { $0.count > 2 })
        return right.split(separator: " ").contains { words.contains(String($0)) }
    }

    private static func stripMusixmatchNotice(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cut = raw.split(whereSeparator: \.isNewline).prefix { line in
            let text = line.lowercased()
            return !text.contains("not for commercial use") && !text.contains("*******")
        }
        return cut.joined(separator: "\n")
    }

    private static func stripTimestamps(_ raw: String?) -> String? {
        raw?.replacingOccurrences(of: #"(?m)^\s*\[\d+:\d+(?:\.\d+)?\]\s*"#, with: "", options: .regularExpression)
    }

    private static func plainLines(_ raw: String?) -> [String]? {
        guard let raw else { return nil }
        let lines = raw.split(whereSeparator: \.isNewline).map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return lines.isEmpty ? nil : lines
    }

    private static func nonEmpty(_ lines: [SyncedLyricLine]) -> [SyncedLyricLine]? {
        lines.contains { !$0.text.isEmpty } ? lines : nil
    }

    private static func xmlValue(_ xml: String, tag: String) -> String? {
        // These fields have literal, attribute-free tags. Avoid compiling two regexes per line.
        guard let open = xml.range(of: "<\(tag)>", options: .literal),
              let close = xml.range(of: "</\(tag)>", options: .literal, range: open.upperBound..<xml.endIndex) else { return nil }
        return String(xml[open.upperBound..<close.lowerBound])
    }

    private static func decodeXML(_ text: String) -> String {
        guard text.contains("&") else { return text }
        return text.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func formBody(_ fields: [String: String]) -> Data {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return Data(fields.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }.joined(separator: "&").utf8)
    }

    private static func data(for request: URLRequest) async throws -> (Data, Int) {
        try Task.checkCancellation()
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private struct LRCLIBResponse: Decodable {
        let instrumental: Bool
        let plainLyrics: String?
        let syncedLyrics: String?
    }
}

private actor MusixmatchSession {
    static let shared = MusixmatchSession()
    private var token: String?
    private var expiry = Date.distantPast

    func token() async -> String? {
        guard !Task.isCancelled else { return nil }
        if let token, expiry > Date() { return token }
        guard let fresh = await fetchToken(), fresh.count > 8, !fresh.allSatisfy({ $0 == "0" }), !fresh.contains("UpgradeOnly") else {
            token = nil
            return nil
        }
        token = fresh
        expiry = Date().addingTimeInterval(8 * 60)
        return fresh
    }

    private func fetchToken() async -> String? {
        var endpoint = URLComponents(string: "https://apic-appmobile.musixmatch.com/ws/1.1/token.get")!
        endpoint.queryItems = [
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "app_id", value: "mac-ios-v2.0"),
            URLQueryItem(name: "t", value: String(Int(Date().timeIntervalSince1970 * 1000))),
        ]
        guard let url = endpoint.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 12)
        let agent = "Musixmatch/2025120901 CFNetwork/3860.300.31 Darwin/25.2.0"
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
        request.setValue(agent, forHTTPHeaderField: "X-User-Agent")
        request.setValue("x-mxm-token-guid=", forHTTPHeaderField: "X-Cookie")
        request.setValue("10.1.1", forHTTPHeaderField: "x-mxm-app-version")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = json["message"] as? [String: Any],
              let header = message["header"] as? [String: Any],
              (header["status_code"] as? Int) == 200,
              let body = message["body"] as? [String: Any],
              let value = body["user_token"] as? String else { return nil }
        return value
    }
}
