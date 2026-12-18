
import SwiftUI
import Combine
import CryptoKit
import CommonCrypto
import ImageIO
import UniformTypeIdentifiers
import PDFKit
import Carbon.HIToolbox
import LocalAuthentication
import Security
import CoreImage
import AVKit
import PhotosUI
#if canImport(VLCKit)
import VLCKit
#endif
import Speech
import Vision
import AVFoundation
import CoreAudio
import MediaPlayer
import UserNotifications
import IOKit.pwr_mgt

// MARK: - Video player (plain files): library, playlist, subtitles, bookmarks

struct VideoMeta: Codable, Equatable {
    var position = 0.0
    var duration = 0.0
    var lastPlayed: Date?
    var added = Date()
    var favorite = false
    var rating = 0
    var watched = false
}

/// A bookmark with a note at a moment in a video. Kept on this Mac.
struct VideoNote: Codable, Identifiable, Equatable {
    var id = UUID()
    var path: String
    var name: String
    var time: Double
    var text: String
    var created = Date()
}

struct SubCue {
    let start: Double
    let end: Double
    let text: String
}

enum SubtitleParser {
    static func parse(_ raw: String) -> [SubCue] {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
        var cues: [SubCue] = []
        for block in text.components(separatedBy: "\n\n") {
            let lines = block.components(separatedBy: "\n").filter { !$0.isEmpty }
            guard let at = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[at].components(separatedBy: "-->")
            guard parts.count == 2, let s = seconds(parts[0]), let e = seconds(parts[1]) else { continue }
            let body = lines[(at + 1)...].joined(separator: "\n")
            let clean = body.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .replacingOccurrences(of: "\\{\\\\an?[0-9]+\\}", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty { cues.append(SubCue(start: s, end: e, text: clean)) }
        }
        return cues.sorted { $0.start < $1.start }
    }

    static func seconds(_ raw: String) -> Double? {
        let first = raw.trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init) ?? ""
        let comps = first.replacingOccurrences(of: ",", with: ".").split(separator: ":").map(String.init)
        guard (2...3).contains(comps.count) else { return nil }
        var total = 0.0
        for c in comps {
            guard let v = Double(c) else { return nil }
            total = total * 60 + v
        }
        return total
    }
}

/// Bookmarks (a note at a moment in a video) are kept on this Mac, in a small file in the app's folder.
final class VideoHooks: ObservableObject {
    static let shared = VideoHooks()
    @Published var revision = 0
    private var cache: [VideoNote]?

    private var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Mizzle Video", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("Bookmarks.json")
    }

    func notes() -> [VideoNote] {
        if let cache { return cache }
        let loaded = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode([VideoNote].self, from: $0) } ?? []
        cache = loaded
        return loaded
    }

    func saveNotes(_ list: [VideoNote]) {
        cache = list
        if let data = try? JSONEncoder().encode(list) { try? data.write(to: fileURL, options: .atomic) }
    }
}

/// What the player knows about each video file: where you stopped, favourites, ratings. Kept on this Mac in
/// the app's preferences.
final class VideoLibraryStore: ObservableObject {
    static let shared = VideoLibraryStore()
    static let extensions: Set<String> = ["mp4", "mov", "m4v", "3gp", "avi", "mkv", "webm", "mpg", "mpeg",
                                           "wmv", "flv", "ts", "m2ts", "mts", "ogv", "divx", "vob"]
    /// What the file choosers offer: all movies, plus the extra formats by name.
    static var openTypes: [UTType] {
        [.movie, .mpeg4Movie, .quickTimeMovie] + extensions.sorted().compactMap { UTType(filenameExtension: $0) }
    }

    @Published var meta: [String: VideoMeta] = [:]
    @Published var folders: [String] = []
    @Published var library: [String] = []
    @Published var files: [URL] = []
    private var thumbData: [String: Data] = [:]

    init() {
        let d = UserDefaults.standard
        if let data = d.data(forKey: "videoMeta"), let m = try? JSONDecoder().decode([String: VideoMeta].self, from: data) { meta = m }
        folders = d.stringArray(forKey: "videoWatchedFolders") ?? []
        library = d.stringArray(forKey: "videoLibraryFiles") ?? []
        rescan()
    }

    func saveMeta() {
        if let data = try? JSONEncoder().encode(meta) { UserDefaults.standard.set(data, forKey: "videoMeta") }
    }

    private func saveLists() {
        UserDefaults.standard.set(folders, forKey: "videoWatchedFolders")
        UserDefaults.standard.set(library, forKey: "videoLibraryFiles")
    }

    func rescan() {
        let fm = FileManager.default
        var found: [URL] = []
        for folder in folders {
            guard let walker = fm.enumerator(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil,
                                             options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            var seen = 0
            for case let url as URL in walker {
                seen += 1
                if seen > 5000 { break }
                if Self.extensions.contains(url.pathExtension.lowercased()) { found.append(url) }
            }
        }
        for p in library where fm.fileExists(atPath: p) { found.append(URL(fileURLWithPath: p)) }
        var unique = Set<String>()
        files = found.filter { unique.insert($0.path).inserted }
        for u in files where meta[u.path] == nil {
            var m = VideoMeta()
            m.added = (try? u.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
            meta[u.path] = m
        }
    }

    func update(_ path: String, _ change: (inout VideoMeta) -> Void) {
        var m = meta[path] ?? VideoMeta()
        change(&m)
        meta[path] = m
    }

    func addFiles(_ urls: [URL]) {
        for u in urls where !library.contains(u.path) { library.append(u.path) }
        saveLists()
        rescan()
    }

    func addFolder(_ url: URL) {
        if !folders.contains(url.path) { folders.append(url.path) }
        saveLists()
        rescan()
    }

    /// Adds the videos that are in a folder (and the folders inside it) right now, as ordinary library files.
    /// Unlike a watched folder, videos that appear in it later are not added. Returns how many new videos were added.
    @discardableResult
    func addFolderOnce(_ url: URL) -> Int {
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: url, includingPropertiesForKeys: nil,
                                         options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return 0 }
        var known = Set(library)
        var added = 0
        var seen = 0
        for case let file as URL in walker {
            seen += 1
            if seen > 50_000 { break }
            guard Self.extensions.contains(file.pathExtension.lowercased()), known.insert(file.path).inserted else { continue }
            library.append(file.path)
            added += 1
        }
        saveLists()
        rescan()
        return added
    }

    func removeFolder(_ path: String) {
        folders.removeAll { $0 == path }
        saveLists()
        rescan()
    }

    func removeFile(_ path: String) {
        library.removeAll { $0 == path }
        saveLists()
        rescan()
    }

    /// Forgets where you stopped in every video, so the "Continue watching" list is empty.
    /// Favourites, ratings and which videos you have finished are kept.
    func clearContinueWatching() {
        for key in Array(meta.keys) { meta[key]?.position = 0 }
        saveMeta()
    }

    /// Empties the library: forgets every video that was added by hand and stops watching every folder.
    /// No video file on the Mac is touched.
    func clearLibrary() {
        library = []
        folders = []
        saveLists()
        rescan()
    }

    /// A small picture from the video and its length. The picture is made in the background, but the shared lists
    /// (thumbnails and lengths) are only touched on the main thread, because many rows ask at the same time.
    @MainActor
    func info(for url: URL) async -> (Data?, Double) {
        if let cached = thumbData[url.path], let known = meta[url.path]?.duration, known > 0 { return (cached, known) }
        let result = await Task.detached(priority: .utility) { () -> (Data?, Double) in
            let asset = AVURLAsset(url: url)
            let loaded = try? await asset.load(.duration)
            let seconds = loaded.map { CMTimeGetSeconds($0) } ?? 0
            let duration = seconds.isFinite ? seconds : 0
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 320, height: 180)
            let at = CMTime(seconds: duration > 10 ? min(duration * 0.1, 60) : 1, preferredTimescale: 600)
            guard let cg = try? generator.copyCGImage(at: at, actualTime: nil) else { return (nil, duration) }
            let data = NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: 0.7])
            return (data, duration)
        }.value
        if let data = result.0 { thumbData[url.path] = data }
        if result.1 > 0, (meta[url.path]?.duration ?? 0) == 0 { update(url.path) { $0.duration = result.1 } }
        return result
    }
}

// MARK: - Other video formats (VLCKit)

/// Plays the formats macOS can't (mkv, avi, webm, wmv, flv and more) with VLCKit, VideoLAN's player engine, when
/// the VLCKit framework was added at build time (see build.sh). Without it this does nothing and Mizzle Video
/// says so when you try to open such a file. Normal mp4, mov, m4v and 3gp files always use the built-in player.
final class VLCBackend: NSObject {
    static let shared = VLCBackend()
    static let native: Set<String> = ["mp4", "mov", "m4v", "3gp"]
    static func needsVLC(_ url: URL) -> Bool { !native.contains(url.pathExtension.lowercased()) }

    /// Where the picture is drawn. The video window shows this view while a VLC video plays.
    let view: NSView = {
        let v = NSView(frame: .zero)
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.black.cgColor
        return v
    }()
    var onEnded: (() -> Void)?
    private var level = 100
    private var savedLevel = 100
    private(set) var muted = false

    func setVolume(_ percent: Int) {
        level = min(100, max(0, percent))
        if !muted { applyVolume(level) }
    }
    var volume: Int { level }

    func setMuted(_ on: Bool) {
        muted = on
        applyVolume(on ? 0 : level)
    }

    /// Colour, rotation, flip, zoom and pan for the VLC picture, done on the layer that holds it (best effort).
    func applyPicture(brightness: Double, contrast: Double, saturation: Double, gamma: Double, hue: Double,
                      rotation: Int, flipH: Bool, flipV: Bool, zoom: Double, panX: Double, panY: Double) {
        view.wantsLayer = true
        view.layerUsesCoreImageFilters = true
        view.layer?.masksToBounds = true
        let filters = VideoQueue.colourFilters(brightness: brightness, contrast: contrast, saturation: saturation, gamma: gamma, hue: hue)
        view.layer?.filters = filters.isEmpty ? nil : filters
        guard let layer = view.layer else { return }
        if rotation == 0 && !flipH && !flipV && zoom <= 1 {
            layer.sublayerTransform = CATransform3DIdentity
            return
        }
        let w = view.bounds.width, h = view.bounds.height
        guard w > 0, h > 0 else { return }
        // The transform turns about the layer's anchor point, so shift it to the middle of the picture.
        let dx = w / 2 - layer.anchorPoint.x * w
        let dy = h / 2 - layer.anchorPoint.y * h
        let quarter = rotation == 90 || rotation == 270
        let fit = quarter ? min(w / h, h / w) : 1
        let z = CGFloat(max(1, zoom))
        var m = CATransform3DMakeTranslation(-dx, -dy, 0)
        m = CATransform3DConcat(m, CATransform3DMakeScale(flipH ? -fit : fit, flipV ? -fit : fit, 1))
        m = CATransform3DConcat(m, CATransform3DMakeRotation(-CGFloat(rotation) * .pi / 180, 0, 0, 1))
        m = CATransform3DConcat(m, CATransform3DMakeScale(z, z, 1))
        m = CATransform3DConcat(m, CATransform3DMakeTranslation(dx + CGFloat(panX) * (z - 1) * w / 2,
                                                                 dy + CGFloat(panY) * (z - 1) * h / 2, 0))
        layer.sublayerTransform = m
    }

#if canImport(VLCKit)
    static let available = true
    private let player = VLCMediaPlayer()

    override init() {
        super.init()
        player.drawable = view
        player.delegate = self
    }

    private func applyVolume(_ v: Int) { player.audio?.volume = Int32(v) }
    func load(_ url: URL) { player.media = VLCMedia(url: url) }
    func play() { player.play() }
    func pause() { if player.isPlaying { player.pause() } }
    func stop() { player.stop() }
    var isPlaying: Bool { player.isPlaying }
    var time: Double { Double(player.time.intValue) / 1000 }
    var length: Double { Double((player.media?.length)?.intValue ?? 0) / 1000 }
    func seek(_ seconds: Double) { player.time = VLCTime(int: Int32(max(0, seconds) * 1000)) }
    var rate: Float {
        get { player.rate }
        set { player.rate = newValue }
    }

    var audioNames: [String] { (player.audioTrackNames as? [String]) ?? [] }
    var audioIndexes: [Int] { ((player.audioTrackIndexes as? [NSNumber]) ?? []).map { $0.intValue } }
    var currentAudio: Int { Int(player.currentAudioTrackIndex) }
    func setAudio(_ index: Int) { player.currentAudioTrackIndex = Int32(index) }

    var subtitleNames: [String] { (player.videoSubTitlesNames as? [String]) ?? [] }
    var subtitleIndexes: [Int] { ((player.videoSubTitlesIndexes as? [NSNumber]) ?? []).map { $0.intValue } }
    var currentSubtitle: Int { Int(player.currentVideoSubTitleIndex) }
    func setSubtitle(_ index: Int) { player.currentVideoSubTitleIndex = Int32(index) }
    func addSubtitleFile(_ url: URL) { _ = player.addPlaybackSlave(url, type: .subtitle, enforce: true) }

