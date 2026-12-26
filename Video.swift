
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
import MediaToolbox
import CoreAudio
import MediaPlayer
import UserNotifications
import IOKit.pwr_mgt

// MARK: - Video player (plain files): library, playlist, subtitles, bookmarks

/// SwiftUI's `@State`, by another name. From the macOS 27 SDK on, writing `@State` uses a macro whose plugin comes only
/// with Xcode, so it can't be built with the Command Line Tools alone. This name goes to the same `State` type directly.
typealias ViewState<Value> = SwiftUI.State<Value>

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

/// "name.ext" in this folder, or "name 2.ext", "name 3.ext" and so on if that is taken.
func freeName(in folder: URL, _ name: String, _ ext: String) -> URL {
    var url = folder.appendingPathComponent(name + "." + ext)
    var n = 2
    while (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil {
        url = folder.appendingPathComponent("\(name) \(n).\(ext)")
        n += 1
    }
    return url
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

    /// The saved file couldn't be read, so it mustn't be written over.
    private var unreadable = false
    private var told = false

    func notes() -> [VideoNote] {
        if let cache { return cache }
        let file = fileURL
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch {
            var info = stat()
            if lstat(file.path, &info) != 0, errno == ENOENT {               // no bookmarks yet
                unreadable = false
                cache = []
                return []
            }
            unreadable = true                                                // asked again next time
            tellOnce("Your bookmarks can\u{2019}t be read right now",
                     "Nothing has been changed. New bookmarks can\u{2019}t be saved until the file can be read again.\n\n\(error.localizedDescription)")
            return []
        }
        if let loaded = try? JSONDecoder().decode([VideoNote].self, from: data) {
            unreadable = false
            cache = loaded
            return loaded
        }
        // Damaged: put it aside under another name, so nothing in it is lost, and start a new list.
        let aside = freeName(in: file.deletingLastPathComponent(), "Bookmarks (damaged)", "json")
        do {
            try FileManager.default.moveItem(at: file, to: aside)
            unreadable = false
            cache = []
            tellOnce("Your bookmarks file was damaged",
                     "It has been kept as \u{201C}\(aside.lastPathComponent)\u{201D} in Library/Application Support/Mizzle Video, and a new list has been started.")
        } catch {
            unreadable = true
            tellOnce("Your bookmarks file is damaged",
                     "It has been left as it is. New bookmarks can\u{2019}t be saved.\n\n\(error.localizedDescription)")
        }
        return []
    }

    /// False if the list couldn't be saved; the bookmarks then stay as they were.
    @discardableResult
    func saveNotes(_ list: [VideoNote]) -> Bool {
        guard !unreadable else {
            tell("The bookmark change was not saved", "The bookmarks file can\u{2019}t be read, so it has been left alone.")
            return false
        }
        do {
            try JSONEncoder().encode(list).write(to: fileURL, options: .atomic)
            cache = list
            return true
        } catch {
            tell("The bookmark change was not saved", error.localizedDescription)
            return false
        }
    }

    private func tellOnce(_ title: String, _ text: String) {
        guard !told else { return }
        told = true
        tell(title, text)
    }

    /// Shown a moment later: bookmarks are read while a window is being drawn, which is no time for an alert.
    private func tell(_ title: String, _ text: String) {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = title
            alert.informativeText = text
            alert.runModal()
        }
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

    @Published var meta: [String: VideoMeta] = [:] { didSet { metaRevision &+= 1 } }
    @Published var folders: [String] = []
    @Published var library: [String] = []
    @Published var files: [URL] = [] { didSet { filesRevision &+= 1 } }
    /// True while folders are being looked through for videos (in the background).
    @Published private(set) var scanning = false
    // Go up by one whenever `meta` or `files` change, so the library can keep its sorted lists until they do.
    private(set) var metaRevision = 0
    private(set) var filesRevision = 0
    private var scanGeneration = 0
    private var thumbData: [String: Data] = [:]
    private var noThumb = Set<String>()       // videos a picture couldn't be made from (asked again next launch)

    /// Small pictures for the list, saved so they don't have to be made again every time the app opens.
    static var thumbFolder: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("Mizzle Video Thumbnails", isDirectory: true)
    }

    /// The saved picture's name: changes if the video file changes.
    static func thumbKey(for url: URL) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        let stamp = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let text = "\(url.path)|\(size)|\(Int(stamp))"
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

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

    fileprivate func saveLists() {
        UserDefaults.standard.set(folders, forKey: "videoWatchedFolders")
        UserDefaults.standard.set(library, forKey: "videoLibraryFiles")
    }

    /// Looks through the watched folders and the added files again. This runs in the background, so a big
    /// folder doesn't freeze the window; the library updates when it's done.
    func rescan() {
        scanGeneration += 1
        let generation = scanGeneration
        let folders = self.folders
        let library = self.library
        let known = Set(meta.keys)
        scanning = true
        DispatchQueue.global(qos: .userInitiated).async {
            let fm = FileManager.default
            var found: [URL] = []
            for folder in folders {
                guard let walker = fm.enumerator(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil,
                                                 options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
                var seen = 0
                for case let url as URL in walker {
                    seen += 1
                    if seen > 500_000 { break }     // a safety limit; before, big folders were cut off at 5,000 files
                    if VideoLibraryStore.extensions.contains(url.pathExtension.lowercased()) { found.append(url) }
                }
            }
            for p in library where fm.fileExists(atPath: p) { found.append(URL(fileURLWithPath: p)) }
            var unique = Set<String>()
            let files = found.filter { unique.insert($0.path).inserted }
            var fresh: [String: VideoMeta] = [:]
            for u in files where !known.contains(u.path) {
                var m = VideoMeta()
                m.added = (try? u.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
                fresh[u.path] = m
            }
            DispatchQueue.main.async {
                let store = VideoLibraryStore.shared
                guard generation == store.scanGeneration else { return }    // a newer look is on its way
                store.files = files
                if !fresh.isEmpty {
                    var all = store.meta
                    for (path, m) in fresh where all[path] == nil { all[path] = m }
                    store.meta = all
                }
                store.scanning = false
            }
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
    /// Unlike a watched folder, videos that appear in it later are not added. The folder is looked through in
    /// the background; `done` gets how many new videos were added.
    func addFolderOnce(_ url: URL, done: @escaping (Int) -> Void = { _ in }) {
        scanning = true
        DispatchQueue.global(qos: .userInitiated).async {
            var paths: [String] = []
            if let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil,
                                                           options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
                var seen = 0
                for case let file as URL in walker {
                    seen += 1
                    if seen > 500_000 { break }
                    if VideoLibraryStore.extensions.contains(file.pathExtension.lowercased()) { paths.append(file.path) }
                }
            }
            DispatchQueue.main.async {
                let store = VideoLibraryStore.shared
                var known = Set(store.library)
                var list = store.library
                var added = 0
                for p in paths where known.insert(p).inserted {
                    list.append(p)
                    added += 1
                }
                store.library = list
                store.saveLists()
                store.rescan()
                done(added)
            }
        }
    }

    /// Videos and folders dropped on a window: files are added, folders are added with everything in them.
    /// `done` gets a short message saying what happened.
    func addDropped(_ urls: [URL], done: @escaping (String) -> Void) {
        let fm = FileManager.default
        var files: [URL] = []
        var folders: [URL] = []
        for u in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: u.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue { folders.append(u) }
            else if Self.extensions.contains(u.pathExtension.lowercased()) { files.append(u) }
        }
        if files.isEmpty && folders.isEmpty { done("There were no videos in what was dropped."); return }
        if !files.isEmpty { addFiles(files) }
        if folders.isEmpty { done("Added \(files.count) video\(files.count == 1 ? "" : "s")."); return }
        var total = files.count
        var left = folders.count
        for f in folders {
            addFolderOnce(f) { n in
                total += n
                left -= 1
                if left == 0 { done(total == 0 ? "No new videos were found." : "Added \(total) video\(total == 1 ? "" : "s").") }
            }
        }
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
    /// The pictures are also saved in Library/Caches/Mizzle Video Thumbnails, so they are only made once.
    @MainActor
    func info(for url: URL) async -> (Data?, Double) {
        let known = meta[url.path]?.duration ?? 0
        if known > 0, let cached = thumbData[url.path] { return (cached, known) }
        if known > 0, noThumb.contains(url.path) { return (nil, known) }
        let result = await Task.detached(priority: .utility) { () -> (Data?, Double) in
            let fm = FileManager.default
            let folder = VideoLibraryStore.thumbFolder
            let key = VideoLibraryStore.thumbKey(for: url)
            let saved = folder.appendingPathComponent(key + ".jpg")
            let none = folder.appendingPathComponent(key + ".none")
            // Already made before: no need to open the video at all.
            if known > 0 {
                if let data = try? Data(contentsOf: saved), !data.isEmpty { return (data, known) }
                if fm.fileExists(atPath: none.path) { return (nil, known) }
            }
            let asset = AVURLAsset(url: url)
            let loaded = try? await asset.load(.duration)
            let seconds = loaded.map { CMTimeGetSeconds($0) } ?? 0
            let duration = seconds.isFinite && seconds > 0 ? seconds : known
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 320, height: 180)
            let at = CMTime(seconds: duration > 10 ? min(duration * 0.1, 60) : 1, preferredTimescale: 600)
            var data: Data?
            if let cg = try? generator.copyCGImage(at: at, actualTime: nil) {
                data = NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: 0.7])
            }
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            if let data { try? data.write(to: saved, options: .atomic) } else { try? Data().write(to: none) }
            return (data, duration)
        }.value
        if let data = result.0 { thumbData[url.path] = data } else { noThumb.insert(url.path) }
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
    /// Volume boost in percent (100 = normal). VLC goes up to 200%.
    var boostPercent = 100 { didSet { if !muted { applyVolume(level) } } }
    /// Even out loud and quiet parts (VLC's volume normaliser). Used from the next video that opens.
    static var levelling = false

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

    private func applyVolume(_ v: Int) { player.audio?.volume = Int32(min(200, v * boostPercent / 100)) }
    func load(_ url: URL) {
        let media: VLCMedia? = VLCMedia(url: url)
        if VLCBackend.levelling { media?.addOption(":audio-filter=normvol") }
        player.media = media
    }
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

    /// What VLC knows about the playing file's tracks (for File info).
    var trackInfo: [VLCTrackInfo] {
        guard let list = player.media?.tracksInformation as? [[AnyHashable: Any]] else { return [] }
        func number(_ d: [AnyHashable: Any], _ key: String) -> Int { (d[key] as? NSNumber)?.intValue ?? 0 }
        return list.compactMap { d in
            let type = d[VLCMediaTracksInformationType] as? String
            var t: VLCTrackInfo
            if type == VLCMediaTracksInformationTypeVideo { t = VLCTrackInfo(kind: .video) }
            else if type == VLCMediaTracksInformationTypeAudio { t = VLCTrackInfo(kind: .audio) }
            else if type == VLCMediaTracksInformationTypeText { t = VLCTrackInfo(kind: .text) }
            else { return nil }
            // VLC keeps the four letters with the first one in the lowest byte
            let code = (d[VLCMediaTracksInformationCodec] as? NSNumber)?.uint32Value ?? 0
            if code != 0 { t.codec = String(decoding: [UInt8(code & 255), UInt8(code >> 8 & 255), UInt8(code >> 16 & 255), UInt8(code >> 24 & 255)], as: UTF8.self) }
            t.width = number(d, VLCMediaTracksInformationVideoWidth)
            t.height = number(d, VLCMediaTracksInformationVideoHeight)
            let per = number(d, VLCMediaTracksInformationFrameRateDenominator)
            if per > 0 { t.fps = Double(number(d, VLCMediaTracksInformationFrameRate)) / Double(per) }
            t.channels = number(d, VLCMediaTracksInformationAudioChannelsNumber)
            t.rate = number(d, VLCMediaTracksInformationAudioRate)
            t.language = d[VLCMediaTracksInformationLanguage] as? String ?? ""
            return t
        }
    }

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
    var trackInfo: [VLCTrackInfo] { [] }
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

/// The video picture while the fast engine plays (black while a file is being opened).
struct FastHostView: NSViewRepresentable {
    let view: NSView?
    func makeNSView(context: Context) -> NSView {
        if let view { return view }
        let blank = NSView(frame: .zero)
        blank.wantsLayer = true
        blank.layer?.backgroundColor = NSColor.black.cgColor
        return blank
    }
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
    @Published var currentTime = 0.0 { didSet { if autoSkipIntro { checkIntroAutoSkip() } } }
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
    /// The row of tools under the player (Speed to Bookmarks) is showing. Remembered.
    @Published var showTools: Bool = UserDefaults.standard.object(forKey: "videoShowTools") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(showTools, forKey: "videoShowTools")
            if !showTools { say(Self.toolsHiddenMessage) }
        }
    }
    static let toolsHiddenMessage = "Tools hidden. Press T to show them"      // shown at the top left; other messages are centred
    @Published var miniMode = false        // the player is shrunk to a small floating window
    @Published var fullScreen = false      // the video fills the display. See FullScreen.swift
    @Published var controlsVisible = true  // in full screen they fade away
    /// Whether they do that by themselves. If not, they stay until the Hide button or H.
    @Published var autoHideControls: Bool = UserDefaults.standard.object(forKey: "videoAutoHideControls") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoHideControls, forKey: "videoAutoHideControls") }
    }
    @Published var resumedAt: Double?
    @Published var isPlaying = false
    @Published var message: String?
    @Published var problem: String?
    @Published var usingVLC = false
    /// The fast engine has this video (or is opening it). See FastPlayer.swift.
    @Published private(set) var usingFast = false
    @Published private(set) var fastView: NSView?
    @Published var fastEngine: Bool = UserDefaults.standard.object(forKey: "videoFastEngine") as? Bool ?? true {
        didSet { UserDefaults.standard.set(fastEngine, forKey: "videoFastEngine"); fastEngineChanged() }
    }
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
    @Published var audioDelay = 0.0 { didSet { if usingVLC { vlc.setAudioDelay(audioDelay) } else { fast?.setAudioDelay(audioDelay) } } }
    @Published var chapters: [VideoChapter] = []
    private var vlcDelaysApplied = false
    // Auto-play next: after a video ends, the next one starts after a short countdown.
    @Published var autoPlayNext: Bool = UserDefaults.standard.object(forKey: "videoAutoNext") as? Bool ?? true { didSet { UserDefaults.standard.set(autoPlayNext, forKey: "videoAutoNext"); if !autoPlayNext { cancelCountdown() } } }
    @Published var nextCountdown: Int?
    @Published var nextName = ""
    // Sound: volume boost (percent) and evening out loud and quiet parts. Both are remembered.
    @Published var boost: Int = UserDefaults.standard.object(forKey: "videoBoost") as? Int ?? 100 {
        didSet { UserDefaults.standard.set(boost, forKey: "videoBoost"); applySound(); say(boost == 100 ? "Volume boost off" : "Volume boost \(boost)%") }
    }
    @Published var levelling: Bool = UserDefaults.standard.bool(forKey: "videoLevelling") {
        didSet {
            UserDefaults.standard.set(levelling, forKey: "videoLevelling")
            applySound()
            say(levelling ? (usingVLC ? "Evening out the sound from the next video" : "Evening out the sound") : "Sound as recorded")
        }
    }
    // Intros: each show can remember where its intro starts and ends, so it can be skipped.
    @Published var autoSkipIntro: Bool = UserDefaults.standard.bool(forKey: "videoAutoSkipIntro") {
        didSet { UserDefaults.standard.set(autoSkipIntro, forKey: "videoAutoSkipIntro") }
    }
    @Published private(set) var introRevision = 0
    private var skippedIntroFor: String?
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
        if usingFast {
            pausePlayback()
            fast?.step(direction)
            fastChanged()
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
        if usingFast {
            // colour changes need AVPlayer's picture filters; the rest the fast engine does itself
            if coloursAreNeutral { fast?.setPicture(fastPicture) } else { switchToStandard() }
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

    // MARK: sound

    /// Passes the sound settings to whichever engine is playing.
    func applySound() {
        VideoAudioBoost.gain = Float(boost) / 100
        VideoAudioBoost.level = levelling
        VLCBackend.levelling = levelling
        vlc.boostPercent = boost
        fast?.setVolume(player.volume * Float(boost) / 100, muted: player.isMuted)
    }

    /// The file that is open now, playing or paused.
    var playingPath: String? { current?.path }

    // MARK: intros

    private static let introsKey = "videoIntros"

    /// The show the playing video belongs to (its series folder), or nil when nothing is playing.
    var currentShow: String? { current.map { VideoSeries.folder(for: $0).path } }

    /// Where this show's intro starts and ends, if it has been set.
    var currentIntro: (start: Double, end: Double)? {
        _ = introRevision
        guard let show = currentShow,
              let pair = UserDefaults.standard.dictionary(forKey: Self.introsKey)?[show] as? [Double],
              pair.count == 2, pair[1] > pair[0] else { return nil }
        return (pair[0], pair[1])
    }

    /// True while the picture is inside this show's intro (and not in its last half second).
    var inIntro: Bool {
        guard let intro = currentIntro else { return false }
        return currentTime >= intro.start && currentTime < intro.end - 0.5
    }

    private func saveIntro(_ start: Double, _ end: Double) {
        guard let show = currentShow else { return }
        var all = UserDefaults.standard.dictionary(forKey: Self.introsKey) ?? [:]
        all[show] = [start, end]
        UserDefaults.standard.set(all, forKey: Self.introsKey)
        introRevision += 1
    }

    func setIntroStart() {
        let end = currentIntro.map { $0.end > currentTime ? $0.end : currentTime + 60 } ?? currentTime + 60
        saveIntro(currentTime, end)
        say("Intro starts at \(Self.clock(currentTime)). Now play to its end and choose Intro ends here.")
    }

    func setIntroEnd() {
        let start = currentIntro.map { $0.start < currentTime ? $0.start : 0 } ?? 0
        saveIntro(start, currentTime)
        say("Intro saved for this show: \(Self.clock(start)) to \(Self.clock(currentTime))")
    }

    func clearIntro() {
        guard let show = currentShow else { return }
        var all = UserDefaults.standard.dictionary(forKey: Self.introsKey) ?? [:]
        all[show] = nil
        UserDefaults.standard.set(all, forKey: Self.introsKey)
        introRevision += 1
        say("Intro forgotten for this show")
    }

    func skipIntro() {
        guard let intro = currentIntro, inIntro else { return }
        seek(to: intro.end)
        say("Skipped the intro")
    }

    /// With "Skip intros automatically" on, jumps past the intro once per video.
    private func checkIntroAutoSkip() {
        guard inIntro, let path = current?.path, skippedIntroFor != path else { return }
        skippedIntroFor = path
        skipIntro()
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
    /// Where the seek bar is being dragged to; nil when it isn't.
    @Published private(set) var scrubTime: Double?
    private lazy var seeker = ScrubSeeker(player: player)
    private var scrubRun = 0
    private var resumeAfterScrub = false
    private var lastVLCScrub = 0.0
    /// Where a seek still on its way will land, so quick presses of the arrow keys add up; nil when none is.
    private var pendingSeek: Double?
    private var seekRun = 0
    private var fast: FastVideo?
    private var fastRun = 0                         // goes up when the fast engine is left, so a file still opening is dropped
    private var fastStart = 0.0                     // while opening: where to start, and whether to play
    private var fastPlay = true
    private var fastTimer: Timer?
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
    private var legibleChoices: [AVMediaSelectionOption] = []      // what legibleOptions names, in the same order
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
            guard let self, !self.usingVLC, !self.usingFast else { return }
            self.tick(t.seconds)
        }
        player.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self, !self.usingVLC, !self.usingFast else { return }
                self.statusChanged(status)
            }
            .store(in: &cancellables)
        SoundOutputs.shared.$airPlayOn
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.airPlayChanged() }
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
        guard scrubTime == nil else { return }      // held still while the seek bar is dragged; not a real pause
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
        guard t.isFinite, scrubTime == nil, pendingSeek == nil else { return }
        if abs(t - currentTime) >= 0.5 { currentTime = t }
        if !usingVLC, !usingFast, let d = player.currentItem?.duration.seconds, d.isFinite, d > 0, abs(d - duration) > 0.5 { duration = d }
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

    /// Files and folders dropped on the player. Folders are looked through (in the background) for videos,
    /// in natural order. With nothing playing they start at once; otherwise they join the end of the playlist.
    func addDropped(_ urls: [URL]) {
        DispatchQueue.global(qos: .userInitiated).async {
            let fm = FileManager.default
            var found: [URL] = []
            for u in urls {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: u.path, isDirectory: &isDir) else { continue }
                if isDir.boolValue {
                    var inFolder: [URL] = []
                    if let walker = fm.enumerator(at: u, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
                        for case let f as URL in walker where VideoLibraryStore.extensions.contains(f.pathExtension.lowercased()) {
                            inFolder.append(f)
                            if inFolder.count >= 20_000 { break }
                        }
                    }
                    found += inFolder.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
                } else if VideoLibraryStore.extensions.contains(u.pathExtension.lowercased()) {
                    found.append(u)
                }
            }
            DispatchQueue.main.async {
                let q = VideoQueue.shared
                guard !found.isEmpty else { q.say("There were no videos in what was dropped"); return }
                if q.items.isEmpty {
                    q.set(found)
                } else {
                    q.add(found)
                    q.say("Added \(found.count) to the playlist")
                }
            }
        }
    }

    func add(_ urls: [URL]) {
        let fresh = urls.filter { !items.contains($0) }
        items.append(contentsOf: fresh)
        if player.currentItem == nil, !usingVLC, !usingFast, !fresh.isEmpty { play(items.count - fresh.count) }
    }

    func play(_ i: Int, resume: Bool = true) {
        guard items.indices.contains(i) else { return }
        cancelScrub()
        cancelCountdown()
        skippedIntroFor = nil
        applySound()
        rotation = 0
        flipH = false
        flipV = false
        zoom = 1; panX = 0; panY = 0
        subtitleDelay = 0; audioDelay = 0
        chapters = []
        savePosition()
        endFast()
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
        loopA = nil
        loopB = nil
        subtitle = ""
        resumedAt = nil
        lastSave = 0
        currentTime = 0
        duration = 0
        loadSidecarSubtitles(for: url)
        var start = 0.0
        if resume, let m = VideoLibraryStore.shared.meta[url.path], m.position > 5,
           m.duration == 0 || m.position < m.duration * 0.95 {
            start = m.position
            resumedAt = m.position
        }
        if fastWanted(url) { beginFast(url, at: start, play: true) } else { beginStandard(url, at: start, play: true) }
        VideoLibraryStore.shared.update(url.path) { $0.lastPlayed = Date() }
        updateNowPlaying()
    }

    /// Plays a file with AVPlayer.
    private func beginStandard(_ url: URL, at start: Double, play: Bool) {
        let item = AVPlayerItem(url: url)
        VideoAudioBoost.attach(to: item)       // volume boost and evening out the sound
        player.replaceCurrentItem(with: item)
        applyPicture()
        prepareTracks(item)
        applyTextStyle()
        if start > 0 {
            player.seek(to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        if play { player.play() }
    }

    // MARK: the fast engine (FastPlayer.swift)

    var coloursAreNeutral: Bool { brightness == 0 && contrast == 1 && saturation == 1 && gamma == 1 && hue == 0 }

    private var fastPicture: FastPicture {
        FastPicture(rotation: rotation, flipH: flipH, flipV: flipV, zoom: zoom, panX: panX, panY: panY, shape: aspectMode)
    }

    /// Over AirPlay the sound is heard about two seconds late. AVPlayer holds the picture back to match, so it plays these.
    private func fastWanted(_ url: URL) -> Bool { fastEngine && !SoundOutputs.shared.airPlayOn && coloursAreNeutral && FastVideoPlayer.suits(url) }

    private func beginFast(_ url: URL, at start: Double, play: Bool, audio: Int? = nil) {
        endFast()
        usingFast = true                                    // first, so AVPlayer letting go isn't taken for a pause
        player.pause()
        player.replaceCurrentItem(with: nil)
        clearTracks()
        fastStart = start
        fastPlay = play
        setPlayingState(play)
        let run = fastRun
        Task { @MainActor [weak self] in
            let result = await FastVideoPlayer.open(url, audio: audio)
            guard let self, self.fastRun == run, self.usingFast, self.current == url else { result?.close(); return }
            guard let opened = result else {
                // not a file for it (built-in subtitles, a turned phone video, an unusual format…)
                let at = self.fastStart, go = self.fastPlay
                self.endFast()
                self.beginStandard(url, at: at, play: go)
                return
            }
            self.fast = opened
            self.fastView = opened.view
            self.duration = opened.length
            self.audioOptions = opened.audioNames
            self.selectedAudio = opened.audioIndex
            opened.onEnd = { [weak self] in
                guard let self, self.usingFast else { return }
                self.setPlayingState(false)
                self.lastSave = self.position            // or the next tick would save the end as the place to resume
                self.advance(auto: true)
            }
            opened.onFail = { [weak self] in self?.switchToStandard() }
            opened.setRate(Float(self.speed))
            opened.setVolume(self.player.volume * Float(self.boost) / 100, muted: self.player.isMuted)
            if self.audioDelay != 0 { opened.setAudioDelay(self.audioDelay) }
            opened.setPicture(self.fastPicture)
            opened.start(at: self.fastStart, play: self.fastPlay)
            self.loadChapters(AVURLAsset(url: url)) { [weak self] in self?.fastRun == run }
            self.startFastTimer()
            self.fastChanged()
        }
    }

    private func startFastTimer() {
        fastTimer?.invalidate()
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.fastChanged() }
        RunLoop.main.add(t, forMode: .common)               // also while a menu is open
        fastTimer = t
    }

    /// Brings the window up to date with the fast engine.
    private func fastChanged() {
        guard usingFast, let fast else { return }
        setPlayingState(fast.isPlaying)
        tick(fast.time)
    }

    private func endFast() {
        guard usingFast else { return }
        fastRun += 1
        fastTimer?.invalidate()
        fastTimer = nil
        fast?.close()
        fast = nil
        fastView = nil
        usingFast = false
    }

    /// The same video, from the same moment, with AVPlayer.
    private func switchToStandard() {
        guard usingFast, let url = current else { return }
        let at = position, go = fast?.isPlaying ?? fastPlay
        scrubTime = nil
        endFast()
        beginStandard(url, at: at, play: go)
    }

    /// The Mac's sound moved to or from AirPlay. Coming back, the fast engine starts again with the next video.
    private func airPlayChanged() {
        if usingFast, SoundOutputs.shared.airPlayOn { switchToStandard() }
    }

    private func fastEngineChanged() {
        guard let url = current, !usingVLC else { return }
        if usingFast, !fastEngine {
            switchToStandard()
        } else if !usingFast, fastWanted(url), player.currentItem != nil {
            let at = position, go = player.timeControlStatus != .paused
            cancelScrub()
            beginFast(url, at: at, play: go)
        }
    }

    func startOver() {
        resumedAt = nil
        seek(to: 0)
    }

    /// Where playback is, in seconds, whichever engine is playing.
    var position: Double {
        if usingFast { return fast?.time ?? fastStart }
        return usingVLC ? vlc.time : (player.currentTime().seconds.isFinite ? player.currentTime().seconds : 0)
    }

    func resumePlayback() {
        if usingFast { playFast() } else if usingVLC { vlc.play() } else { startNow() }
    }

    private func playFast() {
        if let fast {
            if fast.isAtEnd { cancelCountdown() }           // it starts again from the beginning
            fast.play()
        } else {
            fastPlay = true
        }
        setPlayingState(true)
        updateNowPlaying()
    }

    private func pauseFast() {
        if let fast { fast.pause() } else { fastPlay = false }
        setPlayingState(false)
        updateNowPlaying()
    }

    /// Starts straight away instead of waiting for AVPlayer to buffer ahead (the files are on this Mac), and from the
    /// beginning when the video had finished. Adapted from FFWD's `AVPlayerPlayback.play(rate:)`, © 2026 Mstormer, GPL v3 or later.
    private func startNow() {
        guard let item = player.currentItem, item.status == .readyToPlay else { player.play(); return }
        if pendingSeek == nil, item.duration.isNumeric, item.currentTime() >= item.duration - CMTime(value: 1, timescale: 10) {
            cancelCountdown()
            seek(to: 0)
        }
        player.playImmediately(atRate: Float(speed))
    }

    func pausePlayback() {
        resumeAfterScrub = false
        if usingFast { pauseFast() } else if usingVLC { vlc.pause() } else { player.pause() }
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
        cancelScrub()
        cancelCountdown()
        savePosition()
        endFast()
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
        guard let url = current, player.currentItem != nil || usingVLC || usingFast else { return }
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
        if usingFast {
            if fast?.isPlaying ?? fastPlay { pauseFast() } else { playFast() }
        } else if usingVLC {
            if vlc.isPlaying { vlc.pause() } else { vlc.play() }
        } else if scrubTime != nil {
            resumeAfterScrub.toggle()          // takes effect when the seek bar is let go
        } else if player.timeControlStatus == .paused {
            startNow()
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
        if usingFast {
            if let fast { fast.seek(to: seconds) } else { fastStart = max(0, seconds) }
            if scrubTime == nil { currentTime = position }
            updateNowPlaying()
            return
        }
        let target = max(0, seconds)
        seekRun += 1
        let run = seekRun
        pendingSeek = target
        seeker.seekExactly(to: target) { [weak self] in
            guard let self, self.seekRun == run else { return }
            self.pendingSeek = nil
            self.tick(self.position)          // also when paused: the subtitle for this moment
            self.updateNowPlaying()
        }
        if scrubTime == nil { currentTime = target }          // the seek bar moves at once
    }

    // Dragging the seek bar: the video is held still and shows the nearest picture it can get quickly, then goes to
    // the exact moment when you let go. VLC videos keep playing and are moved about eight times a second at most.

    func beginScrub() {
        if usingVLC {
            scrubTime = position
            lastVLCScrub = 0
            return
        }
        if usingFast {
            scrubTime = position
            return
        }
        guard player.currentItem != nil else { return }
        scrubRun += 1
        if scrubTime == nil {                       // otherwise the last drag is still landing: keep what it remembered
            resumeAfterScrub = player.timeControlStatus != .paused
            scrubTime = position
            player.pause()
        }
    }

    func scrub(to seconds: Double) {
        guard scrubTime != nil else { seek(to: seconds); return }
        scrubTime = seconds
        if usingVLC {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastVLCScrub >= 0.12 { lastVLCScrub = now; vlc.seek(seconds) }
            return
        }
        if usingFast {
            if let fast { fast.scrub(to: seconds) } else { fastStart = max(0, seconds) }
            return
        }
        seeker.scrub(to: seconds)
    }

    func endScrub() {
        guard let wanted = scrubTime else { return }
        if usingVLC {
            scrubTime = nil
            seek(to: wanted)
            return
        }
        if usingFast {
            scrubTime = nil
            fast?.endScrub()
            currentTime = position
            updateNowPlaying()
            return
        }
        scrubRun += 1
        let run = scrubRun
        // Let go at the very end while playing: leave a moment to play, so the video ends as usual.
        let target = resumeAfterScrub && duration > 1 ? min(wanted, duration - 0.2) : wanted
        seeker.seekExactly(to: target) { [weak self] in
            guard let self, self.scrubRun == run, self.scrubTime != nil else { return }
            self.scrubTime = nil
            self.currentTime = target
            if self.resumeAfterScrub {
                self.resumeAfterScrub = false
                self.startNow()
            } else {
                self.statusChanged(self.player.timeControlStatus)
            }
            self.tick(self.position)
            self.updateNowPlaying()
        }
    }

    private func cancelScrub() {
        scrubRun += 1
        scrubTime = nil
        resumeAfterScrub = false
        seekRun += 1
        pendingSeek = nil
        seeker.reset()
    }

    func skip(_ seconds: Double) {
        let target = max(0, (pendingSeek ?? position) + seconds)
        seek(to: duration > 0 ? min(target, duration) : target)
    }

    func changeVolume(_ delta: Float) {
        if usingVLC {
            vlc.setVolume(vlc.volume + Int(delta * 100))
            say("Volume \(vlc.volume)%")
            return
        }
        player.volume = min(1, max(0, player.volume + delta))
        applySound()
        say("Volume \(Int(player.volume * 100))%")
    }

    func toggleMute() {
        if usingVLC {
            vlc.setMuted(!vlc.muted)
            say(vlc.muted ? "Muted" : "Sound on")
            return
        }
        player.isMuted.toggle()
        applySound()
        say(player.isMuted ? "Muted" : "Sound on")
    }

    func setSpeed(_ value: Double) {
        speed = value
        player.defaultRate = Float(value)
        if usingFast { fast?.setRate(Float(value)); updateNowPlaying() }
        else if usingVLC { vlc.rate = Float(value) }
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

    /// Forget the sound and subtitle tracks of the video before.
    private func clearTracks() {
        itemCancellables.removeAll()
        audioOptions = []
        legibleOptions = []
        audioGroup = nil
        legibleGroup = nil
        legibleChoices = []
        selectedAudio = 0
        selectedLegible = -1
    }

    private func loadChapters(_ asset: AVAsset, still: @escaping () -> Bool) {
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
            if still() { self.chapters = list }
        }
    }

    private func prepareTracks(_ item: AVPlayerItem) {
        clearTracks()
        item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] status in
                guard status == .readyToPlay, let self, let item else { return }
                let asset = item.asset
                Task { @MainActor in
                    if let g = try? await asset.loadMediaSelectionGroup(for: .audible), self.player.currentItem === item {
                        self.audioGroup = g
                        self.audioOptions = g.options.map { $0.displayName }
                        if let sel = item.currentMediaSelection.selectedMediaOption(in: g), let i = g.options.firstIndex(of: sel) {
                            self.selectedAudio = i
                        }
                    }
                    if let g = try? await asset.loadMediaSelectionGroup(for: .legible), self.player.currentItem === item {
                        self.legibleGroup = g
                        // macOS adds a "Forced" copy of each subtitle track that usually shows nothing: leave those out,
                        // unless there is nothing else. (Found in FFWD, © 2026 Mstormer, GPL v3 or later.)
                        let full = g.options.filter { !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) }
                        self.legibleChoices = full.isEmpty ? g.options : full
                        self.legibleOptions = self.legibleChoices.map { $0.displayName }
                    }
                }
                self.loadChapters(asset) { [weak self] in self?.player.currentItem === item }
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
        if usingFast {
            // the engine takes its sound track when it opens a file: open it again from here
            guard let url = current, let fast, audioOptions.indices.contains(i), i != selectedAudio else { return }
            let at = position, go = fast.isPlaying
            beginFast(url, at: at, play: go, audio: i)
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
        if legibleChoices.indices.contains(i) {
            player.currentItem?.select(legibleChoices[i], in: g)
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
        guard let url = current, let asset = player.currentItem?.asset ?? (usingFast ? AVURLAsset(url: url) : nil) else { completion(nil, ""); return }
        // the fast engine names the start of the frame on screen: a hair later is safely inside it
        let time = usingFast ? CMTime(seconds: position + 0.002, preferredTimescale: 90000) : player.currentTime()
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
                // two pictures from the same second both stay
                let file = freeName(in: folder, (name as NSString).deletingPathExtension, "png")
                try data.write(to: file, options: .atomic)
                self.say("Saved \(file.lastPathComponent)")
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
        guard hooks.saveNotes(hooks.notes() + [note]) else { return }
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
    var bare = false            // no controls of its own: in full screen the player's are over the video
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .floating
        view.allowsPictureInPicturePlayback = true
        view.showsFullScreenToggleButton = false      // the player window goes full screen itself
        return view
    }
    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        nsView.videoGravity = fill ? .resizeAspectFill : .resizeAspect
        let style: AVPlayerViewControlsStyle = bare ? .none : .floating
        if nsView.controlsStyle != style { nsView.controlsStyle = style }
    }
}

