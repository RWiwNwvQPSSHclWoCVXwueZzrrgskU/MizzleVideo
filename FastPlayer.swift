// Connects the fast video engine (FFWDEngine.swift) to Mizzle's player: MP4 and MOV on Apple silicon with macOS 14.2 or
// later. Anywhere else, and for any file the engine can't take, `FastVideoPlayer.open` answers nil and AVPlayer plays it.
//
// The hand-over between dragging and playing (`seek(toFrame:)`, `settle`, `syncPlayer`, `display`) is adapted from FFWD
// (https://github.com/Mstormer/FFWD), file Player/App.swift, changed for Mizzle Video in December 2026.
// Copyright © 2026 Mstormer. Licensed under the GNU General Public License v3 or any later version; see LICENSE.

import AppKit
import AVFoundation
import QuartzCore

/// How the picture is turned, flipped, shaped and zoomed.
struct FastPicture {
    var rotation = 0                    // 0, 90, 180, 270 clockwise
    var flipH = false, flipV = false
    var zoom = 1.0, panX = 0.0, panY = 0.0
    var shape = 0                       // 0 original, 1 fill, 2 16:9, 3 4:3 (VideoQueue.aspectMode)
}

/// A video playing in the fast engine. Main thread only.
protocol FastVideo: AnyObject {
    var view: NSView { get }
    var length: Double { get }
    /// The moment on screen, or the one a seek is on its way to.
    var time: Double { get }
    /// Playing, or about to go on playing once a seek lands.
    var isPlaying: Bool { get }
    var isAtEnd: Bool { get }
    var audioNames: [String] { get }
    var audioIndex: Int { get }
    var onEnd: (() -> Void)? { get set }
    /// The decoder gave up on this file.
    var onFail: (() -> Void)? { get set }

    func start(at seconds: Double, play: Bool)
    func play()
    func pause()
    func setRate(_ r: Float)
    func seek(to seconds: Double)
    func scrub(to seconds: Double)
    func endScrub()
    func step(_ frames: Int)
    /// 1 = 100%; up to 3.
    func setVolume(_ v: Float, muted: Bool)
    func setAudioDelay(_ seconds: Double)
    func setPicture(_ p: FastPicture)
    func close()
}

enum FastVideoPlayer {
    /// This Mac can run the engine at all.
    static var supported: Bool {
        #if arch(arm64)
        if #available(macOS 14.2, *) { return true }
        #endif
        return false
    }

    /// Worth trying for this file. The engine reads the file straight from the disk, so files on a network drive, which can
    /// drop out at any time, stay with AVPlayer.
    static func suits(_ url: URL) -> Bool {
        guard supported, url.isFileURL, VLCBackend.native.contains(url.pathExtension.lowercased()) else { return false }
        return (try? url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal ?? false
    }

    static func open(_ url: URL, audio: Int?) async -> FastVideo? {
        #if arch(arm64)
        if #available(macOS 14.2, *) { return await FastVideoPlayback.open(url, audio: audio) }
        #endif
        return nil
    }
}

#if arch(arm64)
/// Two layers over each other: the player's own, and one the scrub engine draws on while you drag or skip. The scrub engine
/// shows the exact frame first; then the player is brought to the same frame underneath and takes the screen back.
@available(macOS 14.2, *)
final class FastVideoPlayback: FastVideo {
    let view: NSView = {
        let v = NSView(frame: .zero)
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.black.cgColor
        v.layer?.masksToBounds = true
        v.postsFrameChangedNotifications = true
        return v
    }()
    var onEnd: (() -> Void)?
    var onFail: (() -> Void)?

    private let native: NativePlayback
    private let index: MediaIndex
    private let engine: ScrubEngine
    private let scrubLayer = AVSampleBufferDisplayLayer()
    private var scrubFormat: CMVideoFormatDescription?      // on the engine's output thread (it calls one at a time)
    private var frameObserver: NSObjectProtocol?
    private let shape: CGSize                               // the picture's own size
    private var picture = FastPicture()

    private var rate: Float = 1
    private var target: Int?                                // frame a drag or skip is on its way to; nil when the player has the screen
    private var resume = false                              // play on once it lands
    private var syncing = false                             // the player is on its way to the same frame
    private var pendingSettle = false
    private var exactShown = -1
    private var settleGen = 0
    private var settleWork: DispatchWorkItem?
    private var closed = false

    static func open(_ url: URL, audio: Int?) async -> FastVideo? {
        let asset = AVURLAsset(url: url)
        guard let (native, index) = await NativePlayback.make(asset: asset, audioIndex: audio) else { return nil }
        guard !native.soundMissing, index.duration > 0, let engine = ScrubEngine(index: index) else { native.teardown(); return nil }
        let made: FastVideoPlayback = await MainActor.run { FastVideoPlayback(native, index, engine) }
        return made
    }

