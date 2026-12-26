// The fast video engine for MP4 and MOV: exact-frame scrubbing, and speed changes without a pause.
//
// Taken from FFWD (https://github.com/Mstormer/FFWD), files Player/Engine.swift, Playback.swift, AudioOut.swift, Boost.swift,
// Codecs.swift and FFmpeg.swift (its two small lock classes only; no FFmpeg is used here).
// Copyright © 2026 Mstormer. Licensed under the GNU General Public License v3 or any later version; see LICENSE.
//
// Changed for Mizzle Video, December 2026: Matroska, FFmpeg, equalizer, spatial audio, output choice, Vivid HDR and ambient
// mode removed; Dolby Vision left to AVPlayer; volume boost up to 300%; `Evener` added for Mizzle's "even out loud and quiet
// parts"; everything marked for macOS 14.2 so the app itself still runs on macOS 13. FastPlayer.swift connects it to Mizzle.
//
// Comments that name an owner, a user or an issue number are FFWD's own history.

#if arch(arm64)
import AppKit
import AVFoundation
import AudioToolbox
import CoreAudio
import CoreMedia
import QuartzCore
import UniformTypeIdentifiers
import VideoToolbox

/// A value shared between the feed queue and the main thread.
@available(macOS 14.2, *)
final class Locked<T> {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T { get { lock.withLock { v } } set { lock.withLock { v = newValue } } }
}

/// An Int several threads read and one writes: lets a running decode notice a newer seek and stop.
@available(macOS 14.2, *)
final class Latest {
    private let lock = NSLock()
    private var v = 0
    var value: Int { lock.withLock { v } }
    @discardableResult func bump() -> Int { lock.withLock { v &+= 1; return v } }
}

@available(macOS 14.2, *)
extension Array {
    /// The same elements in storage of exactly their size: tables built by appending keep up to twice
    /// the room they need.
    var compacted: [Element] {
        Array(unsafeUninitializedCapacity: count) { b, n in n = b.initialize(from: self).1 }
    }
}

/// One video sample, in decode order.
@available(macOS 14.2, *)
struct Sample {
    var pts: Int64
    var dts: Int64
    var dur: Int64
    var offset: Int64
    var size: Int32
    var sync: Bool
    var droppable: Bool
}

/// A flat sample table for the video track plus a read-only mapping of the file,
/// so the scrub engine can hand raw samples to VideoToolbox with no demuxer in between.
@available(macOS 14.2, *)
final class MediaIndex {
    let samples: [Sample]          // decode order
    let byPTS: [Int32]             // decode indices sorted by presentation time
    let syncOf: [Int32]            // decode index of the sync sample governing each sample
    let timescale: Int32
    let format: CMVideoFormatDescription
    let duration: Double
    let frameDuration: Double
    private let base: UnsafeMutableRawPointer
    private let mappedLength: Int
    private let codec: CMVideoCodecType
    private let nalLen: Int
    /// HEVC: how many temporal sub-layers the stream says it has (hvcC), 0 when it doesn't say.
    private let temporalLayers: Int
    private let dropState: UnsafeMutablePointer<UInt8>   // 0 not read yet, 1 droppable, 2 referenced

    /// Files whose samples sit whole and contiguous at the offsets the sample cursor reports: MP4/MOV/3GP.
    /// MPEG program and transport streams (VOB, MPG, TS) split each frame into packets, so their ranges
    /// aren't a frame's bytes; those play through AVPlayer without an index.
    static func readsSamplesDirectly(_ url: URL) -> Bool {
        guard let t = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType ?? UTType(filenameExtension: url.pathExtension) else { return false }
        return [UTType.mpeg4Movie, .quickTimeMovie, UTType("public.3gpp"), UTType("public.3gpp2")].compactMap { $0 }.contains { t.conforms(to: $0) }
    }

    convenience init?(asset: AVURLAsset) async {
        guard Self.readsSamplesDirectly(asset.url),
              let track = try? await asset.loadTracks(withMediaType: .video).first,
              (try? await track.load(.canProvideSampleCursors)) == true,
              let fmt = try? await track.load(.formatDescriptions).first,
              let cursor = track.makeSampleCursorAtFirstSampleInDecodeOrder()
        else { return nil }
        let ts = (try? await track.load(.naturalTimeScale)) ?? 600
        let url = asset.url.standardizedFileURL.absoluteURL

        // room for every frame up front (growing a large table leaves the old copies with the allocator)
        let fps = Double((try? await track.load(.nominalFrameRate)) ?? 0)
        let secs = (try? await track.load(.timeRange))?.duration.seconds ?? 0
        var out: [Sample] = []
        out.reserveCapacity(fps > 0 && secs.isFinite ? Int(fps * secs * 1.02) + 64 : 1 << 16)
        func conv(_ t: CMTime) -> Int64 { t.convertScale(ts, method: .roundHalfAwayFromZero).value }
        let ownPath = url.standardizedFileURL.path
        var lastURL: URL?
        repeat {
            // external data refs: not supported (normalising a path per sample cost ~0.4 s on long files)
            let u = cursor.currentChunkStorageURL
            if u != lastURL { guard u?.standardizedFileURL.path == ownPath else { return nil }; lastURL = u }
            let r = cursor.currentSampleStorageRange
            guard r.length >= 0, r.length <= Int(Int32.max) else { return nil }   // a sample over 2 GB (corrupt stsz): AVPlayer instead of a trap
            let si = cursor.currentSampleSyncInfo
            out.append(Sample(pts: conv(cursor.presentationTimeStamp),
                              dts: conv(cursor.decodeTimeStamp),
                              dur: conv(cursor.currentSampleDuration),
                              offset: r.offset, size: Int32(r.length),
                              sync: si.sampleIsFullSync.boolValue,
                              droppable: si.sampleIsDroppable.boolValue))
        } while cursor.stepInDecodeOrder(byCount: 1) == 1
        self.init(url: url, samples: out, timescale: ts, format: fmt)
    }

    init?(url: URL, samples out: [Sample], timescale ts: Int32, format fmt: CMVideoFormatDescription) {
        var out = out
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        fstat(fd, &st)
        // a file cut short (an interrupted copy or download) lists frames past its end: reading them from the
        // mapping would crash, so the index stops where the data does (and so does the timeline)
        let size = Int64(st.st_size)
        if let cut = out.firstIndex(where: { $0.offset < 0 || $0.offset + Int64($0.size) > size }) { out.removeSubrange(cut...) }
        guard !out.isEmpty else { return nil }
        if !out.contains(where: { $0.sync }) { for i in out.indices { out[i].sync = true } }
        out[0].sync = true

        var sync = [Int32](repeating: 0, count: out.count)
        var last: Int32 = 0
        for i in out.indices { if out[i].sync { last = Int32(i) }; sync[i] = last }

        guard let p = mmap(nil, Int(st.st_size), PROT_READ, MAP_PRIVATE, fd, 0), p != MAP_FAILED else { return nil }

        // Container rarely flags non-reference frames; the first slice NAL header says. It's read lazily
        // (isDroppable): scanning every sample up front reads pages across the whole file, 0.5-2 s for 4K.
        // HEVC / Dolby Vision whose parameter sets sit only in the stream (an empty hvcC): VideoToolbox can't make a session from that
        let fmt = HEVCSets.inBand(fmt, first: out.first { $0.sync }.map { UnsafeRawBufferPointer(start: p + Int($0.offset), count: Int($0.size)) })
        let codec = CMFormatDescriptionGetMediaSubType(fmt)
        var nalLen: Int32 = 4
        if codec == kCMVideoCodecType_H264 {
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: nil, nalUnitHeaderLengthOut: &nalLen)
        } else if codec == kCMVideoCodecType_HEVC {
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: nil, nalUnitHeaderLengthOut: &nalLen)
        }
        self.codec = codec
        self.nalLen = Int(nalLen)
        let atoms = CMFormatDescriptionGetExtension(fmt, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
        temporalLayers = (atoms?["hvcC"] as? Data).flatMap { $0.count > 21 ? Int(($0[$0.startIndex + 21] >> 3) & 7) : nil } ?? 0
        dropState = .allocate(capacity: out.count)
        dropState.initialize(repeating: 0, count: out.count)

        samples = out.capacity > out.count + out.count / 8 ? out.compacted : out
        byPTS = out.indices.sorted { out[$0].pts < out[$1].pts }.map(Int32.init)
        syncOf = sync
        timescale = ts
        format = DisplayTone.format(fmt)          // so the decoded pictures aren't washed out (see DisplayTone)
        base = p
        mappedLength = Int(st.st_size)
        let lastS = out[Int(byPTS.last!)]
        let first = out[Int(byPTS[0])].pts
        startPTS = first
        duration = Double(lastS.pts + lastS.dur - first) / Double(ts)
        frameDuration = Double(out.map(\.dur).max() ?? 1) / Double(ts)
    }

    deinit { munmap(base, mappedLength); dropState.deallocate() }

    /// Nothing references this frame: skip it unless it's the one to show. Byte-sized entries, so the
    /// chase thread and the playback queue can both fill them in.
    func isDroppable(_ i: Int) -> Bool {
        let s = samples[i]
        if s.sync { return false }
        if s.droppable { return true }
        switch dropState[i] {
        case 1: return true
        case 2: return false
        default: break
        }
        var drop = false
        if codec == kCMVideoCodecType_H264 || codec == kCMVideoCodecType_HEVC {
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            var o = Int(s.offset)
            let end = min(o + Int(s.size), mappedLength)
            while o + nalLen + 2 <= end {
                var n = 0
                for k in 0..<nalLen { n = n << 8 | Int(bytes[o + k]) }
                let h = bytes[o + nalLen]
                if codec == kCMVideoCodecType_H264 {
                    let type = h & 0x1f
                    if type == 1 || type == 5 { drop = (h & 0x60) == 0; break }
                } else {
                    let type = (h >> 1) & 0x3f
                    // the "_N" picture types are unreferenced within their own temporal sub-layer only: higher
                    // sub-layers may still use them (120/240 fps iPhone video), so only the top layer's can go
                    let layer = Int(bytes[o + nalLen + 1] & 7)        // temporal id + 1
                    if type < 32 { drop = type <= 14 && type % 2 == 0 && temporalLayers > 0 && layer >= temporalLayers; break }
                }
                o += nalLen + n
            }
        }
        dropState[i] = drop ? 1 : 2
        return drop
    }

    /// The timeline's zero: the earliest picture.
    let startPTS: Int64

    /// Decode index of the frame on screen at `seconds` (the last frame starting at or before it). To the nearest tick,
    /// not down: a paused player reports its frame's exact start, which comes back a hair short in floating point and
    /// named the frame before, so a step forward from it went nowhere (owner, 2026-12-14).
    func frame(at seconds: Double) -> Int {
        let t = startPTS + Int64((seconds * Double(timescale)).rounded())
        var lo = 0, hi = byPTS.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if samples[Int(byPTS[mid])].pts <= t { lo = mid } else { hi = mid - 1 }
        }
        return Int(byPTS[lo])
    }

    /// Place in presentation order (0 = the first picture) of the frame on screen at `seconds`; the pictures are `byPTS.count`.
    func ordinal(at seconds: Double) -> Int {
        let t = startPTS + Int64((seconds * Double(timescale)).rounded())
        var lo = 0, hi = byPTS.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if samples[Int(byPTS[mid])].pts <= t { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    /// Presentation-order neighbour of a decode index.
    func step(_ d: Int, by n: Int) -> Int {
        guard let i = byPTS.firstIndex(of: Int32(d)) else { return d }
        return Int(byPTS[max(0, min(byPTS.count - 1, i + n))])
    }

    func seconds(_ d: Int) -> Double { Double(samples[d].pts - startPTS) / Double(timescale) }
    /// The middle of frame `d`'s own time on screen (up to the next picture in presentation order). A player sent here
    /// shows `d` itself: half the longest frame went past an 8 ms frame of a variable-rate screen recording into the
    /// next one, so a frame step jumped one more (owner, 2026-12-14).
    func middle(_ d: Int) -> Double {
        guard let i = byPTS.firstIndex(of: Int32(d)) else { return seconds(d) + frameDuration * 0.5 }
        let end = i + 1 < byPTS.count ? seconds(Int(byPTS[i + 1])) : seconds(d) + frameDuration
        return seconds(d) + max(0, end - seconds(d)) * 0.5
    }

    /// Sync sample a decode must start from to reach `d` (steps back one GOP for open-GOP leading pictures).
    func gopStart(for d: Int) -> Int {
        var g = Int(syncOf[d])
        if samples[d].pts < samples[g].pts, g > 0 { g = Int(syncOf[g - 1]) }
        return g
    }

    /// A decoder for this video, hardware where there is one, with pictures the display layers take as they are.
    /// Real time for playback; not for scrubbing, where every frame must come out.
    func makeSession(realTime: Bool) -> VTDecompressionSession? {
        let spec = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true] as CFDictionary
        let a: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true]
        let attrs = a as CFDictionary
        var s: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: spec,
                                           imageBufferAttributes: attrs, outputCallback: nil,
                                           decompressionSessionOut: &s) == noErr, let s else { return nil }
        VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: realTime ? kCFBooleanTrue : kCFBooleanFalse)
        return s
    }

    func sampleBuffer(_ d: Int) -> CMSampleBuffer? {
        let s = samples[d]
        guard let block = mappedBlock(base + Int(s.offset), Int(s.size)) else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: s.dur, timescale: timescale),
                                        presentationTimeStamp: CMTime(value: s.pts, timescale: timescale),
                                        decodeTimeStamp: CMTime(value: s.dts, timescale: timescale))
        var size = Int(s.size)
        var sb: CMSampleBuffer?
        CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                  sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                  sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb)
        return sb
    }
}