/// One saved video playlist in a list: click to play it, right-click for Delete.
struct SavedPlaylistRow: View {
    let name: String
    let paths: [String]
    let onPlay: () -> Void
    let onDelete: () -> Void
    @ViewState private var hovering = false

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
    @ViewState private var showPlaylistMenu = false
    @ViewState private var showBookmarks = false
    @ViewState private var showPicture = false
    @ViewState private var showChapters = false
    @ViewState private var showSync = false
    @ViewState private var showInfo = false
    @ViewState private var hoverX: CGFloat?            // where the pointer is over the seek bar
    @ViewState private var seekWidth: CGFloat = 1
    @ObservedObject private var preview = VideoScrubPreview.shared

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

    private var currentURL: URL? {
        queue.index.flatMap { queue.items.indices.contains($0) ? queue.items[$0] : nil }
    }

    /// The moment under the pointer on the seek bar.
    private func hoverTime(_ x: CGFloat) -> Double {
        guard queue.duration > 0, seekWidth > 0 else { return 0 }
        return Double(min(max(x / seekWidth, 0), 1)) * queue.duration
    }

    private var seekBar: some View {
        HStack(spacing: 8) {
            Text(VideoQueue.clock(queue.scrubTime ?? queue.currentTime)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Slider(value: Binding(get: { min(queue.scrubTime ?? queue.currentTime, max(queue.duration, 1)) },
                                  set: { queue.scrub(to: $0) }),
                   in: 0...max(queue.duration, 1),
                   onEditingChanged: { dragging in if dragging { queue.beginScrub() } else { queue.endScrub() } })
                .background(GeometryReader { g in
                    Color.clear
                        .onAppear { seekWidth = g.size.width }
                        .onChange(of: g.size.width) { w in seekWidth = w }
                })
                // Point at the bar to see a small picture of that moment (and its time) above it.
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let point):
                        hoverX = point.x
                        preview.request(url: queue.usingVLC ? nil : currentURL, seconds: hoverTime(point.x))
                    case .ended:
                        hoverX = nil
                    }
                }
                // Its bottom edge starts level with the bar's and is then lifted clear of the whole row, so it is always over
                // the video and never over the bar, whatever its height (with or without a picture).
                .overlay(alignment: .bottomLeading) {
                    if let x = hoverX, queue.duration > 0 {
                        let half: CGFloat = 70
                        let centre = min(max(x, half), max(half, seekWidth - half))
                        VStack(spacing: 3) {
                            if !queue.usingVLC, let image = preview.image {
                                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                                    .frame(width: 128, height: 72).clipped().cornerRadius(4)
                            }
                            Text(VideoQueue.clock(hoverTime(x))).font(.caption.monospacedDigit())
                        }
                        .padding(5)
                        .frame(width: half * 2)
                        .background(Color.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 7))
                        .foregroundColor(.white)
                        .fixedSize()
                        .offset(x: centre - half, y: -40)
                        .allowsHitTesting(false)
                    }
                }
            Text(VideoQueue.clock(queue.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .zIndex(1)
    }

    /// In full screen the controls are over the bottom of the picture, so subtitles move up out of their way.
    private var controlsCoverVideo: Bool { queue.fullScreen && queue.controlsVisible }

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
            Button { showInfo.toggle() } label: { Image(systemName: "info.circle") }
                .help("File info: the type of file, its picture and sound, and which player it uses (\u{2318}I)")
                .keyboardShortcut("i", modifiers: .command)
                .disabled(currentURL == nil)
                .popover(isPresented: $showInfo) {
                    if let url = currentURL { VideoFileInfoView(url: url, playing: true) }
                }
            Spacer()
            Text(queue.index.map { queue.items.indices.contains($0) ? queue.items[$0].deletingPathExtension().lastPathComponent : "" } ?? "")
                .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            Spacer()
            SoundOutputMenu { queue.say($0) }
            Button { VideoQueueWindow.shared.setMini(true) } label: { Image(systemName: "pip.enter") }
                .help("Mini player: a small video window that stays on top (\u{21E7}\u{2318}M)")
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(queue.items.isEmpty)
            if queue.fullScreen {
                Toggle("Auto-hide", isOn: $queue.autoHideControls).toggleStyle(.checkbox).fixedSize()
                    .help("Hide these controls by themselves after 3 seconds. Untick it to keep them until you press Hide.")
                Button { VideoFullScreen.shared.toggleControls() } label: { Text("Hide") }
                    .help(queue.autoHideControls ? "Hide these controls now (H). Move the mouse to bring them back."
                          : "Hide these controls (H). Press H again, or move the pointer to the bottom of the screen, to bring them back.")
            }
            Button { VideoFullScreen.shared.toggle() } label: {
                Image(systemName: queue.fullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
            }
            .help(queue.fullScreen ? "Leave full screen (F, Esc, or double-click the video)" : "Full screen (F, or double-click the video)")
            Toggle(isOn: Binding(get: { queue.onTop }, set: { VideoQueueWindow.shared.setOnTop($0) })) {
                Image(systemName: "pin")
            }.toggleStyle(.button).help("Keep this window on top")
            Toggle(isOn: $queue.showTools) {
                Image(systemName: "wrench.and.screwdriver")
            }.toggleStyle(.button).help(queue.showTools ? "Hide the tools, Speed to Bookmarks (T)" : "Show the tools, Speed to Bookmarks (T)")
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
                if FastVideoPlayer.supported {
                    Divider()
                    Toggle("Fast engine for MP4 and MOV", isOn: $queue.fastEngine)
                    if queue.index != nil {
                        Text(queue.usingFast ? "This video uses the fast engine" : "This video uses the standard player")
                    }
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
            Menu(queue.boost != 100 || queue.levelling ? "Sound \u{2713}" : "Sound") {
                Section("Volume boost") {
                    ForEach([100, 150, 200, 300], id: \.self) { b in
                        Button((queue.boost == b ? "\u{2713} " : "") + (b == 100 ? "Normal" : "\(b)%")) { queue.boost = b }
                    }
                }
                Toggle("Even out loud and quiet parts", isOn: $queue.levelling)
            }
            .fixedSize()
            .help("Make quiet videos louder, and keep loud adverts and explosions from jumping out. Other video formats (VLC) go up to 200%.")
            Menu(queue.currentIntro != nil ? "Intro \u{2713}" : "Intro") {
                if let intro = queue.currentIntro {
                    Text("This show's intro: \(VideoQueue.clock(intro.start)) to \(VideoQueue.clock(intro.end))")
                }
                Button("Intro starts here (\(VideoQueue.clock(queue.currentTime)))") { queue.setIntroStart() }
                Button("Intro ends here (\(VideoQueue.clock(queue.currentTime)))") { queue.setIntroEnd() }
                Button("Forget this show's intro") { queue.clearIntro() }
                    .disabled(queue.currentIntro == nil)
                Divider()
                Toggle("Skip intros automatically", isOn: $queue.autoSkipIntro)
            }
            .fixedSize()
            .disabled(queue.currentShow == nil)
            .help("Mark where this show's intro starts and ends once; then a Skip intro button appears in every episode.")
            Menu("Screenshot") {
                Button("Save to a folder") { queue.saveScreenshotToFolder() }
                Button("Choose the folder…") { queue.saveScreenshotToFolder(chooseFolder: true) }
            }.fixedSize()
            Button { queue.stepFrame(-1) } label: { Image(systemName: "backward.frame") }
                .help("Back one frame (,). The video pauses.")
            Button { queue.stepFrame(1) } label: { Image(systemName: "forward.frame") }
                .help("Forward one frame (.). The video pauses.")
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
            delayRow("Sound", $queue.audioDelay, enabled: queue.usingVLC || queue.usingFast)
            Text(queue.usingVLC || queue.usingFast ? "A plus number plays the sound later; a minus number plays it earlier."
                                : "Sound delay works for videos played with VLC (mkv, avi, webm and similar). For mp4 and mov it needs the fast engine (in the Speed menu).")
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
                    if queue.usingVLC { VLCHostView() }
                    else if queue.usingFast { FastHostView(view: queue.fastView).id(queue.fastView.map { ObjectIdentifier($0) }) }
                    else { PlainPlayerView(player: queue.player, fill: queue.aspectMode == 1, bare: queue.fullScreen) }
                    if queue.items.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "film").font(.system(size: 40)).foregroundStyle(.secondary)
                            Text("No video playing").foregroundStyle(.secondary)
                            Button("Open videos…") { addFiles() }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.black.opacity(0.85))
                    }
                    if queue.inIntro && !queue.autoSkipIntro {
                        HStack {
                            Spacer()
                            Button("Skip intro") { queue.skipIntro() }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.large)
                                .help("Jump to the end of this show's intro (I)")
                                .keepsItsClicks()
                        }
                        .padding(.trailing, 24)
                        .padding(.bottom, controlsCoverVideo ? 150 : 24)
                    }
                    if !queue.subtitle.isEmpty {
                        Text(queue.subtitle)
                            .font(.system(size: CGFloat(subSize), weight: .semibold))
                            .foregroundColor(Self.subColors[min(max(subColor, 0), 3)])
                            .multilineTextAlignment(.center)
                            .shadow(color: .black, radius: 2).shadow(color: .black, radius: 2)
                            .padding(.horizontal, 24)
                            .padding(.bottom, controlsCoverVideo ? 150 : 64)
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
                            .keepsItsClicks()
                            .padding(.top, 12).padding(.horizontal, 24)
                        }
                        if let m = queue.message {
                            Text(m).font(.callout).padding(.horizontal, 12).padding(.vertical, 6)
                                .background(.black.opacity(0.7), in: Capsule()).foregroundColor(.white)
                                .padding(.top, 12).padding(.horizontal, 12)
                                .frame(maxWidth: .infinity, alignment: m == VideoQueue.toolsHiddenMessage ? .leading : .center)
                        }
                        if let n = queue.nextCountdown {
                            HStack(spacing: 8) {
                                Text("Next in \(n) s: \(queue.nextName)").lineLimit(1).truncationMode(.middle)
                                Button("Play now") { queue.playNextNow() }.buttonStyle(.link)
                                Button("Cancel") { queue.cancelCountdown() }.buttonStyle(.link)
                            }
                            .font(.callout).padding(.horizontal, 12).padding(.vertical, 6)
                            .background(.black.opacity(0.7), in: Capsule()).foregroundColor(.white)
                            .keepsItsClicks()
                            .padding(.top, 12)
                        }
                        if let r = queue.resumedAt {
                            HStack(spacing: 8) {
                                Text("Resumed at \(VideoQueue.clock(r))")
                                Button("Start over") { queue.startOver() }.buttonStyle(.link)
                            }
                            .font(.callout).padding(.horizontal, 12).padding(.vertical, 6)
                            .background(.black.opacity(0.7), in: Capsule()).foregroundColor(.white)
                            .keepsItsClicks()
                        }
                        Spacer()
                    }
                    .allowsHitTesting(queue.resumedAt != nil || queue.problem != nil || queue.nextCountdown != nil)
                    if queue.miniMode { VideoMiniControls() }
                    if queue.fullScreen {
                        FullScreenControls(isVisible: queue.controlsVisible) {
                            seekBar
                            transport.padding(.bottom, queue.showTools ? 0 : 8)
                            if queue.showTools { tools }
                        }
                    }
                }
                .background(VideoClickArea(kind: .video))
                if !queue.miniMode && !queue.fullScreen {
                    seekBar
                    transport.padding(.bottom, queue.showTools ? 0 : 8)
                    if queue.showTools { tools }
                }
            }
        }
        .frame(minWidth: queue.miniMode ? 200 : 560, minHeight: queue.miniMode ? 112 : 440)
        // Drop video files or folders on the player to add them to the playlist.
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            VideoDrop.urls(from: providers) { urls in queue.addDropped(urls) }
            return true
        }
    }
}