    func snapshot(to path: String) { player.saveVideoSnapshot(at: path, withWidth: 0, andHeight: 0) }

    // The next few use selectors by name, so this still builds with a VLCKit that lacks one of them.
    private func setDelay(_ key: String, _ seconds: Double) {
        let setter = "set" + String(key.prefix(1)).uppercased() + String(key.dropFirst()) + ":"
        guard player.responds(to: NSSelectorFromString(setter)) else { return }
        player.setValue(NSNumber(value: Int(seconds * 1_000_000)), forKey: key)
    }
    func setAudioDelay(_ seconds: Double) { setDelay("currentAudioPlaybackDelay", seconds) }
    func setSubtitleDelay(_ seconds: Double) { setDelay("currentVideoSubTitleDelay", seconds) }
    func nextFrame() {
        let sel = NSSelectorFromString("nextFrame")
        if player.responds(to: sel) { _ = player.perform(sel) }
    }
    var chapters: [(title: String, time: Double)] {
        let key = "chapterDescriptions"
        guard player.responds(to: NSSelectorFromString(key)),
              let list = player.value(forKey: key) as? [[String: Any]] else { return [] }
        var out: [(title: String, time: Double)] = []
        for (i, d) in list.enumerated() {
            var name = "Chapter \(i + 1)"
            var ms: Double?
            for (k, v) in d {
                let lk = k.lowercased()
                if lk.contains("name"), let t = v as? String, !t.isEmpty { name = t }
                else if lk.contains("offset"), let n = v as? NSNumber { ms = n.doubleValue }
            }
            if let ms { out.append((title: name, time: ms / 1000)) }
        }
        return out
    }
#else
    static let available = false
    private func applyVolume(_ v: Int) {}
    func load(_ url: URL) {}
    func play() {}
    func pause() {}
    func stop() {}
    var isPlaying: Bool { false }
    var time: Double { 0 }
    var length: Double { 0 }
    func seek(_ seconds: Double) {}
    var rate: Float {
        get { 1 }
        set {}
    }
    var audioNames: [String] { [] }
    var audioIndexes: [Int] { [] }
    var currentAudio: Int { -1 }
    func setAudio(_ index: Int) {}
    var subtitleNames: [String] { [] }
    var subtitleIndexes: [Int] { [] }
    var currentSubtitle: Int { -1 }
    func setSubtitle(_ index: Int) {}
    func addSubtitleFile(_ url: URL) {}
    func snapshot(to path: String) {}
    func setAudioDelay(_ seconds: Double) {}
    func setSubtitleDelay(_ seconds: Double) {}
    func nextFrame() {}
    var chapters: [(title: String, time: Double)] { [] }
#endif
}

#if canImport(VLCKit)
extension VLCBackend: VLCMediaPlayerDelegate {
    func mediaPlayerStateChanged(_ aNotification: Notification) {
        if player.state == .ended {
            DispatchQueue.main.async { [weak self] in self?.onEnded?() }
        }
    }
}
#endif

/// The video picture while a VLC video plays.
struct VLCHostView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { VLCBackend.shared.view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// One chapter of a video.
struct VideoChapter: Identifiable {
    let id = UUID()
    var title: String
    var time: Double
}

/// The video playlist and player engine: one window, one queue.
final class VideoQueue: ObservableObject {
    static let shared = VideoQueue()
    static let savedKey = "videoPlaylists"
    static let speeds: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2]

    @Published var items: [URL] = []
    @Published var index: Int?
    @Published var shuffle = false
    @Published var repeatMode = 0                 // 0 off, 1 whole playlist, 2 one video
    @Published var speed = 1.0
    @Published var loopA: Double?
    @Published var loopB: Double?
    @Published var currentTime = 0.0
    @Published var duration = 0.0
    @Published var subtitle = ""
    @Published var externalSubtitleName: String?
    @Published var externalOn = false
    @Published var audioOptions: [String] = []
    @Published var legibleOptions: [String] = []
    @Published var selectedAudio = 0
    @Published var selectedLegible = -1
    @Published var sleepEnd: Date?
    @Published var sleepAfterVideo = false
    @Published var onTop = false
    @Published var resumedAt: Double?
    @Published var isPlaying = false
    @Published var message: String?
    @Published var problem: String?
    @Published var usingVLC = false
    // Picture controls. Colour and aspect are remembered; rotation and flip start fresh for every video.
    @Published var brightness: Double = UserDefaults.standard.double(forKey: "videoBrightness") { didSet { UserDefaults.standard.set(brightness, forKey: "videoBrightness"); applyPicture() } }
    @Published var contrast: Double = UserDefaults.standard.object(forKey: "videoContrast") as? Double ?? 1 { didSet { UserDefaults.standard.set(contrast, forKey: "videoContrast"); applyPicture() } }
    @Published var saturation: Double = UserDefaults.standard.object(forKey: "videoSaturation") as? Double ?? 1 { didSet { UserDefaults.standard.set(saturation, forKey: "videoSaturation"); applyPicture() } }
    @Published var aspectMode: Int = UserDefaults.standard.integer(forKey: "videoAspect") { didSet { UserDefaults.standard.set(aspectMode, forKey: "videoAspect"); applyPicture() } }   // 0 original, 1 fill, 2 16:9, 3 4:3
    @Published var rotation = 0 { didSet { applyPicture() } }   // 0, 90, 180, 270 clockwise
    @Published var flipH = false { didSet { applyPicture() } }
    @Published var flipV = false { didSet { applyPicture() } }
    @Published var gamma: Double = UserDefaults.standard.object(forKey: "videoGamma") as? Double ?? 1 { didSet { UserDefaults.standard.set(gamma, forKey: "videoGamma"); applyPicture() } }
    @Published var hue: Double = UserDefaults.standard.double(forKey: "videoHue") { didSet { UserDefaults.standard.set(hue, forKey: "videoHue"); applyPicture() } }   // degrees
    @Published var zoom = 1.0 { didSet { applyPicture() } }      // 1 = whole picture; starts fresh for every video
    @Published var panX = 0.0 { didSet { applyPicture() } }      // -1...1 while zoomed in
    @Published var panY = 0.0 { didSet { applyPicture() } }
    // Sync: seconds to shift subtitles / sound. They start at zero for every video.
    @Published var subtitleDelay = 0.0 { didSet { if usingVLC { vlc.setSubtitleDelay(subtitleDelay) } } }
    @Published var audioDelay = 0.0 { didSet { if usingVLC { vlc.setAudioDelay(audioDelay) } } }
    @Published var chapters: [VideoChapter] = []
    private var vlcDelaysApplied = false
    // Auto-play next: after a video ends, the next one starts after a short countdown.
    @Published var autoPlayNext: Bool = UserDefaults.standard.object(forKey: "videoAutoNext") as? Bool ?? true { didSet { UserDefaults.standard.set(autoPlayNext, forKey: "videoAutoNext"); if !autoPlayNext { cancelCountdown() } } }
    @Published var nextCountdown: Int?
    @Published var nextName = ""
    private var countdownTimer: Timer?
    private var pictureTask: Task<Void, Never>?

    var pictureIsDefault: Bool {
        brightness == 0 && contrast == 1 && saturation == 1 && gamma == 1 && hue == 0
            && rotation == 0 && !flipH && !flipV && aspectMode == 0 && zoom == 1 && panX == 0 && panY == 0
    }

    func resetPicture() {
        brightness = 0; contrast = 1; saturation = 1; gamma = 1; hue = 0; aspectMode = 0; rotation = 0; flipH = false; flipV = false
        zoom = 1; panX = 0; panY = 0
    }

    /// The colour filters for the current settings (empty when everything is neutral).
    static func colourFilters(brightness: Double, contrast: Double, saturation: Double, gamma: Double, hue: Double) -> [CIFilter] {
        var list: [CIFilter] = []
        if brightness != 0 || contrast != 1 || saturation != 1, let f = CIFilter(name: "CIColorControls") {
            f.setValue(brightness, forKey: kCIInputBrightnessKey)
            f.setValue(contrast, forKey: kCIInputContrastKey)
            f.setValue(saturation, forKey: kCIInputSaturationKey)
            list.append(f)
        }
        if gamma != 1, let f = CIFilter(name: "CIGammaAdjust") {
            f.setValue(gamma, forKey: "inputPower")
            list.append(f)
        }
        if hue != 0, let f = CIFilter(name: "CIHueAdjust") {
            f.setValue(hue * Double.pi / 180, forKey: kCIInputAngleKey)
            list.append(f)
        }
        return list
    }

    // MARK: chapters and frame stepping

    var currentChapter: Int? {
        guard !chapters.isEmpty else { return nil }
        return chapters.lastIndex { $0.time <= currentTime + 0.3 } ?? 0
    }

    func goToChapter(_ i: Int) {
        guard chapters.indices.contains(i) else { return }
        seek(to: chapters[i].time)
    }

    func nextChapter() {
        guard let c = currentChapter, chapters.indices.contains(c + 1) else { return }
        goToChapter(c + 1)
    }

    func previousChapter() {
        guard let c = currentChapter else { return }
        // Within the first few seconds of a chapter, go to the one before; otherwise back to its start.
        if currentTime - chapters[c].time > 3 || c == 0 { goToChapter(c) } else { goToChapter(c - 1) }
    }

    /// Steps one frame forward (1) or back (-1). The video is paused first.
    func stepFrame(_ direction: Int) {
        guard current != nil else { return }
        if usingVLC {
            vlc.pause()
            if direction > 0 { vlc.nextFrame() } else { seek(to: max(0, vlc.time - 0.042)) }
            return
        }
        pausePlayback()
        player.currentItem?.step(byCount: direction > 0 ? 1 : -1)
    }

    /// Colour, rotation, flip and a forced shape. Fill-screen is done by the view; the rest by a video composition.
    func applyPicture() {
        pictureTask?.cancel()
        let stretch: Double = aspectMode == 2 ? 16.0 / 9.0 : (aspectMode == 3 ? 4.0 / 3.0 : 0)
        if usingVLC {
            vlc.applyPicture(brightness: brightness, contrast: contrast, saturation: saturation, gamma: gamma, hue: hue,
                             rotation: rotation, flipH: flipH, flipV: flipV, zoom: zoom, panX: panX, panY: panY)
            return
        }
        guard let item = player.currentItem else { return }
        let neutral = brightness == 0 && contrast == 1 && saturation == 1 && gamma == 1 && hue == 0 && rotation == 0 && !flipH && !flipV && stretch == 0 && zoom <= 1
        if neutral {
            if item.videoComposition != nil { item.videoComposition = nil }
            return
        }
        let asset = item.asset
        let cb = brightness, cc = contrast, cs = saturation, cg = gamma, ch = hue
        let rot = rotation, fh = flipH, fv = flipV
        let zm = CGFloat(max(1, zoom)), pX = CGFloat(panX), pY = CGFloat(panY)
        pictureTask = Task { @MainActor [weak self] in
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let natural = try? await track.load(.naturalSize),
                  let pt = try? await track.load(.preferredTransform) else { return }
            guard let self, !Task.isCancelled, self.player.currentItem === item else { return }
            let o = natural.applying(pt)
            let w = abs(o.width), h = abs(o.height)
            guard w > 0, h > 0 else { return }
            let quarter = rot == 90 || rot == 270
            let rw = quarter ? h : w, rh = quarter ? w : h
            let outH = stretch > 0 ? rw / CGFloat(stretch) : rh
            let render = CGSize(width: rw, height: outH)
            let comp = AVMutableVideoComposition(asset: asset) { request in
                var img = request.sourceImage
                for f in VideoQueue.colourFilters(brightness: cb, contrast: cc, saturation: cs, gamma: cg, hue: ch) {
                    f.setValue(img, forKey: kCIInputImageKey)
                    img = f.outputImage ?? img
                }
                let ext = request.sourceImage.extent
                var t = CGAffineTransform(translationX: -ext.midX, y: -ext.midY)
                t = t.concatenating(CGAffineTransform(scaleX: fh ? -1 : 1, y: fv ? -1 : 1))
                t = t.concatenating(CGAffineTransform(rotationAngle: -CGFloat(rot) * .pi / 180))
                t = t.concatenating(CGAffineTransform(scaleX: 1, y: outH / rh))
                t = t.concatenating(CGAffineTransform(scaleX: zm, y: zm))
                t = t.concatenating(CGAffineTransform(translationX: render.width / 2 + pX * (zm - 1) * render.width / 2,
                                                       y: render.height / 2 + pY * (zm - 1) * render.height / 2))
                img = img.transformed(by: t).cropped(to: CGRect(origin: .zero, size: render))
                request.finish(with: img, context: nil)
            }
            comp.renderSize = render
            item.videoComposition = comp
        }
    }

    // MARK: auto-play next

