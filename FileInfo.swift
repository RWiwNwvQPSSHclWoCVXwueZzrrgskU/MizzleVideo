// File info: what kind of file a video is, what is inside it, and which player it uses.

import SwiftUI
import AVFoundation
import UniformTypeIdentifiers

/// One track as VLC describes it.
struct VLCTrackInfo {
    enum Kind { case video, audio, text }
    var kind: Kind
    var codec = ""              // its four letters
    var width = 0, height = 0
    var fps = 0.0
    var channels = 0, rate = 0
    var language = ""
}

/// What the player is doing with the file, read on the main thread before the file is looked at.
struct VideoFileContext {
    enum Player { case notPlaying, fast, standard, vlc }
    var player: Player
    var fastEngineOn: Bool
    var coloursNeutral: Bool
    var airPlay = false
    var vlcTracks: [VLCTrackInfo] = []
    var vlcLength = 0.0

    @MainActor static func now(for url: URL, playing: Bool) -> VideoFileContext {
        let q = VideoQueue.shared
        var c = VideoFileContext(player: .notPlaying, fastEngineOn: q.fastEngine, coloursNeutral: q.coloursAreNeutral,
                                 airPlay: SoundOutputs.shared.airPlayOn)
        guard playing else { return c }
        c.player = q.usingVLC ? .vlc : (q.usingFast ? .fast : .standard)
        if q.usingVLC {
            c.vlcTracks = VLCBackend.shared.trackInfo
            c.vlcLength = VLCBackend.shared.length
        }
        return c
    }
}

struct VideoFileInfo {
    struct Row: Identifiable {
        let id = UUID()
        var label: String
        var value: String
        var isPrivate = false           // left out of Copy (where the file is kept)
    }
    struct Section: Identifiable {
        let id = UUID()
        var title: String
        var rows: [Row]
    }

    var name: String
    var sections: [Section] = []
    var note: String?