extension Notification.Name {
    /// The video player asks for the Videos window (which now holds the playlist).
}

/// The video playlist, shown on the right of the Videos window (it used to sit beside the playing video).
struct VideoPlaylistPanel: View {
    @ObservedObject private var queue = VideoQueue.shared
    @ViewState private var showPlaylistMenu = false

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
        VideoFullScreen.shared.attach(to: w)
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
        if !VideoQueue.shared.miniMode && !VideoQueue.shared.fullScreen { window?.level = on ? .floating : .normal }
    }

    private var fullFrame: NSRect?

    /// The mini player: the same window, shrunk to a small 16:9 picture with no title bar or controls, floating
    /// above other windows on every desktop. Pointing at it shows play controls and a button to go back.
    /// Its size and place are remembered.
    func setMini(_ on: Bool) {
        guard let w = window else { return }
        let q = VideoQueue.shared
        guard q.miniMode != on else { return }
        if on, w.styleMask.contains(.fullScreen) {
            w.toggleFullScreen(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.setMini(true) }
            return
        }
        q.miniMode = on
        let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        if on {
            fullFrame = w.frame
            w.styleMask.insert(.fullSizeContentView)
            w.titleVisibility = .hidden
            w.titlebarAppearsTransparent = true
            for b in buttons { w.standardWindowButton(b)?.isHidden = true }
            w.level = .floating
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            w.contentAspectRatio = NSSize(width: 16, height: 9)
            var frame = UserDefaults.standard.string(forKey: "videoMiniFrame").map { NSRectFromString($0) } ?? .zero
            if frame.width < 200, let area = (w.screen ?? NSScreen.main)?.visibleFrame {
                frame = NSRect(x: area.maxX - 420, y: area.minY + 20, width: 400, height: 225)
            }
            w.setFrame(frame, display: true, animate: true)
        } else {
            UserDefaults.standard.set(NSStringFromRect(w.frame), forKey: "videoMiniFrame")
            w.contentResizeIncrements = NSSize(width: 1, height: 1)     // lets the window be any shape again
            w.styleMask.remove(.fullSizeContentView)
            w.titleVisibility = .visible
            w.titlebarAppearsTransparent = false
            for b in buttons { w.standardWindowButton(b)?.isHidden = false }
            w.level = q.onTop ? .floating : .normal
            w.collectionBehavior = [.fullScreenPrimary]
            if let f = fullFrame { w.setFrame(f, display: true, animate: true) }
        }
    }

    private func installKeys() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let w = self.window, NSApp.keyWindow === w else { return event }
            if w.firstResponder is NSText { return event }
            if !event.modifierFlags.intersection([.command, .control, .option]).isEmpty { return event }
            let q = VideoQueue.shared
            if q.fullScreen, event.charactersIgnoringModifiers?.lowercased() == "h" {
                VideoFullScreen.shared.toggleControls()
                return nil
            }
            VideoFullScreen.shared.noteActivity()       // shows the controls for a moment
            switch event.keyCode {
            case 53:                                    // Esc leaves the mini player, or full screen
                if q.miniMode { self.setMini(false) } else if q.fullScreen { VideoFullScreen.shared.toggle() } else { return event }
            case 49: q.togglePlayPause()
            case 123: q.skip(-10)
            case 124: q.skip(10)
            case 126: q.changeVolume(0.05)
            case 125: q.changeVolume(-0.05)
            default:
                switch event.charactersIgnoringModifiers?.lowercased() {
                case "f": VideoFullScreen.shared.toggle()
                case "m": q.toggleMute()
                case "n": q.advance(auto: false)
                case "p": q.previous()
                case "[": q.slower()
                case "]": q.faster()
                case "s": q.quickScreenshot()
                case "b": q.addBookmark()
                case "t":
                    guard !q.miniMode else { return event }        // the mini player has no tools to hide
                    q.showTools.toggle()
                case ",": q.stepFrame(-1)              // here, not on the buttons, so they work with the tools hidden
                case ".": q.stepFrame(1)
                case "i":
                    guard q.inIntro else { return event }
                    q.skipIntro()
                default: return event
                }
            }
            return nil
        }
    }

    func windowWillEnterFullScreen(_ notification: Notification) { VideoFullScreen.shared.willEnter() }
    func windowWillExitFullScreen(_ notification: Notification) { VideoFullScreen.shared.willExit() }
    func windowDidExitFullScreen(_ notification: Notification) { VideoFullScreen.shared.didExit() }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { VideoFullScreen.shared.didExit() }

    func windowWillClose(_ notification: Notification) {
        if VideoQueue.shared.miniMode { setMini(false) }        // so the full-size window is what's remembered
        VideoFullScreen.shared.detach()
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
        c.countLimit = 1500
        return c
    }()
    // The saved covers' small JPEG files, kept in memory once read, so a cover dropped from `cache` comes back
    // at once instead of flashing while it is read from disk again.
    private var jpegs: [String: Data] = [:]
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
        if let data = jpegs[key], let image = NSImage(data: data) {
            cache.setObject(image, forKey: key as NSString)
            return image
        }
        if without.contains(key) || inFlight.contains(key) { return nil }
        inFlight.insert(key)
        let customPath = custom[key]
        let folder = series.folder
        let first = series.urls.first
        Task.detached {
            let data = await VideoCoverCache.build(id: key, folder: folder, first: first, custom: customPath)
            let image = data.flatMap { VideoCoverCache.decoded($0) }
            await MainActor.run { VideoCoverCache.shared.finish(key, image, data) }
        }
        return nil
    }

    private func finish(_ key: String, _ image: NSImage?, _ data: Data?) {
        inFlight.remove(key)
        if let data { jpegs[key] = data }
        if let image {
            cache.setObject(image, forKey: key as NSString)
            scheduleRedraw()
        } else {
            without.insert(key)
        }
    }

    private var redrawScheduled = false
    /// Redraws the covers at most five times a second, however many arrive.
    private func scheduleRedraw() {
        guard !redrawScheduled else { return }
        redrawScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.redrawScheduled = false
            self?.version += 1
        }
    }

    /// Decodes a cover in the background, so scrolling doesn't have to.
    private static func decoded(_ data: Data) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    // MARK: Getting every cover

    @Published private(set) var fetchPercent: Int?
    private var fetchTask: Task<Void, Never>?

    /// Makes and saves the cover of every series or folder, a few at a time, so the whole wall shows its
    /// pictures straight away. Covers already saved are only read. Progress shows above the wall.
    func fetchAll(_ list: [VideoSeries]) {
        guard fetchTask == nil, !list.isEmpty else { return }
        let jobs = list.map { (id: $0.id, folder: $0.folder, first: $0.urls.first, custom: custom[$0.id]) }
        fetchPercent = 0
        fetchTask = Task.detached(priority: .utility) {
            let total = jobs.count
            var done = 0
            for start in stride(from: 0, to: total, by: 4) {
                if Task.isCancelled { break }
                let batch = Array(jobs[start..<min(start + 4, total)])
                let got = await withTaskGroup(of: (String, Data)?.self) { group -> [(String, Data)] in
                    for job in batch {
                        group.addTask {
                            guard let data = await VideoCoverCache.build(id: job.id, folder: job.folder, first: job.first, custom: job.custom)
                            else { return nil }
                            return (job.id, data)
                        }
                    }
                    var found: [(String, Data)] = []
                    for await item in group { if let item { found.append(item) } }
                    return found
                }
                done += batch.count
                let p = min(99, done * 100 / total)
                await MainActor.run {
                    let covers = VideoCoverCache.shared
                    for (id, data) in got { covers.jpegs[id] = data }
                    if covers.fetchPercent != p { covers.fetchPercent = p }
                }
            }
            await MainActor.run {
                let covers = VideoCoverCache.shared
                covers.fetchTask = nil
                covers.fetchPercent = nil
                covers.without.removeAll()
                covers.version += 1
            }
        }
    }

    func stopFetching() { fetchTask?.cancel() }

    func setCover(_ id: String, to url: URL?) {
        if let url { custom[id] = url.path } else { custom[id] = nil }
        UserDefaults.standard.set(custom, forKey: "videoSeriesCovers")
        cache.removeObject(forKey: id as NSString)
        jpegs[id] = nil
        without.remove(id)
        version += 1
    }

    /// Deletes the saved covers. They are made again when the wall needs them.
    func clearSaved() {
        try? FileManager.default.removeItem(at: Self.coverFolder)
        cache.removeAllObjects()
        jpegs.removeAll()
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

    /// The cover as a small JPEG: the saved one if there is one, otherwise made now and saved.
    private static func build(id: String, folder: URL, first: URL?, custom: String?) async -> Data? {
        guard let src = source(folder: folder, first: first, custom: custom) else { return nil }
        let attrs = try? FileManager.default.attributesOfItem(atPath: src.url.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        let stamp = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let text = "\(id)|\(src.url.path)|\(size)|\(Int(stamp))"
        let key = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        let saved = coverFolder.appendingPathComponent(key + ".jpg")
        if let data = try? Data(contentsOf: saved), !data.isEmpty { return data }
        var base: NSImage?
        if src.isImage {
            base = NSImage(contentsOf: src.url)
        } else {
            let result = await VideoLibraryStore.shared.info(for: src.url)
            base = result.0.flatMap { NSImage(data: $0) }
        }
        guard let base, let cover = portrait(base) else { return nil }
        try? FileManager.default.createDirectory(at: coverFolder, withIntermediateDirectories: true)
        guard let tiff = cover.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.82]) else { return nil }
        try? jpeg.write(to: saved, options: .atomic)
        return jpeg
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
    @ViewState private var image: NSImage?
    @ViewState private var length = 0.0
    @ViewState private var showInfo = false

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
            Button("File info") { showInfo = true }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        .popover(isPresented: $showInfo) {
            VideoFileInfoView(url: url, playing: VideoQueue.shared.playingPath == url.path)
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
    @ViewState private var confirmClearLibrary = false
    @ObservedObject private var hooks = VideoHooks.shared
    @ViewState private var query = ""
    @ViewState private var sort: Sort = .name
    @ViewState private var favoritesOnly = false
    @ViewState private var show: Show = .all
    @ViewState private var note: String?
    @AppStorage("videoShowPlaylistPanel") private var showPlaylist = true      // the playlist on the left
    @AppStorage("videoLibraryView") private var viewMode = 0          // 0 list, 1 series wall
    @AppStorage("videoCoverSize") private var coverSize = 130.0
    @ViewState private var openSeries: String?
    // Not observed here: only the cover pictures and the cover buttons redraw when a cover arrives.
    private let covers = VideoCoverCache.shared
    @ViewState private var memo = VideoViewMemo()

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

    private func addFolderOnce() {
        let panel = NSOpenPanel()
        panel.title = "Choose a folder of videos to add"
        panel.prompt = "Add"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        store.addFolderOnce(url) { n in
            note = n == 0 ? "No new videos were found in \"\(url.lastPathComponent)\"."
                          : "Added \(n) video\(n == 1 ? "" : "s") from \"\(url.lastPathComponent)\"."
        }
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

    /// The sorted, filtered list is kept until the videos, their details or the choices above change,
    /// instead of being worked out again on every redraw.
    private var visible: [URL] {
        memo.get("visible", key: "\(store.filesRevision)|\(store.metaRevision)|\(query)|\(sort)|\(show)|\(favoritesOnly)") { computeVisible }
    }

    private var computeVisible: [URL] {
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
        memo.get("continue", key: "\(store.filesRevision)|\(store.metaRevision)") { computeContinueWatching }
    }

    private var computeContinueWatching: [URL] {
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
        memo.get("series", key: "\(store.filesRevision)|\(store.metaRevision)|\(query)|\(sort)|\(show)|\(favoritesOnly)") { computeSeriesList }
    }

    private var computeSeriesList: [VideoSeries] {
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
        VideoSeriesCover(series: series)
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
                    VideoCoverButtons(series: { seriesList })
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
        // Playlist on the left, library on the right, so the blue Mizzle Video Player button
        // ends up in the bottom right corner of the window (where Playlist is in the player).
        HStack(spacing: 0) {
            if showPlaylist {
                VideoPlaylistPanel()
                    .frame(width: 320)
                Divider()
            }
            libraryBody
        }
    }

    /// The library itself (left side of the Videos window).
    @ViewBuilder
    private var libraryBody: some View {
        VStack(alignment: .leading, spacing: 10) {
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
            // The buttons sit along the bottom, with the blue Mizzle Video Player button at the far right.
            Text("Plays ordinary video files straight from your Mac. Nothing is copied or changed. Your place in each video, favourites, ratings, bookmarks and notes are remembered on this Mac.")
                .font(.footnote).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button { showPlaylist.toggle() } label: {
                    Label(showPlaylist ? "Hide playlist" : "Show playlist", systemImage: "sidebar.left")
                }
                .help(showPlaylist ? "Hide the playlist on the left, for more room" : "Show the playlist on the left")
                // Loading progress, then a green light once nothing is loading (like Mizzle Audio).
                VideoLoadIndicator()
                Spacer()
                Button("Add files…", action: openFiles)
                Button("Add folder…", action: addFolderOnce)
                    .help("Adds the videos that are in a folder now (including its sub-folders)")
                Button("Watch a folder…", action: addFolder)
                    .help("Adds a folder and keeps adding new videos that appear in it")
                Button("Close", action: onClose)
                    .keyboardShortcut(.defaultAction)
                Button("Mizzle Video Player") { VideoQueueWindow.shared.show() }
                    .buttonStyle(.borderedProminent)          // blue, at the far right
                    .keyboardShortcut("1", modifiers: .command)
                    .help("Bring up the video window (\u{2318}1)")
            }
        }
        .padding(16)
        .frame(minWidth: 800, maxWidth: .infinity, minHeight: 500, maxHeight: .infinity)
        .onAppear { store.rescan() }
        // Drop video files or folders anywhere on the library to add them.
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            VideoDrop.urls(from: providers) { urls in store.addDropped(urls) { note = $0 } }
            return true
        }
        .confirmationDialog("Clear the library?", isPresented: $confirmClearLibrary) {
            Button("Clear library", role: .destructive) { store.clearLibrary() }
        } message: {
            Text("This empties the list and stops watching every folder. No video file is deleted from your Mac. Your places, favourites and ratings are kept, and come back if you add a video again.")
        }
    }
}