    /// Starts the "next in 5 seconds" countdown. Returns false if there is nothing to play next.
    private func startCountdown() -> Bool {
        guard autoPlayNext, items.count > 1, countdownTimer == nil else { return false }
        let cur = index ?? -1
        if shuffle {
            nextName = "a random video"
        } else if items.indices.contains(cur + 1) {
            nextName = items[cur + 1].deletingPathExtension().lastPathComponent
        } else if repeatMode == 1 {
            nextName = items[0].deletingPathExtension().lastPathComponent
        } else {
            return false
        }
        nextCountdown = 5
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            let left = (self.nextCountdown ?? 1) - 1
            if left <= 0 { self.playNextNow() } else { self.nextCountdown = left }
        }
        if let t = countdownTimer { RunLoop.main.add(t, forMode: .common) }      // keep running while a menu is open or a list is scrolling
        return true
    }

    func cancelCountdown() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        nextCountdown = nil
    }

    /// Skips the rest of the countdown and starts the next video.
    func playNextNow() {
        cancelCountdown()
        advance(auto: true, countdown: false)
    }

    let player = AVPlayer()
    var ownsMediaKeys = false
    private var current: URL?
    private var history: [Int] = []
    private var cues: [SubCue] = []
    private var cancellables = Set<AnyCancellable>()
    private var itemCancellables = Set<AnyCancellable>()
    private var endObserver: NSObjectProtocol?
    private var timeObserver: Any?
    private var activity: NSObjectProtocol?
    private var audioGroup: AVMediaSelectionGroup?
    private var legibleGroup: AVMediaSelectionGroup?
    private var lastSave = 0.0
    private var remoteReady = false
    private var vlcTimer: Timer?
    private let vlc = VLCBackend.shared

    init() {
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, let item = note.object as? AVPlayerItem, item === self.player.currentItem else { return }
            self.advance(auto: true)
        }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] t in
            guard let self, !self.usingVLC else { return }
            self.tick(t.seconds)
        }
        player.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self, !self.usingVLC else { return }
                self.statusChanged(status)
            }
            .store(in: &cancellables)
    }

    static func clock(_ seconds: Double) -> String {
        let t = Int(max(0, seconds.isFinite ? seconds : 0))
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, (t / 60) % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }

    // MARK: session

    func beginSession() {
        ownsMediaKeys = true
        setupRemote()
    }

    func endSession() {
        savePosition()
        stop()
        ownsMediaKeys = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func setupRemote() {
        guard !remoteReady else { return }
        remoteReady = true
        let c = MPRemoteCommandCenter.shared()
        for command in [c.playCommand, c.pauseCommand, c.togglePlayPauseCommand, c.nextTrackCommand,
                        c.previousTrackCommand, c.changePlaybackPositionCommand] as [MPRemoteCommand] {
            command.isEnabled = true
        }
        _ = c.playCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { if self?.ownsMediaKeys == true { self?.resumePlayback() } }
            return .success
        }
        _ = c.pauseCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { if self?.ownsMediaKeys == true { self?.pausePlayback() } }
            return .success
        }
        _ = c.togglePlayPauseCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { if self?.ownsMediaKeys == true { self?.togglePlayPause() } }
            return .success
        }
        _ = c.nextTrackCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { if self?.ownsMediaKeys == true { self?.advance(auto: false) } }
            return .success
        }
        _ = c.previousTrackCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { if self?.ownsMediaKeys == true { self?.previous() } }
            return .success
        }
        _ = c.changePlaybackPositionCommand.addTarget { [weak self] event in
            if let e = event as? MPChangePlaybackPositionCommandEvent {
                let t = e.positionTime
                DispatchQueue.main.async { if self?.ownsMediaKeys == true { self?.seek(to: t) } }
            }
            return .success
        }
    }

    private func updateNowPlaying() {
        guard ownsMediaKeys else { return }
        let center = MPNowPlayingInfoCenter.default()
        guard let url = current else {
            center.nowPlayingInfo = nil
            return
        }
        center.nowPlayingInfo = [
            MPMediaItemPropertyTitle: url.deletingPathExtension().lastPathComponent,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? speed : 0
        ]
        center.playbackState = isPlaying ? .playing : .paused
    }

    private func statusChanged(_ status: AVPlayer.TimeControlStatus) {
        setPlayingState(status == .playing)
    }

    private func setPlayingState(_ playing: Bool) {
        guard playing != isPlaying || (playing && activity == nil) || (!playing && activity != nil) else { return }
        isPlaying = playing
        if isPlaying, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled],
                                                             reason: "Playing a video")
        } else if !isPlaying, let a = activity {
            ProcessInfo.processInfo.endActivity(a)
            activity = nil
        }
        updateNowPlaying()
    }

    private func tick(_ t: Double) {
        guard t.isFinite else { return }
        if abs(t - currentTime) >= 0.5 { currentTime = t }
        if !usingVLC, let d = player.currentItem?.duration.seconds, d.isFinite, d > 0, abs(d - duration) > 0.5 { duration = d }
        if let a = loopA, let b = loopB, b > a, t >= b { seek(to: a) }
        if externalOn {
            let d = subtitleDelay
            let text = cues.first { $0.start + d <= t && t <= $0.end + d }?.text ?? ""
            if text != subtitle { subtitle = text }
        } else if !subtitle.isEmpty {
            subtitle = ""
        }
        if let end = sleepEnd, Date() >= end {
            sleepEnd = nil
            pausePlayback()
            say("Sleep timer: paused.")
        }
        if abs(t - lastSave) >= 5 {
            lastSave = t
            savePosition()
            updateNowPlaying()
        }
    }

    func say(_ text: String) {
        message = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            if self?.message == text { self?.message = nil }
        }
    }

    // MARK: queue

    /// Replaces the playlist and starts at `start`.
    func set(_ urls: [URL], start: Int = 0) {
        items = urls
        history = []
        guard !urls.isEmpty else { stop(); return }
        play(min(max(start, 0), urls.count - 1))
    }

    func add(_ urls: [URL]) {
        let fresh = urls.filter { !items.contains($0) }
        items.append(contentsOf: fresh)
        if player.currentItem == nil, !usingVLC, !fresh.isEmpty { play(items.count - fresh.count) }
    }

    func play(_ i: Int, resume: Bool = true) {
        guard items.indices.contains(i) else { return }
        cancelCountdown()
        rotation = 0
        flipH = false
        flipV = false
        zoom = 1; panX = 0; panY = 0
        subtitleDelay = 0; audioDelay = 0
        chapters = []
        savePosition()
        let url = items[i]
        index = i
        current = url
        history.append(i)
        if history.count > 200 { history.removeFirst(history.count - 200) }
        problem = nil
        if VLCBackend.needsVLC(url) {
            beginVLC(url, resume: resume)
            return
        }
        endVLC()
        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)
        applyPicture()
        loopA = nil
        loopB = nil
        subtitle = ""
        resumedAt = nil
        lastSave = 0
        currentTime = 0
        duration = 0
        prepareTracks(item)
        loadSidecarSubtitles(for: url)
        applyTextStyle()
        if resume, let m = VideoLibraryStore.shared.meta[url.path], m.position > 5,
           m.duration == 0 || m.position < m.duration * 0.95 {
            player.seek(to: CMTime(seconds: m.position, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            resumedAt = m.position
        }
        player.play()
        VideoLibraryStore.shared.update(url.path) { $0.lastPlayed = Date() }
        updateNowPlaying()
    }

    func startOver() {
        resumedAt = nil
        seek(to: 0)
    }

    /// Where playback is, in seconds, whichever engine is playing.
    var position: Double {
        usingVLC ? vlc.time : (player.currentTime().seconds.isFinite ? player.currentTime().seconds : 0)
    }

    func resumePlayback() {
        if usingVLC { vlc.play() } else { player.play() }
    }

    func pausePlayback() {
        if usingVLC { vlc.pause() } else { player.pause() }
    }

    // MARK: other formats (VLCKit)

    private func beginVLC(_ url: URL, resume: Bool) {
        guard VLCBackend.available else {
            player.pause()
            player.replaceCurrentItem(with: nil)
            usingVLC = false
            problem = "\(url.pathExtension.uppercased()) files need VLCKit, which this copy of Mizzle Video was built without. Add VLCKit.framework next to build.sh and build again (see the notes in build.sh)."
            return
        }
        player.pause()
        player.replaceCurrentItem(with: nil)
        usingVLC = true
        cues = []
        externalOn = false
        externalSubtitleName = nil
        subtitle = ""
        audioOptions = []
        legibleOptions = []
        selectedAudio = 0
        selectedLegible = -1
        loopA = nil
        loopB = nil
        resumedAt = nil
        lastSave = 0
        currentTime = 0
        duration = 0
        itemCancellables.removeAll()
        vlc.onEnded = { [weak self] in
            guard let self, self.usingVLC else { return }
            self.advance(auto: true)
        }
        vlcDelaysApplied = false
        vlc.load(url)
        vlc.play()
        applyPicture()
        vlc.rate = Float(speed)
        vlc.setVolume(vlc.volume)
        if resume, let m = VideoLibraryStore.shared.meta[url.path], m.position > 5,
           m.duration == 0 || m.position < m.duration * 0.95 {
            resumedAt = m.position
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, self.usingVLC, self.current == url else { return }
                self.vlc.seek(m.position)
            }
        }
        startVLCTimer()
        VideoLibraryStore.shared.update(url.path) { $0.lastPlayed = Date() }
        updateNowPlaying()
    }

    private func startVLCTimer() {
        vlcTimer?.invalidate()
        vlcTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self, self.usingVLC else { return }
            let len = self.vlc.length
            if len > 0, abs(len - self.duration) > 0.5 { self.duration = len }
            self.setPlayingState(self.vlc.isPlaying)
            let audio = self.vlc.audioNames
            let subs = self.vlc.subtitleNames
            if audio != self.audioOptions {
                self.audioOptions = audio
                if let i = self.vlc.audioIndexes.firstIndex(of: self.vlc.currentAudio) { self.selectedAudio = i }
            }
            if subs != self.legibleOptions {
                self.legibleOptions = subs
                if let i = self.vlc.subtitleIndexes.firstIndex(of: self.vlc.currentSubtitle) { self.selectedLegible = i }
            }
            if !self.vlcDelaysApplied, self.vlc.isPlaying {
                self.vlcDelaysApplied = true
                self.vlc.setSubtitleDelay(self.subtitleDelay)
                self.vlc.setAudioDelay(self.audioDelay)
            }
            let found = self.vlc.chapters
            if found.count != self.chapters.count {
                self.chapters = found.map { VideoChapter(title: $0.title, time: $0.time) }
            }
            self.tick(self.vlc.time)
        }
    }

    private func endVLC() {
        guard usingVLC else { return }
        vlcTimer?.invalidate()
        vlcTimer = nil
        vlc.onEnded = nil
        vlc.stop()
        usingVLC = false
    }

    private func markFinished() {
        guard let url = current else { return }
        VideoLibraryStore.shared.update(url.path) {
            $0.watched = true
            $0.position = 0
            $0.lastPlayed = Date()
        }
        VideoLibraryStore.shared.saveMeta()
    }

    func advance(auto: Bool, countdown: Bool = true) {
        guard !items.isEmpty else { return }
        cancelCountdown()
        if auto && countdown { markFinished() }
        if auto && sleepAfterVideo {
            sleepAfterVideo = false
            pausePlayback()
            say("Sleep timer: paused after this video.")
            return
        }
        let cur = index ?? -1
        if auto && repeatMode == 2, items.indices.contains(cur) {
            seek(to: 0)
            resumePlayback()
            return
        }
        if auto && countdown && repeatMode != 2 && startCountdown() { return }
        if shuffle && items.count > 1 {
            var n = Int.random(in: items.indices)
            while n == cur { n = Int.random(in: items.indices) }
            play(n)
            return
        }
        if items.indices.contains(cur + 1) { play(cur + 1) }
        else if repeatMode == 1 || !auto { play(0) }
    }

    func previous() {
        if position > 3 {
            seek(to: 0)
            return
        }
        if shuffle, history.count >= 2 {
            history.removeLast()
            play(history.removeLast())
            return
        }
        if let cur = index, items.indices.contains(cur - 1) { play(cur - 1) } else { seek(to: 0) }
    }

    func remove(at offsets: IndexSet) {
        items.remove(atOffsets: offsets)
        index = current.flatMap { items.firstIndex(of: $0) }
        history = []
    }

    func move(from source: IndexSet, to destination: Int) {
        items.move(fromOffsets: source, toOffset: destination)
        index = current.flatMap { items.firstIndex(of: $0) }
        history = []
    }

    func stop() {
        cancelCountdown()
        savePosition()
        endVLC()
        problem = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        index = nil
        current = nil
        history = []
        subtitle = ""
        cues = []
        externalOn = false
        externalSubtitleName = nil
        audioOptions = []
        legibleOptions = []
        sleepEnd = nil
        sleepAfterVideo = false
        loopA = nil
        loopB = nil
        itemCancellables.removeAll()
    }

    private func savePosition() {
        guard let url = current, player.currentItem != nil || usingVLC else { return }
        let t = position
        guard t.isFinite else { return }
        let total = duration
        VideoLibraryStore.shared.update(url.path) { m in
            m.position = t
            if total > 0 { m.duration = total }
            m.lastPlayed = Date()
            if total > 0, t / total > 0.9 { m.watched = true }
        }
        VideoLibraryStore.shared.saveMeta()
    }

    // MARK: transport

    func togglePlayPause() {
        if usingVLC {
            if vlc.isPlaying { vlc.pause() } else { vlc.play() }
        } else if player.timeControlStatus == .paused {
            player.play()
        } else {
            player.pause()
        }
    }

    func seek(to seconds: Double) {
        if usingVLC {
            vlc.seek(seconds)
            currentTime = max(0, seconds)
            return
        }
        player.seek(to: CMTime(seconds: max(0, seconds), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func skip(_ seconds: Double) {
        seek(to: position + seconds)
    }

    func changeVolume(_ delta: Float) {
        if usingVLC {
            vlc.setVolume(vlc.volume + Int(delta * 100))
            say("Volume \(vlc.volume)%")
            return
        }
        player.volume = min(1, max(0, player.volume + delta))
        say("Volume \(Int(player.volume * 100))%")
    }

    func toggleMute() {
        if usingVLC {
            vlc.setMuted(!vlc.muted)
            say(vlc.muted ? "Muted" : "Sound on")
            return
        }
        player.isMuted.toggle()
        say(player.isMuted ? "Muted" : "Sound on")
    }

    func setSpeed(_ value: Double) {
        speed = value
        player.defaultRate = Float(value)
        if usingVLC { vlc.rate = Float(value) }
        else if player.timeControlStatus != .paused { player.rate = Float(value) }
        say(String(format: "Speed %.2g×", value))
    }

    func faster() {
        if let next = Self.speeds.first(where: { $0 > speed + 0.01 }) { setSpeed(next) }
    }

    func slower() {
        if let prev = Self.speeds.last(where: { $0 < speed - 0.01 }) { setSpeed(prev) }
    }

    func setLoopA() {
        let t = position
        loopA = t
        if let b = loopB, b <= t { loopB = nil }
        say("Loop start \(Self.clock(t))")
    }

    func setLoopB() {
        let t = position
        guard let a = loopA, t > a else { say("Set the loop start (A) first."); return }
        loopB = t
        say("Looping \(Self.clock(a)) to \(Self.clock(t))")
    }

    func clearLoop() {
        loopA = nil
        loopB = nil
        say("Loop cleared")
    }

    func setSleep(minutes: Int?) {
        sleepAfterVideo = false
        sleepEnd = minutes.map { Date().addingTimeInterval(Double($0) * 60) }
        say(minutes.map { "Pausing in \($0) minutes" } ?? "Sleep timer off")
    }

    // MARK: subtitles and audio

    private func prepareTracks(_ item: AVPlayerItem) {
        itemCancellables.removeAll()
        audioOptions = []
        legibleOptions = []
        audioGroup = nil
        legibleGroup = nil
        selectedAudio = 0
        selectedLegible = -1
        item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] status in
                guard status == .readyToPlay, let self, let item else { return }
                let asset = item.asset
                Task { @MainActor in
                    if let g = try? await asset.loadMediaSelectionGroup(for: .audible) {
                        self.audioGroup = g
                        self.audioOptions = g.options.map { $0.displayName }
                        if let sel = item.currentMediaSelection.selectedMediaOption(in: g), let i = g.options.firstIndex(of: sel) {
                            self.selectedAudio = i
                        }
                    }
                    if let g = try? await asset.loadMediaSelectionGroup(for: .legible) {
                        self.legibleGroup = g
                        self.legibleOptions = g.options.map { $0.displayName }
                    }
                }
                Task { @MainActor in
                    guard let groups = try? await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: Locale.preferredLanguages),
                          !groups.isEmpty else { return }
                    var list: [VideoChapter] = []
                    for (i, g) in groups.enumerated() {
                        var title = "Chapter \(i + 1)"
                        if let titleItem = g.items.first(where: { $0.commonKey == .commonKeyTitle }),
                           let text = try? await titleItem.load(.stringValue), !text.isEmpty { title = text }
                        list.append(VideoChapter(title: title, time: g.timeRange.start.seconds))
                    }
                    if self.player.currentItem === item { self.chapters = list }
                }
                let d = item.duration.seconds
                if d.isFinite, d > 0 { self.duration = d }
            }
            .store(in: &itemCancellables)
    }

    func selectAudio(_ i: Int) {
        if usingVLC {
            let ids = vlc.audioIndexes
            if ids.indices.contains(i) { vlc.setAudio(ids[i]); selectedAudio = i }
            return
        }
        guard let g = audioGroup, g.options.indices.contains(i) else { return }
        player.currentItem?.select(g.options[i], in: g)
        selectedAudio = i
    }

    func selectLegible(_ i: Int) {
        externalOn = false
        subtitle = ""
        if usingVLC {
            let ids = vlc.subtitleIndexes
            if ids.indices.contains(i) { vlc.setSubtitle(ids[i]); selectedLegible = i }
            else { vlc.setSubtitle(-1); selectedLegible = -1 }
            return
        }
        guard let g = legibleGroup else { return }
        if g.options.indices.contains(i) {
            player.currentItem?.select(g.options[i], in: g)
            selectedLegible = i
        } else {
            player.currentItem?.select(nil, in: g)
            selectedLegible = -1
        }
    }

    func subtitlesOff() {
        selectLegible(-1)
        externalOn = false
    }

    func useExternalSubtitles() {
        if usingVLC { return }
        guard !cues.isEmpty else { return }
        if let g = legibleGroup { player.currentItem?.select(nil, in: g) }
        selectedLegible = -1
        externalOn = true
    }

    func loadSubtitleFile(_ url: URL) {
        if usingVLC {
            vlc.addSubtitleFile(url)
            externalSubtitleName = url.lastPathComponent
            say("Loaded \(url.lastPathComponent)")
            return
        }
        let raw = (try? String(contentsOf: url, encoding: .utf8)) ?? (try? String(contentsOf: url, encoding: .isoLatin1)) ?? ""
        cues = SubtitleParser.parse(raw)
        externalSubtitleName = url.lastPathComponent
        if cues.isEmpty { say("No subtitles found in \(url.lastPathComponent).") } else { useExternalSubtitles() }
    }

    private func loadSidecarSubtitles(for url: URL) {
        cues = []
        externalOn = false
        externalSubtitleName = nil
        let base = url.deletingPathExtension()
        for suffix in [".srt", ".vtt", ".en.srt", ".en.vtt"] {
            let candidate = URL(fileURLWithPath: base.path + suffix)
            if FileManager.default.fileExists(atPath: candidate.path) {
                loadSubtitleFile(candidate)
                return
            }
        }
    }

    /// Size and colour for subtitles that are part of the video file. (Loaded subtitle files are drawn by the player view.)
    func applyTextStyle() {
        guard let item = player.currentItem else { return }
        let size = UserDefaults.standard.object(forKey: "videoSubSize") as? Int ?? 26
        let color = UserDefaults.standard.integer(forKey: "videoSubColor")
        let colors: [[Double]] = [[1, 1, 1, 1], [1, 1, 0.92, 0.2], [1, 0.3, 0.9, 1], [1, 0.4, 1, 0.4]]
        let chosen = colors[min(max(color, 0), colors.count - 1)]
        let attributes: [String: Any] = [
            kCMTextMarkupAttribute_ForegroundColorARGB as String: chosen,
            kCMTextMarkupAttribute_RelativeFontSize as String: Double(size) / 26.0 * 100.0
        ]
        if let rule = AVTextStyleRule(textMarkupAttributes: attributes) { item.textStyleRules = [rule] }
    }

    // MARK: screenshots and bookmarks

    func screenshot(_ completion: @escaping (Data?, String) -> Void) {
        if usingVLC {
            guard let url = current else { completion(nil, ""); return }
            let name = url.deletingPathExtension().lastPathComponent + " " + Self.clock(vlc.time).replacingOccurrences(of: ":", with: "-") + ".png"
            let temp = NSTemporaryDirectory() + "mizzle-shot-" + UUID().uuidString + ".png"
            vlc.snapshot(to: temp)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                let data = try? Data(contentsOf: URL(fileURLWithPath: temp))
                try? FileManager.default.removeItem(atPath: temp)
                completion(data, name)
            }
            return
        }
        guard let item = player.currentItem, let url = current else { completion(nil, ""); return }
        let asset = item.asset
        let time = player.currentTime()
        let name = url.deletingPathExtension().lastPathComponent + " " + Self.clock(time.seconds).replacingOccurrences(of: ":", with: "-") + ".png"
        DispatchQueue.global(qos: .userInitiated).async {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let cg = try? generator.copyCGImage(at: time, actualTime: nil)
            let data = cg.flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
            DispatchQueue.main.async { completion(data, name) }
        }
    }

    func saveScreenshotToFolder(chooseFolder: Bool = false) {
        screenshot { data, name in
            guard let data else { self.say("Couldn't capture this frame."); return }
            let defaults = UserDefaults.standard
            var folder = defaults.string(forKey: "videoShotFolder").map { URL(fileURLWithPath: $0) }
            if chooseFolder || folder == nil || !FileManager.default.fileExists(atPath: folder!.path) {
                let panel = NSOpenPanel()
                panel.title = "Choose where screenshots are saved"
                panel.canChooseFiles = false
                panel.canChooseDirectories = true
                panel.canCreateDirectories = true
                guard panel.runModal() == .OK, let picked = panel.url else { return }
                defaults.set(picked.path, forKey: "videoShotFolder")
                folder = picked
            }
            guard let folder else { return }
            do {
                try data.write(to: folder.appendingPathComponent(name), options: .atomic)
                self.say("Saved \(name)")
            } catch {
                self.say("Could not save: \(error.localizedDescription)")
            }
        }
    }

    func quickScreenshot() {
        saveScreenshotToFolder()
    }

    func addBookmark() {
        guard let url = current else { return }
        let t = position
        let alert = NSAlert()
        alert.messageText = "Bookmark at \(Self.clock(t))"
        alert.informativeText = "A note to remember this moment."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let hooks = VideoHooks.shared
        let note = VideoNote(path: url.path, name: url.lastPathComponent, time: t, text: field.stringValue)
        hooks.saveNotes(hooks.notes() + [note])
        hooks.revision += 1
        say("Bookmark saved")
    }


    // MARK: saved playlists (file paths only)

    static func saved() -> [String: [String]] {
        UserDefaults.standard.dictionary(forKey: savedKey) as? [String: [String]] ?? [:]
    }

    func save(as name: String) {
        var all = Self.saved()
        all[name] = items.map(\.path)
        UserDefaults.standard.set(all, forKey: Self.savedKey)
        objectWillChange.send()
    }

    func load(_ name: String) {
        let urls = (Self.saved()[name] ?? []).map { URL(fileURLWithPath: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
        set(urls)
    }

    func deleteSaved(_ name: String) {
        var all = Self.saved()
        all[name] = nil
        UserDefaults.standard.set(all, forKey: Self.savedKey)
        objectWillChange.send()
    }
}

struct PlainPlayerView: NSViewRepresentable {
    let player: AVPlayer
    var fill = false
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .floating
        view.allowsPictureInPicturePlayback = true
        view.showsFullScreenToggleButton = true
        return view
    }
    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        nsView.videoGravity = fill ? .resizeAspectFill : .resizeAspect
    }
}