/// Opt-in event trace (MIZZLE_TRACE=/path) for finding out what the engine did; off in normal use.
@available(macOS 14.2, *)
enum Trace {
    static let fh: FileHandle? = {
        guard let p = ProcessInfo.processInfo.environment["MIZZLE_TRACE"] else { return nil }
        FileManager.default.createFile(atPath: p, contents: nil)
        return FileHandle(forWritingAtPath: p)
    }()
    static let q = DispatchQueue(label: "trace")
    static func log(_ s: @autoclosure () -> String) {
        guard let fh else { return }
        let line = String(format: "%.4f ", CACurrentMediaTime()) + s() + "\n"
        q.async { fh.write(line.data(using: .utf8)!) }
    }
}

/// Small LRU of decoded frames, bounded by bytes.
@available(macOS 14.2, *)
final class FrameCache {
    private var map: [Int: (CVPixelBuffer, UInt64)] = [:]
    private var tick: UInt64 = 0
    private(set) var bytes = 0
    let budget: Int
    init(budget: Int) { self.budget = budget }

    func peek(_ k: Int) -> CVPixelBuffer? { map[k]?.0 }

    func removeAll() { map = [:]; bytes = 0 }

    func get(_ k: Int) -> CVPixelBuffer? {
        guard let e = map[k] else { return nil }
        tick += 1; map[k] = (e.0, tick)
        return e.0
    }

    func put(_ k: Int, _ px: CVPixelBuffer) {
        if map[k] != nil { return }
        tick += 1
        map[k] = (px, tick)
        bytes += CVPixelBufferGetDataSize(px)
        while bytes > budget, let victim = map.min(by: { $0.value.1 < $1.value.1 }) {
            bytes -= CVPixelBufferGetDataSize(victim.value.0)
            map[victim.key] = nil
        }
    }
}

/// The scrub engine: a single decoder that continuously "chases" the latest target frame.
/// Moving the target never queues work; it just redirects the chase. Every decoded picture that is
/// closer to the current target than what's on screen gets shown, so the picture keeps moving even
/// when the exact frame is hundreds of decodes away (long-GOP camera footage).
@available(macOS 14.2, *)
final class ScrubEngine {
    let index: MediaIndex
    /// Called on the decode thread with a frame to display immediately.
    var onFrame: ((CVPixelBuffer, Int, _ exact: Bool) -> Void)?
    /// The chase could not produce this frame (decoder error); called on the chase thread.
    var onFail: ((Int) -> Void)?

    private let lock = NSLock()
    private var target = -1               // decode index we want on screen (-1: nothing asked for yet)
    private var gen = 0
    private var prefetchList: [Int] = []   // frames worth decoding ahead of time while idle
    private var idle = false               // player paused: the decoder is ours to use in the background
    private lazy var keyframes: [Int] = index.samples.indices.filter { index.samples[$0].sync }
    private let wake = DispatchSemaphore(value: 0)
    private var warmAsked = false, lastWarm = 0.0        // guarded by lock
    private var thread: Thread?
    private var alive = true

    /// One hardware decoder session positioned somewhere in the file. Two lanes let one chase the GOP under
    /// the pointer while the other pre-decodes the keyframe of the GOP the pointer is heading into, hiding the
    /// 15-20 ms a 4K keyframe takes to decode.
    private final class Lane {
        let session: VTDecompressionSession
        var gop = -1                       // sync sample this lane was last reset to
        var next = -1                      // next decode index to feed in that GOP
        var used = 0
        var broken = false                 // the decoder reported an error: rebuild before next use (guarded by outLock)
        init(_ s: VTDecompressionSession) { session = s }
    }

    // decode-thread state
    private var lanes: [Lane] = []
    private var tick = 0
    private var direction = 0              // +1 dragging forward, -1 backward (guarded by lock)
    private var lastSeekAt = 0.0           // when the target last moved (guarded by lock)
    private var prevSeekAt = 0.0           // the move before that (guarded by lock)

    /// The pointer is still moving: worth showing in-between pictures and pre-decoding the next GOP.
    /// Once it stops, every decode goes to reaching the exact frame. A lone seek (a click, a single skip)
    /// isn't motion: it goes straight to full batches, ~20 ms sooner to a deep frame.
    private var moving: Bool {
        lock.lock(); defer { lock.unlock() }
        let now = CACurrentMediaTime()
        // a run of seeks (a drag, a held key: its first repeat comes ~0.27 s after the press) is motion
        return now - lastSeekAt < 0.06 && lastSeekAt - prevSeekAt < 0.35
    }

    /// The pointer was released: stop treating the last seeks as motion.
    func settle() {
        lock.lock(); lastSeekAt = 0; prevSeekAt = 0; lock.unlock()
        wake.signal()
    }
    private var failedGen = -1
    private var retries = 0
    private var restartTarget = -1, restarts = 0      // fresh sessions started toward one frame without reaching it
    private var failedPrefetch = -1
    private var laneMisses = 0             // times in a row the system had no decoder to give
    // shared with VideoToolbox's output thread (guarded by outLock)
    private let outLock = NSLock()
    private var shown = -1                 // decode index currently on screen
    /// Decoded-frame cache. A 4K frame is ~15 MB, so this is the main memory cost of fast seeking.
    static let defaultCacheMB = 32
    private let cache = FrameCache(budget: ScrubEngine.defaultCacheMB << 20)

    init?(index: MediaIndex) {
        self.index = index
        guard let first = ScrubEngine.makeLane(index) else { return nil }
        VTDecompressionSessionInvalidate(first.session)
        let t = Thread { [weak self] in self?.run() }
        t.qualityOfService = .userInteractive
        t.name = "mizzle.chase"
        t.start()
    }

    /// Decoder sessions are created when seeking starts and released after a few idle seconds:
    /// each 4K session keeps a pool of decoded-frame buffers alive (~250 MB) for as long as it exists.
    private static func makeLane(_ index: MediaIndex) -> Lane? { index.makeSession(realTime: false).map(Lane.init) }

    private func ensureLanes(_ n: Int) {
        while lanes.count < n, let l = ScrubEngine.makeLane(index) {
            Trace.log("lane created (\(lanes.count + 1))")
            lanes.append(l)
        }
    }

    private func releaseLanes() {
        guard !lanes.isEmpty else { return }
        for l in lanes {
            VTDecompressionSessionWaitForAsynchronousFrames(l.session)
            VTDecompressionSessionInvalidate(l.session)
        }
        Trace.log("lanes released")
        lanes = []
    }