/// The video library (the Videos window) in a window of its own, so it can be moved, resized and kept open.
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


// MARK: - Helpers added in 1.1

/// Keeps the filtered and sorted copies of the library until the library actually changes,
/// instead of working them out again on every redraw.
final class VideoViewMemo {
    private var keys: [String: String] = [:]
    private var values: [String: Any] = [:]
    func get<T>(_ name: String, key: String, _ make: () -> T) -> T {
        if keys[name] == key, let value = values[name] as? T { return value }
        let value = make()
        keys[name] = key
        values[name] = value
        return value
    }
}

/// Reads the file addresses out of something dropped on a window.
enum VideoDrop {
    static func urls(from providers: [NSItemProvider], done: @escaping ([URL]) -> Void) {
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []
        for provider in providers where provider.canLoadObject(ofClass: URL.self) {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url {
                    lock.lock()
                    urls.append(url)
                    lock.unlock()
                }
                group.leave()
            }
        }
        group.notify(queue: .main) { done(urls) }
    }
}

/// One series' cover on the wall. It watches the cover store itself, so a cover arriving redraws only
/// the covers on screen, not the whole window.
struct VideoSeriesCover: View {
    let series: VideoSeries
    @ObservedObject private var covers = VideoCoverCache.shared

    var body: some View {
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
            // A thin edge instead of a drop shadow: shadows on many covers make scrolling slow.
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.12), lineWidth: 1))
    }
}

