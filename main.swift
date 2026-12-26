// Mizzle Video: the video player, as an app of its own.
// The player itself is in Video.swift. This file is only the app around it: the menu bar item that shows
// or hides the player, the menus, and the start-up and shut-down steps.

import Cocoa
import SwiftUI
import Combine

final class VideoAppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var bag = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        migrateSettingsFromMizzle()                  // before the player reads its library and settings
        buildMainMenu()
        setUpStatusItem()
        VideoQueue.shared.$isPlaying
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshStatusItem() }
            .store(in: &bag)
        VideoQueueWindow.shared.show()
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        VideoQueue.shared.endSession()
    }

    // Closing the player window leaves the app running in the menu bar.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        VideoQueueWindow.shared.show()
        return true
    }

    /// First launch only: copies the video library, favourites, ratings and settings from the Mizzle app.
    private func migrateSettingsFromMizzle() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: "videoSettingsImported") == nil else { return }
        defaults.set(true, forKey: "videoSettingsImported")
        guard let old = UserDefaults(suiteName: "com.example.Mizzle") else { return }
        for (key, value) in old.dictionaryRepresentation() where key.hasPrefix("video") {
            if defaults.object(forKey: key) == nil { defaults.set(value, forKey: key) }
        }
    }

    // MARK: Menu bar item

    private func setUpStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem = item
        refreshStatusItem()
    }

    private func refreshStatusItem() {
        guard let button = statusItem?.button else { return }
        let image = NSImage(systemSymbolName: VideoQueue.shared.isPlaying ? "play.rectangle.fill" : "play.rectangle",
                            accessibilityDescription: "Mizzle Video")
        image?.isTemplate = true
        button.image = image
    }

    /// Click: show or hide the player. Right-click (or control-click): a small menu of controls.
    @objc private func statusItemClicked(_ sender: Any?) {
        let event = NSApp.currentEvent
        let wantsMenu = event?.type == .rightMouseUp || (event?.modifierFlags.contains(.control) ?? false)
        if wantsMenu { showControlMenu() } else { VideoQueueWindow.shared.toggle() }
    }

    private func showControlMenu() {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        add("Show or hide the video player" + (VideoQueue.shared.isPlaying ? "  \u{2713}" : ""), #selector(togglePlayer))
        add("Show the video library", #selector(showLibrary))
        menu.addItem(.separator())
        add(VideoQueue.shared.isPlaying ? "Pause" : "Play", #selector(playPause))
        add("Next video", #selector(nextVideo))
        add("Previous video", #selector(previousVideo))
        add("Mute or unmute", #selector(toggleMute))
        menu.addItem(.separator())
        // How long the app has been running (like Mizzle). A button rather than plain text so it shows bright; it does nothing.
        add(uptimeText, #selector(doNothing))
        add("Quit Mizzle Video", #selector(quit))
        statusItem?.menu = menu
        statusItem?.button?.performClick(nil)
        statusItem?.menu = nil          // so the next left-click toggles the player again
    }

    @objc private func togglePlayer() { VideoQueueWindow.shared.toggle() }
    @objc private func toggleFullScreenVideo() { VideoFullScreen.shared.toggle() }
    @objc private func showLibrary() { VideoLibraryWindow.shared.showLibrary() }
    @objc private func playPause() { VideoQueue.shared.togglePlayPause() }
    @objc private func nextVideo() { VideoQueue.shared.advance(auto: false) }
    @objc private func previousVideo() { VideoQueue.shared.previous() }
    @objc private func toggleMute() { VideoQueue.shared.toggleMute() }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func doNothing() {}

    private let started = Date()
    /// "Uptime 3h 12 min", "Uptime 2d 4h 5 min", "Uptime 7 min". Worked out each time the menu opens.
    private var uptimeText: String {
        let minutes = max(0, Int(Date().timeIntervalSince(started) / 60))
        let days = minutes / 1440, hours = (minutes % 1440) / 60, mins = minutes % 60
        if days > 0 { return "Uptime \(days)d \(hours)h \(mins) min" }
        if hours > 0 { return "Uptime \(hours)h \(mins) min" }
        return "Uptime \(mins) min"
    }
    @objc private func showAbout() { VideoAboutWindow.shared.show(tab: 0) }
    @objc private func showHelp() { VideoAboutWindow.shared.show(tab: 1) }

    // MARK: Main menu

    private func buildMainMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Mizzle Video", action: #selector(showAbout), keyEquivalent: "").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Mizzle Video", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others",
                                         action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Mizzle Video", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        // Player menu: the same shortcut the video player had inside Mizzle
        let playerItem = NSMenuItem()
        let player = NSMenu(title: "Player")
        let show = NSMenuItem(title: "Show or hide the video player", action: #selector(togglePlayer), keyEquivalent: "v")
        show.keyEquivalentModifierMask = [.command, .option]
        show.target = self
        player.addItem(show)
        let lib = NSMenuItem(title: "Show the video library", action: #selector(showLibrary), keyEquivalent: "l")
        lib.keyEquivalentModifierMask = [.command, .option]
        lib.target = self
        player.addItem(lib)
        let full = NSMenuItem(title: "Full screen, in or out", action: #selector(toggleFullScreenVideo), keyEquivalent: "f")
        full.keyEquivalentModifierMask = [.command, .control]
        full.target = self
        player.addItem(full)
        playerItem.submenu = player
        main.addItem(playerItem)

        let windowItem = NSMenuItem()
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowItem.submenu = window
        main.addItem(windowItem)
        NSApp.windowsMenu = window

        // Help menu: opens the About window on its Shortcuts page
        let helpItem = NSMenuItem()
        let help = NSMenu(title: "Help")
        help.addItem(withTitle: "Mizzle Video Help and Shortcuts", action: #selector(showHelp), keyEquivalent: "?").target = self
        helpItem.submenu = help
        main.addItem(helpItem)
        NSApp.helpMenu = help

        NSApp.mainMenu = main
    }
}

let app = NSApplication.shared
let delegate = VideoAppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
