import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

/// A Notes drawer that slides out of the right edge of the screen when you push the cursor
/// against it. Type anything, press Return, and the Java backend files it (reminder, password,
/// link, to-do…). The note then shows up under its heading in the list below.
final class SideNotesController: ObservableObject {
    @Published private(set) var isOpen = false
    /// Keep the drawer open when you click elsewhere (Esc or × still close it).
    @Published var pinned = false
    @Published var searching = false
    /// Bumped whenever the editor should take the keyboard.
    @Published private(set) var focusToken = 0

    let model = NotesModel()
    let settings = AppSettings.shared

    static let width: CGFloat = 360
    static let flare: CGFloat = 14
    /// Room around the drawer inside the window for its shadow.
    static let margin: CGFloat = 28

    private var panel: NotchPanel!
    /// The drawer's background lives in a window of its own that never takes the keyboard,
    /// like the island's. macOS draws Liquid Glass dark and flat in the window you're typing
    /// in, so drawing it in the drawer itself made it go dark the moment you clicked in.
    private var surface: SurfacePanel!
    private var openReason: OpenReason = .hover
    /// You clicked or typed in the drawer since it opened. A drawer you only hovered closes
    /// when the cursor leaves; an engaged one stays until you click elsewhere or press Esc.
    private var engaged = false
    /// Set once the cursor moves off the edge and into the drawer.
    private var entered = false
    private var edgeTime = 0.0, outsideTime = 0.0, idleTime = 0.0
    /// The cursor has to leave the edge before it can open the drawer again, so a cursor
    /// parked against the edge doesn't keep reopening it.
    private var armed = true
    private var lastMouse = NSPoint.zero
    private var dockOnRight = false
    private var hideWork: DispatchWorkItem?
    private var bag = Set<AnyCancellable>()
    private var monitors: [Any] = []

    /// The drawer's height on the current screen.
    @Published private(set) var height: CGFloat = 600