/// "Get all covers" (with its progress) and "Clear saved covers" above the wall.
struct VideoCoverButtons: View {
    let series: () -> [VideoSeries]
    @ObservedObject private var covers = VideoCoverCache.shared

    var body: some View {
        if let p = covers.fetchPercent {
            ProgressView(value: Double(p), total: 100).progressViewStyle(.linear).frame(width: 90)
            Text("Getting covers \(p)%").font(.caption).monospacedDigit().foregroundStyle(.secondary).fixedSize()
            Button("Stop") { covers.stopFetching() }
                .controlSize(.small)
                .help("Stops after the covers it is making now. Covers already made are kept.")
        } else {
            Button("Get all covers") { covers.fetchAll(series()) }
                .controlSize(.small)
                .help("Makes and saves the cover of every series and folder, so the whole wall shows its pictures straight away.")
        }
        Button("Clear saved covers") { covers.clearSaved() }
            .controlSize(.small)
            .disabled(covers.fetchPercent != nil)
            .help("Covers are saved on this Mac, unencrypted, so the wall opens quickly. This deletes them; they are made again when needed. Pictures you chose yourself are kept.")
    }
}

/// The About and Help window: what Mizzle Video does, and every shortcut.
/// Opened from Mizzle Video > About, or Help > Mizzle Video Help and Shortcuts (⌘?).
final class VideoAboutWindow {
    static let shared = VideoAboutWindow()
    private var window: NSWindow?