    /// Whether VideoToolbox will decode this stream at all (e.g. AV1 needs an M3 or later).
    static func canDecode(_ index: MediaIndex) -> Bool {
        // AV1 only has a hardware decoder on M3 and later; without one it goes to FFmpeg's dav1d, whatever a session create answers
        if CMFormatDescriptionGetMediaSubType(index.format) == kCMVideoCodecType_AV1, !VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) { return false }
        var s: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: index.format, decoderSpecification: nil,
                                           imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &s) == noErr,
              let s else { return false }
        VTDecompressionSessionInvalidate(s)
        return true
    }

    func stop() {
        lock.lock(); alive = false; lock.unlock()
        wake.signal()
    }

    deinit { lanes.forEach { VTDecompressionSessionInvalidate($0.session) } }

    /// Point the chase at a new frame (decode index). Returns immediately.
    func seek(frame d: Int) {
        Trace.log("seek \(d)")
        lock.lock()
        if d != target { direction = d > target ? 1 : -1 }
        prevSeekAt = lastSeekAt
        lastSeekAt = CACurrentMediaTime()
        target = d; gen &+= 1
        lock.unlock()
        wake.signal()
    }

    /// The scrub layer was cleared: show the target again even if it was already on screen.
    func redisplay() {
        outLock.lock(); shown = -1; outLock.unlock()
        lock.lock(); gen &+= 1; lock.unlock()
        wake.signal()
    }

    /// Frames the user is likely to ask for next (e.g. ±5 s). Decoded into the cache only while otherwise idle.
    func prefetch(_ frames: [Int]) {
        lock.lock(); prefetchList = frames; lock.unlock()
        wake.signal()
    }

    /// Allow background decoding (only while the player is paused, so playback never loses the decoder).
    /// Playback starting empties the cache: its 4K frames sit in the system decoder's memory (~12 MB
    /// each) and nothing uses them while playing. Pausing fills it again.
    func setIdle(_ on: Bool) {
        lock.lock(); idle = on; lock.unlock()
        if on { wake.signal() } else { outLock.lock(); cache.removeAll(); outLock.unlock() }
    }

    private func nextPrefetch() -> Int? {
        lock.lock(); let l = prefetchList, on = idle, t = target; lock.unlock()
        guard on else { return nil }
        outLock.lock(); defer { outLock.unlock() }
        if let p = l.first(where: { cache.peek($0) == nil }) { return p }
        // Then warm the keyframe cache outward from the playhead, so a drag across GOPs shows
        // every keyframe it crosses without decoding. Stop at 60% of the budget to leave room.
        guard cache.bytes < cache.budget * 6 / 10 else { return nil }
        guard t >= 0 else { return nil }
        let tp = index.samples[t].pts
        return keyframes.filter { cache.peek($0) == nil }
            .min { abs(index.samples[$0].pts - tp) < abs(index.samples[$1].pts - tp) }
    }

    private func isWanted(_ d: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return d == target || prefetchList.contains(d)
    }

    private func current() -> (Int, Int, Bool) {
        lock.lock(); defer { lock.unlock() }
        return (target, gen, alive)
    }

    private func shownFrame() -> Int { outLock.lock(); defer { outLock.unlock() }; return shown }

    private func distance(_ a: Int, _ b: Int) -> Int64 {
        abs(index.samples[a].pts - index.samples[b].pts)
    }

    /// Show `d` if it is closer to the current target than what's on screen. Caller holds outLock.
    private func offer(_ px: CVPixelBuffer, _ d: Int) {
        let t = current().0
        if shown >= 0, d != t, distance(d, t) >= distance(shown, t) { return }
        shown = d
        Trace.log("show \(d) target \(t)")
        onFrame?(px, d, d == t)
    }

    /// The pointer reached the timeline: a click is likely, so have a decoder session ready (created, never fed, so
    /// playback is undisturbed). It goes again after the usual idle wait. Asked at most every 0.5 s.
    func warm() {
        lock.lock()
        let now = CACurrentMediaTime()
        guard now - lastWarm > 0.5 else { lock.unlock(); return }
        lastWarm = now; warmAsked = true
        lock.unlock()
        wake.signal()
    }

    private func run() {
        while true {
            let (t, g, alive) = current()
            if !alive { return }
            lock.lock(); let warmNow = warmAsked; warmAsked = false; lock.unlock()
            if warmNow { ensureLanes(1) }
            if t < 0 {                                   // nothing asked for yet: don't decode on spec
                if wake.wait(timeout: .now() + 1.5) == .timedOut { releaseLanes() }
                continue
            }
            outLock.lock()
            let done = shown == t
            let cached = done ? nil : cache.get(t)
            if let cached { offer(cached, t) }
            outLock.unlock()
            if done || cached != nil || g == failedGen {
                if done, let p = nextPrefetch(), p != failedPrefetch {
                    chase(toward: p, gen: g, prefetching: true)
                } else if wake.wait(timeout: .now() + 1.5) == .timedOut {
                    releaseLanes()
                }
                continue
            }
            chase(toward: t, gen: g)
        }
    }

    private func feed(_ lane: Lane, _ d: Int) {
        guard let sb = index.sampleBuffer(d) else { return }
        let keep = index.samples[d].sync
        Trace.log("feed \(d)")
        let st = VTDecompressionSessionDecodeFrame(lane.session, sampleBuffer: sb, flags: [._EnableAsynchronousDecompression],
                                                   infoFlagsOut: nil) { [weak self, weak lane] status, _, image, _, _ in
            guard let self else { return }
            // A picture whose references lie before its keyframe (the leading pictures of an open GOP, common
            // in HandBrake's HEVC) can't be decoded from that keyframe; the session itself is fine and the
            // frames after it decode. Treating it as a dead session restarted the same GOP forever (2026-12-01).
            if status == kVTVideoDecoderReferenceMissingErr {
                Trace.log("reference missing at \(d)")
            } else if status != noErr {
                Trace.log("decode error \(status) at \(d)")
                self.outLock.lock(); lane?.broken = true; self.outLock.unlock()
            }
            guard status == noErr, let image else { return }
            Trace.log("out \(d)")
            self.outLock.lock()
            if keep || self.isWanted(d) { self.cache.put(d, image) }
            self.offer(image, d)
            self.outLock.unlock()
        }
        if st != noErr {
            Trace.log("decode refused \(st) at \(d)")
            outLock.lock(); lane.broken = true; outLock.unlock()
        }
    }

    /// Throw away sessions the decoder gave up on (e.g. after the hardware decoder reset); fresh ones follow.
    private func dropBrokenLanes() -> Bool {
        outLock.lock(); let bad = lanes.filter { $0.broken }; outLock.unlock()
        guard !bad.isEmpty else { return false }
        Trace.log("dropping \(bad.count) broken lanes")
        for l in bad { VTDecompressionSessionInvalidate(l.session) }
        lanes.removeAll { l in bad.contains { $0 === l } }
        return true
    }

    /// Feed a short batch toward `t`, then return so the run loop can notice a retarget.
    private func chase(toward t: Int, gen g: Int, prefetching: Bool = false) {
        let start = index.gopStart(for: t)
        // a session that keeps breaking before it gets to the frame: give up after three fresh starts instead of
        // restarting the GOP forever (nothing else would ever report the frame as reached or failed)
        if dropBrokenLanes() {
            if restartTarget == t { restarts += 1 } else { restartTarget = t; restarts = 1 }
            if restarts > 3 {
                restartTarget = -1; restarts = 0; retries = 0
                if prefetching { failedPrefetch = t } else if current().1 == g { failedGen = g; onFail?(t) }
                return
            }
        }
        ensureLanes(1)
        guard !lanes.isEmpty else {
            // no decoder to be had: a short wait and another go, then report it, rather than ask again without a pause
            laneMisses += 1
            Trace.log("no decoder (\(laneMisses))")
            if laneMisses < 5 { _ = wake.wait(timeout: .now() + 0.1); return }
            laneMisses = 0
            if prefetching { failedPrefetch = t } else if current().1 == g { failedGen = g; onFail?(t) }
            return
        }
        laneMisses = 0
        let lane: Lane
        if let l = lanes.first(where: { $0.gop == start && $0.next >= 0 && $0.next <= t }) {
            lane = l
        } else {
            // No drain: feeding a keyframe resets the session's references, and any stale pictures still
            // in flight lose the closest-to-target test in offer(). Retargeting costs nothing.
            lane = lanes.min { $0.used < $1.used }!
            Trace.log("reset gop \(start) target \(t)")
            lane.gop = start; lane.next = start
            outLock.lock()
            if let px = cache.get(start) { offer(px, start) }
            outLock.unlock()
        }
        tick += 1; lane.used = tick
        let live = moving
        let batch = live ? 4 : 12
        var fed = 0
        var i = lane.next
        while i <= t && fed < batch {
            // the user moved: drop speculation at once, but remember what this lane has already been fed;
            // feeding those frames again corrupts the decoder's references (HEVC reports bad data, -12909)
            if prefetching && current().0 != shownFrame() { lane.next = i; return }
            if i != t && index.isDroppable(i) { i += 1; continue }   // nothing references it and it isn't the goal
            feed(lane, i)
            fed += 1
            i += 1
        }
        // H.264 holds pictures back for B-frame reordering. Pull them out only while the pointer moves
        // (so in-between frames show); forcing it on a settled chase stalls the decoder pipeline.
        if fed > 0 && live { VTDecompressionSessionFinishDelayedFrames(lane.session) }
        lane.next = i
        if !prefetching && live { speculate(from: start, besides: lane) }
        if i > t {
            VTDecompressionSessionWaitForAsynchronousFrames(lane.session)
            outLock.lock()
            let reached = prefetching ? cache.get(t) != nil : shown == t
            outLock.unlock()
            if !reached {
                if dropBrokenLanes(), retries < 2 {
                    retries += 1                       // decoder error: start this frame over on a fresh session
                } else if prefetching {
                    failedPrefetch = t; retries = 0
                } else if current().1 == g {
                    failedGen = g; retries = 0
                    onFail?(t)
                }
            } else {
                retries = 0; restartTarget = -1; restarts = 0
            }
        }
    }

    /// While the pointer moves, put the other lane on the keyframe of the GOP it is heading into.
    private func speculate(from start: Int, besides active: Lane) {
        lock.lock(); let dir = direction; lock.unlock()
        guard dir != 0, let k = keyframes.firstIndex(of: start) else { return }
        let n = k + dir
        guard keyframes.indices.contains(n) else { return }
        let g = keyframes[n]
        guard !lanes.contains(where: { $0.gop == g }) else { return }
        ensureLanes(2)
        guard let spare = lanes.first(where: { $0 !== active }) else { return }
        Trace.log("speculate gop \(g)")
        spare.gop = g
        feed(spare, g)
        spare.next = g + 1
        VTDecompressionSessionFinishDelayedFrames(spare.session)
    }
}

