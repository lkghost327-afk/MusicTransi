import Foundation
import YouTubeKit

actor YouTubeSource {
    static let shared = YouTubeSource()

    private struct CachedStream {
        let url: URL
        let expires: Date
    }

    private var streamCache: [String: CachedStream] = [:]
    private let clientVersion = "1.20260121.03.00"

    nonisolated static func warmUp() async {
        _ = try? await YouTube(videoID: "dQw4w9WgXcQ", methods: [.local]).streams
    }

    static func videoID(from id: String) -> String? {
        if id.range(of: #"^[A-Za-z0-9_-]{11}$"#, options: .regularExpression) != nil {
            return id
        }
        guard let regex = try? NSRegularExpression(pattern: #"(?:[?&]v=|youtu\.be/)([A-Za-z0-9_-]{11})(?:[^A-Za-z0-9_-]|$)"#),
              let match = regex.firstMatch(in: id, range: NSRange(id.startIndex..., in: id)),
              let range = Range(match.range(at: 1), in: id) else {
            return nil
        }
        return String(id[range])
    }

    // MARK: - Search & Browse (YouTube Music InnerTube)

    func searchSongs(_ query: String) async throws -> [Track] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let json = try await musicPost("search", body: [
            "context": musicContext(),
            "query": trimmed,
            "params": "EgWKAQIIAWoMEAMQBBAJEAoQBRAV"
        ])
        var seen = Set<String>()
        var tracks: [Track] = []
        for item in collectRenderers(named: "musicResponsiveListItemRenderer", in: json) {
            guard let track = parseSongRenderer(item), track.durationSeconds > 0, seen.insert(track.id).inserted else { continue }
            tracks.append(track)
            if tracks.count >= 30 { break }
        }
        return tracks
    }

    func searchAlbums(_ query: String) async throws -> [Album] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let json = try await musicPost("search", body: [
            "context": musicContext(),
            "query": trimmed,
            "params": "EgWKAQIYAWoMEAMQBBAJEAoQBRAV"
        ])
        var seen = Set<String>()
        var albums: [Album] = []
        for item in collectRenderers(named: "musicResponsiveListItemRenderer", in: json) {
            guard let nav = item["navigationEndpoint"] as? [String: Any],
                  let browse = nav["browseEndpoint"] as? [String: Any],
                  let browseId = browse["browseId"] as? String,
                  !browseId.isEmpty,
                  seen.insert(browseId).inserted else { continue }
            let cols = flexColumnRuns(item)
            let title = cols.first?.joined() ?? ""
            guard !title.isEmpty else { continue }
            let metaSegments = splitSegments(cols.dropFirst().first ?? [])
            let artist = metaSegments.dropFirst().first(where: { !isYearToken($0) }) ?? metaSegments.first ?? ""
            let artwork = bestThumbnail(in: item)
            albums.append(Album(id: browseId, title: title, artist: artist, artwork: artwork, trackCount: 0))
            if albums.count >= 30 { break }
        }
        return albums
    }

    func albumTracks(_ album: Album) async throws -> [Track] {
        let json = try await musicPost("browse", body: [
            "context": musicContext(),
            "browseId": album.id
        ])
        var seen = Set<String>()
        var tracks: [Track] = []
        for item in collectRenderers(named: "musicResponsiveListItemRenderer", in: json) {
            guard var track = parseAlbumTrackRenderer(item, album: album), seen.insert(track.id).inserted else { continue }
            if track.artist.isEmpty { track.artist = album.artist }
            if track.artwork.isEmpty { track.artwork = album.artwork }
            tracks.append(track)
        }
        return tracks
    }

    // MARK: - Radio / Autoplay

    func radio(seed: Track, excluded: [Track]) async throws -> [Track] {
        guard !seed.local else { return [] }
        var radioError: Error?
        let related: [Track]
        do {
            related = try await fetchMusicRadio(seed: seed)
        } catch {
            if error is CancellationError { throw error }
            radioError = error
            related = []
        }

        let initial = RadioPolicy.select(candidates: related, excluded: excluded + [seed], limit: 3)
        if initial.count >= 3 { return initial }

        let artist = RadioPolicy.stripTopicSuffix(seed.artist)
        guard !artist.isEmpty else {
            if let radioError { throw radioError }
            return initial
        }

        let fallback: [Track]
        do {
            fallback = try await searchSongs(artist).filter { RadioPolicy.artistMatches($0.artist, artist) }
        } catch {
            if error is CancellationError { throw error }
            if initial.isEmpty { throw error }
            fallback = []
        }
        return RadioPolicy.select(candidates: initial + fallback, excluded: excluded + [seed], limit: 3)
    }

    private func fetchMusicRadio(seed: Track) async throws -> [Track] {
        guard let vid = Self.videoID(from: seed.id) else { return [] }
        let json = try await musicPost("next", body: [
            "context": musicContext(),
            "videoId": vid,
            "playlistId": "RDAMVM\(vid)",
            "isAudioOnly": true,
            "enablePersistentPlaylistPanel": true
        ])
        let renderers = collectRenderers(named: "playlistPanelVideoRenderer", in: json)
        var atvTracks: [Track] = []
        var anyTracks: [Track] = []
        var seenATV = Set<String>()
        var seenAny = Set<String>()

        for r in renderers {
            guard let id = r["videoId"] as? String,
                  id.range(of: #"^[A-Za-z0-9_-]{11}$"#, options: .regularExpression) != nil else { continue }
            let url = "https://www.youtube.com/watch?v=\(id)"
            let title = runsText(r["title"])
            let duration = parseDuration(runsText(r["lengthText"]))
            let artist = firstRunText(r["shortBylineText"])
            let artwork = bestThumbnail(fromThumbDict: r["thumbnail"] as? [String: Any])
            let track = Track(id: url, title: title, artist: artist, durationSeconds: duration, local: false, artwork: artwork, automatic: false, music: true)

            let nav = r["navigationEndpoint"] as? [String: Any]
            let watch = nav?["watchEndpoint"] as? [String: Any]
            let configs = watch?["watchEndpointMusicSupportedConfigs"] as? [String: Any]
            let musicConfig = configs?["watchEndpointMusicConfig"] as? [String: Any]
            let type = musicConfig?["musicVideoType"] as? String

            if type == "MUSIC_VIDEO_TYPE_ATV", seenATV.insert(url).inserted {
                atvTracks.append(track)
            }
            if seenAny.insert(url).inserted {
                anyTracks.append(track)
            }
        }
        return atvTracks.isEmpty ? anyTracks : atvTracks
    }

    // MARK: - Stream Resolution (On-Device via YouTubeKit + Direct Fallback)

    func resolveAudio(_ track: Track) async throws -> URL {
        let urls = try await resolveCandidates(track)
        guard let first = urls.first else {
            throw NSError(domain: "YouTubeSource", code: 2, userInfo: [NSLocalizedDescriptionKey: "No playable audio stream was returned for this track."])
        }
        return first
    }

    func resolveDownloadCandidates(_ track: Track) async throws -> [URL] {
        let all = try await resolveCandidates(track)
        let direct = all.filter { $0.pathExtension.lowercased() != "m3u8" && !$0.absoluteString.contains("/manifest/hls") }
        return direct.isEmpty ? all : direct
    }

    func resolveCandidates(_ track: Track) async throws -> [URL] {
        if track.local {
            return [Store.documents.appendingPathComponent(track.id)]
        }
        if let offline = await MainActor.run(body: { DownloadManager.shared.localURL(for: track) }) {
            return [offline]
        }
        if let cached = streamCache[track.id], cached.expires > Date() {
            return [cached.url]
        }

        guard let vid = Self.videoID(from: track.id) else {
            throw NSError(domain: "YouTubeSource", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid track identifier."])
        }

        var ytKitError: Error?
        let fastURLs = await withTaskGroup(of: (isFast: Bool, urls: [URL], err: Error?).self) { group in
            group.addTask {
                if let direct = try? await self.directPlayerFallback(videoID: vid), !direct.isEmpty {
                    return (true, direct, nil)
                }
                return (true, [], nil)
            }
            group.addTask {
                do {
                    let yt = YouTube(videoID: vid, methods: [.local])
                    let allStreams = try await yt.streams

                    let audioOnly = allStreams
                        .filterAudioOnly()
                        .filter(\.isNativelyPlayable)
                        .sorted { lhs, rhs in
                            let lb = lhs.averageBitrate ?? lhs.bitrate ?? 0
                            let rb = rhs.averageBitrate ?? rhs.bitrate ?? 0
                            let lTarget = (lb > 0 && lb <= 256_000) ? 0 : 1
                            let rTarget = (rb > 0 && rb <= 256_000) ? 0 : 1
                            if lTarget != rTarget { return lTarget < rTarget }
                            return lb > rb
                        }

                    let progressive = allStreams
                        .filterVideoAndAudio()
                        .filter(\.isNativelyPlayable)
                        .sorted { ($0.averageBitrate ?? $0.bitrate ?? 0) > ($1.averageBitrate ?? $1.bitrate ?? 0) }

                    let candidates = Array((audioOnly + progressive).prefix(4))
                    if let firstStream = candidates.first {
                        try await firstStream.waitUntilAvailable()
                    }
                    var urls = candidates.map(\.url)
                    if let hls = (try? await yt.livestreams)?.first?.url {
                        urls.append(hls)
                    }
                    return (false, urls, nil)
                } catch {
                    return (false, [], error)
                }
            }

            for await result in group {
                if !result.urls.isEmpty {
                    group.cancelAll()
                    return result.urls
                }
                if let err = result.err {
                    ytKitError = err
                }
            }
            return [URL]()
        }

        if let first = fastURLs.first {
            streamCache[track.id] = CachedStream(url: first, expires: Date().addingTimeInterval(15 * 60))
            return fastURLs
        }

        if Bridge.isConfigured, let bridged = try? await Bridge.audio(track) {
            return [bridged]
        }

        throw NSError(domain: "YouTubeSource", code: 2, userInfo: [NSLocalizedDescriptionKey: friendlyMessage(for: ytKitError)])
    }

    private func directPlayerFallback(videoID: String) async throws -> [URL] {
        let clients: [(name: String, ver: String, ua: String, extra: [String: Any])] = [
            ("IOS", "20.10.4", "com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)", ["deviceMake": "Apple", "deviceModel": "iPhone16,2", "osName": "iPhone", "osVersion": "18.3.2"]),
            ("ANDROID_VR", "1.65.10", "com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip", ["androidSdkVersion": 32, "deviceModel": "Quest 3"])
        ]
        for c in clients {
            guard let endpoint = URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false") else { continue }
            var clientDict: [String: Any] = ["clientName": c.name, "clientVersion": c.ver, "hl": "en", "gl": "US"]
            for (k, v) in c.extra { clientDict[k] = v }
            let body: [String: Any] = ["context": ["client": clientDict], "videoId": videoID, "contentCheckOk": true, "racyCheckOk": true]
            var req = URLRequest(url: endpoint, timeoutInterval: 15)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(c.ua, forHTTPHeaderField: "User-Agent")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let sd = json["streamingData"] as? [String: Any] else { continue }

            var urls: [URL] = []
            let adaptive = (sd["adaptiveFormats"] as? [[String: Any]] ?? []) + (sd["formats"] as? [[String: Any]] ?? [])
            let m4a = adaptive.filter { ($0["mimeType"] as? String ?? "").contains("audio/mp4") && ($0["url"] as? String) != nil }
                .sorted { ($0["bitrate"] as? Int ?? 0) > ($1["bitrate"] as? Int ?? 0) }
            for item in m4a.prefix(3) {
                if let s = item["url"] as? String, let u = URL(string: s) { urls.append(u) }
            }
            if let hlsStr = sd["hlsManifestUrl"] as? String, let hls = URL(string: hlsStr) {
                urls.append(hls)
            }
            if !urls.isEmpty { return urls }
        }
        return []
    }

    private func friendlyMessage(for error: Error?) -> String {
        if let ytErr = error as? YouTubeKitError {
            switch ytErr {
            case .videoAgeRestricted, .extractError, .videoUnavailable:
                return "YouTube blocked playback on this Wi-Fi/network (bot check) or the stream is unavailable. Try switching to mobile data, try another song, or connect your optional companion in Settings."
            default:
                if let desc = ytErr.errorDescription, !desc.isEmpty { return desc }
            }
        }
        return error?.localizedDescription ?? "Could not play this song. Try mobile data or another track."
    }

    // MARK: - InnerTube HTTP & JSON Helpers

    private func musicContext() -> [String: Any] {
        ["client": [
            "clientName": "WEB_REMIX",
            "clientVersion": clientVersion,
            "hl": "en",
            "gl": "US"
        ]]
    }

    private func musicPost(_ endpoint: String, body: [String: Any]) async throws -> [String: Any] {
        guard let url = URL(string: "https://music.youtube.com/youtubei/v1/\(endpoint)?prettyPrint=false") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://music.youtube.com", forHTTPHeaderField: "Origin")
        request.setValue("https://music.youtube.com/", forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw NSError(domain: "YouTubeSource", code: 3, userInfo: [NSLocalizedDescriptionKey: "Music search service returned an error. Check your internet connection."])
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.cannotParseResponse)
        }
        return obj
    }

    private func collectRenderers(named targetKey: String, in node: Any) -> [[String: Any]] {
        var result: [[String: Any]] = []
        if let dict = node as? [String: Any] {
            if let matched = dict[targetKey] as? [String: Any] {
                result.append(matched)
            } else {
                for value in dict.values {
                    result.append(contentsOf: collectRenderers(named: targetKey, in: value))
                }
            }
        } else if let array = node as? [Any] {
            for element in array {
                result.append(contentsOf: collectRenderers(named: targetKey, in: element))
            }
        }
        return result
    }

    private func parseSongRenderer(_ item: [String: Any]) -> Track? {
        guard let vid = extractVideoId(from: item) else { return nil }
        let cols = flexColumnRuns(item)
        let title = cols.first?.joined() ?? ""
        guard !title.isEmpty else { return nil }
        let segments = splitSegments(cols.dropFirst().first ?? [])
        let duration = segments.last.map(parseDuration) ?? 0
        let artist = segments.first ?? ""
        let artwork = bestThumbnail(in: item)
        return Track(
            id: "https://www.youtube.com/watch?v=\(vid)",
            title: title,
            artist: artist,
            durationSeconds: duration,
            local: false,
            artwork: artwork,
            automatic: false,
            music: true
        )
    }

    private func parseAlbumTrackRenderer(_ item: [String: Any], album: Album) -> Track? {
        guard let vid = extractVideoId(from: item) else { return nil }
        let cols = flexColumnRuns(item)
        let title = cols.first?.joined() ?? ""
        guard !title.isEmpty else { return nil }
        let segments = splitSegments(cols.dropFirst().first ?? [])
        let artist = segments.first ?? album.artist
        let fixed = fixedColumnRuns(item)
        let duration = fixed.first.map { parseDuration($0.joined()) } ?? 0
        let artwork = bestThumbnail(in: item)
        return Track(
            id: "https://www.youtube.com/watch?v=\(vid)",
            title: title,
            artist: artist,
            durationSeconds: duration,
            local: false,
            artwork: artwork.isEmpty ? album.artwork : artwork,
            automatic: false,
            music: true
        )
    }

    private func extractVideoId(from item: [String: Any]) -> String? {
        if let pd = item["playlistItemData"] as? [String: Any], let vid = pd["videoId"] as? String, !vid.isEmpty {
            return vid
        }
        if let overlay = item["overlay"] as? [String: Any],
           let thumbOverlay = overlay["musicItemThumbnailOverlayRenderer"] as? [String: Any],
           let content = thumbOverlay["content"] as? [String: Any],
           let playBtn = content["musicPlayButtonRenderer"] as? [String: Any],
           let nav = playBtn["playNavigationEndpoint"] as? [String: Any],
           let watch = nav["watchEndpoint"] as? [String: Any],
           let vid = watch["videoId"] as? String, !vid.isEmpty {
            return vid
        }
        return nil
    }

    private func flexColumnRuns(_ item: [String: Any]) -> [[String]] {
        guard let cols = item["flexColumns"] as? [[String: Any]] else { return [] }
        return cols.map { col in
            let r = col["musicResponsiveListItemFlexColumnRenderer"] as? [String: Any]
            let text = r?["text"] as? [String: Any]
            let runs = text?["runs"] as? [[String: Any]] ?? []
            return runs.compactMap { $0["text"] as? String }
        }
    }

    private func fixedColumnRuns(_ item: [String: Any]) -> [[String]] {
        guard let cols = item["fixedColumns"] as? [[String: Any]] else { return [] }
        return cols.map { col in
            let r = col["musicResponsiveListItemFixedColumnRenderer"] as? [String: Any]
            let text = r?["text"] as? [String: Any]
            let runs = text?["runs"] as? [[String: Any]] ?? []
            return runs.compactMap { $0["text"] as? String }
        }
    }

    private func splitSegments(_ runs: [String]) -> [String] {
        var segments: [String] = []
        var current = ""
        for part in runs {
            if part.trimmingCharacters(in: .whitespaces) == "•" {
                let cleaned = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty { segments.append(cleaned) }
                current = ""
            } else {
                current += part
            }
        }
        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { segments.append(tail) }
        return segments
    }

    private func isYearToken(_ value: String) -> Bool {
        value.range(of: #"^\d{4}$"#, options: .regularExpression) != nil
    }

    private func parseDuration(_ text: String) -> Int {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.range(of: #"^\d+(?::\d{2}){1,2}$"#, options: .regularExpression) != nil else { return 0 }
        return trimmed.split(separator: ":").reduce(0) { $0 * 60 + (Int($1) ?? 0) }
    }

    private func runsText(_ node: Any?) -> String {
        guard let dict = node as? [String: Any] else { return "" }
        if let simple = dict["simpleText"] as? String { return simple }
        let runs = dict["runs"] as? [[String: Any]] ?? []
        return runs.compactMap { $0["text"] as? String }.joined()
    }

    private func firstRunText(_ node: Any?) -> String {
        guard let dict = node as? [String: Any],
              let runs = dict["runs"] as? [[String: Any]] else { return "" }
        return runs.first?["text"] as? String ?? ""
    }

    private func bestThumbnail(in item: [String: Any]) -> String {
        let thumb = item["thumbnail"] as? [String: Any]
        let renderer = thumb?["musicThumbnailRenderer"] as? [String: Any]
        return bestThumbnail(fromThumbDict: renderer?["thumbnail"] as? [String: Any])
    }

    private func bestThumbnail(fromThumbDict dict: [String: Any]?) -> String {
        guard let list = dict?["thumbnails"] as? [[String: Any]] else { return "" }
        let best = list.max { ($0["width"] as? Int ?? 0) < ($1["width"] as? Int ?? 0) }
        var url = best?["url"] as? String ?? ""
        if url.hasPrefix("//") { url = "https:" + url }
        if url.contains("lh3.googleusercontent.com") || url.contains("yt3.googleusercontent.com") {
            url = url.replacingOccurrences(of: #"=w\d+-h\d+[^&\s]*"#, with: "=w544-h544-l90-rj", options: .regularExpression)
        }
        return url
    }
}

// MARK: - Radio Policy (Ported from RadioPolicy.kt)

private enum RadioPolicy {
    private static let alteredPattern = #"(?i)\b(bass\s*boost(?:ed)?|speed\s*up|sped\s*up|slow(?:ed)?\s*(?:and|[+&])\s*reverb|tiktok\s*(?:version|edit)|8d\s*audio|16d\s*audio|fan\s*edit|concert|live\s+at)\b"#
    private static let unwantedPattern = #"(?i)\b(trailer|teaser|interview|reaction|podcast|review|karaoke|cover|remix|instrumental|acapella|a cappella|bootleg|tribute|nightcore|slowed|reverb|sped[ -]?up|speed[ -]?up|bass[ -]?boost(?:ed)?|8d|16d|tutorial|behind the scenes|live performance)\b"#
    private static let decorationPattern = #"(?i)\b(official|music video|audio|video|lyrics?|lyrical|visuali[sz]er|hd|hq|4k|remaster(?:ed)?(?: \d{4})?)\b"#

    private static func matches(_ pattern: String, in text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func plain(_ value: String) -> String {
        let folded = value.lowercased().folding(options: [.diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    static func stripTopicSuffix(_ artist: String) -> String {
        artist.replacingOccurrences(of: #"(?i)\s*-\s*topic$|vevo$"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func artistMatches(_ a: String, _ b: String) -> Bool {
        plain(stripTopicSuffix(a)) == plain(stripTopicSuffix(b))
    }

    static func songKey(_ track: Track) -> String {
        var title = track.title
        if let regex = try? NSRegularExpression(pattern: #"\s+[-–—|]\s+"#),
           let match = regex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
           let range = Range(match.range, in: title) {
            let left = String(title[..<range.lowerBound])
            let right = String(title[range.upperBound...])
            let suffix = plain(right
                .replacingOccurrences(of: decorationPattern, with: "", options: .regularExpression)
                .replacingOccurrences(of: unwantedPattern, with: "", options: .regularExpression))
            if suffix.isEmpty {
                title = left
            } else if artistMatches(left, track.artist) || matches(decorationPattern, in: right) || matches(unwantedPattern, in: right) {
                title = right
            }
        }
        title = title.replacingOccurrences(of: #"(?i)[(\[][^)\]]*(?:official|audio|video|lyric|remaster|bass|slowed|reverb|sped|hd|4k)[^)\]]*[)\]]"#, with: "", options: .regularExpression)
        title = title.replacingOccurrences(of: #"(?i)\b(?:feat\.?|ft\.?)\s+.*$"#, with: "", options: .regularExpression)
        return plain(title
            .replacingOccurrences(of: unwantedPattern, with: "", options: .regularExpression)
            .replacingOccurrences(of: decorationPattern, with: "", options: .regularExpression))
    }

    static func eligible(_ track: Track) -> Bool {
        track.music && !track.local && (60...900).contains(track.durationSeconds) &&
        !track.artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !matches(unwantedPattern, in: track.title) &&
        !matches(alteredPattern, in: track.title + " " + track.artist) &&
        !matches(#"(?i)(karaoke|tribute to|bass boosted|nightcore|slowed.*reverb)"#, in: track.artist) &&
        songKey(track).count >= 2
    }

    static func sameRecording(_ a: Track, _ b: Track) -> Bool {
        if a.id == b.id { return true }
        if songKey(a) != songKey(b) { return false }
        if artistMatches(a.artist, b.artist) { return true }
        let upload = matches(decorationPattern, in: a.title) || matches(decorationPattern, in: b.title) ||
            matches(unwantedPattern, in: a.title) || matches(unwantedPattern, in: b.title)
        let close = a.durationSeconds <= 0 || b.durationSeconds <= 0 ||
            abs(a.durationSeconds - b.durationSeconds) <= max(8, Int(Double(a.durationSeconds) * 0.06))
        return upload && close
    }

    static func select(candidates: [Track], excluded: [Track], limit: Int = 3) -> [Track] {
        guard limit > 0 else { return [] }
        var chosen: [Track] = []
        var pool = candidates.filter { candidate in
            eligible(candidate) && !excluded.contains(where: { sameRecording(candidate, $0) })
        }
        while chosen.count < limit, !pool.isEmpty {
            let recent = Array((excluded + chosen).suffix(2))
            let avoid = (recent.count == 2 && artistMatches(recent[0].artist, recent[1].artist)) ? recent[1].artist : nil
            let idx = avoid.flatMap { a in pool.firstIndex(where: { !artistMatches($0.artist, a) }) } ?? 0
            var picked = pool.remove(at: idx)
            if !chosen.contains(where: { sameRecording($0, picked) }) {
                picked.automatic = true
                chosen.append(picked)
            }
        }
        return chosen
    }
}