    func show(tab: Int) {
        UserDefaults.standard.set(tab, forKey: "videoAboutTab")
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 640),
                             styleMask: [.titled, .closable, .resizable, .miniaturizable],
                             backing: .buffered, defer: false)
            w.title = "About Mizzle Video"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: VideoAboutView())
            w.center()
            w.setFrameAutosaveName("MizzleVideoAbout")
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

struct VideoAboutView: View {
    @AppStorage("videoAboutTab") private var tab = 0
    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = info?["CFBundleVersion"] as? String
        return build.map { "\(short) (\($0))" } ?? short
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Page", selection: $tab) {
                Text("About").tag(0)
                Text("Shortcuts").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 260)
            .padding(.top, 12)
            Divider().padding(.top, 10)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if tab == 0 { about } else { shortcuts }
                }
                .padding(22)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(minWidth: 480, minHeight: 480)
    }

    private var about: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 72, height: 72)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Mizzle Video").font(.title.weight(.semibold))
                    Text("Version \(version)").foregroundStyle(.secondary)
                    Text("A video library and player for files on your Mac. No streaming, no accounts.").font(.callout)
                }
            }
            section("Library", [
                "A Videos window with a list or a wall of series covers, Continue watching, favourites, ratings and watched folders.",
                "Remembers where you stopped in every video. Clear empties Continue watching; Clear library\u{2026} empties the list (your video files are never deleted).",
                "Folders are looked through in the background, so big folders don't freeze the window.",
                "Hide playlist, at the bottom left, tucks the playlist away for more room; the same button brings it back.",
                "The bottom row shows what is loading, then a green light that stays on once nothing is loading.",
                "Get all covers saves every series cover on this Mac, so the wall shows straight away. List pictures are saved too.",
                "Drop video files or folders on the Videos window or the player to add them.",
            ])
            section("Player", [
                "Plays MP4 and MOV with macOS itself, and MKV, AVI, WebM, WMV, FLV and more with the bundled VLC engine.",
                "Audio and subtitle tracks, subtitle files, size, colour and timing; picture controls; chapters; A\u{2013}B loop; speed.",
                "Bookmarks at any moment, screenshots saved to a folder, a sleep timer, and auto-play of the next video.",
                "Skip intro: mark a show's intro once (Intro menu) and a Skip intro button appears in every episode, or have it skipped automatically.",
                "Fast engine: on Macs with Apple silicon, most MP4 and MOV files scrub to the exact frame and change speed without a pause (Speed menu to turn it off).",
                "Sound: volume boost up to 300% (200% for VLC formats), and evening out loud and quiet parts.",
                "AirPlay button: choose where the sound plays, find AirPlay speakers, or send the Mac's picture to a TV.",
                "File info (the \u{24D8} beside Repeat, or right-click a video in the list): the type of file, resolution, codecs, sound, subtitles, and which player it uses.",
                "Point at the seek bar to see a picture of that moment and its time (pictures for MP4 and MOV).",
                "Full screen: the video fills the display, and the controls fade away until you move the mouse. Untick Auto-hide to keep them until you press Hide.",
                "Mini player: a small video window that floats above everything, with play controls when you point at it.",
                "The blue Playlist button (\u{2318}L) opens the Videos window; Mizzle Video Player (\u{2318}1) brings the player back.",
            ])
            section("Menu bar", [
                "Click the icon to show or hide the player; right-click it for play, pause, next, previous, mute, the library and Quit.",
                "Video keeps playing after the window is closed.",
            ])
            section("Your files", [
                "Nothing is copied or changed. Your places, favourites and ratings are kept on this Mac; bookmarks in Library/Application Support/Mizzle Video; pictures in Library/Caches.",
            ])
            VStack(alignment: .leading, spacing: 6) {
                Link("Mizzle Video on GitHub", destination: URL(string: "https://github.com/RWiwNwvQPSSHclWoCVXwueZzrrgskU/MizzleVideo")!)
                Text("Released under the GNU General Public License v3.0. Includes VLCKit by VideoLAN (LGPL 2.1 or later). Parts of the playback code adapted from FFWD, \u{00A9} 2026 Mstormer (GPL v3 or later). This software comes with no warranty.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func section(_ title: String, _ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            ForEach(lines, id: \.self) { line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\u{2022}").foregroundStyle(.secondary)
                    Text(line).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var shortcuts: some View {
        VStack(alignment: .leading, spacing: 18) {
            keys("In the player", [
                ("Space", "Play or pause"),
                ("\u{2190} / \u{2192}", "Back or forward 10 seconds"),
                ("\u{2191} / \u{2193}", "Volume up or down"),
                ("F", "Full screen, in and out"),
                ("H", "In full screen, hide or show the controls"),
                ("M", "Mute or unmute"),
                ("N / P", "Next or previous video"),
                ("[ / ]", "Slower or faster"),
                (", / .", "Back or forward one frame (pauses)"),
                ("S", "Screenshot"),
                ("B", "Bookmark this moment"),
                ("I", "Skip the intro (once it is set for the show)"),
                ("T", "Show or hide the tools (Speed to Bookmarks)"),
                ("\u{2318}I", "File info: what type of file it is and which player it uses"),
                ("\u{21E7}\u{2318}M", "Mini player"),
                ("Esc", "Leave full screen or the mini player"),
                ("\u{2318}L", "Open the Videos window (playlist and library)"),
            ])
            keys("In the Videos window", [
                ("\u{2318}1", "Bring up the player"),
                ("Return", "Close the Videos window"),
            ])
            keys("In Mizzle Video", [
                ("\u{2325}\u{2318}V", "Show or hide the player"),
                ("\u{2325}\u{2318}L", "Show the video library"),
                ("\u{2318}?", "This help"),
                ("\u{2318}M", "Minimise the window"),
                ("\u{2318}H", "Hide Mizzle Video"),
                ("\u{2325}\u{2318}H", "Hide other apps"),
                ("\u{2318}Q", "Quit"),
            ])
            keys("With the mouse", [
                ("Click a cover", "Open a series to see its episodes"),
                ("Double-click the video", "Full screen, in and out"),
                ("Double-click a cover", "Play a series, from where you left off"),
                ("Right-click", "More choices for videos and series"),
                ("Drag in", "Drop video files or folders on either window to add them"),
                ("Menu bar icon", "Click to show or hide; right-click for controls"),
            ])
        }
    }

    private func keys(_ title: String, _ rows: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(row.0)
                        .font(.system(.callout, design: .rounded).weight(.medium))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color.secondary.opacity(0.15)))
                        .frame(width: 150, alignment: .leading)
                    Text(row.1).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}


