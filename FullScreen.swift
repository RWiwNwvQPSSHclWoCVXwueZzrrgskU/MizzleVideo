// Full screen for the player: the video fills the display, and the controls sit
// on top of it, fading away with the pointer until the mouse is moved.
import AppKit
import SwiftUI

/// Decides when the controls fade. Kept apart from the window so that the rules are in one place.
struct ControlsClock {
    static let patience = 3.0               // seconds after the last movement
    static let patienceOverControls = 6.0   // longer when the pointer has been left on them

    static let creep = 10.0                 // points

    private(set) var lastActivity = 0.0
    private(set) var lastMoved = 0.0        // of the pointer, even when it didn't bring the controls back
    private var lastPointer = CGPoint.zero
    private var hiddenAt: Double?           // when they were hidden by hand, with the button or H
    var fadesByItself = true                // the Auto-hide setting
    var isHiddenByHand: Bool { hiddenAt != nil }

    mutating func activity(at time: Double) {
        lastActivity = time
        hiddenAt = nil
    }

    /// Hidden by hand: they stay away, even while paused, until there is a real reason to come back.
    mutating func hide(at time: Double, pointer: CGPoint) {
        hiddenAt = time
        lastPointer = pointer
    }

    /// True if the pointer has really moved. macOS also reports a move when only what is under it has changed.
    /// With Auto-hide off, they were put away on purpose, so only going down to where they were (`atTheBottom`) brings them back.
    mutating func pointerMoved(to point: CGPoint, at time: Double, atTheBottom: Bool = false) -> Bool {
        let distance = hypot(point.x - lastPointer.x, point.y - lastPointer.y)
        if let hiddenAt {
            // Letting go of the mouse after pressing the button shouldn't bring them straight back.
            guard time - hiddenAt > 0.7, distance > 60, fadesByItself || atTheBottom else {
                if distance > Self.creep { lastMoved = time }
                return false
            }
            self.hiddenAt = nil
        }
        // A hand resting on the mouse makes it creep a little. That isn't somebody wanting the controls.
        guard distance > Self.creep else { return false }
        lastPointer = point
        lastActivity = time
        lastMoved = time
        return true
    }

    /// `isNeeded` is when they have to stay: paused, or something opened from them is in use.
    mutating func shouldShow(at time: Double, isNeeded: Bool, pointerIsOver: Bool) -> Bool {
        if hiddenAt != nil { return false }
        if isNeeded || !fadesByItself { lastActivity = time }
        return time - lastActivity < (pointerIsOver ? Self.patienceOverControls : Self.patience)
    }
}

/// Runs full screen for the player window. The player tells it when its window opens and closes.
/// Like the rest of the player, it is only used from the main thread.
final class VideoFullScreen {
    static let shared = VideoFullScreen()

    private weak var window: NSWindow?
    private var mouseMonitor: Any?
    private var timer: Timer?
    private var clock = ControlsClock()

