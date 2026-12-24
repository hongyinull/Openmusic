import AVFoundation
import CryptoKit
import Foundation
import MediaPlayer
import Observation
import OpenMusicCore
import UIKit

// Apple Music's motion artwork (the animated album covers labels deliver with a release) for the song playing,
// whatever service plays it. A personal-build feature: Apple doesn't offer this data to other apps, so it is read
// the way music.apple.com reads it, with the web player's token, and it can stop working whenever Apple changes that.

/// An album's animated covers, as HLS playlists.
nonisolated struct MotionArtwork: Hashable, Sendable, Codable {
    /// Apple Music's album id: the cover belongs to the album, so its songs share it.
    var albumID: String
    /// Square (1:1), shown in place of the cover.
    var square: URL?
    /// Tall (3:4), shown full width at the top of Now Playing and on the lock screen.
    var tall: URL?
}

/// The covers of the song on show, downloaded: what the views and the lock screen use.
struct MotionClips {
    var artwork: MotionArtwork
    var square: URL?
    var tall: URL?
    var squarePreview: UIImage?
    var tallPreview: UIImage?
}

// MARK: Matching

/// Which Apple Music song is the one playing: the same title and artist, at about the same length.
nonisolated enum MotionMatch {
    struct Candidate {
        var title: String
        var artist: String
        var album: String?
        var duration: TimeInterval?
        var albumID: String?
        var editorialVideo: [String: Any]?
    }

    /// Lowercased, width and accents folded, bracketed asides ("(Official Video)", "[Remastered]") and punctuation gone.
    static func normalize(_ text: String) -> String {
        var s = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        let pairs: [(Character, Character)] = [("(", ")"), ("[", "]"), ("【", "】"), ("「", "」"), ("《", "》"), ("〈", "〉")]
        for (open, close) in pairs {
            while let start = s.firstIndex(of: open), let end = s[start...].firstIndex(of: close) {
                s.removeSubrange(start...end)
            }
        }
        for noise in [" - official video", " official music video", " official video", " official mv", " mv", " lyrics", " lyric video", " audio"] {
            s = s.replacingOccurrences(of: noise, with: "")
        }
        return String(s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// The title without what YouTube adds around it ("Artist - Title (Official Video)" → "Title").
    static func cleanTitle(_ title: String, artist: String) -> String {
        var t = title
        if !normalize(artist).isEmpty, let dash = t.range(of: " - "), normalize(String(t[..<dash.lowerBound])).contains(normalize(artist)) || normalize(artist).contains(normalize(String(t[..<dash.lowerBound]))) {
            t = String(t[dash.upperBound...])
        }
        for (open, close) in [("(", ")"), ("[", "]"), ("【", "】")] {
            while let start = t.range(of: open), let end = t.range(of: close, range: start.upperBound..<t.endIndex) {
                t.removeSubrange(start.lowerBound..<end.upperBound)
            }
        }
        return t.trimmingCharacters(in: .whitespaces)
    }

    /// The cache key of a song: its title and first artist, normalized.
    static func key(title: String, artist: String) -> String {
        normalize(cleanTitle(title, artist: artist)) + "|" + normalize(artist)
    }

    /// Higher is a better match; under `minimumScore` isn't one.
    static func score(_ c: Candidate, title: String, artists: [String], duration: TimeInterval?) -> Int {
        let want = normalize(cleanTitle(title, artist: artists.first ?? ""))
        let have = normalize(c.title)
        guard !want.isEmpty, !have.isEmpty else { return 0 }
        var score = 0
        if want == have { score += 3 } else if want.contains(have) || have.contains(want) { score += 2 } else { return 0 }
        let candidateArtist = normalize(c.artist)
        let artistMatches = artists.map(normalize).contains { !$0.isEmpty && (candidateArtist.contains($0) || $0.contains(candidateArtist)) }
        if artistMatches { score += 2 }
        if let duration, let other = c.duration {
            let gap = abs(duration - other)
            if gap <= 3 { score += 2 } else if gap <= 10 { score += 1 } else if gap > 30 { score -= 3 }
        }
        // Same title, other artist: only when the length agrees too (a romanized name against a Chinese one).
        if !artistMatches, score < 5 { return 0 }
        return score
    }

    static let minimumScore = 4

    static func best(_ candidates: [Candidate], title: String, artists: [String], duration: TimeInterval?) -> Candidate? {
        candidates
            .map { ($0, score($0, title: title, artists: artists, duration: duration)) }
            .filter { $0.1 >= minimumScore }
            .max { $0.1 < $1.1 }?.0
    }

    /// The square and tall playlists in an `editorialVideo` attribute.
    static func videos(_ editorialVideo: [String: Any]?, albumID: String) -> MotionArtwork? {
        guard let editorialVideo else { return nil }
        func url(_ keys: [String]) -> URL? {
            for key in keys {
                if let entry = editorialVideo[key] as? [String: Any], let video = entry["video"] as? String, let url = URL(string: video) { return url }
            }
            return nil
        }
        let square = url(["motionDetailSquare", "motionSquareVideo1x1"])
        let tall = url(["motionDetailTall", "motionTallVideo3x4"])
        guard square != nil || tall != nil else { return nil }
        return MotionArtwork(albumID: albumID, square: square, tall: tall)
    }

    /// The album id in a catalog song's web link (`…/album/name/1499378108?i=1499378615`).
    static func albumID(fromSongURL url: String?) -> String? {
        guard let url, let components = URLComponents(string: url) else { return nil }
        let parts = components.path.split(separator: "/")
        guard let index = parts.firstIndex(of: "album"), let id = parts.last, parts.count > index + 1, id.allSatisfy(\.isNumber) else { return nil }
        return String(id)
    }
}

// MARK: HLS

nonisolated enum MotionHLS {
    struct Variant: Sendable { var url: URL; var width: Int; var hevc: Bool }

    static func variants(_ playlist: String, base: URL) -> [Variant] {
        var out: [Variant] = []
        var pending: (width: Int, hevc: Bool)?
        for line in playlist.split(whereSeparator: \.isNewline).map(String.init) {
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                var width = 0
                if let range = line.range(of: "RESOLUTION=") {
                    let value = line[range.upperBound...].prefix { $0 != "," }
                    width = Int(value.split(separator: "x").first ?? "") ?? 0
                }
                let hevc = line.contains("hvc1") || line.contains("hev1")
                pending = (width, hevc)
            } else if let p = pending, !line.hasPrefix("#"), !line.isEmpty {
                if let url = URL(string: line, relativeTo: base)?.absoluteURL { out.append(Variant(url: url, width: p.width, hevc: p.hevc)) }
                pending = nil
            }
        }
        return out
    }

    /// About 800 px wide or the closest under it (a 20 s loop is then about 3 MB), HEVC first (smaller files); the smallest one if all are wider.
    static func choose(_ variants: [Variant], maxWidth: Int = 800) -> Variant? {
        let fitting = variants.filter { $0.width <= maxWidth }
        let pool = fitting.isEmpty ? variants.sorted { $0.width < $1.width }.prefix(1).map { $0 } : fitting
        return pool.max { ($0.width, $0.hevc ? 1 : 0) < ($1.width, $1.hevc ? 1 : 0) }
    }

    /// The files a media playlist plays, in order and each once: its init section (`#EXT-X-MAP`) and segments.
    /// Apple's motion playlists are byte ranges of one MP4, so this is usually a single file.
    static func files(_ playlist: String, base: URL) -> [URL] {
        var out: [URL] = []
        func add(_ s: String) {
            guard let url = URL(string: s, relativeTo: base)?.absoluteURL, !out.contains(url) else { return }
            out.append(url)
        }
        for line in playlist.split(whereSeparator: \.isNewline).map(String.init) {
            if line.hasPrefix("#EXT-X-MAP:"), let start = line.range(of: "URI=\"") {
                add(String(line[start.upperBound...].prefix { $0 != "\"" }))
            } else if !line.hasPrefix("#"), !line.isEmpty {
                add(line)
            }
        }
        return out
    }
}

// MARK: Service

/// Finds, downloads and keeps the covers. Off the main actor; one lookup per song at a time.
actor MotionArtworkService {
    static let shared = MotionArtworkService()

    nonisolated struct Entry: Codable, Sendable {
        var artwork: MotionArtwork?
        var checked: Date
    }

    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    /// Downloaded clips are kept up to this size, the least recently shown deleted first.
    private static let cacheLimit: Int64 = 150 * 1024 * 1024
    /// A song with no animated cover is asked about again after this long (labels add them later).
    private static let missRetry: TimeInterval = 7 * 86_400

    private let folder: URL
    private let indexURL: URL
    private var index: [String: Entry]
    private var lookups: [String: Task<MotionArtwork??, Never>] = [:]
    private var downloads: [URL: Task<URL?, Never>] = [:]
    private var token: String?
    private var tokenExpiry = Date.distantPast

    init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        folder = caches.appending(path: "MotionArtwork", directoryHint: .isDirectory)
        indexURL = folder.appending(path: "index.json")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        index = (try? JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: indexURL))) ?? [:]
    }

    /// The covers of a song, from the index or Apple Music. Nil when it has none or can't be told.
    func artwork(for track: Track, storefront: String, cellular: Bool) async -> MotionArtwork? {
        let artists = track.artists.map(\.name)
        let key = MotionMatch.key(title: track.title, artist: artists.first ?? "")
        if let entry = index[key], entry.artwork != nil || Date.now.timeIntervalSince(entry.checked) < Self.missRetry {
            return entry.artwork
        }
        if let running = lookups[key] { return await running.value ?? nil }
        let title = track.title, duration = track.duration
        let task = Task { await self.lookUp(title: title, artists: artists, duration: duration, storefront: storefront, cellular: cellular) }
        lookups[key] = task
        let result = await task.value
        lookups[key] = nil
        // A failed request (offline, a refused token) isn't remembered as "no cover"; an answer is.
        if case .some(let answer) = result {
            index[key] = Entry(artwork: answer, checked: .now)
            saveIndex()
        }
        return result ?? nil
    }

    /// The downloaded MP4 of one playlist, fetched once and kept.
    func file(for playlist: URL, cellular: Bool) async -> URL? {
        let name = SHA256.hash(data: Data(playlist.absoluteString.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        let destination = folder.appending(path: name + ".mp4")
        if FileManager.default.fileExists(atPath: destination.path) {
            try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: destination.path)
            return destination
        }
        if let running = downloads[playlist] { return await running.value }
        let task = Task { await self.download(playlist, to: destination, cellular: cellular) }
        downloads[playlist] = task
        let result = await task.value
        downloads[playlist] = nil
        if result != nil { trimCache() }
        return result
    }

    // MARK: Lookup

    /// `.some(nil)`: Apple Music answered and there is no cover. `nil`: no answer.
    private func lookUp(title: String, artists: [String], duration: TimeInterval?, storefront: String, cellular: Bool) async -> MotionArtwork?? {
        let term = MotionMatch.cleanTitle(title, artist: artists.first ?? "") + " " + (artists.first ?? "")
        var search = URLComponents(string: "https://amp-api.music.apple.com/v1/catalog/\(storefront)/search")!
        search.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "types", value: "songs"),
            URLQueryItem(name: "limit", value: "10"),
            URLQueryItem(name: "extend", value: "editorialVideo"),
        ]
        guard let root = await api(search.url!, cellular: cellular) else { return nil }
        let songs = ((root["results"] as? [String: Any])?["songs"] as? [String: Any])?["data"] as? [[String: Any]] ?? []
        let candidates = songs.compactMap { song -> MotionMatch.Candidate? in
            guard let a = song["attributes"] as? [String: Any], let name = a["name"] as? String else { return nil }
            let related = ((song["relationships"] as? [String: Any])?["albums"] as? [String: Any])?["data"] as? [[String: Any]]
            return MotionMatch.Candidate(
                title: name, artist: a["artistName"] as? String ?? "", album: a["albumName"] as? String,
                duration: (a["durationInMillis"] as? Double).map { $0 / 1000 },
                albumID: related?.first?["id"] as? String ?? MotionMatch.albumID(fromSongURL: a["url"] as? String),
                editorialVideo: a["editorialVideo"] as? [String: Any]
            )
        }
        guard let match = MotionMatch.best(candidates, title: title, artists: artists, duration: duration),
              let albumID = match.albumID else { return .some(nil) }
        // Some releases carry the video on the song itself.
        if let found = MotionMatch.videos(match.editorialVideo, albumID: albumID) { return .some(found) }
        var album = URLComponents(string: "https://amp-api.music.apple.com/v1/catalog/\(storefront)/albums/\(albumID)")!
        album.queryItems = [URLQueryItem(name: "extend", value: "editorialVideo")]
        guard let albumRoot = await api(album.url!, cellular: cellular) else { return nil }
        let attributes = ((albumRoot["data"] as? [[String: Any]])?.first?["attributes"]) as? [String: Any]
        return .some(MotionMatch.videos(attributes?["editorialVideo"] as? [String: Any], albumID: albumID))
    }

    /// A catalog request with the web player's token; a refused token is fetched again once.
    private func api(_ url: URL, cellular: Bool, retried: Bool = false) async -> [String: Any]? {
        guard let token = await currentToken(cellular: cellular) else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("https://music.apple.com", forHTTPHeaderField: "Origin")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session(cellular: cellular).data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode else { return nil }
        if status == 401 || status == 403, !retried {
            self.token = nil
            return await api(url, cellular: cellular, retried: true)
        }
        guard status == 200 else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// The token music.apple.com's own player uses, read from its script and kept until it expires.
    private func currentToken(cellular: Bool) async -> String? {
        if let token, tokenExpiry > .now.addingTimeInterval(300) { return token }
        let session = session(cellular: cellular)
        var page = URLRequest(url: URL(string: "https://music.apple.com/us/new")!)
        page.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        guard let html = try? await session.data(for: page).0, let text = String(data: html, encoding: .utf8),
              let scriptPath = text.firstMatch(of: /\/assets\/index[^"']*\.js/).map({ String($0.output) }),
              let scriptURL = URL(string: "https://music.apple.com" + scriptPath) else { return nil }
        var script = URLRequest(url: scriptURL)
        script.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        guard let js = try? await session.data(for: script).0, let source = String(data: js, encoding: .utf8) else { return nil }
        // The script holds a few JWT-shaped strings; the player's token is the one Apple's web player issued.
        let tokens = source.matches(of: /eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+/).map { String($0.output) }
        guard let jwt = tokens.first(where: { Self.payload(of: $0)?["iss"] as? String == "AMPWebPlay" }) ?? tokens.first else { return nil }
        token = jwt
        tokenExpiry = Self.expiry(of: jwt) ?? .now.addingTimeInterval(86_400)
        return jwt
    }

    private static func payload(of jwt: String) -> [String: Any]? {
        let parts = jwt.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func expiry(of jwt: String) -> Date? {
        (payload(of: jwt)?["exp"] as? Double).map { Date(timeIntervalSince1970: $0) }
    }

    // MARK: Download

    private func download(_ playlist: URL, to destination: URL, cellular: Bool) async -> URL? {
        let session = session(cellular: cellular)
        guard let master = try? await session.data(from: playlist).0, let masterText = String(data: master, encoding: .utf8) else { return nil }
        // A master playlist lists variants; a media playlist lists the files themselves.
        var mediaURL = playlist
        var mediaText = masterText
        if masterText.contains("#EXT-X-STREAM-INF") {
            guard let variant = MotionHLS.choose(MotionHLS.variants(masterText, base: playlist)),
                  let text = try? await session.data(from: variant.url).0 else { return nil }
            mediaURL = variant.url
            mediaText = String(data: text, encoding: .utf8) ?? ""
        }
        var files = MotionHLS.files(mediaText, base: mediaURL)
        if files.isEmpty, let mp4 = URL(string: mediaURL.absoluteString.replacingOccurrences(of: ".m3u8", with: "-.mp4")) {
            files = [mp4]
        }
        guard !files.isEmpty else { return nil }
        let partial = destination.appendingPathExtension("part")
        FileManager.default.createFile(atPath: partial.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: partial) else { return nil }
        defer { try? handle.close() }
        for file in files {
            guard !Task.isCancelled, let (data, response) = try? await session.data(from: file),
                  (response as? HTTPURLResponse)?.statusCode == 200 else {
                try? FileManager.default.removeItem(at: partial)
                return nil
            }
            try? handle.write(contentsOf: data)
        }
        try? handle.close()
        try? FileManager.default.removeItem(at: destination)
        guard (try? FileManager.default.moveItem(at: partial, to: destination)) != nil else { return nil }
        return destination
    }

    private func trimCache() {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)
            .filter({ $0.pathExtension == "mp4" }) else { return }
        let info = files.map { url -> (URL, Date, Int64) in
            let values = try? url.resourceValues(forKeys: Set(keys))
            return (url, values?.contentModificationDate ?? .distantPast, Int64(values?.fileSize ?? 0))
        }.sorted { $0.1 < $1.1 }
        var total = info.reduce(0) { $0 + $1.2 }
        for (url, _, size) in info where total > Self.cacheLimit {
            try? FileManager.default.removeItem(at: url)
            total -= size
        }
    }

    private func saveIndex() {
        if let data = try? JSONEncoder().encode(index) { try? data.write(to: indexURL, options: .atomic) }
    }

    private var sessions: [Bool: URLSession] = [:]

    /// Cellular allowed or not (Settings › Animated Artwork › Wi-Fi Only); never in Low Data Mode.
    private func session(cellular: Bool) -> URLSession {
        if let existing = sessions[cellular] { return existing }
        let configuration = URLSessionConfiguration.default
        configuration.allowsExpensiveNetworkAccess = cellular
        configuration.allowsConstrainedNetworkAccess = false
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 20
        let session = URLSession(configuration: configuration)
        sessions[cellular] = session
        return session
    }
}

// MARK: Model

/// The current song's covers, for Now Playing and the lock screen. Follows the player; loads nothing while the
/// feature is off, in Low Power Mode or with Reduce Motion on.
@Observable
final class MotionArtworkModel {
    static let enabledKey = "motionArtwork.enabled"
    static let wifiOnlyKey = "motionArtwork.wifiOnly"

    /// The clips of the song playing; nil while loading or when it has none.
    private(set) var clips: MotionClips?
    private(set) var clipsTrackID: String?
    @ObservationIgnored private var loading: Task<Void, Never>?

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [enabledKey: true, wifiOnlyKey: true])
    }

    var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: Self.enabledKey)
            && !ProcessInfo.processInfo.isLowPowerModeEnabled
            && !UIAccessibility.isReduceMotionEnabled
    }

    /// Called on every track change. `publish` updates the lock screen once the clips are in.
    func trackChanged(_ track: Track?, publish: @escaping @MainActor () -> Void) {
        loading?.cancel()
        guard let track, isEnabled else {
            if clips != nil { clips = nil; clipsTrackID = nil; publish() }
            return
        }
        if clipsTrackID == track.id { return }
        // The same album's cover stays on show while the next song's is looked up.
        let previous = clips
        let cellular = !UserDefaults.standard.bool(forKey: Self.wifiOnlyKey)
        let storefront = (Locale.current.region?.identifier ?? "US").lowercased()
        loading = Task { [weak self] in
            let service = MotionArtworkService.shared
            guard let artwork = await service.artwork(for: track, storefront: storefront, cellular: cellular) else {
                guard let self, !Task.isCancelled else { return }
                self.clips = nil
                self.clipsTrackID = track.id
                publish()
                return
            }
            if let previous, previous.artwork == artwork {
                guard let self, !Task.isCancelled else { return }
                self.clips = previous
                self.clipsTrackID = track.id
                return
            }
            var squareFile: URL?
            var tallFile: URL?
            if let square = artwork.square { squareFile = await service.file(for: square, cellular: cellular) }
            if let tall = artwork.tall { tallFile = await service.file(for: tall, cellular: cellular) }
            var previews: (UIImage?, UIImage?) = (nil, nil)
            if let squareFile { previews.0 = await Self.firstFrame(squareFile) }
            if let tallFile { previews.1 = await Self.firstFrame(tallFile) }
            guard let self, !Task.isCancelled else { return }
            if squareFile == nil, tallFile == nil {
                self.clips = nil
            } else {
                self.clips = MotionClips(artwork: artwork, square: squareFile, tall: tallFile,
                                         squarePreview: previews.0, tallPreview: previews.1)
            }
            self.clipsTrackID = track.id
            publish()
        }
    }

    /// The lock screen's animated artwork for the current clips (iOS 26), keyed as `nowPlayingInfo` takes it.
    func nowPlayingInfo(for track: Track) -> [String: Any] {
        guard #available(iOS 26, *), clipsTrackID == track.id, let clips else { return [:] }
        var info: [String: Any] = [:]
        let supported = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
        if let file = clips.square, let preview = clips.squarePreview, supported.contains(MPNowPlayingInfoProperty1x1AnimatedArtwork) {
            info[MPNowPlayingInfoProperty1x1AnimatedArtwork] = Self.animated(id: clips.artwork.albumID + ".square", file: file, preview: preview)
        }
        if let file = clips.tall, let preview = clips.tallPreview, supported.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork) {
            info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = Self.animated(id: clips.artwork.albumID + ".tall", file: file, preview: preview)
        }
        return info
    }

    @available(iOS 26, *)
    private static func animated(id: String, file: URL, preview: UIImage) -> MPMediaItemAnimatedArtwork {
        MPMediaItemAnimatedArtwork(
            artworkID: id,
            previewImageRequestHandler: { _ in preview },
            videoAssetFileURLRequestHandler: { _ in file }
        )
    }

    private static func firstFrame(_ file: URL) async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file))
        generator.appliesPreferredTrackTransform = true
        guard let image = try? await generator.image(at: .zero).image else { return nil }
        return UIImage(cgImage: image)
    }
}