/// Volume boost and evening out loud and quiet parts for videos macOS plays itself. A small audio "tap" sits in
/// the sound path: it raises the level, follows how loud the sound is to even it out, and softly limits peaks so
/// boosted sound doesn't crackle. The settings are read live, so changes are heard straight away.
enum VideoAudioBoost {
    static var gain: Float = 1          // 1 = normal, 3 = 300%
    static var level = false            // even out loud and quiet parts
    private static var isFloat = true   // the tap only changes 32-bit float sound (what AVPlayer gives it)
    private static var envelope: Float = 0.1
    private static var smoothGain: Float = 1

    /// Adds the tap to a video's sound once its sound track is known.
    static func attach(to item: AVPlayerItem) {
        Task {
            guard let track = try? await item.asset.loadTracks(withMediaType: .audio).first,
                  let mix = makeMix(track: track) else { return }
            await MainActor.run { item.audioMix = mix }
        }
    }

    private static func makeMix(track: AVAssetTrack) -> AVAudioMix? {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: nil,
            init: nil,
            finalize: nil,
            prepare: { _, _, format in
                let f = format.pointee
                VideoAudioBoost.isFloat = (f.mFormatFlags & kAudioFormatFlagIsFloat) != 0 && f.mBitsPerChannel == 32
            },
            unprepare: nil,
            process: { tap, frames, _, bufferList, framesOut, flagsOut in
                VideoAudioBoost.process(tap, frames, bufferList, framesOut, flagsOut)
            })
        var tap: MTAudioProcessingTap?
        guard MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap) == noErr,
              let tap else { return nil }
        let params = AVMutableAudioMixInputParameters(track: track)
        params.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        return mix
    }

    private static func process(_ tap: MTAudioProcessingTap, _ frames: CMItemCount,
                                _ bufferList: UnsafeMutablePointer<AudioBufferList>,
                                _ framesOut: UnsafeMutablePointer<CMItemCount>,
                                _ flagsOut: UnsafeMutablePointer<MTAudioProcessingTapFlags>) {
        guard MTAudioProcessingTapGetSourceAudio(tap, frames, bufferList, flagsOut, nil, framesOut) == noErr else { return }
        let boost = gain
        let even = level
        guard isFloat, boost != 1 || even || smoothGain != 1 else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        var target = boost
        if even {
            // How loud is this moment? Follow it quickly when it gets louder, slowly when it gets quieter.
            var sum: Float = 0
            var count = 0
            for buffer in buffers {
                guard let data = buffer.mData else { continue }
                let n = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
                let samples = data.assumingMemoryBound(to: Float.self)
                for i in 0..<n { sum += samples[i] * samples[i] }
                count += n
            }
            if count > 0 {
                let rms = (sum / Float(count)).squareRoot()
                envelope += (rms - envelope) * (rms > envelope ? 0.3 : 0.02)
                if envelope > 0.0005 { target *= min(4, max(0.25, 0.1 / envelope)) }   // aim for about -20 dB
            }
        }
        smoothGain += (target - smoothGain) * 0.2          // glide, so changes don't click
        let g = smoothGain
        for buffer in buffers {
            guard let data = buffer.mData else { continue }
            let n = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
            let samples = data.assumingMemoryBound(to: Float.self)
            for i in 0..<n {
                let s = samples[i] * g
                let a = abs(s)
                // Soft limit above 0.8, so boosted peaks round off instead of crackling.
                samples[i] = a <= 0.8 ? s : (s < 0 ? -1 : 1) * (0.8 + 0.2 * tanhf((a - 0.8) / 0.2))
            }
        }
    }
}