    private init(_ native: NativePlayback, _ index: MediaIndex, _ engine: ScrubEngine) {
        self.native = native
        self.index = index
        self.engine = engine
        let size = CMVideoFormatDescriptionGetPresentationDimensions(index.format, usePixelAspectRatio: true, useCleanAperture: true)
        shape = size.width > 0 && size.height > 0 ? size : CGSize(width: 16, height: 9)

        scrubLayer.allowHDR()
        scrubLayer.isHidden = true
        // a stopped clock of its own, or the layer polls the host clock for as long as it holds a picture
        var tb: CMTimebase?
        if CMTimebaseCreateWithSourceClock(allocator: nil, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &tb) == noErr, let tb {
            CMTimebaseSetTime(tb, time: .zero)
            CMTimebaseSetRate(tb, rate: 0)
            scrubLayer.controlTimebase = tb
        }
        // the shape is worked out in `place`, so each layer just fills its own bounds
        scrubLayer.videoGravity = .resize
        (native.layer as? AVSampleBufferDisplayLayer)?.videoGravity = .resize
        view.layer?.addSublayer(native.layer)
        view.layer?.addSublayer(scrubLayer)

        native.onEnd = { [weak self] in self?.onEnd?() }
        native.onDamaged = { [weak self] in self?.failed() }
        engine.onFrame = { [weak self] px, d, exact in
            self?.display(px)
            if exact { DispatchQueue.main.async { self?.engineReached(d) } }
        }
        engine.onFail = { [weak self] d in DispatchQueue.main.async { self?.engineFailed(d) } }
        frameObserver = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: view, queue: nil) { [weak self] _ in
            self?.place()
        }
    }

    deinit { if let o = frameObserver { NotificationCenter.default.removeObserver(o) } }

    // MARK: state

    var length: Double { index.duration }
    var time: Double { target.map { index.seconds($0) } ?? min(native.currentSeconds, length) }
    var isPlaying: Bool { target != nil ? resume : native.isPlaying }
    var isAtEnd: Bool { target == nil && native.currentSeconds >= length - 0.05 }
    var audioNames: [String] { native.audioNames }
    var audioIndex: Int { native.audioIndex }

    // MARK: transport

    func start(at seconds: Double, play: Bool) {
        guard seconds > 0 else {                            // the player opens on its first picture
            if play { self.play() } else { engine.setIdle(true) }
            return
        }
        let d = index.frame(at: min(seconds, max(0, length - 0.2)))
        target = d
        resume = play
        syncPlayer(d, gen: settleGen)
    }

    func play() {
        guard !closed else { return }
        if target != nil {
            resume = true
            if !syncing { settleGen &+= 1; settleWork?.cancel(); settle() }
            return
        }
        engine.prefetch([])
        engine.setIdle(false)
        native.play(rate: rate)
    }

    func pause() {
        if target != nil { resume = false; return }
        native.pause()
        engine.setIdle(true)
        prefetchAround(time)
    }

    func setRate(_ r: Float) {
        rate = r
        native.setRate(r)
    }

    func seek(to seconds: Double) { seek(toFrame: index.frame(at: inside(seconds)), settleAfter: 0.12) }

    /// A drag: the picture follows until `endScrub`.
    func scrub(to seconds: Double) { seek(toFrame: index.frame(at: max(0, min(seconds, length - 0.001))), settleAfter: nil) }

    func endScrub() {
        guard let d = target else { return }
        let last = index.frame(at: inside(index.seconds(d)))
        if last != d { seek(toFrame: last, settleAfter: nil) }
        engine.settle()
        settle()
    }

    func step(_ frames: Int) {
        pause()
        let d = target ?? index.frame(at: native.currentSeconds)
        seek(toFrame: index.step(d, by: frames), settleAfter: 0.4)
    }

    /// Going on playing from the very end would start the video again: leave a moment to play, so it ends as usual.
    private func inside(_ s: Double) -> Double { max(0, min(s, length - (isPlaying ? 0.2 : 0.001))) }

    // MARK: sound

    func setVolume(_ v: Float, muted: Bool) {
        native.volume = v
        native.isMuted = muted
    }

    func setAudioDelay(_ seconds: Double) { if native.supportsAudioDelay { native.setAudioDelay(seconds) } }

    // MARK: picture

    func setPicture(_ p: FastPicture) {
        picture = p
        place()
    }