    /// For the clipboard, without the folder, so it is safe to paste into a public report.
    var text: String {
        var lines = [name]
        for s in sections {
            lines.append("")
            lines.append(s.title)
            for r in s.rows where !r.isPrivate { lines.append("  \(r.label): \(r.value)") }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: reading a file

    static func load(_ url: URL, _ context: VideoFileContext) async -> VideoFileInfo {
        var info = VideoFileInfo(name: url.lastPathComponent)
        let ext = url.pathExtension
        var file: [Row] = []
        let described = UTType(filenameExtension: ext)?.localizedDescription ?? ""
        file.append(Row(label: "Type", value: described.isEmpty ? ext.uppercased() : "\(ext.uppercased()) (\(described))"))
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]), let size = values.fileSize else {
            info.sections = [Section(title: "File", rows: file)]
            info.note = "This file can't be found. It may have been moved, or its drive isn't connected."
            return info
        }
        file.append(Row(label: "Size", value: ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)))
        let folder = Row(label: "Folder", value: (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath, isPrivate: true)

        if VLCBackend.needsVLC(url) {
            if context.vlcLength > 0 { file.append(Row(label: "Length", value: await clock(context.vlcLength))) }
            file.append(folder)
            info.sections = [Section(title: "File", rows: file)] + vlcSections(context.vlcTracks)
            if context.player != .vlc { info.note = "Play this video to see its picture and sound details." }
            info.sections.append(Section(title: "Player", rows: [Row(label: "Plays with", value: "VLC, because macOS can't play \(ext.uppercased()) files itself")]))
            return info
        }

        let asset = AVURLAsset(url: url)
        if let d = try? await asset.load(.duration), d.seconds.isFinite, d.seconds > 0 {
            file.append(Row(label: "Length", value: await clock(d.seconds)))
        }
        file.append(folder)
        info.sections = [Section(title: "File", rows: file)]

        // whatever stops the fast engine is noticed on the way
        var reason: String?
        func because(_ why: String) { if reason == nil { reason = why } }
        if !FastVideoPlayer.supported { because("the fast engine needs Apple silicon and macOS 14.2 or later") }
        if !context.fastEngineOn { because("the fast engine is turned off in the Speed menu") }
        if context.airPlay { because("it keeps the picture in step with AirPlay sound") }
        if !context.coloursNeutral { because("the picture's colours are changed") }
        if !FastVideoPlayer.suits(url) { because("the file is on a network drive") }

        // picture
        let videos = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        if videos.count > 1 { because("it has more than one picture track") }
        if let v = videos.first {
            var rows: [Row] = []
            if let natural = try? await v.load(.naturalSize), let turn = try? await v.load(.preferredTransform) {
                let r = natural.applying(turn)
                rows.append(Row(label: "Resolution", value: resolution(Int(abs(r.width).rounded()), Int(abs(r.height).rounded()))))
                if !turn.isIdentity { because("the video is stored turned, like many phone videos") }
            }
            if let f = try? await v.load(.nominalFrameRate), f > 0 { rows.append(Row(label: "Frame rate", value: "\(short(Double(f))) per second")) }
            if let format = (try? await v.load(.formatDescriptions))?.first {
                let code = CMFormatDescriptionGetMediaSubType(format)
                let letters = fourLetters(code)
                rows.append(Row(label: "Codec", value: videoCodec(letters)))
                let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
                var range = "Standard (SDR)"
                if letters == "dvh1" || letters == "dvhe" {
                    range = "HDR (Dolby Vision)"
                    because("it is Dolby Vision")
                } else if transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String) {
                    range = "HDR (HDR10 / PQ)"
                } else if transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String) {
                    range = "HDR (HLG)"
                }
                rows.append(Row(label: "Colour range", value: range))
            }
            if let b = try? await v.load(.estimatedDataRate), b > 0 { rows.append(Row(label: "Data rate", value: dataRate(Double(b)))) }
            info.sections.append(Section(title: "Picture", rows: rows))
        }

        // sound
        let audios = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        var sound: [Row] = []
        for (i, a) in audios.enumerated() {
            var parts: [String] = []
            if let format = (try? await a.load(.formatDescriptions))?.first {
                parts.append(audioCodec(fourLetters(CMFormatDescriptionGetMediaSubType(format))))
                if let d = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
                    parts.append(speakers(Int(d.mChannelsPerFrame)))
                    if d.mSampleRate > 0 { parts.append("\(short(d.mSampleRate / 1000)) kHz") }
                }
            }
            if let code = (try? await a.load(.languageCode)) ?? nil, let l = language(code) { parts.append(l) }
            sound.append(Row(label: audios.count == 1 ? "Track" : "Track \(i + 1)", value: parts.isEmpty ? "Unknown" : parts.joined(separator: ", ")))
        }
        info.sections.append(Section(title: "Sound", rows: sound.isEmpty ? [Row(label: "Track", value: "None")] : sound))

        // subtitles, without the automatic and forced-only extras macOS lists
        var subtitles: [String] = []
        if let group = (try? await asset.loadMediaSelectionGroup(for: .legible)) ?? nil {
            subtitles = group.options
                .filter { !$0.mediaSubTypes.isEmpty && !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) }
                .map { $0.displayName }
        }
        if !subtitles.isEmpty { because("it has built-in subtitles") }
        info.sections.append(Section(title: "Subtitles", rows: [Row(label: "Built in", value: subtitles.isEmpty ? "None" : subtitles.joined(separator: ", "))]))

        // player
        let plays: String
        switch context.player {
        case .fast: plays = "The fast engine"
        case .vlc: plays = "VLC"
        case .standard: plays = "The standard player, because " + (reason ?? "the fast engine can't take this kind of file")
        case .notPlaying: plays = reason.map { "The standard player, because " + $0 } ?? "The fast engine, if it can take this file"
        }
        info.sections.append(Section(title: "Player", rows: [Row(label: "Plays with", value: plays)]))
        return info
    }

    private static func vlcSections(_ tracks: [VLCTrackInfo]) -> [Section] {
        guard !tracks.isEmpty else { return [] }
        var list: [Section] = []
        if let v = tracks.first(where: { $0.kind == .video }) {
            var rows: [Row] = []
            if v.width > 0, v.height > 0 { rows.append(Row(label: "Resolution", value: resolution(v.width, v.height))) }
            if v.fps > 0 { rows.append(Row(label: "Frame rate", value: "\(short(v.fps)) per second")) }
            rows.append(Row(label: "Codec", value: videoCodec(v.codec)))
            list.append(Section(title: "Picture", rows: rows))
        }
        let audios = tracks.filter { $0.kind == .audio }
        let sound = audios.enumerated().map { i, a -> Row in
            var parts = [audioCodec(a.codec)]
            if a.channels > 0 { parts.append(speakers(a.channels)) }
            if a.rate > 0 { parts.append("\(short(Double(a.rate) / 1000)) kHz") }
            if let l = language(a.language) { parts.append(l) }
            return Row(label: audios.count == 1 ? "Track" : "Track \(i + 1)", value: parts.joined(separator: ", "))
        }
        list.append(Section(title: "Sound", rows: sound.isEmpty ? [Row(label: "Track", value: "None")] : sound))
        let texts = tracks.filter { $0.kind == .text }.enumerated().map { i, t in language(t.language) ?? "Track \(i + 1)" }
        list.append(Section(title: "Subtitles", rows: [Row(label: "Built in", value: texts.isEmpty ? "None" : texts.joined(separator: ", "))]))
        return list
    }

    // MARK: words

    @MainActor private static func clock(_ s: Double) -> String { VideoQueue.clock(s) }

    /// Up to two decimals, without trailing zeros: 23.98, 25, 44.1.
    private static func short(_ v: Double) -> String {
        let r = (v * 100).rounded() / 100
        return r == r.rounded() ? String(Int(r)) : String(format: "%g", r)
    }

    private static func resolution(_ w: Int, _ h: Int) -> String {
        let long = max(w, h), side = min(w, h)
        var name = ""
        if long >= 7600 { name = " (8K)" }
        else if long >= 3800 { name = " (4K)" }
        else if long >= 1900 || side == 1080 { name = " (Full HD)" }
        else if long >= 1270 || side == 720 { name = " (HD)" }
        return "\(w) \u{00D7} \(h)\(name)"
    }

    private static func dataRate(_ bits: Double) -> String {
        bits >= 1_000_000 ? String(format: "%.1f Mbit/s", bits / 1_000_000) : String(format: "%.0f kbit/s", bits / 1000)
    }

    private static func speakers(_ n: Int) -> String {
        switch n {
        case 1: return "mono"
        case 2: return "stereo"
        case 6: return "5.1 surround"
        case 8: return "7.1 surround"
        default: return "\(n) channels"
        }
    }

    private static func language(_ code: String) -> String? {
        guard !code.isEmpty, code != "und" else { return nil }
        return Locale.current.localizedString(forLanguageCode: code) ?? code
    }

    private static func fourLetters(_ code: FourCharCode) -> String {
        let bytes = [UInt8(code >> 24 & 255), UInt8(code >> 16 & 255), UInt8(code >> 8 & 255), UInt8(code & 255)]
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func videoCodec(_ letters: String) -> String {
        let c = letters.trimmingCharacters(in: .whitespaces)
        switch c.lowercased() {
        case "avc1", "avc3", "h264": return "H.264"
        case "hvc1", "hev1", "hevc": return "HEVC (H.265)"
        case "dvh1", "dvhe": return "HEVC (Dolby Vision)"
        case "av01": return "AV1"
        case "vp80", "vp08": return "VP8"
        case "vp90", "vp09": return "VP9"
        case "mp4v": return "MPEG-4"
        case "mpgv", "mp2v", "mp1v": return "MPEG-2"
        case "h263", "s263": return "H.263"
        case "jpeg", "mjpg", "mjpa", "mjpb": return "Motion JPEG"
        case "wmv1", "wmv2", "wmv3": return "Windows Media Video"
        case "vc-1", "wvc1": return "VC-1"
        case "theo": return "Theora"
        case "flv1": return "Flash Video"
        case "apcn", "apch", "apcs", "apco", "ap4h", "ap4x", "aprn", "aprh": return "Apple ProRes"
        default: return c.isEmpty ? "Unknown" : c
        }
    }

    private static func audioCodec(_ letters: String) -> String {
        let c = letters.trimmingCharacters(in: .whitespaces)
        switch c.lowercased() {
        case "aac", "mp4a": return "AAC"
        case "aach", "aacp": return "HE-AAC"
        case "ac-3", "a52": return "Dolby Digital (AC-3)"
        case "ec-3", "eac3": return "Dolby Digital Plus (E-AC-3)"
        case "mlp", "trhd": return "Dolby TrueHD"
        case "dts": return "DTS"
        case "alac": return "Apple Lossless"
        case "flac": return "FLAC"
        case "opus": return "Opus"
        case "vorb": return "Vorbis"
        case ".mp3", "mp3", "mpga": return "MPEG audio (MP3)"
        case "lpcm", "araw", "s16l", "s24l", "f32l": return "Uncompressed (PCM)"
        case "wma1", "wma2", "wmap": return "Windows Media Audio"
        default: return c.isEmpty ? "Unknown" : c
        }
    }
}