@available(macOS 14.2, *)
enum HEVCSets {
    /// An HEVC or Dolby Vision description with no parameter sets in its hvcC gets them from the first keyframe (4-byte
    /// length-prefixed NAL units: VPS 32, SPS 33, PPS 34). The Dolby Vision record (dvcC/dvvC) and colour tags are kept.
    static func inBand(_ f: CMVideoFormatDescription, first: UnsafeRawBufferPointer?) -> CMVideoFormatDescription {
        let sub = CMFormatDescriptionGetMediaSubType(f)
        guard [kCMVideoCodecType_HEVC, 0x68657631, 0x64766831, 0x64766865].contains(sub), let first, first.count > 8 else { return f }   // hvc1 hev1 dvh1 dvhe
        let ext = (CMFormatDescriptionGetExtensions(f) as? [CFString: Any]) ?? [:]
        var atoms = (ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] as? [String: Any]) ?? [:]
        if let h = atoms["hvcC"] as? Data, h.count > 22, h[h.startIndex + 22] > 0 { return f }      // already has them
        var sets: [[UInt8]] = [], o = 0
        while o + 4 <= first.count, sets.count < 16 {
            let n = Int(first[o]) << 24 | Int(first[o + 1]) << 16 | Int(first[o + 2]) << 8 | Int(first[o + 3]); o += 4
            guard n > 1, n <= first.count - o else { break }
            let t = (first[o] >> 1) & 0x3F
            if t >= 32 && t <= 34, n <= 0xFFFF { sets.append(Array(first[o..<o + n])) }
            o += n
        }
        guard sets.count >= 3, let h = atoms["hvcC"] as? Data, h.count >= 23 else { return f }
        // the same record with the sets filled in: its 22-byte header (profile, level, length size) stays as the file wrote it
        var rec = [UInt8](h.prefix(22)); rec.append(UInt8(Set(sets.map { ($0[0] >> 1) & 0x3F }).count))
        for t: UInt8 in [32, 33, 34] {
            let group = sets.filter { ($0[0] >> 1) & 0x3F == t }
            guard !group.isEmpty else { continue }
            rec += [0x80 | t, UInt8(group.count >> 8), UInt8(group.count & 0xFF)]
            for g in group { rec += [UInt8(g.count >> 8), UInt8(g.count & 0xFF)] + g }
        }
        atoms["hvcC"] = Data(rec)
        var keep = ext
        keep[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = atoms
        keep[kCMFormatDescriptionExtension_VerbatimISOSampleEntry] = nil          // the file's own entry still has the empty record
        let code: CMVideoCodecType = sub == 0x64766831 || sub == 0x64766865 ? 0x64766831 : kCMVideoCodecType_HEVC   // dvh1 keeps the Dolby Vision decode
        var out: CMVideoFormatDescription?, d = CMVideoFormatDescriptionGetDimensions(f)
        guard CMVideoFormatDescriptionCreate(allocator: nil, codecType: code, width: d.width, height: d.height,
                                             extensions: keep as CFDictionary, formatDescriptionOut: &out) == noErr, let out else { return f }
        _ = d
        return out
    }
}

/// A block buffer over `n` bytes of a mapped file, not copied (whoever holds the mapping outlives the buffer).
@available(macOS 14.2, *)
func mappedBlock(_ p: UnsafeRawPointer, _ n: Int) -> CMBlockBuffer? {
    var block: CMBlockBuffer?
    guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: UnsafeMutableRawPointer(mutating: p), blockLength: n,
                                             blockAllocator: kCFAllocatorNull, customBlockSource: nil, offsetToData: 0,
                                             dataLength: n, flags: 0, blockBufferOut: &block) == noErr else { return nil }
    return block
}

/// How SDR pictures meet the display. Tagged BT.709 (or untagged), macOS converts the camera curve
/// scene-referred, which lifts shadows and mid-tones: video looks washed out next to IINA/mpv and VLC, which
/// put the encoded values on the display's own curve. Retagged, macOS does the same (measured with a grey
/// ramp: within 1 level of mpv on average, Bench/colortest). HDR (PQ, HLG) and unusual tags stay as they are.
/// Each path honours a different tag: software pictures the sRGB curve, VideoToolbox's a plain gamma.
@available(macOS 14.2, *)
enum DisplayTone {
    static let sdr: Set<String> = [kCVImageBufferTransferFunction_ITU_R_709_2 as String,
                                           kCVImageBufferTransferFunction_SMPTE_240M_1995 as String,
                                           kCVImageBufferTransferFunction_ITU_R_2020 as String]

    /// The stream's description for VideoToolbox: its pictures carry the description's colour tags, so
    /// playback and scrubbing both come out right.
    static func format(_ f: CMVideoFormatDescription) -> CMVideoFormatDescription {
        // 'hev1' (parameter sets may also sit in the stream) is HEVC all the same, but VideoToolbox makes no session for that
        // code: 4K HDR10+ files tagged so went to software decoding. Same description under the plain HEVC code.
        // 'dvhe' is Dolby Vision's 'hev1': plain 'dvh1' keeps the Dolby Vision decode (profile 5 needs it, or the colours go green)
        if CMFormatDescriptionGetMediaSubType(f) == 0x64766865 {   // 'dvhe'
            var out: CMVideoFormatDescription?, d = CMVideoFormatDescriptionGetDimensions(f)
            if CMVideoFormatDescriptionCreate(allocator: nil, codecType: 0x64766831, width: d.width, height: d.height,      // 'dvh1'
                                              extensions: CMFormatDescriptionGetExtensions(f), formatDescriptionOut: &out) == noErr, let out { _ = d; return format(out) }
        }
        if CMFormatDescriptionGetMediaSubType(f) == 0x68657631 {   // 'hev1'
            var out: CMVideoFormatDescription?, d = CMVideoFormatDescriptionGetDimensions(f)
            if CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_HEVC, width: d.width, height: d.height,
                                              extensions: CMFormatDescriptionGetExtensions(f), formatDescriptionOut: &out) == noErr, let out { _ = d; return format(out) }
        }
        if let t = CMFormatDescriptionGetExtension(f, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String,
           !sdr.contains(t) { return f }
        var ext = (CMFormatDescriptionGetExtensions(f) as? [CFString: Any]) ?? [:]
        ext[kCMFormatDescriptionExtension_TransferFunction] = kCVImageBufferTransferFunction_UseGamma
        ext[kCMFormatDescriptionExtension_GammaLevel] = 2.2
        var out: CMVideoFormatDescription?
        let d = CMVideoFormatDescriptionGetDimensions(f)
        guard CMVideoFormatDescriptionCreate(allocator: nil, codecType: CMFormatDescriptionGetMediaSubType(f), width: d.width, height: d.height,
                                             extensions: ext as CFDictionary, formatDescriptionOut: &out) == noErr, let out else { return f }
        return out
    }

}

@available(macOS 14.2, *)
extension CALayer {
    /// PQ and HLG pictures shown with the display's extra brightness and macOS's tone mapping, as AVPlayer does; SDR is unchanged.
    func allowHDR() {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) { preferredDynamicRange = .high; return }
        #endif
        wantsExtendedDynamicRangeContent = true
    }
}

// MARK: - Sound

/// Audio for NativePlayback, from wherever the file keeps it. Used on the player's feed queue only.
@available(macOS 14.2, *)
protocol AudioSource: AnyObject {
    var format: CMAudioFormatDescription { get }
    /// Start over from just before `seconds` (on the video's timeline).
    func reset(at seconds: Double)
    /// The next buffer to play, or nil at the end.
    func next() -> CMSampleBuffer?
    /// How far decoded audio runs behind the buffers' timestamps (encoder priming, Opus pre-skip), seconds.
    var codecDelay: Double { get }
}

@available(macOS 14.2, *)
extension AudioSource { var codecDelay: Double { 0 } }

/// MP4/MOV audio decoded to PCM by AVAssetReader (a new reader per seek), which also applies the file's
/// priming and edit lists, so every buffer's time is exact.
@available(macOS 14.2, *)
final class AssetAudio: AudioSource {
    let format: CMAudioFormatDescription
    private let asset: AVURLAsset
    private let track: AVAssetTrack
    private let shift: CMTime                      // movie time → the video's media timeline (edit lists)
    private let settings: [String: Any]
    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?

    init?(asset: AVURLAsset, track: AVAssetTrack, format source: CMAudioFormatDescription, shift: CMTime) {
        guard let d = CMAudioFormatDescriptionGetStreamBasicDescription(source)?.pointee, d.mSampleRate > 0, d.mChannelsPerFrame > 0 else { return nil }
        // interleaved Float32 at the track's own rate and channel count, keeping its channel layout
        var asbd = AudioStreamBasicDescription(mSampleRate: d.mSampleRate, mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                               mBytesPerPacket: 4 * d.mChannelsPerFrame, mFramesPerPacket: 1,
                                               mBytesPerFrame: 4 * d.mChannelsPerFrame, mChannelsPerFrame: d.mChannelsPerFrame,
                                               mBitsPerChannel: 32, mReserved: 0)
        var size = 0
        let layout = CMAudioFormatDescriptionGetChannelLayout(source, sizeOut: &size)
        var f: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: layout != nil ? size : 0, layout: layout,
                                             magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &f) == noErr,
              let f else { return nil }
        var s: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                                AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
                                AVSampleRateKey: d.mSampleRate, AVNumberOfChannelsKey: Int(d.mChannelsPerFrame)]
        if let layout { s[AVChannelLayoutKey] = Data(bytes: layout, count: size) }
        settings = s
        format = f
        self.asset = asset
        self.track = track
        self.shift = shift
    }

    func reset(at seconds: Double) {
        reader?.cancelReading()
        reader = nil; output = nil
        guard let r = try? AVAssetReader(asset: asset) else { return }
        let o = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        o.alwaysCopiesSampleData = false
        guard r.canAdd(o) else { return }
        r.add(o)
        let start = CMTimeSubtract(CMTime(seconds: max(0, seconds), preferredTimescale: 90000), shift)
        r.timeRange = CMTimeRange(start: CMTimeMaximum(.zero, start), end: .positiveInfinity)
        guard r.startReading() else { return }
        reader = r; output = o
    }

    func next() -> CMSampleBuffer? {
        guard let sb = output?.copyNextSampleBuffer() else { return nil }
        guard shift != .zero else { return sb }
        var info = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: max(1, CMSampleBufferGetNumSamples(sb)))
        var n = 0
        guard CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: info.count, arrayToFill: &info, entriesNeededOut: &n) == noErr else { return sb }
        for i in 0..<n { info[i].presentationTimeStamp = CMTimeAdd(info[i].presentationTimeStamp, shift); info[i].decodeTimeStamp = .invalid }
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sb, sampleTimingEntryCount: n, sampleTimingArray: &info, sampleBufferOut: &out)
        return out ?? sb
    }
}