    func attach(to window: NSWindow) {
        detach()
        self.window = window
        window.acceptsMouseMovedEvents = true
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .leftMouseDragged,
                                                                   .rightMouseDown]) { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return event }
            return self.handle(event, in: window) ? nil : event
        }
    }

    func detach() {
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
        didExit()
        window = nil
    }

    func toggle() {
        guard let window else { return }
        if VideoQueue.shared.miniMode {
            // The mini player can't fill the screen, so go back to the full player first.
            VideoQueueWindow.shared.setMini(false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.window?.toggleFullScreen(nil) }
        } else {
            window.toggleFullScreen(nil)
        }
    }

    // MARK: - The window says it is changing

    func willEnter() {
        window?.level = .normal             // a window kept on top can't go full screen on every Mac
        VideoQueue.shared.controlsVisible = true
        VideoQueue.shared.fullScreen = true
        clock.activity(at: now)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            VideoFullScreen.shared.tick()
        }
    }

    func willExit() {
        timer?.invalidate()
        timer = nil
        NSCursor.setHiddenUntilMouseMoves(false)
        VideoQueue.shared.controlsVisible = true
        VideoQueue.shared.fullScreen = false
    }

    /// Also when macOS couldn't go full screen after all.
    func didExit() {
        willExit()
        if VideoQueue.shared.onTop, !VideoQueue.shared.miniMode { window?.level = .floating }
    }

    // MARK: - Showing and hiding the controls

    /// Something was pressed, so show the controls for a moment.
    func noteActivity() {
        guard VideoQueue.shared.fullScreen else { return }
        // With Auto-hide off, playing and skipping leave controls that were put away where they are.
        clock.fadesByItself = VideoQueue.shared.autoHideControls
        if !clock.fadesByItself && clock.isHiddenByHand { return }
        clock.activity(at: now)
        setVisible(true)
    }

    /// The Hide button and the H key.
    func toggleControls() {
        guard VideoQueue.shared.fullScreen else { return }
        if VideoQueue.shared.controlsVisible {
            clock.hide(at: now, pointer: NSEvent.mouseLocation)
            setVisible(false)
        } else {
            clock.activity(at: now)
            setVisible(true)
        }
    }

    private var now: Double { ProcessInfo.processInfo.systemUptime }

    private func setVisible(_ visible: Bool) {
        let queue = VideoQueue.shared
        guard queue.controlsVisible != visible else { return }
        withAnimation(.easeInOut(duration: visible ? 0.15 : 0.4)) { queue.controlsVisible = visible }
    }

    fileprivate func tick() {
        let queue = VideoQueue.shared
        guard queue.fullScreen, let window else { return }
        // Dragging the seek bar and open menus need no check: macOS holds this timer until they are finished.
        let popUp = hasPopUp(window)
        let isNeeded = !queue.isPlaying || popUp
        clock.fadesByItself = queue.autoHideControls
        let over = VideoClickMarks.isOverGuard(window.mouseLocationOutsideOfEventStream, in: window)
        let show = clock.shouldShow(at: now, isNeeded: isNeeded, pointerIsOver: over)
        if Self.explains {
            say(!show ? "hidden" : !queue.isPlaying ? "showing: the video is paused" : popUp ? "showing: a pop-up is open"
                : !queue.autoHideControls ? "showing: Auto-hide is off"
                : over ? "showing: the pointer is on the controls (6 seconds)" : "showing: counting down 3 seconds")
        }
        setVisible(show)
        // The pointer comes back by itself as soon as the mouse moves.
        if !show && window.isKeyWindow && NSApp.isActive && now - clock.lastMoved > 1 { NSCursor.setHiddenUntilMouseMoves(true) }
    }

    /// A pop-up from one of the buttons is in use. macOS attaches other windows to the player in full screen,
    /// such as the one for its title bar, so being attached isn't enough: it has to be the one in use.
    private func hasPopUp(_ window: NSWindow) -> Bool {
        guard let key = NSApp.keyWindow, key !== window else { return false }
        return (window.childWindows ?? []).contains { $0 === key }
    }

    /// Started from Terminal with MIZZLE_EXPLAIN=1, it says why the controls are showing.
    private static let explains = ProcessInfo.processInfo.environment["MIZZLE_EXPLAIN"] != nil
    private var lastSaid = ""
    private func say(_ what: String) {
        guard Self.explains, what != lastSaid else { return }
        lastSaid = what
        print(String(format: "%.1f  ", now) + what)
        fflush(stdout)
    }

    /// Returns true if the event has been dealt with.
    private func handle(_ event: NSEvent, in window: NSWindow) -> Bool {
        let queue = VideoQueue.shared
        if queue.fullScreen {
            if event.type == .mouseMoved || event.type == .leftMouseDragged {
                clock.fadesByItself = queue.autoHideControls
                let atTheBottom = event.locationInWindow.y < 130
                if clock.pointerMoved(to: NSEvent.mouseLocation, at: now, atTheBottom: atTheBottom) {
                    say("the mouse moved")
                    setVisible(true)
                }
            } else {
                say("a click")
                noteActivity()
            }
        }
        guard event.type == .leftMouseDown, event.clickCount == 2, !queue.miniMode, !queue.items.isEmpty,
              VideoClickMarks.isOverVideo(event.locationInWindow, in: window),
              !VideoClickMarks.isOverGuard(event.locationInWindow, in: window),
              !isOverButton(event.locationInWindow, in: window) else { return false }
        toggle()
        return true
    }

    /// The standard player has buttons of its own over the video.
    private func isOverButton(_ point: NSPoint, in window: NSWindow) -> Bool {
        var view = window.contentView?.superview?.hitTest(point)
        while let current = view {
            if current is NSControl { return true }
            view = current.superview
        }
        return false
    }
}

/// Marks where the video is, and what is on top of it that has clicks of its own.
/// It is only looked at, never clicked: every click goes through it.
struct VideoClickArea: NSViewRepresentable {
    enum Kind { case video, guarded }
    let kind: Kind

    final class MarkView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> NSView {
        let view = MarkView()
        if kind == .video { VideoClickMarks.video = view } else { VideoClickMarks.guards.add(view) }
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Finds the marked areas again when there is a click.
enum VideoClickMarks {
    static weak var video: NSView?
    static let guards = NSHashTable<NSView>.weakObjects()

    static func isOverVideo(_ point: NSPoint, in window: NSWindow) -> Bool {
        guard let video else { return false }
        return contains(video, point, in: window)
    }

    static func isOverGuard(_ point: NSPoint, in window: NSWindow) -> Bool {
        guards.allObjects.contains { contains($0, point, in: window) }
    }

    private static func contains(_ view: NSView, _ point: NSPoint, in window: NSWindow) -> Bool {
        view.window === window && view.bounds.contains(view.convert(point, from: nil))
    }
}

extension View {
    /// A double-click here isn't for full screen, because there are buttons to press.
    func keepsItsClicks() -> some View { background(VideoClickArea(kind: .guarded)) }
}

/// The controls while the video fills the screen. They stay in place when they
/// fade, so that their keyboard shortcuts go on working.
struct FullScreenControls<Content: View>: View {
    let isVisible: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 6) { content() }
            .padding(.top, 10)
            .padding(.bottom, 6)
            .frame(maxWidth: 1100)
            .background(Color.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 14))
            .environment(\.colorScheme, .dark)
            .keepsItsClicks()
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
            .opacity(isVisible ? 1 : 0)
            .allowsHitTesting(isVisible)
    }
}