/// One saved video playlist in a list: click to play it, right-click for Delete.
struct SavedPlaylistRow: View {
    let name: String
    let paths: [String]
    let onPlay: () -> Void
    let onDelete: () -> Void
    @State private var hovering = false

    var body: some View {
        let present = paths.filter { FileManager.default.fileExists(atPath: $0) }.count
        HStack(spacing: 8) {
            Image(systemName: "play.fill").font(.caption).foregroundStyle(.secondary).frame(width: 14)
            Text(name).lineLimit(1)
            Spacer(minLength: 8)
            Text("\(present) video\(present == 1 ? "" : "s")" + (present < paths.count ? " (\(paths.count - present) missing)" : ""))
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 6).fill(hovering ? Color.accentColor.opacity(0.18) : Color.clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { if present > 0 { onPlay() } }
        .opacity(present == 0 ? 0.5 : 1)
        .contextMenu {
            Button("Delete this playlist", role: .destructive, action: onDelete)
        }
        .help("Click to play. Right-click to delete (the videos themselves are not deleted).")
    }
}

struct VideoQueueView: View {
    @ObservedObject private var queue = VideoQueue.shared
    @ObservedObject private var hooks = VideoHooks.shared
    @AppStorage("videoSubSize") private var subSize = 26
    @AppStorage("videoSubColor") private var subColor = 0
    @State private var showPlaylistMenu = false
    @State private var showBookmarks = false
    @State private var showPicture = false
    @State private var showChapters = false
    @State private var showSync = false

    private static let subColors: [Color] = [.white, .yellow, .cyan, .green]
    private static let subColorNames = ["White", "Yellow", "Cyan", "Green"]