/// The File info panel: shown from the button beside Repeat, or by right-clicking a video in the list.
struct VideoFileInfoView: View {
    let url: URL
    let playing: Bool
    @ObservedObject private var queue = VideoQueue.shared
    @ViewState private var info: VideoFileInfo?
    @ViewState private var copied = false

    /// Read again when another video starts, the player changes, or VLC has found out more.
    private var key: String { "\(url.path)|\(playing)|\(queue.usingFast)|\(queue.usingVLC)|\(queue.duration > 0)|\(queue.audioOptions.count)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("File info").font(.headline)
                Spacer()
                Button(copied ? "Copied" : "Copy") { copy() }
                    .disabled(info == nil)
                    .help("Copy these details, without the folder, to paste into a message or a report")
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            if let info {
                Text(info.name).lineLimit(3).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                ForEach(info.sections) { section in
                    Divider()
                    Text(section.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(section.rows) { row in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(row.label).foregroundStyle(.secondary).frame(width: 90, alignment: .leading)
                            Text(row.value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .font(.callout)
                    }
                }
                if let note = info.note {
                    Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            }
        }
        .padding(16)
        .frame(width: 420)
        .task(id: key) {
            let found = await VideoFileInfo.load(url, VideoFileContext.now(for: url, playing: playing))
            if !Task.isCancelled { info = found }
        }
    }

    private func copy() {
        guard let info else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(info.text, forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
    }
}
