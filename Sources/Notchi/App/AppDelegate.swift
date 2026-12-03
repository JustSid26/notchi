import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private(set) var controller: IslandController!
    private var statusItem: NSStatusItem!
    private var pendingURLs: [URL] = []
    private var dockItems: [IslandDock: NSMenuItem] = [:]
    private var hoverItem: NSMenuItem?
    private var edgeNotesItem: NSMenuItem?
    private var notesItem: NSMenuItem?
    private var captureItem: NSMenuItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        controller = IslandController()
        controller.start()
        setupStatusItem()
        // The menu bar icon's window too, so the paw doesn't show in a share either.
        CapturePrivacy.applyAll()
        HotKey.shared.register { [weak self] in self?.controller.toggleFromHotkey() }
        // ⌘⌥ (press and release together) also toggles the island.
        ModifierChord.shared.start { [weak self] in self?.controller.toggleFromHotkey() }
        pendingURLs.forEach { controller.handle(url: $0) }
        pendingURLs = []
    }

    func applicationWillTerminate(_ notification: Notification) {
        ActivityMonitor.shared.saveForLater()
        BackendLauncher.stop()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let controller else { pendingURLs.append(contentsOf: urls); return }
        urls.forEach { controller.handle(url: $0) }
    }

    // MARK: - Menu bar item

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "pawprint.fill", accessibilityDescription: "Notchi")

        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(item("Open Island", #selector(openIsland), key: ""))
        let notes = item("Quick Notes", #selector(openNotes), key: "")
        notesItem = notes
        menu.addItem(notes)

        let position = NSMenuItem(title: "Island Position", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for d in IslandDock.allCases {
            let i = item(d.label, #selector(chooseDock(_:)), key: "")
            i.representedObject = d.rawValue
            i.image = NSImage(systemSymbolName: d.symbol, accessibilityDescription: nil)
            dockItems[d] = i
            sub.addItem(i)
        }
        position.submenu = sub
        menu.addItem(position)
        let hover = item("Open on Hover", #selector(toggleHover), key: "")
        hoverItem = hover
        menu.addItem(hover)
        let edge = item("Notes from Right Edge", #selector(toggleEdgeNotes), key: "")
        edgeNotesItem = edge
        menu.addItem(edge)
        let capture = item("Hide from Screen Sharing", #selector(toggleCapture), key: "")
        captureItem = capture
        menu.addItem(capture)

        menu.addItem(item("Settings…", #selector(openSettings), key: ","))
        menu.addItem(.separator())
        menu.addItem(item("Quit Notchi", #selector(quit), key: "q"))
        statusItem.menu = menu
    }

    private func item(_ title: String, _ action: Selector, key: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        return i
    }

    func menuWillOpen(_ menu: NSMenu) {
        for (d, i) in dockItems { i.state = AppSettings.shared.dock == d ? .on : .off }
        hoverItem?.state = AppSettings.shared.openOnHover ? .on : .off
        edgeNotesItem?.state = AppSettings.shared.edgeNotes ? .on : .off
        captureItem?.state = AppSettings.shared.hideFromCapture ? .on : .off
        // Show ⌘⌥← next to Quick Notes when that shortcut is on.
        let shortcut = AppSettings.shared.notesShortcut && controller.sideNotes.openKeyFree
        notesItem?.keyEquivalent = shortcut ? String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!)) : ""
        notesItem?.keyEquivalentModifierMask = shortcut ? [.command, .option] : []
    }

    @objc private func chooseDock(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let d = IslandDock(rawValue: raw) else { return }
        AppSettings.shared.dock = d
    }

    @objc private func toggleHover() { AppSettings.shared.openOnHover.toggle() }
    @objc private func toggleEdgeNotes() { AppSettings.shared.edgeNotes.toggle() }
    @objc private func toggleCapture() { AppSettings.shared.hideFromCapture.toggle() }
    @objc private func openIsland() { controller.open(.programmatic) }
    @objc private func openNotes() { controller.sideNotes.show(.programmatic) }
    @objc private func openSettings() { controller.openSettings() }
    @objc private func quit() { NSApp.terminate(nil) }
}