    private func askName() -> String? {
        let alert = NSAlert()
        alert.messageText = "Name this playlist"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    private func addFiles() {
        let panel = NSOpenPanel()
        panel.title = "Add videos to the playlist"
        panel.allowedContentTypes = VideoLibraryStore.openTypes
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        queue.add(panel.urls)
    }

    private func chooseSubtitles() {
        let panel = NSOpenPanel()
        panel.title = "Choose a subtitle file"
        panel.allowedContentTypes = ["srt", "vtt"].compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        queue.loadSubtitleFile(url)
    }

    private var currentPath: String? {
        queue.index.flatMap { queue.items.indices.contains($0) ? queue.items[$0].path : nil }
    }

    private var bookmarks: [VideoNote] {
        _ = hooks.revision
        guard let path = currentPath else { return [] }
        return hooks.notes().filter { $0.path == path }.sorted { $0.time < $1.time }
    }

    private var seekBar: some View {
        HStack(spacing: 8) {
            Text(VideoQueue.clock(queue.currentTime)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Slider(value: Binding(get: { min(queue.currentTime, max(queue.duration, 1)) },
                                  set: { queue.seek(to: $0) }),
                   in: 0...max(queue.duration, 1))
            Text(VideoQueue.clock(queue.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
    }

    private var transport: some View {
        HStack(spacing: 10) {
            Button { queue.previous() } label: { Image(systemName: "backward.end.fill") }.help("Previous (P)")
            Button { queue.skip(-10) } label: { Image(systemName: "gobackward.10") }.help("Back 10 seconds (←)")
            Button { queue.togglePlayPause() } label: { Image(systemName: queue.isPlaying ? "pause.fill" : "play.fill") }.help("Play or pause (space)")
            Button { queue.skip(10) } label: { Image(systemName: "goforward.10") }.help("Forward 10 seconds (→)")
            Button { queue.advance(auto: false) } label: { Image(systemName: "forward.end.fill") }.help("Next (N)")
            Toggle(isOn: $queue.shuffle) { Image(systemName: "shuffle") }.toggleStyle(.button).help("Shuffle")
            Button {
                queue.repeatMode = (queue.repeatMode + 1) % 3
            } label: {
                Image(systemName: queue.repeatMode == 2 ? "repeat.1" : "repeat")
                    .foregroundStyle(queue.repeatMode == 0 ? Color.secondary : Color.accentColor)
            }
            .help(queue.repeatMode == 0 ? "Repeat: off" : (queue.repeatMode == 1 ? "Repeat: whole playlist" : "Repeat: this video"))
            Spacer()
            Text(queue.index.map { queue.items.indices.contains($0) ? queue.items[$0].deletingPathExtension().lastPathComponent : "" } ?? "")
                .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            Spacer()
            Toggle(isOn: Binding(get: { queue.onTop }, set: { VideoQueueWindow.shared.setOnTop($0) })) {
                Image(systemName: "pin")
            }.toggleStyle(.button).help("Keep this window on top")
            Button {
                VideoLibraryWindow.shared.showLibrary()
            } label: {
                Label("Playlist", systemImage: "list.bullet.rectangle")
                    .padding(.horizontal, 6).padding(.vertical, 2)
            }
            .buttonStyle(.borderedProminent)          // blue, matching the "Video" button in the Videos window
            .keyboardShortcut("l", modifiers: .command)
            .help("Bring up the library and the playlist (\u{2318}L)")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10)
    }

    private var tools: some View {
        HStack(spacing: 8) {
            Menu("Speed \(String(format: "%.2g", queue.speed))×") {
                ForEach(VideoQueue.speeds, id: \.self) { s in
                    Button(String(format: "%.2g×", s)) { queue.setSpeed(s) }
                }
            }.fixedSize()
            Menu("Audio & subtitles") {
                if !queue.audioOptions.isEmpty {
                    Section("Audio") {
                        ForEach(Array(queue.audioOptions.enumerated()), id: \.offset) { i, name in
                            Button((queue.selectedAudio == i ? "✓ " : "") + name) { queue.selectAudio(i) }
                        }
                    }
                }
                Section("Subtitles") {
                    Button((!queue.externalOn && queue.selectedLegible < 0 ? "✓ " : "") + "Off") { queue.subtitlesOff() }
                    ForEach(Array(queue.legibleOptions.enumerated()), id: \.offset) { i, name in
                        Button((queue.selectedLegible == i ? "✓ " : "") + name) { queue.selectLegible(i) }
                    }
                    if let file = queue.externalSubtitleName {
                        Button((queue.externalOn ? "✓ " : "") + file) { queue.useExternalSubtitles() }
                    }
                    Button("Load a subtitle file…") { chooseSubtitles() }
                }
                Section("Subtitle size") {
                    ForEach([18, 22, 26, 32, 40], id: \.self) { s in
                        Button((subSize == s ? "✓ " : "") + "\(s)") { subSize = s; queue.applyTextStyle() }
                    }
                }
                Section("Subtitle colour") {
                    ForEach(0..<4, id: \.self) { i in
                        Button((subColor == i ? "✓ " : "") + Self.subColorNames[i]) { subColor = i; queue.applyTextStyle() }
                    }
                }
            }.fixedSize()
            Menu("Loop") {
                Button("Set start (A)") { queue.setLoopA() }
                Button("Set end (B)") { queue.setLoopB() }
                Button("Clear loop") { queue.clearLoop() }.disabled(queue.loopA == nil)
            }.fixedSize()
            Menu(queue.sleepEnd != nil || queue.sleepAfterVideo ? "Sleep ✓" : "Sleep") {
                Button("In 15 minutes") { queue.setSleep(minutes: 15) }
                Button("In 30 minutes") { queue.setSleep(minutes: 30) }
                Button("In 60 minutes") { queue.setSleep(minutes: 60) }
                Button("After this video") { queue.sleepEnd = nil; queue.sleepAfterVideo = true; queue.say("Pausing after this video") }
                Button("Off") { queue.setSleep(minutes: nil) }
            }.fixedSize()
            Menu("Screenshot") {
                Button("Save to a folder") { queue.saveScreenshotToFolder() }
                Button("Choose the folder…") { queue.saveScreenshotToFolder(chooseFolder: true) }
            }.fixedSize()
            Button { queue.stepFrame(-1) } label: { Image(systemName: "backward.frame") }
                .help("Back one frame (,). The video pauses.")
                .keyboardShortcut(",", modifiers: [])
            Button { queue.stepFrame(1) } label: { Image(systemName: "forward.frame") }
                .help("Forward one frame (.). The video pauses.")
                .keyboardShortcut(".", modifiers: [])
            Button { showChapters.toggle() } label: { Label("Chapters", systemImage: "list.bullet") }
                .disabled(queue.chapters.isEmpty)
                .help(queue.chapters.isEmpty ? "This video has no chapters" : "Jump to a chapter")
                .popover(isPresented: $showChapters) { chapterList }
            Button { showSync.toggle() } label: { Label("Sync", systemImage: "waveform.badge.plus") }
                .help("Shift the subtitles or the sound if they are out of step with the picture")
                .popover(isPresented: $showSync) { syncControls }
            Button { showPicture.toggle() } label: { Label("Picture", systemImage: "slider.horizontal.3") }
                .popover(isPresented: $showPicture) { pictureControls }
            Button { showBookmarks.toggle() } label: { Label("Bookmarks", systemImage: "bookmark") }
                .popover(isPresented: $showBookmarks) { bookmarkList }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }

    /// The Playlists drop-down: click a saved playlist to play it at once; right-click one to delete it.
    private var playlistsMenu: some View {
        let saved = VideoQueue.saved()
        let names = saved.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return VStack(alignment: .leading, spacing: 2) {
            Button { queue.autoPlayNext.toggle() } label: {
                Label("Auto-play the next video (5 second countdown)", systemImage: queue.autoPlayNext ? "checkmark.square" : "square")
            }
            .buttonStyle(.plain).padding(.horizontal, 8).padding(.vertical, 5)
            Button { showPlaylistMenu = false; addFiles() } label: { Label("Add videos\u{2026}", systemImage: "plus") }
                .buttonStyle(.plain).padding(.horizontal, 8).padding(.vertical, 5)
            Button {
                showPlaylistMenu = false
                if let name = askName() { queue.save(as: name) }
            } label: { Label("Save this playlist\u{2026}", systemImage: "square.and.arrow.down") }
                .buttonStyle(.plain).padding(.horizontal, 8).padding(.vertical, 5)
                .disabled(queue.items.isEmpty)
            Divider().padding(.vertical, 4)
            if names.isEmpty {
                Text("No saved playlists yet.").font(.callout).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.vertical, 4)
            } else {
                Text("Saved playlists").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 8)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(names, id: \.self) { name in
                            SavedPlaylistRow(name: name, paths: saved[name] ?? [],
                                             onPlay: { showPlaylistMenu = false; queue.load(name) },
                                             onDelete: { queue.deleteSaved(name) })
                        }
                    }
                }
                .frame(maxHeight: 260)
            }
        }
        .padding(8)
        .frame(width: 340)
    }

    private var chapterList: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Chapters").font(.headline)
                Spacer()
                Button { queue.previousChapter() } label: { Image(systemName: "backward.end") }.help("Previous chapter")
                Button { queue.nextChapter() } label: { Image(systemName: "forward.end") }.help("Next chapter")
            }
            .buttonStyle(.borderless)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(queue.chapters.enumerated()), id: \.element.id) { i, ch in
                        Button {
                            queue.goToChapter(i)
                        } label: {
                            HStack {
                                Text(ch.title).lineLimit(1).fontWeight(queue.currentChapter == i ? .bold : .regular)
                                Spacer(minLength: 12)
                                Text(VideoQueue.clock(ch.time)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 3).padding(.horizontal, 6)
                            .background(queue.currentChapter == i ? Color.accentColor.opacity(0.2) : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 300)
        }
        .padding(12)
        .frame(width: 340)
    }

    private func delayRow(_ title: String, _ value: Binding<Double>, enabled: Bool) -> some View {
        HStack {
            Text(title).frame(width: 90, alignment: .leading)
            Button { value.wrappedValue = ((value.wrappedValue - 0.5) * 10).rounded() / 10 } label: { Text("\u{2212}0.5") }
            Button { value.wrappedValue = ((value.wrappedValue - 0.1) * 10).rounded() / 10 } label: { Image(systemName: "minus") }
            Text(String(format: "%+.1f s", value.wrappedValue)).font(.body.monospacedDigit()).frame(width: 64)
            Button { value.wrappedValue = ((value.wrappedValue + 0.1) * 10).rounded() / 10 } label: { Image(systemName: "plus") }
            Button { value.wrappedValue = ((value.wrappedValue + 0.5) * 10).rounded() / 10 } label: { Text("+0.5") }
            Button("Reset") { value.wrappedValue = 0 }.disabled(value.wrappedValue == 0)
        }
        .disabled(!enabled)
    }

    private var syncControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Sync").font(.headline)
            delayRow("Subtitles", $queue.subtitleDelay, enabled: true)
            Text("A plus number shows the subtitles later; a minus number shows them earlier. This works for subtitle files you load, and for subtitles inside videos played with VLC. Subtitles built into mp4 or mov files cannot be shifted.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            delayRow("Sound", $queue.audioDelay, enabled: queue.usingVLC)
            Text(queue.usingVLC ? "A plus number plays the sound later; a minus number plays it earlier."
                                : "Sound delay works for videos played with VLC (mkv, avi, webm and similar). It is not available for mp4 and mov.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("Both start at zero again for each video.").font(.caption).foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: 520)
    }

    private var pictureControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Picture").font(.headline)
                Spacer()
                Button("Reset") { queue.resetPicture() }.disabled(queue.pictureIsDefault)
            }
            HStack {
                Text("Shape").frame(width: 80, alignment: .leading)
                Picker("Shape", selection: $queue.aspectMode) {
                    Text("Original").tag(0)
                    Text("Fill screen").tag(1)
                    Text("16:9").tag(2)
                    Text("4:3").tag(3)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }
            Text(queue.usingVLC ? "Fill screen and the 16:9 and 4:3 shapes work on normal video files (mp4, mov, m4v). Other formats keep their own shape."
                                : "16:9 and 4:3 stretch the picture to that shape. Fill screen crops the edges so there are no black bars.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button { queue.rotation = (queue.rotation + 270) % 360 } label: { Label("Rotate left", systemImage: "rotate.left") }
                Button { queue.rotation = (queue.rotation + 90) % 360 } label: { Label("Rotate right", systemImage: "rotate.right") }
                Toggle(isOn: $queue.flipH) { Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right") }
                    .toggleStyle(.button).help("Flip left to right")
                Toggle(isOn: $queue.flipV) { Image(systemName: "arrow.up.and.down.righttriangle.up.righttriangle.down") }
                    .toggleStyle(.button).help("Flip upside down")
            }
            Divider()
            HStack {
                Text("Brightness").frame(width: 80, alignment: .leading)
                Slider(value: $queue.brightness, in: -0.4...0.6)
                Text(String(format: "%+.0f", queue.brightness * 100)).font(.caption.monospacedDigit()).frame(width: 34, alignment: .trailing)
            }
            HStack {
                Text("Contrast").frame(width: 80, alignment: .leading)
                Slider(value: $queue.contrast, in: 0.5...1.8)
                Text(String(format: "%.0f%%", queue.contrast * 100)).font(.caption.monospacedDigit()).frame(width: 40, alignment: .trailing)
            }
            HStack {
                Text("Saturation").frame(width: 80, alignment: .leading)
                Slider(value: $queue.saturation, in: 0...2)
                Text(String(format: "%.0f%%", queue.saturation * 100)).font(.caption.monospacedDigit()).frame(width: 40, alignment: .trailing)
            }
            HStack {
                Text("Gamma").frame(width: 80, alignment: .leading)
                Slider(value: $queue.gamma, in: 0.5...2)
                Text(String(format: "%.2f", queue.gamma)).font(.caption.monospacedDigit()).frame(width: 40, alignment: .trailing)
            }
            HStack {
                Text("Hue").frame(width: 80, alignment: .leading)
                Slider(value: $queue.hue, in: -180...180)
                Text(String(format: "%+.0f\u{00B0}", queue.hue)).font(.caption.monospacedDigit()).frame(width: 40, alignment: .trailing)
            }
            Divider()
            HStack {
                Text("Zoom").frame(width: 80, alignment: .leading)
                Slider(value: $queue.zoom, in: 1...4)
                Text(String(format: "%.0f%%", queue.zoom * 100)).font(.caption.monospacedDigit()).frame(width: 40, alignment: .trailing)
            }
            HStack {
                Text("Left / right").frame(width: 80, alignment: .leading)
                Slider(value: $queue.panX, in: -1...1)
                Text("").frame(width: 40)
            }
            .disabled(queue.zoom <= 1)
            HStack {
                Text("Up / down").frame(width: 80, alignment: .leading)
                Slider(value: $queue.panY, in: -1...1)
                Text("").frame(width: 40)
            }
            .disabled(queue.zoom <= 1)
            Text("Zoom in on part of the picture, then move across it with the two sliders. Brightness helps with dark films. Zoom, rotation and flip start fresh for each video; the colour sliders and shape are remembered.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: 480)
    }

    private var bookmarkList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Bookmarks").font(.headline)
                Spacer()
                Button("Add at \(VideoQueue.clock(queue.currentTime))") { queue.addBookmark() }
            }
            if bookmarks.isEmpty {
                Text("No bookmarks on this video yet.").font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(bookmarks) { note in
                HStack {
                    Button(VideoQueue.clock(note.time)) { queue.seek(to: note.time) }.buttonStyle(.link)
                    Text(note.text.isEmpty ? "(no note)" : note.text).lineLimit(2)
                    Spacer()
                    Button { 
                        hooks.saveNotes(hooks.notes().filter { $0.id != note.id })
                        hooks.revision += 1
                    } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
                }
            }
        }
        .padding(12)
        .frame(width: 340)
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 6) {
                ZStack(alignment: .bottom) {
                    if queue.usingVLC { VLCHostView() } else { PlainPlayerView(player: queue.player, fill: queue.aspectMode == 1) }
                    if queue.items.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "film").font(.system(size: 40)).foregroundStyle(.secondary)
                            Text("No video playing").foregroundStyle(.secondary)
                            Button("Open videos…") { addFiles() }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.black.opacity(0.85))
                    }
                    if !queue.subtitle.isEmpty {
                        Text(queue.subtitle)
                            .font(.system(size: CGFloat(subSize), weight: .semibold))
                            .foregroundColor(Self.subColors[min(max(subColor, 0), 3)])
                            .multilineTextAlignment(.center)
                            .shadow(color: .black, radius: 2).shadow(color: .black, radius: 2)
                            .padding(.horizontal, 24)
                            .padding(.bottom, 64)
                            .allowsHitTesting(false)
                    }
                    VStack {
                        if let problem = queue.problem {
                            VStack(spacing: 8) {
                                Text(problem).multilineTextAlignment(.center)
                                HStack {
                                    Button("VLCKit website") { NSWorkspace.shared.open(URL(string: "https://code.videolan.org/videolan/VLCKit")!) }
                                    Button("Dismiss") { queue.problem = nil }
                                }
                            }
                            .font(.callout).padding(12)
                            .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 10)).foregroundColor(.white)
                            .padding(.top, 12).padding(.horizontal, 24)
                        }
                        if let m = queue.message {
                            Text(m).font(.callout).padding(.horizontal, 12).padding(.vertical, 6)
                                .background(.black.opacity(0.7), in: Capsule()).foregroundColor(.white)
                                .padding(.top, 12)
                        }
                        if let n = queue.nextCountdown {
                            HStack(spacing: 8) {
                                Text("Next in \(n) s: \(queue.nextName)").lineLimit(1).truncationMode(.middle)
                                Button("Play now") { queue.playNextNow() }.buttonStyle(.link)
                                Button("Cancel") { queue.cancelCountdown() }.buttonStyle(.link)
                            }
                            .font(.callout).padding(.horizontal, 12).padding(.vertical, 6)
                            .background(.black.opacity(0.7), in: Capsule()).foregroundColor(.white)
                            .padding(.top, 12)
                        }
                        if let r = queue.resumedAt {
                            HStack(spacing: 8) {
                                Text("Resumed at \(VideoQueue.clock(r))")
                                Button("Start over") { queue.startOver() }.buttonStyle(.link)
                            }
                            .font(.callout).padding(.horizontal, 12).padding(.vertical, 6)
                            .background(.black.opacity(0.7), in: Capsule()).foregroundColor(.white)
                        }
                        Spacer()
                    }
                    .allowsHitTesting(queue.resumedAt != nil || queue.problem != nil || queue.nextCountdown != nil)
                }
                seekBar
                transport
                tools
            }
        }
        .frame(minWidth: 560, minHeight: 440)
    }
}

