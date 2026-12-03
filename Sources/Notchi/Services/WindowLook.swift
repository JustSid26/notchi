import AppKit
import ScreenCaptureKit

/// One picture of one window, taken only when you press the eye button in the Claude bar.
/// It lives in memory until you send your question (or press ×); nothing is saved.
struct WindowSnapshot: Identifiable {
    let id = UUID()
    let appName: String
    let title: String
    let jpeg: Data
    let thumbnail: NSImage

    /// What Claude is told about the picture.
    var caption: String {
        title.isEmpty ? "my \(appName) window" : "my \(appName) window (“\(title)”)"
    }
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
    static func capture(_ app: NSRunningApplication) async throws -> WindowSnapshot {
        let name = app.localizedName ?? "That app"
        guard hasPermission else {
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