    func start() {
        let p = NotchPanel(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        p.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        let host = FirstMouseHostingView(rootView: SideNotesView(side: self, model: model, backend: Backend.shared,
                                                                  settings: settings))
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        p.contentView = host
        panel = p

        let sp = SurfacePanel(frame: p.frame)
        let glassHost = NSHostingView(rootView: SideNotesSurfaceView(side: self, settings: settings))
        glassHost.sizingOptions = []
        glassHost.autoresizingMask = [.width, .height]
        sp.contentView = glassHost
        surface = sp

        // ⌘⌥← opens the drawer. ⌘⌥→ is only claimed while it's open, so the rest of the
        // time it still reaches your apps (Safari and Chrome use it for the next tab).
        settings.$notesShortcut.removeDuplicates()
            .sink { [weak self] on in
                guard let self else { return }
                if on {
                    self.openKeyFree = HotKey.shared.bind(Self.openKey, key: kVK_LeftArrow, modifiers: cmdKey | optionKey) {
                        [weak self] in self?.show(.hotkey)
                    }
                    TerminalTabs.debugLog("notes: ⌘⌥← hotkey registered=\(self.openKeyFree)")
                } else {
                    HotKey.shared.unbind(Self.openKey)
                    self.openKeyFree = true
                }
                self.syncCloseKey(open: self.isOpen, enabled: on)
            }
            .store(in: &bag)
        $isOpen.removeDuplicates()
            .sink { [weak self] open in
                guard let self else { return }
                self.syncCloseKey(open: open, enabled: self.settings.notesShortcut)
            }
            .store(in: &bag)

        NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification, object: p)
            .sink { [weak self] _ in
                guard let self, self.isOpen, !self.pinned else { return }
                self.hide()
            }
            .store(in: &bag)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] e in
            if let self, self.isOpen, e.window === self.panel { self.engaged = true }
            return e
        } as Any)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, self.isOpen, e.window === self.panel else { return e }
            if e.keyCode == 53 {   // Esc
                if self.searching {
                    self.searching = false
                    self.model.search = ""
                    self.model.refresh()
                    self.focus()
                } else {
                    self.hide()
                }
                return nil
            }
            self.engaged = true
            return TextEditKeys.handle(e) ? nil : e
        } as Any)
    }

    // MARK: - Shortcut

    private static let openKey: UInt32 = 2, closeKey: UInt32 = 3
    /// False when another app already owns ⌘⌥←, so the shortcut can't work.
    @Published private(set) var openKeyFree = true

    private func syncCloseKey(open: Bool, enabled: Bool) {
        if open && enabled {
            HotKey.shared.bind(Self.closeKey, key: kVK_RightArrow, modifiers: cmdKey | optionKey) { [weak self] in
                self?.hide()
            }
        } else {
            HotKey.shared.unbind(Self.closeKey)
        }
    }

    // MARK: - Edge tracking (called from the island's 60 fps tick)

    func track(_ m: NSPoint, dt: Double) {
        defer { lastMouse = m }
        if isOpen { return trackOpen(m, dt) }
        guard settings.edgeNotes, !AreaSelector.shared.isActive, let screen = edgeScreen(m) else {
            edgeTime = 0
            if !atEdge(m) { armed = true }
            return
        }
        // Dragging (a scrollbar, a window, a selection) is never a request for notes.
        if NSEvent.pressedMouseButtons != 0 { armed = false; edgeTime = 0; return }
        guard armed else { return }
        if edgeTime == 0 { dockOnRight = Self.dockIsOnRight() }
        if dockOnRight { return }
        edgeTime += dt
        if edgeTime > 0.25 {
            edgeTime = 0
            armed = false
            show(.hover, on: screen)
        }
    }

    /// The drawer itself, in screen coordinates.
    private var drawerRect: NSRect {
        NSRect(x: panel.frame.maxX - Self.width, y: panel.frame.minY + Self.margin, width: Self.width, height: height)
    }

    private func trackOpen(_ m: NSPoint, _ dt: Double) {
        guard openReason == .hover, !engaged, !pinned else { return }
        let drawer = drawerRect
        // 10 pt of slack around it, and everything up to the screen edge on the right.
        let inside = drawer.insetBy(dx: -10, dy: -10).contains(m)
        if inside, m.x < drawer.maxX - 8, !entered {
            // You came for the notes: take the keyboard so you can just start typing.
            entered = true
            panel.makeKey()
            focus()
        }
        if inside {
            outsideTime = 0
        } else {
            outsideTime += dt
            if outsideTime > 0.35 { return hide() }
        }
        // Opened by a cursor parked at the edge that never came in: tuck away again.
        if !entered {
            idleTime = m == lastMouse ? idleTime + dt : 0
            if idleTime > 2.5 { hide() }
        }
    }

    /// The screen whose right edge the cursor is touching (and not a screen boundary that
    /// carries on into another display).
    private func edgeScreen(_ m: NSPoint) -> NSScreen? {
        guard let s = NSScreen.screens.first(where: { NSMouseInRect(m, $0.frame, false) }) else { return nil }
        let f = s.frame
        guard m.x >= f.maxX - 1.5 else { return nil }
        // Leave the corners to Hot Corners and the menu bar.
        guard m.y > f.minY + 60, m.y < f.maxY - 60 else { return nil }
        let beyond = NSPoint(x: f.maxX + 2, y: m.y)
        if NSScreen.screens.contains(where: { $0 !== s && NSMouseInRect(beyond, $0.frame, false) }) { return nil }
        return s
    }

    private func atEdge(_ m: NSPoint) -> Bool {
        NSScreen.screens.contains { NSMouseInRect(m, $0.frame, false) && m.x >= $0.frame.maxX - 40 }
    }

    /// With the Dock on the right, that edge already belongs to it.
    static func dockIsOnRight() -> Bool {
        UserDefaults(suiteName: "com.apple.dock")?.string(forKey: "orientation") == "right"
    }

    // MARK: - Show / hide

    func show(_ reason: OpenReason, on screen: NSScreen? = nil) {
        hideWork?.cancel()
        let screen = screen ?? NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })
            ?? NSScreen.main
        guard let screen else { return }
        if !isOpen {
            openReason = reason
            engaged = reason != .hover
            entered = reason != .hover
            outsideTime = 0
            idleTime = 0
            place(on: screen, cursorY: reason == .hover ? NSEvent.mouseLocation.y : nil)
            panel.ignoresMouseEvents = false
            panel.orderFrontRegardless()
            surface.order(.below, relativeTo: panel.windowNumber)
            model.refresh()
            DispatchQueue.main.async {
                withAnimation(.spring(response: 0.38, dampingFraction: 0.84)) { self.isOpen = true }
            }
        }
        if reason != .hover {
            panel.makeKey()
            focus()
        }
    }

    func hide() {
        guard isOpen else { return }
        withAnimation(.spring(response: 0.34, dampingFraction: 0.9)) { isOpen = false }
        panel.ignoresMouseEvents = true
        engaged = false
        entered = false
        let w = DispatchWorkItem { [weak self] in
            guard let self, !self.isOpen else { return }
            self.panel.orderOut(nil)
            self.surface.orderOut(nil)
        }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: w)
    }

    func toggle() { isOpen ? hide() : show(.programmatic) }

    func focus() {
        DispatchQueue.main.async { self.focusToken &+= 1 }
    }

    /// Centred on the screen, but moved up or down if needed so the spot where the cursor
    /// hit the edge is inside the drawer (otherwise it would open and close right away).
    private func place(on screen: NSScreen, cursorY: CGFloat?) {
        let vf = screen.visibleFrame, f = screen.frame
        let h = min(620, vf.height - 60)
        if h != height { height = h }
        let half = h / 2
        var cy = vf.midY
        if let y = cursorY { cy = min(max(cy, y - half + 60), y + half - 60) }
        cy = min(max(cy, vf.minY + half + 8), vf.maxY - half - 8)
        let w = Self.width + Self.margin
        let frame = NSRect(x: f.maxX - w, y: cy - half - Self.margin, width: w, height: h + 2 * Self.margin)
        panel.setFrame(frame, display: true)
        surface.setFrame(frame, display: true)
    }
}