extension Notification.Name {
    /// The video player asks for the Videos window (which now holds the playlist).
}

/// The video playlist, shown on the right of the Videos window (it used to sit beside the playing video).
struct VideoPlaylistPanel: View {
    @ObservedObject private var queue = VideoQueue.shared
    @State private var showPlaylistMenu = false

    private func askName() -> String? {
        let alert = NSAlert()
        alert.messageText = "Name this playlist"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    private func addFiles() {
        let panel = NSOpenPanel()
        panel.title = "Add videos to the playlist"
        panel.allowedContentTypes = VideoLibraryStore.openTypes
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        queue.add(panel.urls)
    }

    private var playlistsMenu: some View {
        let saved = VideoQueue.saved()
        let names = saved.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return VStack(alignment: .leading, spacing: 2) {
            Button { queue.autoPlayNext.toggle() } label: {
                Label("Auto-play the next video (5 second countdown)", systemImage: queue.autoPlayNext ? "checkmark.square" : "square")
            }
            .buttonStyle(.plain).padding(.horizontal, 8).padding(.vertical, 5)
            Button { showPlaylistMenu = false; addFiles() } label: { Label("Add videos\u{2026}", systemImage: "plus") }
                .buttonStyle(.plain).padding(.horizontal, 8).padding(.vertical, 5)
            Button {
                showPlaylistMenu = false
                if let name = askName() { queue.save(as: name) }
            } label: { Label("Save this playlist\u{2026}", systemImage: "square.and.arrow.down") }
                .buttonStyle(.plain).padding(.horizontal, 8).padding(.vertical, 5)
                .disabled(queue.items.isEmpty)
            Divider().padding(.vertical, 4)
            if names.isEmpty {
                Text("No saved playlists yet.").font(.callout).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.vertical, 4)
            } else {
                Text("Saved playlists").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 8)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(names, id: \.self) { name in
                            SavedPlaylistRow(name: name, paths: saved[name] ?? [],
                                             onPlay: { showPlaylistMenu = false; queue.load(name); VideoQueueWindow.shared.show() },
                                             onDelete: { queue.deleteSaved(name) })
                        }
                    }
                }
                .frame(maxHeight: 260)
            }
        }
        .padding(8)
        .frame(width: 340)
    }

    var body: some View {
                VStack(spacing: 0) {
                HStack {
                    Button { showPlaylistMenu.toggle() } label: {
                        HStack(spacing: 4) { Text("Playlists"); Image(systemName: "chevron.down").font(.caption2) }
                    }
                    .popover(isPresented: $showPlaylistMenu, arrowEdge: .bottom) { playlistsMenu }
                    Text("Counted").font(.headline)
                    Text("\(queue.items.count)").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear") { queue.set([]) }
                        .disabled(queue.items.isEmpty)
                        .help("Stop and empty the playlist. Saved playlists and your video files are not touched.")
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                Divider()
                List {
                    ForEach(Array(queue.items.enumerated()), id: \.offset) { i, url in
                        HStack {
                            Image(systemName: queue.index == i ? "play.fill" : "film").frame(width: 16)
                            Text(url.deletingPathExtension().lastPathComponent)
                                .fontWeight(queue.index == i ? .semibold : .regular)
                                .lineLimit(2)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { queue.play(i); VideoQueueWindow.shared.show() }
                    }
                    .onMove { queue.move(from: $0, to: $1) }
                    .onDelete { queue.remove(at: $0) }
                }
                }
    }
}

final class VideoQueueWindow: NSObject, NSWindowDelegate {
    static let shared = VideoQueueWindow()
    private var window: NSWindow?
    private var monitor: Any?

    func show() {
        VideoQueue.shared.beginSession()
        if let window {
            Self.keepTitleBarReachable(window)
            window.makeKeyAndOrderFront(nil)
            return
        }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 660),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.title = "Mizzle Video"
        w.isReleasedWhenClosed = false
        w.isMovableByWindowBackground = true        // can also be moved by dragging the picture, like QuickTime
        w.collectionBehavior = [.fullScreenPrimary]
        w.contentView = NSHostingView(rootView: VideoQueueView())
        w.delegate = self
        let name = "MizzleVideoPlaylist"
        if !w.setFrameUsingName(name) { w.center() }
        w.setFrameAutosaveName(name)
        Self.keepTitleBarReachable(w)
        window = w
        installKeys()
        w.makeKeyAndOrderFront(nil)
    }

    /// A spot remembered from a bigger or second display can leave the title bar out of reach, so the window
    /// couldn't be dragged. If so, it is made to fit the main screen and centred.
    private static func keepTitleBarReachable(_ w: NSWindow) {
        let f = w.frame
        let bar = NSRect(x: f.minX, y: f.maxY - 28, width: f.width, height: 28)
        let reachable = NSScreen.screens.contains {
            let overlap = $0.visibleFrame.intersection(bar)
            return overlap.width >= 80 && overlap.height >= 20
        }
        guard !reachable, let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let area = screen.visibleFrame
        let size = NSSize(width: min(f.width, area.width), height: min(f.height, area.height))
        w.setFrame(NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2,
                          width: size.width, height: size.height), display: true)
    }

    /// Opens the video window, or closes it if it is already open (closing stops the video, like the red button).
    func toggle() {
        if let window, window.isVisible { window.close() } else { show() }
    }

    func setOnTop(_ on: Bool) {
        VideoQueue.shared.onTop = on
        window?.level = on ? .floating : .normal
    }

    private func installKeys() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let w = self.window, NSApp.keyWindow === w else { return event }
            if w.firstResponder is NSText { return event }
            if !event.modifierFlags.intersection([.command, .control, .option]).isEmpty { return event }
            let q = VideoQueue.shared
            switch event.keyCode {
            case 49: q.togglePlayPause()
            case 123: q.skip(-10)
            case 124: q.skip(10)
            case 126: q.changeVolume(0.05)
            case 125: q.changeVolume(-0.05)
            default:
                switch event.charactersIgnoringModifiers?.lowercased() {
                case "f": w.toggleFullScreen(nil)
                case "m": q.toggleMute()
                case "n": q.advance(auto: false)
                case "p": q.previous()
                case "[": q.slower()
                case "]": q.faster()
                case "s": q.quickScreenshot()
                case "b": q.addBookmark()
                default: return event
                }
            }
            return nil
        }
    }

    func windowWillClose(_ notification: Notification) {
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        VideoQueue.shared.onTop = false
        VideoQueue.shared.endSession()
        window?.contentView = nil
        window = nil
    }
}

/// One row of the video library: picture, length, progress, favourite and rating.
/// Videos from one folder shown as a single series. Season folders ("Season 1", "S02", "Specials") are folded into
/// the folder above them, so a whole show is one tile.
struct VideoSeries: Identifiable {
    let id: String          // the series folder's path
    let name: String
    let folder: URL
    let urls: [URL]         // in natural order: episode 2 before episode 10

    static func folder(for url: URL) -> URL {
        let parent = url.deletingLastPathComponent()
        let name = parent.lastPathComponent
        let isSeason = name.range(of: #"^(season|series|s)[ ._-]*\d+\b|^specials?$"#,
                                  options: [.regularExpression, .caseInsensitive]) != nil
        return isSeason ? parent.deletingLastPathComponent() : parent
    }
}