    /// Puts both layers where the picture goes: its shape, fitted into the view (or filling it), then flipped, turned and zoomed.
    private func place() {
        let w = view.bounds.width, h = view.bounds.height
        guard w > 0, h > 0 else { return }
        let quarter = picture.rotation == 90 || picture.rotation == 270
        var aspect = quarter ? shape.height / shape.width : shape.width / shape.height
        if picture.shape == 2 { aspect = 16.0 / 9.0 } else if picture.shape == 3 { aspect = 4.0 / 3.0 }
        let wide = w / h > aspect
        let byHeight = picture.shape == 1 ? !wide : wide        // fill: the other side decides
        let outer = byHeight ? CGSize(width: h * aspect, height: h) : CGSize(width: w, height: w / aspect)
        let z = CGFloat(max(1, picture.zoom))
        var t = CGAffineTransform(scaleX: picture.flipH ? -1 : 1, y: picture.flipV ? -1 : 1)
        t = t.concatenating(CGAffineTransform(rotationAngle: -CGFloat(picture.rotation) * .pi / 180))
        t = t.concatenating(CGAffineTransform(scaleX: z, y: z))
        t = t.concatenating(CGAffineTransform(translationX: CGFloat(picture.panX) * (z - 1) * outer.width / 2,
                                              y: CGFloat(picture.panY) * (z - 1) * outer.height / 2))
        let bounds = CGRect(origin: .zero, size: quarter ? CGSize(width: outer.height, height: outer.width) : outer)
        quietly {
            for l in [native.layer, scrubLayer] as [CALayer] {
                l.bounds = bounds
                l.position = CGPoint(x: w / 2, y: h / 2)
                l.setAffineTransform(t)
            }
        }
    }

    private func quietly(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }

    /// Runs on VideoToolbox's output thread: the picture goes straight on the display layer.
    private func display(_ px: CVPixelBuffer) {
        if scrubFormat == nil || !CMVideoFormatDescriptionMatchesImageBuffer(scrubFormat!, imageBuffer: px) {
            var f: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: px, formatDescriptionOut: &f)
            scrubFormat = f
        }
        guard let format = scrubFormat else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: px, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &sb)
        guard let sb else { return }
        if let a = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) as? [NSMutableDictionary], let d = a.first {
            d[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        scrubLayer.sampleBufferRenderer.enqueue(sb)
    }

    // MARK: seeking

    private func seek(toFrame d: Int, settleAfter delay: Double?) {
        guard !closed else { return }
        settleGen &+= 1
        settleWork?.cancel()
        syncing = false
        if target == nil {
            resume = native.isPlaying
            native.pause()
            engine.setIdle(true)
        }
        // the player shares the hardware decoder: an earlier hand-back must not compete with the scrub engine
        native.cancelSeeks()
        pendingSettle = false
        target = d
        quietly { scrubLayer.isHidden = false }
        engine.seek(frame: d)
        if let delay {
            let w = DispatchWorkItem { [weak self] in self?.settle() }
            settleWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
        }
    }

    private func engineReached(_ d: Int) {
        exactShown = d
        guard pendingSettle, d == target else { return }
        pendingSettle = false
        settle()
    }

    /// The scrub engine couldn't decode that frame: let the player go there by itself rather than wait for it.
    private func engineFailed(_ d: Int) {
        guard d == target else { return }
        exactShown = d
        if pendingSettle {
            pendingSettle = false
            syncPlayer(d, gen: settleGen)
        }
    }

    /// The seeking stopped: once the exact frame is on screen, bring the player to it and hand the screen back. Waiting keeps
    /// the two from fighting over the one hardware decoder.
    private func settle() {
        guard let d = target, !closed else { return }
        if exactShown != d { pendingSettle = true; return }
        let g = settleGen
        if resume { syncPlayer(d, gen: g); return }
        // paused: a moment to seek again before the player spends decoder time on it
        let w = DispatchWorkItem { [weak self] in
            guard let self, g == self.settleGen, !self.syncing else { return }
            self.syncPlayer(d, gen: g)
        }
        settleWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: w)
    }

    private func syncPlayer(_ d: Int, gen g: Int, attempt: Int = 0) {
        guard !closed else { return }
        syncing = true
        native.seek(to: index.middle(d)) { [weak self] end in
            guard let self, g == self.settleGen, !self.closed else { return }
            switch end {
            case .shown: break
            case .interrupted:
                // nothing newer behind it: try again rather than leave the player stopped
                if attempt < 3 { self.syncPlayer(d, gen: g, attempt: attempt + 1); return }
            case .stalled:
                // a fresh decoder may do it; if not, AVPlayer takes the video from here
                if attempt < 2 { self.syncPlayer(d, gen: g, attempt: attempt + 1) } else { self.failed() }
                return
            }
            self.syncing = false
            self.target = nil
            if self.resume {
                self.play()
            } else {
                self.engine.setIdle(true)
                self.prefetchAround(self.index.seconds(d))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self, g == self.settleGen, self.target == nil else { return }
                self.quietly { self.scrubLayer.isHidden = true }
                self.scrubLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
            }
        }
    }

    /// While paused, decode the frames most likely asked for next.
    private func prefetchAround(_ s: Double) {
        engine.prefetch([s + 10, s - 10].filter { $0 >= 0 && $0 < length }.map(index.frame(at:)))
    }

    private func failed() {
        guard !closed else { return }
        onFail?()
    }

    func close() {
        guard !closed else { return }
        closed = true
        settleGen &+= 1
        settleWork?.cancel()
        onEnd = nil
        onFail = nil
        engine.stop()
        native.teardown()
        scrubLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }
}
#endif