// MARK: - The drawer

/// The right-edge island silhouette: flush with the screen edge, its flares melting into it.
private struct RightEdgeShape: Shape {
    var flare: CGFloat
    var radius: CGFloat
    func path(in rect: CGRect) -> Path {
        EdgeShape(flare: flare, radius: radius).path(in: rect)
            .applying(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: rect.minX + rect.maxX, ty: 0))
    }
}

private extension View {
    /// Flush with the right edge; slid off-screen while closed. Shared by the drawer and its
    /// background window so the two move as one.
    func drawerPlacement(_ side: SideNotesController) -> some View {
        frame(width: SideNotesController.width, height: side.height)
            .offset(x: side.isOpen ? 0 : SideNotesController.width + SideNotesController.margin + 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
            .environment(\.colorScheme, .dark)
    }
}

/// The drawer's background (solid, frosted or Liquid Glass), drawn in the SurfacePanel behind it.
struct SideNotesSurfaceView: View {
    @ObservedObject var side: SideNotesController
    @ObservedObject var settings: AppSettings

    var body: some View {
        IslandSurface(shape: RightEdgeShape(flare: SideNotesController.flare, radius: 26),
                      style: settings.islandStyle, theme: settings.theme, opacity: settings.islandOpacity)
            .shadow(color: .black.opacity(settings.islandStyle == .glass ? 0.3 : 0.4), radius: 22, x: -6)
            .drawerPlacement(side)
    }
}

struct SideNotesView: View {
    @ObservedObject var side: SideNotesController
    @ObservedObject var model: NotesModel
    @ObservedObject var backend: Backend
    @ObservedObject var settings: AppSettings
    @FocusState private var searchFocused: Bool