/// Series artwork for the video wall. It comes from a picture you chose, or a poster in the folder (poster, folder,
/// cover ...), or a frame from the first episode. Saved as small pictures in the Caches folder, unencrypted,
/// so the wall opens straight away. Your own choices are remembered on this Mac only.
final class VideoCoverCache: ObservableObject {
    static let shared = VideoCoverCache()
    @Published private(set) var version = 0
    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 300
        return c
    }()
    private var inFlight = Set<String>()
    private var without = Set<String>()
    private var custom: [String: String] = UserDefaults.standard.dictionary(forKey: "videoSeriesCovers") as? [String: String] ?? [:]

    private static let posterNames = ["poster", "folder", "cover", "show", "series", "thumb"]
    private static let posterExts = ["jpg", "jpeg", "png", "webp"]

    private static var coverFolder: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("Mizzle Video Covers", isDirectory: true)
    }

    func hasCustom(_ id: String) -> Bool { custom[id] != nil }

    func cover(for series: VideoSeries) -> NSImage? {
        let key = series.id
        if let image = cache.object(forKey: key as NSString) { return image }
        if without.contains(key) || inFlight.contains(key) { return nil }
        inFlight.insert(key)
        let customPath = custom[key]
        let folder = series.folder
        let first = series.urls.first
        Task.detached {
            let image = await VideoCoverCache.build(id: key, folder: folder, first: first, custom: customPath)
            await MainActor.run { VideoCoverCache.shared.finish(key, image) }
        }
        return nil
    }

    private func finish(_ key: String, _ image: NSImage?) {
        inFlight.remove(key)
        if let image {
            cache.setObject(image, forKey: key as NSString)
            version += 1
        } else {
            without.insert(key)
        }
    }

    func setCover(_ id: String, to url: URL?) {
        if let url { custom[id] = url.path } else { custom[id] = nil }
        UserDefaults.standard.set(custom, forKey: "videoSeriesCovers")
        cache.removeObject(forKey: id as NSString)
        without.remove(id)
        version += 1
    }

    /// Deletes the saved covers. They are made again when the wall needs them.
    func clearSaved() {
        try? FileManager.default.removeItem(at: Self.coverFolder)
        cache.removeAllObjects()
        without.removeAll()
        version += 1
    }

    private static func source(folder: URL, first: URL?, custom: String?) -> (url: URL, isImage: Bool)? {
        let fm = FileManager.default
        if let custom, fm.fileExists(atPath: custom) { return (URL(fileURLWithPath: custom), true) }
        var dirs = [folder]
        if let f = first?.deletingLastPathComponent(), f != folder { dirs.append(f) }
        for d in dirs {
            for n in posterNames {
                for e in posterExts {
                    let u = d.appendingPathComponent(n + "." + e)
                    if fm.fileExists(atPath: u.path) { return (u, true) }
                }
            }
        }
        if let first { return (first, false) }
        return nil
    }

    private static func build(id: String, folder: URL, first: URL?, custom: String?) async -> NSImage? {
        guard let src = source(folder: folder, first: first, custom: custom) else { return nil }
        let attrs = try? FileManager.default.attributesOfItem(atPath: src.url.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        let stamp = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let text = "\(id)|\(src.url.path)|\(size)|\(Int(stamp))"
        let key = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        let saved = coverFolder.appendingPathComponent(key + ".jpg")
        if let image = NSImage(contentsOf: saved) { return image }
        var base: NSImage?
        if src.isImage {
            base = NSImage(contentsOf: src.url)
        } else {
            let result = await VideoLibraryStore.shared.info(for: src.url)
            base = result.0.flatMap { NSImage(data: $0) }
        }
        guard let base, let cover = portrait(base) else { return nil }
        try? FileManager.default.createDirectory(at: coverFolder, withIntermediateDirectories: true)
        if let tiff = cover.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
           let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.82]) {
            try? jpeg.write(to: saved, options: .atomic)
        }
        return cover
    }

    /// A 2:3 poster-shaped picture; a wide frame is cropped to its middle.
    private static func portrait(_ image: NSImage) -> NSImage? {
        let target = NSSize(width: 240, height: 360)
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        let scale = max(target.width / image.size.width, target.height / image.size.height)
        let w = image.size.width * scale, h = image.size.height * scale
        let out = NSImage(size: target)
        out.lockFocus()
        image.draw(in: NSRect(x: (target.width - w) / 2, y: (target.height - h) / 2, width: w, height: h),
                   from: .zero, operation: .copy, fraction: 1)
        out.unlockFocus()
        return out
    }
}

struct VideoLibraryRow: View {
    let url: URL
    let meta: VideoMeta
    let onPlay: () -> Void
    let onQueue: () -> Void
    let onFavorite: () -> Void
    let onRate: (Int) -> Void
    let onToggleWatched: () -> Void
    let onRemove: (() -> Void)?
    @State private var image: NSImage?
    @State private var length = 0.0

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Rectangle().fill(Color.secondary.opacity(0.15))
                if let image { Image(nsImage: image).resizable().scaledToFill() }
                else { Image(systemName: "film").foregroundStyle(.secondary) }
            }
            .frame(width: 96, height: 54).clipped().cornerRadius(4)
            .overlay(alignment: .bottom) {
                if meta.position > 0, length > 0, !meta.watched {
                    GeometryReader { g in
                        Rectangle().fill(Color.accentColor).frame(width: g.size.width * min(1, meta.position / length), height: 3)
                            .frame(maxHeight: .infinity, alignment: .bottom)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(url.deletingPathExtension().lastPathComponent).lineLimit(1).truncationMode(.middle)
                    if meta.watched {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).help("Watched")
                    } else if meta.position > 5 {
                        Image(systemName: "circle.lefthalf.filled").foregroundStyle(.orange).help("Started, not finished")
                    } else {
                        Text("NEW").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.accentColor, in: Capsule()).help("Not watched yet")
                    }
                }
                HStack(spacing: 8) {
                    if length > 0 { Text(VideoQueue.clock(length)) }
                    if meta.position > 5, !meta.watched { Text("stopped at \(VideoQueue.clock(meta.position))") }
                    Text(url.deletingLastPathComponent().lastPathComponent).lineLimit(1)
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Menu {
                ForEach(0...5, id: \.self) { n in
                    Button((meta.rating == n ? "✓ " : "") + (n == 0 ? "No rating" : String(repeating: "★", count: n))) { onRate(n) }
                }
            } label: {
                Text(meta.rating > 0 ? String(repeating: "★", count: meta.rating) : "☆")
            }
            .menuStyle(.borderlessButton).fixedSize()
            Button(action: onFavorite) { Image(systemName: meta.favorite ? "heart.fill" : "heart").foregroundStyle(meta.favorite ? Color.red : Color.secondary) }
                .buttonStyle(.borderless).help("Favourite")
            Button(action: onQueue) { Image(systemName: "text.badge.plus") }.buttonStyle(.borderless).help("Add to the playlist")
            Button("Play", action: onPlay)
        }
        .contextMenu {
            Button(meta.watched ? "Mark as not watched" : "Mark as watched", action: onToggleWatched)
            if let onRemove { Button("Remove from the library", action: onRemove) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        .task(id: url.path) {
            let result = await VideoLibraryStore.shared.info(for: url)
            if let d = result.0 { image = NSImage(data: d) }
            length = result.1
        }
    }
}

/// The video player. It plays ordinary video files straight from the Mac (no encryption, no copy), and also
/// remembers your place, favourites, ratings and bookmarks.
struct VideoLibrarySheet: View {
    let onClose: () -> Void

    enum Sort: String, CaseIterable, Identifiable {
        case name = "Name", added = "Date added", length = "Length", played = "Last played", rating = "Rating"
        var id: String { rawValue }
    }

    @ObservedObject private var store = VideoLibraryStore.shared
    @State private var confirmClearLibrary = false
    @ObservedObject private var hooks = VideoHooks.shared
    @State private var query = ""
    @State private var sort: Sort = .name
    @State private var favoritesOnly = false
    @State private var show: Show = .all
    @State private var note: String?
    @State private var showPlaylists = false
    @State private var savedLists: [String: [String]] = [:]
    @AppStorage("videoLibraryView") private var viewMode = 0          // 0 list, 1 series wall
    @AppStorage("videoCoverSize") private var coverSize = 130.0
    @State private var openSeries: String?
    @ObservedObject private var covers = VideoCoverCache.shared

    enum Show: String, CaseIterable, Identifiable {
        case all = "All videos", unwatched = "Not watched yet", started = "Started", watched = "Watched"
        var id: String { rawValue }
    }

    private func play(_ list: [URL], start: Int) {
        let existing = list.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !existing.isEmpty else {
            note = "Those videos aren't there any more."
            return
        }
        let chosen = list.indices.contains(start) ? list[start] : existing[0]
        let begin = existing.firstIndex(of: chosen) ?? 0
        let odd = existing.filter { !["mp4", "mov", "m4v", "3gp"].contains($0.pathExtension.lowercased()) }
        note = odd.isEmpty || VLCBackend.available ? nil
            : "\(odd.count) of these (\(Set(odd.map { $0.pathExtension.lowercased() }).sorted().joined(separator: ", "))) need VLCKit to play. See the notes in build_app.sh."
        VideoQueue.shared.set(existing, start: begin)
        VideoQueueWindow.shared.show()
    }

    private func openFiles() {
        let panel = NSOpenPanel()
        panel.title = "Choose videos to add"
        panel.allowedContentTypes = VideoLibraryStore.openTypes
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        store.addFiles(panel.urls)
        play(panel.urls, start: 0)
    }