/// Small pictures for the seek bar preview. Pictures are made one at a time, the latest asked-for moment
/// first, rounded to 5 seconds and kept for the playing video. MP4 and MOV only (macOS makes them).
final class VideoScrubPreview: ObservableObject {
    static let shared = VideoScrubPreview()
    @Published private(set) var image: NSImage?
    private var generator: AVAssetImageGenerator?
    private var assetURL: URL?
    private var cache: [Int: NSImage] = [:]
    private var pending: Int?
    private var busy = false

    func request(url: URL?, seconds: Double) {
        guard let url else {
            if image != nil { image = nil }
            return
        }
        if url != assetURL {
            assetURL = url
            cache = [:]
            image = nil
            let g = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            g.appliesPreferredTrackTransform = true
            g.maximumSize = CGSize(width: 256, height: 144)
            g.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
            g.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)
            generator = g
        }
        let bucket = max(0, Int(seconds / 5))
        if let hit = cache[bucket] {
            image = hit
            pending = nil
            return
        }
        pending = bucket
        pump()
    }

    private func pump() {
        guard !busy, let bucket = pending, let g = generator, let url = assetURL else { return }
        pending = nil
        busy = true
        let time = CMTime(seconds: Double(bucket) * 5 + 2.5, preferredTimescale: 600)
        g.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) { _, cg, _, _, _ in
            let picture = cg.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
            DispatchQueue.main.async {
                let preview = VideoScrubPreview.shared
                preview.busy = false
                if let picture, preview.assetURL == url {
                    if preview.cache.count > 400 { preview.cache.removeAll() }
                    preview.cache[bucket] = picture
                    if preview.pending == nil { preview.image = picture }
                }
                preview.pump()
            }
        }
    }
}

/// The controls over the mini player, shown while the pointer is over it: back to the full player,
/// play or pause, and 10 seconds back or forward, with a thin progress line along the bottom.
struct VideoMiniControls: View {
    @ObservedObject private var queue = VideoQueue.shared
    @ViewState private var hovering = false

    var body: some View {
        ZStack {
            // Fills the mini player: notices the pointer, and drags the window when you drag the picture.
            VideoWindowDragArea()
            if hovering {
                LinearGradient(colors: [Color.black.opacity(0.55), Color.clear, Color.black.opacity(0.55)],
                               startPoint: .top, endPoint: .bottom)
                    .allowsHitTesting(false)
                VStack {
                    HStack {
                        Button { VideoQueueWindow.shared.setMini(false) } label: {
                            Image(systemName: "pip.exit").font(.system(size: 14, weight: .semibold))
                                .padding(6).background(Circle().fill(Color.black.opacity(0.5)))
                        }
                        .help("Back to the full player (Esc or \u{21E7}\u{2318}M)")
                        .keyboardShortcut("m", modifiers: [.command, .shift])
                        Spacer()
                    }
                    Spacer()
                    HStack(spacing: 22) {
                        Button { queue.skip(-10) } label: { Image(systemName: "gobackward.10").font(.system(size: 18)) }
                        Button { queue.togglePlayPause() } label: {
                            Image(systemName: queue.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 26))
                        }
                        Button { queue.skip(10) } label: { Image(systemName: "goforward.10").font(.system(size: 18)) }
                    }
                    Spacer()
                    GeometryReader { g in
                        let part = queue.duration > 0 ? min(1, queue.currentTime / queue.duration) : 0
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.3))
                            Capsule().fill(Color.white).frame(width: g.size.width * part)
                        }
                    }
                    .frame(height: 3)
                }
                .padding(8)
                .buttonStyle(.plain)
                .foregroundColor(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onHover { inside in withAnimation(.easeInOut(duration: 0.15)) { hovering = inside } }
    }
}

/// A see-through area that moves its window when dragged (the mini player has no title bar).
struct VideoWindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Next to the Hide playlist button: a spinner while folders are looked through, a bar with a percentage while
/// covers are made, and a small green light that stays on once nothing is loading.
struct VideoLoadIndicator: View {
    @ObservedObject private var store = VideoLibraryStore.shared
    @ObservedObject private var covers = VideoCoverCache.shared

    var body: some View {
        HStack(spacing: 6) {
            if let p = covers.fetchPercent {
                ProgressView(value: Double(p), total: 100).progressViewStyle(.linear).frame(width: 110)
                Text("Getting covers \(p)%").monospacedDigit()
            } else if store.scanning {
                ProgressView().progressViewStyle(.circular).controlSize(.small)
                Text("Looking for videos\u{2026}")
            } else {
                Circle()
                    .fill(Color.green)
                    .frame(width: 9, height: 9)
                    .shadow(color: .green.opacity(0.7), radius: 3)
                    .help("Nothing is loading")
                    .accessibilityLabel("Nothing is loading")
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .fixedSize()
    }
}