/// Evens out loud and quiet parts, the way `VideoAudioBoost` does for the videos AVPlayer plays (the same sums, on the
/// sound just before it is scheduled, so a change is heard about half a second later). Used on the audio queue only.
@available(macOS 14.2, *)
final class Evener {
    private var envelope: Float = 0.1
    private var smoothGain: Float = 1

    func process(_ b: AVAudioPCMBuffer) {
        let even = VideoAudioBoost.level
        guard even || abs(smoothGain - 1) > 0.001, let channels = b.floatChannelData, !b.format.isInterleaved else { return }
        let n = Int(b.frameLength), count = Int(b.format.channelCount)
        guard n > 0, count > 0 else { return }
        var target: Float = 1
        if even {
            var sum: Float = 0
            for c in 0..<count { let p = channels[c]; for i in 0..<n { sum += p[i] * p[i] } }
            let rms = (sum / Float(n * count)).squareRoot()
            envelope += (rms - envelope) * (rms > envelope ? 0.3 : 0.02)
            if envelope > 0.0005 { target = min(4, max(0.25, 0.1 / envelope)) }
        }
        let from = smoothGain
        smoothGain += (target - smoothGain) * 0.2
        let step = (smoothGain - from) / Float(n)               // glide across the buffer, so changes don't click
        for c in 0..<count {
            let p = channels[c]
            var g = from
            for i in 0..<n {
                g += step
                let s = p[i] * g, a = abs(s)
                p[i] = a <= 0.8 ? s : (s < 0 ? -1 : 1) * (0.8 + 0.2 * tanhf((a - 0.8) / 0.2))
            }
        }
    }
}

/// Volume past 100% (up to 300%) is Mizzle's own gain, never the Mac's volume. Behind a peak limiter, so the extra
/// level can't clip. Below 100% nothing here is in the signal path (the unit is bypassed).
@available(macOS 14.2, *)
enum Boost {
    static let maxVolume: Float = 3
    static func decibels(_ v: Float) -> Float { v > 1 ? 20 * log10(min(v, maxVolume)) : 0 }

    /// Apple's peak limiter as an engine unit (pre-gain set by `apply`), bypassed until the volume goes past 100%.
    static func makeLimiter() -> AVAudioUnitEffect {
        let d = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_PeakLimiter,
                                          componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        let u = AVAudioUnitEffect(audioComponentDescription: d)
        u.bypass = true
        return u
    }
    static func apply(_ v: Float, to u: AVAudioUnitEffect) {
        let db = decibels(v)
        u.bypass = db == 0
        guard db != 0 else { return }
        AudioUnitSetParameter(u.audioUnit, kLimiterParam_PreGain, kAudioUnitScope_Global, 0, db, 0)
        // 1 ms attack (its look-ahead is added latency: a long one would put the sound behind the picture), slow release:
        // loud sound at 200% comes out near full scale rather than pumped down by a quick release
        AudioUnitSetParameter(u.audioUnit, kLimiterParam_AttackTime, kAudioUnitScope_Global, 0, 0.001, 0)
        AudioUnitSetParameter(u.audioUnit, kLimiterParam_DecayTime, kAudioUnitScope_Global, 0, 0.06, 0)
    }
}

// Audio through AVAudioEngine instead of AVSampleBufferAudioRenderer. The renderer re-primes on every rate
// change and holds the render clock for 40-140 ms (AVPlayer does the same); a time-pitch unit changes rate
// between two render cycles. So: decode here, play through player node → time pitch → output, and let the
// video clock follow what is being heard.

/// An AudioSource's buffers (compressed or PCM) as PCM in one fixed format, starting exactly at the time
/// asked for. Used on one queue only.
@available(macOS 14.2, *)
final class AudioDecoder {
    let output: AVAudioFormat
    private let source: AudioSource
    private let input: AVAudioFormat
    private let converter: AVAudioConverter
    private var pending: CMSampleBuffer?
    private var next: Double?                       // media time of the next frame out
    private var skip = 0                            // frames still to drop to land on the target
    private var target = 0.0
    private(set) var ended = false

    init?(_ source: AudioSource) {
        let input = AVAudioFormat(cmAudioFormatDescription: source.format)
        let sr = input.sampleRate
        let ch = input.channelCount
        guard sr > 0, ch > 0 else { return nil }
        let out: AVAudioFormat?
        if ch > 2, let layout = input.channelLayout {
            out = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr, interleaved: false, channelLayout: layout)
        } else {
            out = AVAudioFormat(standardFormatWithSampleRate: sr, channels: ch)
        }
        guard let out, let conv = AVAudioConverter(from: input, to: out) else { return nil }
        conv.primeMethod = .normal                 // no codec latency added: output lines up with its input
        self.source = source
        self.input = input
        output = out
        converter = conv
    }

    func reset(at seconds: Double) {
        converter.reset()
        source.reset(at: max(0, seconds - 0.1))
        pending = nil
        next = nil
        target = seconds
        skip = 0
        ended = false
    }

    /// Up to `frames` of audio from the target on, or nil at the end.
    func read(_ frames: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        while !ended {
            guard let out = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: frames) else { return nil }
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { [self] _, outStatus in
                // after the first source buffer the converter is fed again until the output buffer is full
                guard let sb = pending ?? source.next() else { outStatus.pointee = .endOfStream; return nil }
                pending = nil
                guard let buf = Self.buffer(sb, input) else { outStatus.pointee = .noDataNow; return nil }
                if next == nil {
                    // a broken timestamp is taken as the target: Int() of NaN or infinity would trap
                    let t = CMSampleBufferGetPresentationTimeStamp(sb).seconds - source.codecDelay
                    next = t.isFinite ? t : target
                    skip = Int(min(1e9, max(0, ((target - next!) * output.sampleRate).rounded())))
                }
                outStatus.pointee = .haveData
                return buf
            }
            if status == .endOfStream || status == .error { ended = true }
            guard out.frameLength > 0 else { if status == .endOfStream || status == .error { return nil }; continue }
            if skip > 0 {
                let drop = min(skip, Int(out.frameLength))
                skip -= drop
                next = next.map { $0 + Double(drop) / output.sampleRate }
                if drop == Int(out.frameLength) { continue }
                Self.dropFront(out, drop)
            }
            next = next.map { $0 + Double(out.frameLength) / output.sampleRate }
            return out
        }
        return nil
    }

    private static func dropFront(_ b: AVAudioPCMBuffer, _ n: Int) {
        guard let d = b.floatChannelData else { return }
        let left = Int(b.frameLength) - n
        for c in 0..<Int(b.format.channelCount) { memmove(d[c], d[c] + n, left * MemoryLayout<Float>.size) }
        b.frameLength = AVAudioFrameCount(left)
    }

    /// A CMSampleBuffer as the converter's input: PCM copied into a PCM buffer, anything else as packets.
    private static func buffer(_ sb: CMSampleBuffer, _ f: AVAudioFormat) -> AVAudioBuffer? {
        let n = CMSampleBufferGetNumSamples(sb)
        guard n > 0 else { return nil }
        if f.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM {   // also 24-bit, 8-bit and big-endian PCM (commonFormat .otherFormat)
            guard let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(n)) else { return nil }
            b.frameLength = AVAudioFrameCount(n)
            guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sb, at: 0, frameCount: Int32(n), into: b.mutableAudioBufferList) == noErr else { return nil }
            return b
        }
        guard let block = CMSampleBufferGetDataBuffer(sb) else { return nil }
        let bytes = CMBlockBufferGetDataLength(block)
        var count = 0
        var descs: UnsafePointer<AudioStreamPacketDescription>?
        CMSampleBufferGetAudioStreamPacketDescriptionsPtr(sb, packetDescriptionsPointerOut: &descs, sizeOut: &count)
        let packets = descs != nil ? count / MemoryLayout<AudioStreamPacketDescription>.size : n
        let b = AVAudioCompressedBuffer(format: f, packetCapacity: AVAudioPacketCount(packets), maximumPacketSize: bytes)
        CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes, destination: b.data)
        b.byteLength = UInt32(bytes)
        b.packetCount = AVAudioPacketCount(packets)
        if let descs, let out = b.packetDescriptions { out.update(from: descs, count: packets) }
        else if let out = b.packetDescriptions, packets == 1 { out.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(bytes)) }
        return b
    }
}

/// Plays an AudioDecoder through player node → time pitch → main mixer, keeping about half a second
/// scheduled. Rate, volume and mute change without a gap. Used on its owner's queue, except where noted.
@available(macOS 14.2, *)
final class AudioOut {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let pitch = AVAudioUnitTimePitch()
    private let limiter = Boost.makeLimiter()                 // volume past 100%: gain behind a peak limiter (bypassed below)
    private let evener = Evener()                              // "Even out loud and quiet parts"
    private let decoder: AudioDecoder
    private let q: DispatchQueue
    private var gen = 0
    private var start = 0.0                         // media time of node sample 0 since the last reset
    private var paused = false                      // the output dropped what it held; start again from the pictures
    private var scheduled = 0.0                     // seconds scheduled since the last reset
    private let pos = Locked((start: 0.0, scheduled: 0.0))   // start and scheduled as one pair, for `heard` on other threads
    private var observer: NSObjectProtocol?
    /// Rate, volume and mute (any thread); plus when playing started and each rate change since, in host
    /// seconds, to know how much audio is still on its way to the speakers.
    private let state = Locked((rate: Float(1), volume: Float(1), muted: false, playing: false, since: 0.0, history: [(Double, Double)]()))
    private let edit = NSLock()                     // held across each read-change-write of `state` (main and aq both write it)
    private func change(_ f: (inout (rate: Float, volume: Float, muted: Bool, playing: Bool, since: Double, history: [(Double, Double)])) -> Void) {
        edit.withLock { var s = state.value; f(&s); state.value = s }
    }
    /// Asked for the current video time when the output device changes (the engine restarts there).
    var resumeTime: (() -> Double)?

