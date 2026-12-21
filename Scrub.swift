// Smooth dragging on the seek bar.
//
// Adapted from FFWD (https://github.com/Mstormer/FFWD), file Player/Playback.swift, `AVPlayerPlayback.scrub(to:)`
// and `seek(to:completion:)`.
// Copyright © 2026 Mstormer. Licensed under the GNU General Public License v3 or any later version; see LICENSE.
//
// Changed for Mizzle Video, December 2026: taken out of FFWD's playback class into one of its own, FFWD's decoder
// suspend/revive steps removed, and `reset()` added for when Mizzle moves to another video mid-drag.

import AVFoundation

/// Seeks for a drag on the seek bar: the newest position only, one seek at a time, to the nearest picture AVPlayer has
/// at hand. The exact seek comes when the drag ends. Main thread only.
final class ScrubSeeker {
    private let player: AVPlayer
    private var busy = false
    private var next: Double?
    private var run = 0                 // goes up at each reset, so a late answer from the video before is ignored

    init(player: AVPlayer) { self.player = player }

    func scrub(to seconds: Double) {
        guard player.currentItem != nil else { return }
        if busy { next = seconds; return }
        busy = true
        let started = run
        let tolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: max(0, seconds), preferredTimescale: 90000),
                    toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.run == started else { return }
                self.busy = false
                if let n = self.next { self.next = nil; self.scrub(to: n) }
            }
        }
    }

    /// Goes to exactly this moment. Replaces any drag position still waiting.
    func seekExactly(to seconds: Double, completion: @escaping () -> Void = {}) {
        next = nil
        guard player.currentItem != nil else { completion(); return }
        player.seek(to: CMTime(seconds: max(0, seconds), preferredTimescale: 90000),
                    toleranceBefore: .zero, toleranceAfter: .zero) { _ in
            DispatchQueue.main.async { completion() }
        }
    }

    /// Forget everything in progress (another video is about to open, or playback stopped).
    func reset() {
        run += 1
        busy = false
        next = nil
    }
}