    private var playlistsPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Saved playlists").font(.headline)
            if savedLists.isEmpty {
                Text("No saved playlists yet. In Mizzle Video, line up some videos, then choose Playlists \u{25B8} Save this playlist\u{2026}.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(width: 320, alignment: .leading)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(savedLists.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, id: \.self) { name in
                            SavedPlaylistRow(name: name, paths: savedLists[name] ?? [],
                                             onPlay: {
                                                 showPlaylists = false
                                                 VideoQueue.shared.load(name)
                                                 VideoQueueWindow.shared.show()
                                             },
                                             onDelete: {
                                                 VideoQueue.shared.deleteSaved(name)
                                                 savedLists = VideoQueue.saved()
                                             })
                        }
                    }
                }
                .frame(width: 360, height: min(320, CGFloat(savedLists.count) * 32 + 10))
            }
        }
        .padding(16)
    }

    private func addFolderOnce() {
        let panel = NSOpenPanel()
        panel.title = "Choose a folder of videos to add"
        panel.prompt = "Add"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let n = store.addFolderOnce(url)
        note = n == 0 ? "No new videos were found in \"\(url.lastPathComponent)\"."
                      : "Added \(n) video\(n == 1 ? "" : "s") from \"\(url.lastPathComponent)\"."
    }

    private func addFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose a folder to watch for videos"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        store.addFolder(url)
    }

    private var visible: [URL] {
        var list = store.files
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        if !q.isEmpty { list = list.filter { $0.lastPathComponent.lowercased().contains(q) } }
        if favoritesOnly { list = list.filter { store.meta[$0.path]?.favorite == true } }
        func m(_ u: URL) -> VideoMeta { store.meta[u.path] ?? VideoMeta() }
        switch show {
        case .all: break
        case .unwatched: list = list.filter { !m($0).watched && m($0).position <= 5 }
        case .started: list = list.filter { !m($0).watched && m($0).position > 5 }
        case .watched: list = list.filter { m($0).watched }
        }
        switch sort {
        case .name: list.sort { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        case .added: list.sort { m($0).added > m($1).added }
        case .length: list.sort { m($0).duration > m($1).duration }
        case .played: list.sort { (m($0).lastPlayed ?? .distantPast) > (m($1).lastPlayed ?? .distantPast) }
        case .rating: list.sort {
            m($0).rating != m($1).rating ? m($0).rating > m($1).rating
                : $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        }
        return list
    }

    private var continueWatching: [URL] {
        store.files.filter { u in
            guard let m = store.meta[u.path] else { return false }
            return m.position > 5 && !m.watched
        }
        .sorted { (store.meta[$0.path]?.lastPlayed ?? .distantPast) > (store.meta[$1.path]?.lastPlayed ?? .distantPast) }
        .prefix(5).map { $0 }
    }

    private func libraryRow(_ url: URL, in list: [URL]) -> some View {
        VideoLibraryRow(
            url: url,
            meta: store.meta[url.path] ?? VideoMeta(),
            onPlay: { play(list, start: list.firstIndex(of: url) ?? 0) },
            onQueue: { VideoQueue.shared.add([url]); VideoQueueWindow.shared.show() },
            onFavorite: { store.update(url.path) { $0.favorite.toggle() }; store.saveMeta() },
            onRate: { n in store.update(url.path) { $0.rating = n }; store.saveMeta() },
            onToggleWatched: {
                store.update(url.path) { m in
                    if m.watched { m.watched = false } else { m.watched = true; m.position = 0 }
                }
                store.saveMeta()
            },
            onRemove: store.library.contains(url.path) ? { store.removeFile(url.path) } : nil)
    }

    // MARK: series wall

    private var seriesList: [VideoSeries] {
        var order: [String] = []
        var buckets: [String: [URL]] = [:]
        for u in visible {
            let id = VideoSeries.folder(for: u).path
            if buckets[id] == nil { order.append(id) }
            buckets[id, default: []].append(u)
        }
        return order.map { id in
            let urls = (buckets[id] ?? []).sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            let folder = URL(fileURLWithPath: id)
            return VideoSeries(id: id, name: folder.lastPathComponent, folder: folder, urls: urls)
        }
    }

    private func isNew(_ u: URL) -> Bool {
        let m = store.meta[u.path] ?? VideoMeta()
        return !m.watched && m.position <= 5
    }

    /// Where "Play" should begin: an episode you left half-way, else the first one not watched, else the first.
    private func resumeIndex(_ series: VideoSeries) -> Int {
        if let i = series.urls.firstIndex(where: { let m = store.meta[$0.path] ?? VideoMeta(); return !m.watched && m.position > 5 }) { return i }
        if let i = series.urls.firstIndex(where: { !(store.meta[$0.path]?.watched ?? false) }) { return i }
        return 0
    }

    private func chooseCover(for series: VideoSeries) {
        let panel = NSOpenPanel()
        panel.title = "Choose a picture for \(series.name)"
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        covers.setCover(series.id, to: url)
    }

    private func setWatched(_ series: VideoSeries, _ watched: Bool) {
        for u in series.urls {
            store.update(u.path) { m in
                m.watched = watched
                if watched { m.position = 0 }
            }
        }
        store.saveMeta()
    }

    private func seriesCover(_ series: VideoSeries) -> some View {
        _ = covers.version
        let image = covers.cover(for: series)
        return Color.clear
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
            .overlay {
                ZStack {
                    LinearGradient(colors: [Color.gray.opacity(0.35), Color.gray.opacity(0.12)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    if let image {
                        Image(nsImage: image).resizable().scaledToFill()
                    } else {
                        Image(systemName: "film").font(.system(size: 30)).foregroundStyle(.secondary)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
    }

    private func seriesTile(_ series: VideoSeries) -> some View {
        let newCount = series.urls.filter { isNew($0) }.count
        let allWatched = series.urls.allSatisfy { store.meta[$0.path]?.watched == true }
        return VStack(alignment: .leading, spacing: 4) {
            seriesCover(series)
                .overlay(alignment: .topTrailing) {
                    if newCount > 0 {
                        Text("\(newCount) new").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.accentColor, in: Capsule()).padding(6)
                    } else if allWatched {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            .background(Circle().fill(.white)).padding(6)
                    }
                }
            Text(series.name).font(.callout.weight(.medium)).lineLimit(2)
            Text(series.urls.count == 1 ? "1 video" : "\(series.urls.count) episodes")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(width: CGFloat(coverSize))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { play(series.urls, start: resumeIndex(series)) }
        .onTapGesture { openSeries = series.id }
        .help("\(series.name). Click to open, double-click to play.")
        .contextMenu {
            Button("Play") { play(series.urls, start: resumeIndex(series)) }
            Button("Play from the start") { play(series.urls, start: 0) }
            Button("Show episodes") { openSeries = series.id }
            Divider()
            Button("Choose a cover picture…") { chooseCover(for: series) }
            if covers.hasCustom(series.id) { Button("Use the automatic cover") { covers.setCover(series.id, to: nil) } }
            Divider()
            Button("Mark all as watched") { setWatched(series, true) }
            Button("Mark all as not watched") { setWatched(series, false) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([series.folder]) }
        }
    }

    private var wallArea: some View {
        VStack(spacing: 0) {
            if let id = openSeries, let series = seriesList.first(where: { $0.id == id }) {
                seriesDetail(series)
            } else {
                let list = seriesList
                HStack(spacing: 8) {
                    Text("\(list.count) series or folder\(list.count == 1 ? "" : "s")").font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: "square.grid.3x3").foregroundStyle(.secondary)
                    Slider(value: $coverSize, in: 90...240).frame(width: 140).help("Cover size")
                    Image(systemName: "square.grid.2x2").foregroundStyle(.secondary)
                    Button("Clear saved covers") { covers.clearSaved() }
                        .controlSize(.small)
                        .help("Covers are saved on this Mac, unencrypted, so the wall opens quickly. This deletes them; they are made again when needed. Pictures you chose yourself are kept.")
                }
                .padding(.horizontal, 6).padding(.vertical, 5)
                Divider()
                ScrollView {
                    if list.isEmpty {
                        Text(store.files.isEmpty ? "Add files, or watch a folder and its videos will appear here." : "Nothing matches.")
                            .foregroundStyle(.secondary).padding(30)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: CGFloat(coverSize), maximum: CGFloat(coverSize) + 20), spacing: 14)],
                                  alignment: .leading, spacing: 18) {
                            ForEach(list) { seriesTile($0) }
                        }
                        .padding(14)
                    }
                }
                Text("Videos in the same folder are shown together, and season folders are folded into their show. For artwork put a poster.jpg (or folder.jpg, cover.jpg) in the folder, or right-click a tile to choose a picture. Switch to the list for bookmarks and videos kept in the vault.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
            }
        }
    }

    private func seriesDetail(_ series: VideoSeries) -> some View {
        let parents = Dictionary(grouping: series.urls) { $0.deletingLastPathComponent().path }
        let keys = parents.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let newCount = series.urls.filter { isNew($0) }.count
        return VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 14) {
                Button { openSeries = nil } label: { Label("All", systemImage: "chevron.left") }.controlSize(.small)
                seriesCover(series).frame(width: 74)
                VStack(alignment: .leading, spacing: 4) {
                    Text(series.name).font(.title3.weight(.semibold)).lineLimit(2)
                    Text("\(series.urls.count) video\(series.urls.count == 1 ? "" : "s")" + (newCount > 0 ? " \u{00B7} \(newCount) not watched yet" : ""))
                        .font(.footnote).foregroundStyle(.secondary)
                    HStack {
                        Button { play(series.urls, start: resumeIndex(series)) } label: { Label("Play", systemImage: "play.fill") }
                        Button("Play from the start") { play(series.urls, start: 0) }
                        Button("Choose a cover picture…") { chooseCover(for: series) }
                    }
                    .controlSize(.small)
                    .padding(.top, 2)
                }
                Spacer()
            }
            .padding(.vertical, 8)
            Divider()
            List {
                ForEach(keys, id: \.self) { key in
                    let urls = parents[key] ?? []
                    Section(keys.count > 1 ? URL(fileURLWithPath: key).lastPathComponent : "Episodes") {
                        ForEach(urls, id: \.self) { libraryRow($0, in: series.urls) }
                    }
                }
            }
        }
    }

    private var bookmarks: [VideoNote] {
        _ = hooks.revision
        return hooks.notes().sorted { $0.created > $1.created }
    }

    private func playBookmark(_ note: VideoNote) {
        let url = URL(fileURLWithPath: note.path)
        guard FileManager.default.fileExists(atPath: url.path) else { self.note = "That video isn't there any more."; return }
        store.update(note.path) { $0.position = max(note.time, 6) ; $0.watched = false }
        play([url], start: 0)
        if note.time <= 5 { VideoQueue.shared.seek(to: note.time) }
    }

    var body: some View {
        HStack(spacing: 0) {
            libraryBody
            Divider()
            VideoPlaylistPanel()
                .frame(width: 320)
        }
    }

    /// The library itself (left side of the Videos window).
    @ViewBuilder
    private var libraryBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button("Mizzle Video Player") { VideoQueueWindow.shared.show() }
                    .buttonStyle(.borderedProminent)          // blue, like Close
                    .keyboardShortcut("1", modifiers: .command)
                    .help("Bring up the video window (\u{2318}1)")
                Spacer()
                Text("Select Video To Play").font(.headline)
                Spacer()
                Button("Add files…", action: openFiles)
                Button("Show playlists") { savedLists = VideoQueue.saved(); showPlaylists.toggle() }
                    .help("Your saved video playlists")
                    .popover(isPresented: $showPlaylists) { playlistsPopover }
                Button("Add folder…", action: addFolderOnce)
                    .help("Adds the videos that are in a folder now (including its sub-folders)")
                Button("Watch a folder…", action: addFolder)
                    .help("Adds a folder and keeps adding new videos that appear in it")
                Button("Close", action: onClose).keyboardShortcut(.defaultAction)
            }
            Text("Plays ordinary video files straight from your Mac. Nothing is copied or changed. Your place in each video, favourites, ratings, bookmarks and notes are remembered on this Mac.")
                .font(.footnote).foregroundStyle(.secondary)
            HStack {
                TextField("Search", text: $query).textFieldStyle(.roundedBorder)
                Picker("View", selection: $viewMode) {
                    Image(systemName: "list.bullet").tag(0)
                    Image(systemName: "square.grid.2x2").tag(1)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 80)
                .help("List, or a wall of series covers")
                Picker("Sort", selection: $sort) { ForEach(Sort.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.menu).frame(width: 170)
                Picker("Show", selection: $show) { ForEach(Show.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.menu).frame(width: 190)
                Toggle(isOn: $favoritesOnly) { Image(systemName: "heart") }.toggleStyle(.button).help("Only favourites")
            }
            if let note { Text(note).font(.footnote).foregroundStyle(.orange) }
            if viewMode == 1 {
                wallArea
            } else {
            List {
                if !continueWatching.isEmpty, query.isEmpty, !favoritesOnly, show == .all {
                    Section {
                        ForEach(continueWatching, id: \.self) { libraryRow($0, in: visible) }
                    } header: {
                        HStack {
                            Text("Continue watching")
                            Spacer()
                            Button("Clear") { store.clearContinueWatching() }
                                .buttonStyle(.borderless)
                                .help("Empties this list. Your favourites and ratings are kept.")
                        }
                    }
                }
                Section {
                    if visible.isEmpty {
                        Text(store.files.isEmpty ? "Add files, or watch a folder and its videos will appear here." : "Nothing matches.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(visible, id: \.self) { libraryRow($0, in: visible) }
                } header: {
                    HStack {
                        Text(favoritesOnly ? "Favourites" : "Library")
                        Spacer()
                        if !favoritesOnly && !store.files.isEmpty {
                            Button("Clear library\u{2026}") { confirmClearLibrary = true }
                                .buttonStyle(.borderless)
                                .help("Empties the library list. No video file is deleted.")
                        }
                    }
                }
                if !store.folders.isEmpty {
                    Section("Watched folders (rescanned when this opens)") {
                        ForEach(store.folders, id: \.self) { path in
                            HStack {
                                Image(systemName: "folder")
                                Text(path).lineLimit(1).truncationMode(.head)
                                Spacer()
                                Button("Stop watching") { store.removeFolder(path) }.buttonStyle(.borderless)
                            }
                        }
                    }
                }
                if !bookmarks.isEmpty {
                    Section("Bookmarks") {
                        ForEach(bookmarks) { b in
                            HStack {
                                Image(systemName: "bookmark")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(b.text.isEmpty ? "(no note)" : b.text).lineLimit(2)
                                    Text("\(b.name) · \(VideoQueue.clock(b.time))").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Play") { playBookmark(b) }
                                Button { hooks.saveNotes(hooks.notes().filter { $0.id != b.id }); hooks.revision += 1 } label: {
                                    Image(systemName: "trash")
                                }.buttonStyle(.borderless)
                            }
                        }
                    }
                }
            }
            }
        }
        .padding(16)
        .frame(minWidth: 800, maxWidth: .infinity, minHeight: 500, maxHeight: .infinity)
        .onAppear { store.rescan() }
        .confirmationDialog("Clear the library?", isPresented: $confirmClearLibrary) {
            Button("Clear library", role: .destructive) { store.clearLibrary() }
        } message: {
            Text("This empties the list and stops watching every folder. No video file is deleted from your Mac. Your places, favourites and ratings are kept, and come back if you add a video again.")
        }
    }
}

/// The video library ("Select Video To Play") in a window of its own, so it can be moved, resized and kept open.
final class VideoLibraryWindow: NSObject, NSWindowDelegate {
    static let shared = VideoLibraryWindow()
    private var window: NSWindow?

    var isOpen: Bool { window?.isVisible == true }

    /// Opens the library window, or brings it to the front if it is already open.
    func showLibrary() {
        if let window {
            NSApp.activate(ignoringOtherApps: true)
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            return
        }
        let h = NSHostingView(rootView: VideoLibrarySheet(onClose: { VideoLibraryWindow.shared.close() }))
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 640),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.title = "Videos"
        w.isReleasedWhenClosed = false
        w.contentMinSize = NSSize(width: 1120, height: 500)
        w.contentView = h
        w.delegate = self
        let name = "MizzleVideoLibraryWindow"
        if !w.setFrameUsingName(name) { w.center() }
        w.setFrameAutosaveName(name)
        if w.frame.width < 1120 || w.frame.height < 500 {
            let area = (w.screen ?? NSScreen.main)?.visibleFrame ?? w.frame
            let width = min(max(w.frame.width, 1120), area.width)
            let height = min(max(w.frame.height, 640), area.height)
            let x = min(max(w.frame.minX, area.minX), area.maxX - width)
            let y = min(max(w.frame.maxY - height, area.minY), area.maxY - height)
            w.setFrame(NSRect(x: x, y: y, width: width, height: height), display: false)
        }
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    func close() { window?.close() }

    func windowWillClose(_ notification: Notification) {
        window?.contentView = nil
        window = nil
    }
}
