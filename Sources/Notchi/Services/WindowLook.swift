import AppKit
import ScreenCaptureKit

/// One picture, taken only when you press the eye (a whole window) or the viewfinder (an area
/// you drag out) in the Claude bar. It lives in memory until you send your question (or
/// press ×); nothing is saved.
struct WindowSnapshot: Identifiable {
    enum Kind { case window, area }
    let id = UUID()
    var kind: Kind = .window
    let appName: String
    let title: String
    let jpeg: Data
    let thumbnail: NSImage

    /// What Claude is told about the picture.
    var caption: String {
        switch kind {
        case .window: title.isEmpty ? "my \(appName) window" : "my \(appName) window (“\(title)”)"
        case .area: "the part of my screen I selected (I was using \(appName))"
        }
    }
    /// The chip's label.
    var label: String { kind == .area ? "Selection" : appName }
    var symbol: String { kind == .area ? "viewfinder" : "eye" }
}

/// Looks at the window you were using. Needs macOS "Screen & System Audio Recording"
/// permission, which macOS asks for the first time.
enum WindowLook {
    enum Failure: LocalizedError {
        case noPermission, noWindow(String), failed(String)
        var errorDescription: String? {
            switch self {
            case .noPermission:
                "Allow Notchi under System Settings → Privacy & Security → Screen & System Audio Recording, then try again."
            case .noWindow(let app): "\(app) has no window open to look at."
            case .failed(let why): "Couldn't look at the window: \(why)"
            }
        }
    }

    static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    static func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    /// The longest side Claude gets. Bigger only costs tokens; text stays readable at this size.
    private static let maxSide: CGFloat = 1600

    /// Captures `app`'s front window on its own, so the island (or anything else on top of it)
    /// isn't in the picture.
    /// Throws `.noPermission` (and asks for it) unless Notchi may capture the screen.
    static func ensurePermission() throws {
        guard !hasPermission else { return }
        // macOS shows its own prompt only the first time; after that, take you to the switch.
        let asked = "askedScreenCapture"
        if UserDefaults.standard.bool(forKey: asked) {
            openPrivacySettings()
        } else {
            UserDefaults.standard.set(true, forKey: asked)
            CGRequestScreenCaptureAccess()
        }
        throw Failure.noPermission
    }

    /// A picture of `rect` (screen coordinates, bottom-left origin) on `screen`, taken
    /// straight from the display with every window of `pid` (Notchi) left out. No temp file.
    static func captureRect(_ rect: CGRect, on screen: NSScreen, appName: String,
                            excludingPID pid: pid_t = ProcessInfo.processInfo.processIdentifier) async throws -> WindowSnapshot {
        try ensurePermission()
        guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        else { throw Failure.failed("couldn't tell which display that was") }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw Failure.failed("that display isn't available")
            }
            let mine = content.applications.filter { $0.processID == pid }
            let filter = SCContentFilter(display: display, excludingApplications: mine, exceptingWindows: [])
            // ScreenCaptureKit measures from the display's top-left corner, AppKit from the bottom-left.
            let local = CGRect(x: rect.minX - screen.frame.minX, y: screen.frame.maxY - rect.maxY,
                               width: rect.width, height: rect.height)
            let scale = CGFloat(filter.pointPixelScale)
            var size = CGSize(width: rect.width * scale, height: rect.height * scale)
            let shrink = min(1, maxSide / max(size.width, size.height))
            size = CGSize(width: (size.width * shrink).rounded(), height: (size.height * shrink).rounded())
            let cfg = SCStreamConfiguration()
            cfg.sourceRect = local
            cfg.width = Int(size.width)
            cfg.height = Int(size.height)
            cfg.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            guard let jpeg = NSBitmapImageRep(cgImage: image)
                .representation(using: .jpeg, properties: [.compressionFactor: 0.85]) else {
                throw Failure.failed("the picture couldn't be encoded")
            }
            return WindowSnapshot(kind: .area, appName: appName, title: "", jpeg: jpeg,
                                  thumbnail: NSImage(cgImage: image, size: size))
        } catch let f as Failure {
            throw f
        } catch {
            if !hasPermission { throw Failure.noPermission }
            throw Failure.failed(error.localizedDescription)
        }
    }

    static func capture(_ app: NSRunningApplication) async throws -> WindowSnapshot {
        let name = app.localizedName ?? "That app"
        try ensurePermission()
        guard let windowID = frontWindowID(of: app.processIdentifier) else { throw Failure.noWindow(name) }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
                throw Failure.noWindow(name)
            }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let cfg = SCStreamConfiguration()
            var size = CGSize(width: window.frame.width * CGFloat(filter.pointPixelScale),
                              height: window.frame.height * CGFloat(filter.pointPixelScale))
            let shrink = min(1, maxSide / max(size.width, size.height))
            size = CGSize(width: (size.width * shrink).rounded(), height: (size.height * shrink).rounded())
            cfg.width = Int(size.width)
            cfg.height = Int(size.height)
            cfg.showsCursor = false
            cfg.ignoreShadowsSingleWindow = true
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            guard let jpeg = NSBitmapImageRep(cgImage: image)
                .representation(using: .jpeg, properties: [.compressionFactor: 0.82]) else {
                throw Failure.failed("the picture couldn't be encoded")
            }
            return WindowSnapshot(appName: name, title: window.title ?? "", jpeg: jpeg,
                                  thumbnail: NSImage(cgImage: image, size: size))
        } catch let f as Failure {
            throw f
        } catch {
            if !hasPermission { throw Failure.noPermission }
            throw Failure.failed(error.localizedDescription)
        }
    }

    /// The app's front-most real window. The window list is ordered front to back.
    private static func frontWindowID(of pid: pid_t) -> CGWindowID? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return nil }
        return pickWindow(in: list, pid: pid)
    }

    /// Browsers keep extra windows in front of the page: in full screen Chrome, Brave, Edge
    /// and Arc draw the tab strip and address bar as a separate 117 pt tall window, and
    /// popups and hover cards are windows too. So skip anything see-through or bar-shaped,
    /// and prefer a window with a title (the page window carries the page's title).
    static func pickWindow(in list: [[String: Any]], pid: pid_t) -> CGWindowID? {
        var untitled: CGWindowID?
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.5,
                  let b = w[kCGWindowBounds as String] as? [String: Any],
                  let width = b["Width"] as? CGFloat, let height = b["Height"] as? CGFloat,
                  width >= 200, height >= 150,
                  let id = w[kCGWindowNumber as String] as? CGWindowID else { continue }
            if let name = w[kCGWindowName as String] as? String, !name.isEmpty { return id }
            if untitled == nil { untitled = id }
        }
        return untitled
    }
}