    private var ready: Bool { backend.connected && backend.supports("notes") }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if side.searching { searchField }
            editor
            if ready { chips }
            list
        }
        .foregroundStyle(.white)
        .padding(.leading, 14)
        .padding(.trailing, 12)
        .padding(.vertical, SideNotesController.flare + 12)
        .drawerPlacement(side)
        .acceptsActivationClicks()
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "note.text").font(.system(size: 13, weight: .bold)).foregroundStyle(Color.islandAccent)
            Text("Notes").font(.system(size: 15, weight: .bold, design: .rounded))
            if let all = model.counts["all"], all > 0 {
                Text("\(all)").font(.system(size: 11, weight: .bold).monospacedDigit()).foregroundStyle(.white.opacity(0.4))
            }
            Spacer()
            headerButton(side.searching ? "magnifyingglass.circle.fill" : "magnifyingglass", "Search") {
                withAnimation(.easeOut(duration: 0.15)) { side.searching.toggle() }
                if side.searching {
                    DispatchQueue.main.async { searchFocused = true }
                } else if !model.search.isEmpty {
                    model.search = ""
                    model.refresh()
                }
            }
            headerButton(side.pinned ? "pin.fill" : "pin", side.pinned ? "Unpin: close when I click elsewhere" : "Keep open",
                         on: side.pinned) { side.pinned.toggle() }
            headerButton("xmark", "Close (Esc)") { side.hide() }
        }
    }

    private func headerButton(_ symbol: String, _ help: String, on: Bool = false, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
                .foregroundStyle(on ? Color.islandAccent : .white.opacity(0.65))
                .frame(width: 24, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.white.opacity(0.5))
            TextField("Search notes", text: $model.search)
                .textFieldStyle(.plain).font(.system(size: 12))
                .focused($searchFocused)
                .onChange(of: model.search) { _, _ in model.searchChanged() }
        }
        .padding(.horizontal, 10).frame(height: 26)
        .background(Capsule().fill(.white.opacity(0.07)))
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topLeading) {
                if model.input.isEmpty {
                    Text(ready ? "Write anything — Notchi files it…" : "Notes need the Java backend")
                        .font(.system(size: 13)).foregroundStyle(.white.opacity(0.35))
                        .allowsHitTesting(false)
                }
                NoteEditor(text: $model.input, focusToken: side.focusToken, enabled: ready,
                           onSubmit: { if ready { model.save() } })
                    .onChange(of: model.input) { _, _ in model.inputChanged() }
            }
            .frame(height: 78)
            editorStatus
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.white.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(Color.islandAccent.opacity(model.input.isEmpty ? 0.15 : 0.5), lineWidth: 1))
    }

    /// Where the note will go (live), or what just happened to the last one.
    private var editorStatus: some View {
        HStack(spacing: 6) {
            if let flash = model.flash {
                Text(flash).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Color(hex: 0x4CD97B)).lineLimit(1)
                    .transition(.opacity)
                Spacer(minLength: 0)
            } else {
                if let p = model.preview { previewChip(p) }
                Spacer(minLength: 4)
                Text("↩ save   ⇧↩ new line").font(.system(size: 9.5, weight: .medium)).foregroundStyle(.white.opacity(0.35))
                    .lineLimit(1).fixedSize()
            }
        }
        .frame(height: 20)
        .animation(.easeOut(duration: 0.15), value: model.preview)
        .animation(.easeOut(duration: 0.2), value: model.flash)
    }

    private func previewChip(_ p: NotePreview) -> some View {
        var label = p.kind.single
        if let due = p.dueAt { label += " · " + relativeDay(due) }
        if p.hasSecret { label += " · will be hidden" }
        return HStack(spacing: 4) {
            Image(systemName: p.kind.symbol).font(.system(size: 9, weight: .bold))
            Text(label).font(.system(size: 10, weight: .semibold, design: .rounded)).lineLimit(1)
        }
        .foregroundStyle(.black.opacity(0.85))
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Capsule().fill(p.kind.tint))
        .help(p.reasons.joined(separator: "\n"))
        .transition(.opacity.combined(with: .scale(scale: 0.9)))
    }

    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                chip(nil, "All", model.counts["all"] ?? 0)
                ForEach(NoteKind.allCases) { k in
                    if (model.counts[k.rawValue] ?? 0) > 0 || model.filter == k {
                        chip(k, k.title, model.counts[k.rawValue] ?? 0)
                    }
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    }

    private func chip(_ k: NoteKind?, _ title: String, _ count: Int) -> some View {
        let on = model.filter == k
        return Button {
            model.filter = k
            model.refresh()
        } label: {
            HStack(spacing: 4) {
                if let k { Image(systemName: k.symbol).font(.system(size: 8.5, weight: .bold)).foregroundStyle(on ? .black : k.tint) }
                Text(title).font(.system(size: 10, weight: .semibold, design: .rounded))
                Text("\(count)").font(.system(size: 9, weight: .bold).monospacedDigit()).opacity(0.6)
            }
            .foregroundStyle(on ? .black : .white.opacity(0.8))
            .padding(.horizontal, 8).padding(.vertical, 3.5)
            .background(Capsule().fill(on ? Color.islandAccent : .white.opacity(0.08)))
        }
        .buttonStyle(.plain)
    }

    /// With "All" selected and no search, notes are shown under their category.
    private var sections: [(id: String, title: String, symbol: String?, notes: [NoteItem])] {
        guard model.filter == nil, model.search.isEmpty else {
            return [("results", "", nil, model.notes)]
        }
        var out: [(String, String, String?, [NoteItem])] = []
        let pinned = model.notes.filter(\.pinned)
        if !pinned.isEmpty { out.append(("pinned", "Pinned", "pin.fill", pinned)) }
        for k in NoteKind.allCases {
            let items = model.notes.filter { !$0.pinned && $0.kind == k }
            if !items.isEmpty { out.append((k.rawValue, k.title, k.symbol, items)) }
        }
        return out
    }

    @ViewBuilder private var list: some View {
        if !ready {
            BackendMissingView(feature: "Notes")
        } else if model.notes.isEmpty {
            VStack(spacing: 5) {
                Text(model.search.isEmpty ? "Nothing here yet" : "Nothing matches “\(model.search)”")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                Text("Links, passwords, reminders (“call mom tomorrow 5pm”), to-dos, contacts and code are filed automatically.")
                    .font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.5)).multilineTextAlignment(.center)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        let all = sections
                        ForEach(all, id: \.id) { s in
                            if !s.title.isEmpty {
                                sectionHeader(s.title, s.symbol, s.notes.count, first: s.id == all.first?.id)
                            }
                            ForEach(s.notes) { n in row(n) }
                        }
                    }
                    .padding(.trailing, 2)
                }
                .onChange(of: model.lastSaved) { _, id in
                    guard let id else { return }
                    withAnimation(.easeOut(duration: 0.3)) { proxy.scrollTo(id, anchor: .center) }
                }
            }
            .animation(.easeOut(duration: 0.25), value: model.lastSaved)
        }
    }
}