    init?(source: AudioSource, queue: DispatchQueue) {
        guard let d = AudioDecoder(source) else { return nil }
        let began = CACurrentMediaTime()
        decoder = d
        q = queue
        engine.attach(node)
        engine.attach(pitch)
        engine.attach(limiter)
        engine.connect(node, to: pitch, format: d.output)
        engine.connect(pitch, to: limiter, format: d.output)
        engine.connect(limiter, to: engine.mainMixerNode, format: d.output)
        engine.prepare()
        guard (try? engine.start()) != nil else { return nil }
        engine.pause()                              // runs only while playing
        Trace.log(String(format: "audio engine made in %.1f ms%@", (CACurrentMediaTime() - began) * 1000, Thread.isMainThread ? " (main thread)" : ""))
        // headphones in or out, another output picked: the engine stops; pick up where the picture is
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            self?.q.async {
                guard let self else { return }
                let was = self.state.value.playing
                self.reset(at: self.resumeTime?() ?? self.start)
                if was { self.play() }
            }
        }
    }

    deinit {
        if let o = observer { NotificationCenter.default.removeObserver(o) }
        node.stop()
        engine.stop()
    }

    static func now() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

    /// From when audio is pulled to when it's heard: the time-pitch unit's buffer plus the output's.
    /// Every unit in the chain counts (owner 2026-12-18: sound half a second behind the picture after resuming): the limiter
    /// adds its own delay, which only the time-pitch's was counted before.
    var latency: Double {
        engine.outputNode.presentationLatency + pitch.auAudioUnit.latency + limiter.auAudioUnit.latency
    }

    /// From any thread.
    var rate: Float {
        get { state.value.rate }
        set {
            change { s in
                s.rate = newValue
                s.history.append((Self.now(), Double(newValue)))
                if s.history.count > 16 { s.history.removeFirst(s.history.count - 16) }
            }
            pitch.rate = newValue
        }
    }
    var volume: Float {
        get { state.value.volume }
        set { change { $0.volume = newValue }; applyVolume() }
    }
    var isMuted: Bool {
        get { state.value.muted }
        set { change { $0.muted = newValue }; applyVolume() }
    }
    private func applyVolume() {
        let s = state.value
        engine.mainMixerNode.outputVolume = s.muted ? 0 : min(1, s.volume)
        Boost.apply(s.volume, to: limiter)
    }

    /// Drop everything and get ready to play from `seconds` (media time). Before the start of the sound (a negative time: the
    /// sound is delayed and the picture is near its beginning) that long a silence plays first, so the sound is late and not early.
    func reset(at seconds: Double) {
        gen &+= 1
        paused = false
        node.stop()
        pitch.reset(); limiter.reset()              // or what the time-pitch unit still held from before (85 ms) comes out first: a stutter of the old place (issue 11)
        decoder.reset(at: max(0, seconds))
        start = seconds
        scheduled = 0
        let g = gen
        if seconds < 0, let quiet = Self.silence(-seconds, decoder.output) {
            schedule(quiet, g)
        }
        fill(gen)
    }

    private static func silence(_ seconds: Double, _ format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let frames = AVAudioFrameCount(min(seconds, 60) * format.sampleRate)
        guard frames > 0, let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        b.frameLength = frames
        for buf in UnsafeMutableAudioBufferListPointer(b.mutableAudioBufferList) { if let d = buf.mData { memset(d, 0, Int(buf.mDataByteSize)) } }
        return b
    }

    func play() {
        idleGen &+= 1
        if paused { reset(at: resumeTime?() ?? start) }
        if !engine.isRunning { try? engine.start() }
        node.play()
        change { s in
            s.playing = true
            s.since = Self.now()
            s.history = [(s.since, Double(s.rate))]
        }
    }

    /// The output keeps running (silent) for a while after a pause: stopping it lets Bluetooth headphones drop their link, and
    /// waking it again took about half a second on AirPods, so the sound came that late after the picture (owner 2026-12-18).
    private var idleGen = 0
    func pause() {
        change { $0.playing = false }
        paused = true
        node.pause()
        idleGen &+= 1; let g = idleGen
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, self.idleGen == g, self.paused else { return }
            self.engine.pause()
        }
    }

    func stop() {
        gen &+= 1
        change { $0.playing = false }
        node.stop()
        engine.stop()
    }

    /// Top up the scheduled audio on the owner's queue (after a rate change).
    func topUp() { q.async { [self] in fill(gen) } }

    /// Keep about half a second (at the current rate) scheduled; each consumed buffer asks for more. (Buffers are 4096 frames, so this is about a dozen calls a second.)
    private func fill(_ g: Int) {
        guard g == gen else { return }
        let ahead = 0.5 * Double(max(1, rate))
        while scheduled - played < ahead {
            guard let b = decoder.read(4096) else { break }
            evener.process(b)
            schedule(b, g)
        }
        pos.value = (start, scheduled)
    }

    /// Queue `b` on the node and count it in `scheduled`; once consumed it asks for more.
    private func schedule(_ b: AVAudioPCMBuffer, _ g: Int) {
        scheduled += Double(b.frameLength) / decoder.output.sampleRate
        node.scheduleBuffer(b, completionCallbackType: .dataConsumed) { [weak self] _ in self?.q.async { self?.fill(g) } }
    }

    /// Seconds of audio the node has handed on since the last reset.
    private var played: Double {
        guard let t = node.lastRenderTime, let p = node.playerTime(forNodeTime: t) else { return 0 }
        return Double(p.sampleTime) / p.sampleRate
    }

    /// The media time being heard now (any thread): what the node has handed on, less what is still in the
    /// time-pitch unit and the output, which went in at the rates of the last `latency` seconds. Nil until
    /// the first audio reaches the speakers, and after the end.
    var heard: Double? {
        let s = state.value, (start, scheduled) = pos.value
        let now = Self.now(), l = latency
        guard s.playing, now - s.since > l, let t = node.lastRenderTime, t.isSampleTimeValid,
              let p = node.playerTime(forNodeTime: t), p.sampleTime > 0 else { return nil }
        let pulled = Double(p.sampleTime) / p.sampleRate
        guard pulled < scheduled else { return nil }          // ran out (end of the track)
        // media seconds pulled during the last `l` seconds = the integral of the rate over that window
        var inFlight = 0.0, until = now
        for (h, r) in s.history.reversed() {
            let from = max(h, now - l)
            if until > from { inFlight += (until - from) * r }
            until = min(until, h)
            if h <= now - l { break }
        }
        return start + pulled - inFlight
    }
}

/// AudioOut for a player whose pictures run on a render synchronizer: audio calls go through their own
/// queue in the order made, and the picture clock starts and changes speed when the sound does (the
/// output is up to a quarter second behind), then `steer` keeps it there.
@available(macOS 14.2, *)
final class SyncedAudio {
    private let out: AudioOut
    private let aq = DispatchQueue(label: "mizzle.audio", qos: .userInitiated)
    private let sync: AVSampleBufferRenderSynchronizer
    private let calm = Locked(0.0)                  // host time before which steering waits (just started/changed)

    init?(source: AudioSource, sync: AVSampleBufferRenderSynchronizer) {
        guard let o = AudioOut(source: source, queue: aq) else { return nil }
        out = o
        self.sync = sync
        o.resumeTime = { [delay] in sync.currentTime().seconds - delay.value }       // the sound runs `delay` behind the picture
    }

    /// Audio delay in seconds (positive: the sound comes later than its picture). The sound is read from `delay`
    /// earlier than the picture's time, and steering holds the picture clock that far ahead of what is heard.
    private let delay = Locked(0.0)
    func reset(at seconds: Double) { let d = delay.value; aq.async { [out] in out.reset(at: seconds - d) } }

    /// A new delay while stopped or playing: from the picture's current time, `playing` carries on.
    func setDelay(_ d: Double, at seconds: Double, playing: Bool, rate r: Float) {
        delay.value = d
        calm.value = AudioOut.now() + 1
        // playing: the picture clock stops while the sound is set up again and starts when it is heard, as play() does; if it ran on,
        // it would be ahead of the new sound and steering would pull it back in one jump a second later
        if playing { pending.bump(); sync.setRate(0, time: sync.currentTime()) }
        aq.async { [out] in
            out.reset(at: seconds - d)
            if playing { out.play() }
        }
        if playing { clockFollows(r) }
    }
    func pause() { pending.bump(); aq.async { [out] in out.pause() } }
    func stop() { aq.sync { out.stop() } }
    var volume: Float { get { out.volume } set { out.volume = newValue } }
    var isMuted: Bool { get { out.isMuted } set { out.isMuted = newValue } }

    private let clockQ = DispatchQueue(label: "mizzle.audio.clock", qos: .userInteractive)
    private let pending = Latest()                  // newest scheduled picture-clock change

    /// Start the sound now and the pictures when it is heard (call where any reset is already queued).
    func play(rate r: Float) {
        out.rate = r
        aq.async { [out] in out.play() }
        clockFollows(r)
    }

    /// Play pressed: the pictures move at once and the sound is read from `latency` further on, so what is heard lines up with them
    /// (issue 11: the picture waited for the sound to be heard, about a quarter second; that much sound is skipped instead).
    func playNow(rate r: Float) {
        out.rate = r
        let lead = out.latency * Double(r), d = delay.value, t = sync.currentTime()
        pending.bump()
        calm.value = AudioOut.now() + out.latency + 0.5
        sync.setRate(r, time: t)
        aq.async { [out] in out.reset(at: t.seconds + lead - d); out.play() }
    }

    /// New speed: the time-pitch unit takes it at once; the pictures change when that audio is heard,
    /// so they never run ahead of or behind the sound.
    func setRate(_ r: Float, playing: Bool) {
        out.rate = r
        // faster, the scheduled sound drains sooner: top it up now rather than when its next buffer is consumed
        out.topUp()
        guard playing else { return }
        clockFollows(r)
    }

    /// The picture clock takes rate `r` once the sound now going out is heard.
    private func clockFollows(_ r: Float) { later(out.latency) { [sync] in sync.setRate(r, time: sync.currentTime()) } }

    /// Paused or seeking: forget picture-clock changes still waiting.
    func cancelClock() { pending.bump() }

    private func later(_ delay: Double, _ change: @escaping () -> Void) {
        let g = pending.bump()
        calm.value = AudioOut.now() + delay + 0.5
        clockQ.asyncAfter(deadline: .now() + delay) { [pending] in if g == pending.value { change() } }
    }

    /// Every half second while playing: nudge the picture clock (at most 1%) toward the audio being heard;
    /// move it outright only when far apart (an output change).
    func steer(rate r: Float) {
        guard r > 0, AudioOut.now() > calm.value, sync.rate > 0, let heard = out.heard else { return }
        let drift = heard + delay.value - sync.currentTime().seconds
        if abs(drift) > 0.25 {
            sync.setRate(r, time: CMTime(seconds: heard + delay.value, preferredTimescale: 1_000_000_000))
        } else {
            sync.rate = r * Float(1 + max(-0.01, min(0.01, drift * 2)))
        }
    }
}

// MARK: - Playback

/// Video decoded here into a sample-buffer display layer on a render synchronizer; audio through
/// SyncedAudio (AVAudioEngine), which the synchronizer follows. Speed changes are instant on both.
@available(macOS 14.2, *)
final class NativePlayback {
    private let index: MediaIndex
    private let origin: Int64, timescale: Int32
    private let display = AVSampleBufferDisplayLayer()
    private var sound: SyncedAudio?
    private let sync = AVSampleBufferRenderSynchronizer()
    private let q = DispatchQueue(label: "mizzle.native.feed", qos: .userInitiated)
    private let audioSource: AudioSource?
    private var vNext = 0                          // decode index of next video sample to enqueue
    private var hideBefore: Int64 = .min           // video pts below this are decoded but not shown (exact seek)
    private var gen = 0
    private var flushedGen = -1                    // generation whose renderer flush has completed
    private var endTimer: Timer?
    private(set) var isPlaying = false
    private var rate: Float = 1
    let duration: Double
    var onEnd: (() -> Void)?
    /// The hardware decoder turned down a run of frames (damaged data): it shows nothing more until the next
    /// keyframe, so Mizzle hands the file to AVPlayer. Called once, on main.
    var onDamaged: (() -> Void)?
    private var badFrames = 0
    // Video is decoded here rather than inside the display layer, so only a few frames are ever queued
    // (the layer decodes up to a second ahead: ~280 MB of 4K pictures). Everything below is on q.
    private var session: VTDecompressionSession?
    private var outFormat: CMVideoFormatDescription?
    private var inflight = 0                       // handed to the decoder, not out yet (this generation)
    private var queued: [Int64] = []               // pts of pictures the layer holds that aren't on screen yet
    // The decoder can hand B-frames back out of display order, and the layer drops a picture that arrives
    // behind a later one (15% of frames at 4x on H.264). Pictures wait here until nothing earlier is still out.
    private var outstanding: [Int64] = []          // pts of frames handed to the decoder, not out yet
    private var reorder: [(pts: Int64, time: CMTime, image: CVImageBuffer)] = []
    private var pumpPending = false
    private var targetQueuedGen = -1               // generation whose exact-seek target has reached the layer
    private var sessionBroken = false
    private var sessionMisses = 0                  // times in a row the system had no decoder to give
    private var sessionRetry = false               // another go is already planned
    private var closed = false
    private var lastDecoded = 0.0                  // host time the decoder last gave a picture
    private let fps: Double
    /// Constant-rate video stored with coarse timestamps (Matroska's are whole milliseconds: 33, 34, 33…)
    /// gets presentation times on an even grid; at 4x the uneven ones beat against a 120 Hz display.
    private let grid: (first: Int64, step: Double)?

    var layer: CALayer { display }

    init(index: MediaIndex, audio source: AudioSource?) {
        self.index = index
        origin = index.startPTS
        timescale = index.timescale
        duration = index.duration
        audioSource = source
        let n = index.byPTS.count
        let first = index.samples[Int(index.byPTS[0])].pts
        var step = n > 1 ? Double(index.samples[Int(index.byPTS[n - 1])].pts - first) / Double(n - 1) : 0
        // constant rate: every timestamp within a quarter frame of the grid (checked over the first 600)
        let cfr = step > 0 && (0..<min(n, 600)).allSatisfy {
            abs(Double(index.samples[Int(index.byPTS[$0])].pts - first) - Double($0) * step) < step / 4
        }
        // the measured spacing comes from the frames read so far (a big Matroska file: its first 40 s) and is off by a fraction of a
        // microsecond, which adds up: about 20 minutes in, two frames snapped to one place and one was dropped, again and again
        // (issue 10, a 24 fps WEB MKV; 2000 frames in two hours, simulated). A standard rate is used exactly; `show` also never
        // moves a frame more than a quarter frame.
        if cfr, step > 0 {
            let measured = Double(index.timescale) / step
            let rates = [24000.0 / 1001, 24, 25, 30000.0 / 1001, 30, 48000.0 / 1001, 48, 50, 60000.0 / 1001, 60, 100, 120000.0 / 1001, 120, 12.5, 15]
            if let r = rates.first(where: { abs(measured - $0) / $0 < 0.0002 }) { step = Double(index.timescale) / r }
        }
        grid = cfr ? (first, step) : nil
        // an uneven file: the average spacing, not the longest gap (issue 19: one 133 ms gap made a 30 fps MP4 count as 7.5 fps,
        // so only 4 pictures were kept ready and refilled every 0.27 s, and about half reached the screen late)
        fps = step > 0 ? Double(index.timescale) / step : 1 / max(index.frameDuration, 0.001)
        display.videoGravity = .resizeAspect; display.allowHDR()
        sync.addRenderer(display.sampleBufferRenderer)
        sound = source.flatMap { SyncedAudio(source: $0, sync: sync) }
        sync.delaysRateChangeUntilHasSufficientMediaData = false
        start(at: 0)
    }

    /// Which of the file's audio tracks is playing (an index into the audio tracks); 0 when there is none.
    private(set) var audioIndex = 0
    /// A plain MP4/MOV (one video track, at most one audio track, no embedded subtitles, no rotation, SDR)
    /// plays here; anything fancier stays with AVPlayer.
    /// Names for the Audio Track menu when the file has more than one (set by `make`).
    private(set) var audioNames: [String] = []

    /// `audioIndex`: the audio track to play (a reopen for another track); nil picks the first one the file has switched on.
    static func make(asset: AVURLAsset, audioIndex want: Int? = nil) async -> (NativePlayback, MediaIndex)? {
        guard let videos = try? await asset.loadTracks(withMediaType: .video), videos.count == 1, let v = videos.first,
              let audios = try? await asset.loadTracks(withMediaType: .audio),
              (try? await asset.loadMediaSelectionGroup(for: .legible))?.embeddedCaptions.isEmpty ?? true,
              let transform = try? await v.load(.preferredTransform), transform.isIdentity,
              let described = try? await v.load(.formatDescriptions).first,
              ![0x64766831, 0x64766865].contains(CMFormatDescriptionGetMediaSubType(described))      // Dolby Vision: AVPlayer
        else { return nil }
        // PQ and HLG play here too since the display layers allow HDR (allowHDR): measured equal to AVPlayer's picture
        var source: AudioSource?
        var names: [String] = [], choice = 0
        if !audios.isEmpty {
            let ok: [AudioFormatID] = [kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2, kAudioFormatAppleLossless,
                                       kAudioFormatAC3, kAudioFormatEnhancedAC3, kAudioFormatMPEGLayer3, kAudioFormatOpus,
                                       kAudioFormatFLAC, kAudioFormatLinearPCM]
            // several audio tracks (since 2026-12-09; AVPlayer took these before and dropped the sound on a speed change): every
            // one must be a kind decoded here, or the menu would offer a track that can't play
            var fmts: [CMAudioFormatDescription] = []
            for t in audios {
                guard let f = try? await t.load(.formatDescriptions).first, ok.contains(CMFormatDescriptionGetMediaSubType(f)) else { return nil }
                fmts.append(f)
            }
            if let w = want, audios.indices.contains(w) { choice = w }
            else { for (i, t) in audios.enumerated() where (try? await t.load(.isEnabled)) == true { choice = i; break } }
            if audios.count > 1 {
                for (i, t) in audios.enumerated() {
                    let title = (try? await AVMetadataItem.metadataItems(from: t.load(.commonMetadata), filteredByIdentifier: .commonIdentifierTitle).first?.load(.stringValue)) ?? nil
                    let code = (try? await t.load(.languageCode)) ?? nil
                    let language = code.flatMap { $0 == "und" ? nil : Locale.current.localizedString(forLanguageCode: $0) }
                    let ch = Int(CMAudioFormatDescriptionGetStreamBasicDescription(fmts[i])?.pointee.mChannelsPerFrame ?? 0)
                    let layout = ch == 1 ? "mono" : ch == 2 ? "stereo" : ch == 6 ? "5.1" : ch == 8 ? "7.1" : "\(ch) channels"
                    names.append(([title, language].compactMap { $0 }.first ?? "Track \(i + 1)") + " (\(layout))")
                }
            }
            // audio comes out on the movie timeline; the video index is on the track's own timeline
            let seg = (try? await v.load(.segments))?.first { !$0.isEmpty }
            let shift = seg.map { CMTimeSubtract($0.timeMapping.source.start, $0.timeMapping.target.start) } ?? .zero
            guard let src = AssetAudio(asset: asset, track: audios[choice], format: fmts[choice], shift: shift) else { return nil }
            source = src
        }
        guard let idx = await MediaIndex(asset: asset), ScrubEngine.canDecode(idx) else { return nil }
        let p = NativePlayback(index: idx, audio: source)
        p.audioNames = names; p.audioIndex = choice
        return (p, idx)
    }

    var currentSeconds: Double { max(0, sync.currentTime().seconds - Double(origin) / Double(timescale)) }
    /// The file has sound but it couldn't be set up here: let AVPlayer play it.
    var soundMissing: Bool { audioSource != nil && sound == nil }
    var supportsAudioDelay: Bool { sound != nil }
    func setAudioDelay(_ d: Double) { sound?.setDelay(d, at: sync.currentTime().seconds, playing: isPlaying, rate: rate) }
    private var level: (volume: Float, muted: Bool) = (1, false)       // kept when there's no audio
    var volume: Float { get { sound?.volume ?? level.volume } set { level.volume = newValue; sound?.volume = newValue } }
    var isMuted: Bool { get { sound?.isMuted ?? level.muted } set { level.muted = newValue; sound?.isMuted = newValue } }

    func play(rate r: Float) {
        rate = r
        let atEnd = currentSeconds >= duration - 0.05
        isPlaying = true
        startEndWatch()
        // from the end: back to the start, and that seek starts the clock and the sound once its picture is up
        if atEnd { seek(to: 0) { _ in }; return }
        // on q, so after any reset queued by a seek (which stops the clock): started here on main, a silent
        // video's clock was stopped again by that reset and stayed at rate 0 while "playing"
        q.async { [self] in
            if let sound { sound.playNow(rate: r) } else if isPlaying { sync.setRate(r, time: sync.currentTime()) }
            pump(gen)
        }
    }

    func pause() {
        isPlaying = false
        sync.rate = 0
        sound?.pause()
        endTimer?.invalidate()
    }

    func setRate(_ r: Float) {
        rate = r
        if let sound { sound.setRate(r, playing: isPlaying) } else if isPlaying { sync.rate = r }
        q.async { [self] in pump(gen) }
    }

    func cancelSeeks() { q.async { self.gen &+= 1 } }