private extension SideNotesView {
    func sectionHeader(_ title: String, _ symbol: String?, _ count: Int, first: Bool) -> some View {
        HStack(spacing: 5) {
            if let symbol { Image(systemName: symbol).font(.system(size: 8.5, weight: .bold)) }
            Text(title.uppercased()).font(.system(size: 9.5, weight: .bold, design: .rounded)).tracking(0.6)
            Text("\(count)").font(.system(size: 9.5, weight: .bold).monospacedDigit()).opacity(0.6)
        }
        .foregroundStyle(.white.opacity(0.45))
        .padding(.top, first ? 0 : 8)
        .padding(.bottom, 2)
        .padding(.leading, 4)
    }

    /// The note you just saved gets a coloured outline for a moment, so you can see where it went.
    func row(_ n: NoteItem) -> some View {
        let just = model.lastSaved == n.id
        return NoteRow(note: n, model: model)
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(n.kind.tint.opacity(just ? 0.9 : 0), lineWidth: 1.5))
            .id(n.id)
    }
}

/// A plain multi-line text view: Return files the note, Shift-Return (or Option-Return)
/// starts a new line. Smart quotes, dashes and autocorrect are off so passwords and code
/// are saved exactly as typed.
struct NoteEditor: NSViewRepresentable {
    @Binding var text: String
    var focusToken: Int
    var enabled: Bool
    var onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        let tv = scroll.documentView as! NSTextView
        tv.delegate = context.coordinator
        tv.drawsBackground = false
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.font = .systemFont(ofSize: 13)
        tv.textColor = .white
        tv.insertionPointColor = NSColor(Color.islandAccent)
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.typingAttributes = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.white]
        tv.string = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.parent = self
        guard let tv = scroll.documentView as? NSTextView else { return }
        if tv.string != text, !tv.hasMarkedText() { tv.string = text }
        tv.isEditable = enabled
        tv.insertionPointColor = NSColor(Color.islandAccent)
        if c.focusToken != focusToken {
            c.focusToken = focusToken
            DispatchQueue.main.async {
                guard let w = tv.window else { return }
                w.makeFirstResponder(tv)
                tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: NoteEditor
        var focusToken: Int

        init(_ parent: NoteEditor) {
            self.parent = parent
            self.focusToken = parent.focusToken
        }

        func textDidChange(_ n: Notification) {
            guard let tv = n.object as? NSTextView else { return }
            parent.text = tv.string
        }

        func textView(_ tv: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                tv.insertNewlineIgnoringFieldEditor(nil)
                return true
            }
            if !tv.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parent.onSubmit() }
            return true
        }
    }
}

/// Notchi has no menu bar of its own, so ⌘C, ⌘V, ⌘X, ⌘A and ⌘Z would never reach a text
/// field. Send them to the focused text view directly.
enum TextEditKeys {
    static func handle(_ e: NSEvent) -> Bool {
        let mods = e.modifierFlags.intersection([.command, .shift, .option, .control])
        guard mods == .command || mods == [.command, .shift],
              let tv = e.window?.firstResponder as? NSTextView else { return false }
        let shift = mods.contains(.shift)
        let action: Selector
        switch e.charactersIgnoringModifiers?.lowercased() ?? "" {
        case "v" where !shift: action = #selector(NSText.paste(_:))
        case "c" where !shift: action = #selector(NSText.copy(_:))
        case "x" where !shift: action = #selector(NSText.cut(_:))
        case "a" where !shift: action = #selector(NSText.selectAll(_:))
        case "z": action = shift ? Selector(("redo:")) : Selector(("undo:"))
        default: return false
        }
        return tv.tryToPerform(action, with: nil)
    }
}