    /// How a seek ended.
    enum SeekEnd {
        case shown              // its picture is up
        case interrupted        // a newer seek took over
        case stalled            // the decoder stopped before reaching the picture
    }

    func seek(to seconds: Double, completion: @escaping (SeekEnd) -> Void) {
        let wasPlaying = isPlaying
        sync.rate = 0
        start(at: seconds) { [weak self] end in
            guard let self else { return }
            if wasPlaying && self.isPlaying {
                if let s = self.sound { self.q.async { s.play(rate: self.rate) } }
                else { self.sync.setRate(self.rate, time: self.sync.currentTime()) }
            }
            completion(end)
        }
    }

    func teardown() {
        pause()
        q.sync { gen &+= 1; closed = true; dropSession() }
        display.sampleBufferRenderer.stopRequestingMediaData()
        sound?.stop()
    }

    // MARK: feeding

    private func pts(_ p: Int64) -> CMTime { CMTime(value: p, timescale: timescale) }

    /// Flush both renderers and restart feeding from the keyframe before `seconds`; frames before the
    /// target are decoded but never shown, so the first picture is the exact one.
    private func start(at seconds: Double, completion: ((SeekEnd) -> Void)? = nil) {
        let seconds = min(max(0, seconds), duration)
        q.async { [self] in
            let d = index.frame(at: seconds)
            let targetPTS = index.samples[d].pts
            let start = index.gopStart(for: d)
            gen &+= 1
            let g = gen
            display.sampleBufferRenderer.stopRequestingMediaData()
            // The hand-off back from the scrub layer waits for this flush to land, then for a picture:
            // displayedPixelBuffer() hands out a new object each call, so comparing identities proves nothing.
            flushedGen = -1
            display.sampleBufferRenderer.flush(removingDisplayedImage: true) { [weak self] in
                self?.q.async { self?.flushedGen = g }
            }
            sync.setRate(0, time: pts(targetPTS))
            vNext = start
            hideBefore = targetPTS
            inflight = 0
            queued = []
            outstanding = []
            reorder = []
            pumpPending = false
            if sessionBroken { dropSession() }
            // audio waits (paused) at the exact target until play resumes
            sound?.pause()
            sound?.reset(at: Double(targetPTS) / Double(timescale))
            pump(g)
            if let completion {
                let now = CACurrentMediaTime()
                waitForPicture(g, deadline: now + 2, limit: now + 15, completion)
            }
        }
    }

    /// Two seconds is plenty as a rule. After that a decoder still handing out pictures is given until `limit` (a long way
    /// from the last keyframe in a large video); one that has gone quiet is reported as stalled.
    private func waitForPicture(_ g: Int, deadline: Double, limit: Double, _ completion: @escaping (SeekEnd) -> Void) {
        guard g == gen else { DispatchQueue.main.async { completion(.interrupted) }; return }
        let shown: Bool
        if #available(macOS 14.4, *) {
            // the target itself must have been queued: right after a flush the layer can still hand out the old picture
            shown = flushedGen == g && targetQueuedGen == g && display.sampleBufferRenderer.displayedPixelBuffer() != nil
        }
        else { shown = targetQueuedGen == g && CACurrentMediaTime() > deadline - 1.85 }
        let now = CACurrentMediaTime()
        // past the deadline, a picture handed to the layer counts: a covered or minimised window never says it is showing it
        if shown || (now > deadline && targetQueuedGen == g) {
            DispatchQueue.main.async { completion(.shown) }
            return
        }
        if now > limit || (now > deadline && now - lastDecoded > 1) {
            Trace.log("seek stalled")
            sessionBroken = true                    // the next try gets a fresh decoder
            DispatchQueue.main.async { completion(.stalled) }
            return
        }
        q.asyncAfter(deadline: .now() + 0.004) { [weak self] in self?.waitForPicture(g, deadline: deadline, limit: limit, completion) }
    }

    /// How many pictures to keep decoded ahead: ~0.1 s of video at the current speed, at least 4.
    private var lead: Int { max(4, Int((0.1 * Double(max(rate, 1)) * fps).rounded(.up))) }

    private func dropSession() {
        if let s = session { VTDecompressionSessionInvalidate(s) }
        session = nil
        sessionBroken = false
    }

    /// Keep `lead` pictures decoded ahead of the clock. Frames before an exact-seek target are decoded for
    /// their references only (and skipped entirely when nothing references them).
    private func pump(_ g: Int, timer: Bool = false) {
        if timer { pumpPending = false }
        guard g == gen else { return }
        guard !closed else { return }
        if session == nil { session = index.makeSession(realTime: true) }
        guard let s = session else { noDecoder(); return }
        sessionMisses = 0
        let now = Int64((sync.currentTime().seconds * Double(index.timescale)).rounded(.down))
        queued.removeAll { $0 <= now }
        while vNext < index.samples.count && queued.count + reorder.count + inflight < lead {
            let d = vNext
            let smp = index.samples[d]
            vNext += 1
            if smp.pts < hideBefore && index.isDroppable(d) { continue }
            guard let sb = index.sampleBuffer(d) else { continue }
            inflight += 1
            let fed = smp.pts
            outstanding.append(fed)
            let st = VTDecompressionSessionDecodeFrame(s, sampleBuffer: sb, flags: [._EnableAsynchronousDecompression],
                                                       infoFlagsOut: nil) { [weak self] status, _, image, t, _ in
                self?.q.async { self?.decoded(g, fed, status, image, t) }
            }
            if st != noErr { inflight -= 1; sessionBroken = true; outstanding.removeLast(); Trace.log("submit error \(st) at \(fed)") }
        }
        if vNext >= index.samples.count { VTDecompressionSessionFinishDelayedFrames(s) }
        // playing: come back once about half the queue has been shown
        // playing, not only while the clock runs (it starts once the sound is heard)
        if (sync.rate > 0 || isPlaying) && !pumpPending && vNext < index.samples.count {
            pumpPending = true
            let wait = Double(max(1, lead / 2)) / fps / Double(max(sync.rate, rate, 0.25))
            q.asyncAfter(deadline: .now() + wait) { [weak self] in self?.pump(g, timer: true) }
        }
    }

    /// The system had no decoder to give (another app may be holding it): try again shortly, and after a few goes let
    /// AVPlayer have the file, or the picture would stay frozen while the sound went on.
    private func noDecoder() {
        guard !sessionRetry else { return }
        sessionMisses += 1
        Trace.log("no playback decoder (\(sessionMisses))")
        if sessionMisses >= 6 {
            sessionMisses = 0
            if let f = onDamaged { DispatchQueue.main.async(execute: f) }
            return
        }
        sessionRetry = true
        q.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            self.sessionRetry = false
            self.pump(self.gen)
        }
    }

    private func decoded(_ g: Int, _ fed: Int64, _ status: OSStatus, _ image: CVImageBuffer?, _ t: CMTime) {
        guard g == gen else { return }
        inflight = max(0, inflight - 1)
        if let i = outstanding.firstIndex(of: fed) { outstanding.remove(at: i) }
        if status != noErr {
            sessionBroken = true
            Trace.log("decode error \(status) at \(fed)")
            // frames before a seek target can fail for want of references (open-GOP leading pictures): not damage
            if fed >= hideBefore { badFrames += 1 }
            if badFrames == 3, let f = onDamaged { DispatchQueue.main.async(execute: f) }
        }
        if status == noErr { lastDecoded = CACurrentMediaTime() }
        if status == noErr { badFrames = 0 }               // a run of failures is damage; one bad frame now and then isn't
        if status == noErr, let image, fed >= hideBefore {
            let at = reorder.firstIndex { $0.pts > fed } ?? reorder.count
            reorder.insert((fed, t, image), at: at)
        }
        // release, in display order, every picture nothing still in the decoder (or about to go in: B-frames
        // follow the frame they show before, within a few frames) can come before
        var floor = outstanding.min() ?? .max
        for d in vNext..<min(vNext + 16, index.samples.count) { floor = min(floor, index.samples[d].pts) }
        while let first = reorder.first, first.pts < floor {
            reorder.removeFirst()
            show(first.image, at: first.time, pts: first.pts, g)
        }
        // every output frees a slot: refill now (frames before a seek target decode back to back,
        // not at the playback pace)
        pump(g)
    }

    private func show(_ image: CVImageBuffer, at t: CMTime, pts p: Int64, _ g: Int) {
        if outFormat == nil || !CMVideoFormatDescriptionMatchesImageBuffer(outFormat!, imageBuffer: image) {
            var f: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image, formatDescriptionOut: &f)
            outFormat = f
        }
        var t = t
        if let g = grid {
            let k = (Double(p - g.first) / g.step).rounded(), on = Double(g.first) + k * g.step
            if abs(on - Double(p)) < g.step / 4 { t = CMTime(seconds: on / Double(index.timescale), preferredTimescale: 1_000_000) }
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(max(1, fps.rounded()))),
                                        presentationTimeStamp: t, decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        if let f = outFormat {
            CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image, formatDescription: f,
                                                     sampleTiming: &timing, sampleBufferOut: &sb)
        }
        guard let sb else { return }
        if sync.rate > 0, CMTimeCompare(t, sync.currentTime()) < 0 { Trace.log("late \(p)") }
        if let l = queued.last, p <= l { Trace.log("ooo \(p) after \(l)") }
        display.sampleBufferRenderer.enqueue(sb)
        queued.append(p)
        targetQueuedGen = g
    }

    /// The half-second watch while playing (main thread): stop and report once the end is reached, then keep the picture
    /// clock on the sound.
    private func startEndWatch() {
        endTimer?.invalidate()
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, self.isPlaying else { return }
            if self.currentSeconds >= self.duration - 0.02 {
                self.pause()
                self.onEnd?()
            }
            self.sound?.steer(rate: self.rate)
        }
        t.tolerance = 0.1
        RunLoop.main.add(t, forMode: .common)              // also while a menu is open or a slider is held
        endTimer = t
    }
}

@available(macOS 14.2, *)
extension AVMediaSelectionGroup {
    /// The caption tracks stored in the file. macOS adds an automatic "Transcribed" option (no media subtype) to every
    /// asset; counting it sent every file to AVPlayer, whose speed change stalls sound and picture for ~130 ms.
    /// AVFoundation adds a forced-only copy of each MP4 text track ("… Forced"): it shows only the lines marked forced,
    /// usually none, and AVPlayer picks it by itself, so built-in MP4 subtitles looked missing (a user, 2026-12-20). Left out.
    var embeddedCaptions: [AVMediaSelectionOption] { options.filter { !$0.mediaSubTypes.isEmpty && !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) } }
}

#endif
