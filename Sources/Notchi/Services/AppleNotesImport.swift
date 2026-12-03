import AppKit
import CryptoKit
import os
import SwiftUI

/// Finds passwords, keys and other credentials in Apple Notes and files them under Passwords in
/// Notchi. Notchi reads the notes itself (macOS asks you first) and nothing leaves the Mac. You
/// see every find with its secret masked and choose what to bring over; each one is kept in your
/// Keychain like any other Notchi password. The originals stay in Apple Notes.
@MainActor
final class AppleNotesImporter: ObservableObject {
    struct Candidate: Identifiable {
        let id: String
        /// The original text. Never shown; saved straight to the Keychain on import.
        let text: String
        let masked: String
        let source: String
        let alreadyImported: Bool
        var selected: Bool
    }

    /// Something an earlier import brought in that no longer passes as a password (code, say).
    struct Stale: Identifiable {
        let id: String
        let display: String
        /// The original still holds a secret; maybe it was just grouped differently last time.
        let stillSecret: Bool
        var selected: Bool
    }

    enum Phase: Equatable {
        case idle, reading
        case checking(Int, Int)
        case review
        case importing(Int, Int)
        case done(imported: Int, removed: Int, failed: Int)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published var candidates: [Candidate] = []
    @Published var stale: [Stale] = []
    @Published private(set) var scanned = 0
    @Published private(set) var locked = 0

    private let log = Logger(subsystem: "dev.notchi.app", category: "import")
    private let queue = DispatchQueue(label: "dev.notchi.apple-notes")

    var selectedCount: Int { candidates.filter(\.selected).count }
    var removeCount: Int { stale.filter(\.selected).count }

    /// Ids this importer makes are name-based (version 5); the app's own notes use random ones.
    static func isImportID(_ id: String) -> Bool {
        id.count == 36 && id[id.index(id.startIndex, offsetBy: 14)] == "5"
    }

    func reset() {
        candidates = []
        stale = []
        scanned = 0
        locked = 0
        phase = .idle
    }

    // MARK: - Scan

    func scan() {
        guard Backend.shared.connected else {
            phase = .failed("Notchi's Java backend isn't running. It sorts and stores your notes, so start it first (Settings → Java backend).")
            return
        }
        candidates = []
        stale = []
        phase = .reading
        queue.async { [weak self] in
            let result = Self.readAppleNotes()
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .failure(let e): self.phase = .failed(e.message)
                case .success(let notes): Task { await self.findCredentials(in: notes) }
                }
            }
        }
    }

    private func findCredentials(in notes: [AppleNote]) async {
        locked = notes.filter(\.locked).count
        let readable = notes.filter { !$0.locked && !$0.text.isEmpty }
        scanned = readable.count
        var found: [Candidate] = []
        var seen = Set<String>()
        for (i, note) in readable.enumerated() {
            phase = .checking(i + 1, readable.count)
            for text in await Self.credentials(in: note.text) {
                let id = Self.stableID(note: note.id, text: text)
                guard seen.insert(id).inserted else { continue }
                // Check the exact text that will be saved, so the backend hides the same secret.
                guard let check = await Backend.shared.checkSecret(text), check.hasSecret else { continue }
                found.append(Candidate(id: id, text: text, masked: check.redacted ?? Self.fallbackMask(text),
                                       source: note.name, alreadyImported: false, selected: true))
            }
        }
        let existingNotes = await existingPasswords()
        let existing = Set(existingNotes.map(\.id))
        candidates = found.map {
            Candidate(id: $0.id, text: $0.text, masked: $0.masked, source: $0.source,
                      alreadyImported: existing.contains($0.id), selected: !existing.contains($0.id))
        }
        let foundIDs = Set(found.map(\.id))
        var old: [Stale] = []
        for n in existingNotes where Self.isImportID(n.id) && !foundIDs.contains(n.id) {
            let original = Backend.secret(of: n)?.text ?? n.text
            if let check = await Backend.shared.checkSecret(original), check.hasSecret {
                old.append(Stale(id: n.id, display: check.redacted ?? n.text, stillSecret: true, selected: false))
            } else {
                old.append(Stale(id: n.id, display: String(original.prefix(240)), stillSecret: false, selected: true))
            }
        }
        stale = old
        log.info("Scanned \(readable.count, privacy: .public) notes (\(self.locked, privacy: .public) locked), found \(found.count, privacy: .public) credentials, \(old.count, privacy: .public) stale imports")
        phase = .review
    }

    private func existingPasswords() async -> [NoteItem] {
        await withCheckedContinuation { cont in
            Backend.shared.loadNotes(category: .credential, query: "") { notes, _ in cont.resume(returning: notes) }
        }
    }

    // MARK: - Import

    func apply() {
        let chosen = candidates.filter(\.selected)
        let remove = stale.filter(\.selected)
        guard !chosen.isEmpty || !remove.isEmpty else { return }
        Task {
            var imported = 0, failed = 0, removed = 0
            let total = chosen.count + remove.count
            for (i, r) in remove.enumerated() {
                phase = .importing(i + 1, total)
                await withCheckedContinuation { cont in Backend.shared.deleteNote(r.id) { cont.resume() } }
                removed += 1
            }
            for (i, c) in chosen.enumerated() {
                phase = .importing(remove.count + i + 1, total)
                let (note, _) = await Backend.shared.createNote(c.text, id: c.id)
                guard let note else { failed += 1; continue }
                if note.kind != .credential {
                    await withCheckedContinuation { cont in
                        Backend.shared.moveToPasswords(note) { cont.resume() }
                    }
                }
                imported += 1
            }
            log.info("Imported \(imported, privacy: .public), removed \(removed, privacy: .public), \(failed, privacy: .public) failed")
            candidates = []          // don't keep the originals in memory
            stale = []
            phase = .done(imported: imported, removed: removed, failed: failed)
        }
    }

    // MARK: - Reading Apple Notes

    struct AppleNote: Sendable {
        let id: String
        let name: String
        let text: String
        let locked: Bool
    }

    /// Walks every folder of every account except Recently Deleted. Locked notes can't be read.
    nonisolated private static let script = """
    on walk(f, out)
        tell application "Notes"
            if (name of f) is "Recently Deleted" then return out
            repeat with n in (every note of f)
                try
                    if password protected of n then
                        set end of out to {id of n, name of n, "", true}
                    else
                        set end of out to {id of n, name of n, plaintext of n, false}
                    end if
                end try
            end repeat
            repeat with sub in (every folder of f)
                set out to my walk(sub, out)
            end repeat
        end tell
        return out
    end walk

    set out to {}
    tell application "Notes" to set accs to every account
    repeat with a in accs
        tell application "Notes" to set fs to every folder of a
        repeat with f in fs
            set out to my walk(f, out)
        end repeat
    end repeat
    return out
    """

    nonisolated private static func readAppleNotes() -> Result<[AppleNote], ImportError> {
        var err: NSDictionary?
        guard let result = NSAppleScript(source: script)?.executeAndReturnError(&err) else {
            let code = (err?[NSAppleScript.errorNumber] as? Int) ?? 0
            if code == -1743 {
                return .failure(ImportError("Notchi isn't allowed to read Apple Notes. Turn on Notchi → Notes in System Settings → Privacy & Security → Automation, then try again."))
            }
            return .failure(ImportError("Couldn't read Apple Notes (error \(code))."))
        }
        var notes: [AppleNote] = []
        var ids = Set<String>()
        guard result.numberOfItems > 0 else { return .success([]) }
        for i in 1...result.numberOfItems {
            guard let item = result.atIndex(i), item.numberOfItems == 4,
                  let id = item.atIndex(1)?.stringValue, ids.insert(id).inserted else { continue }
            notes.append(AppleNote(id: id,
                                   name: item.atIndex(2)?.stringValue ?? "Untitled",
                                   text: item.atIndex(3)?.stringValue ?? "",
                                   locked: item.atIndex(4)?.booleanValue ?? false))
        }
        return .success(notes)
    }

    struct ImportError: Error, Sendable {
        let message: String
        init(_ m: String) { message = m }
    }

    // MARK: - Finding credentials in a note

    /// Labels that name a field of one login rather than an account of their own.
    private static let fieldWords: Set<String> = [
        "password", "pass", "passcode", "passwd", "pwd", "pw", "pin", "user", "username", "user name",
        "login", "email", "e-mail", "mail", "id", "user id", "userid", "key", "api key", "apikey",
        "token", "secret", "otp", "code", "account", "acc", "phone", "number", "mobile",
    ]

    /// "gmail: hunter2" → "gmail". Nil when the line has no "label: value" shape.
    static func label(of line: String) -> String? {
        var s = line.trimmingCharacters(in: .whitespaces)
        for bullet in ["- ", "• ", "* ", "– "] where s.hasPrefix(bullet) { s.removeFirst(bullet.count) }
        let lower = s.lowercased()
        let cut = [":", "=", " - ", " – ", " is "].compactMap { lower.range(of: $0)?.lowerBound }.min()
        guard let cut, lower.distance(from: lower.startIndex, to: cut) <= 40 else { return nil }
        let l = lower[..<cut].trimmingCharacters(in: .whitespaces)
        return l.isEmpty ? nil : l
    }

    /// The line names its own account ("gmail: …", "wifi password is …"), not just a field.
    static func ownsLabel(_ line: String) -> Bool {
        guard let l = label(of: line) else { return false }
        return !fieldWords.contains(l)
    }

    /// Splits a note into the pieces worth importing. A paragraph (lines between blank lines)
    /// holding one login is kept whole, with the note's title added for context. A list of
    /// separate accounts ("gmail: …", "wifi: …") becomes one entry per line.
    static func credentials(in raw: String) async -> [String] {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\u{2028}", with: "\n")
        var paragraphs: [[String]] = [[]]
        for line in text.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty {
                if !(paragraphs.last?.isEmpty ?? true) { paragraphs.append([]) }
            } else {
                paragraphs[paragraphs.count - 1].append(t)
            }
        }
        paragraphs.removeAll(where: \.isEmpty)
        guard let title = paragraphs.first?.first else { return [] }
        let backend = Backend.shared

        // Most notes have no secrets at all: one check for the whole note skips them.
        if text.count <= 5_000, await backend.checkSecret(text)?.hasSecret != true { return [] }

        var out: [String] = []
        for (p, lines) in paragraphs.enumerated() {
            let whole = lines.joined(separator: "\n")
            let withTitle = p == 0 ? whole : title + "\n" + whole
            if lines.count == 1 {
                if await backend.checkSecret(whole)?.hasSecret == true { out.append(withTitle) }
                continue
            }
            if whole.count <= 5_000, await backend.checkSecret(whole)?.hasSecret != true { continue }
            var secret: [Bool] = []
            for l in lines { secret.append(await backend.checkSecret(l)?.hasSecret == true) }
            let secretLines = secret.indices.filter { secret[$0] }
            let named = secretLines.filter { ownsLabel(lines[$0]) }
            // Keep a short paragraph that is one login together; split lists and long paragraphs.
            if named.count < 2 && (lines.count <= 6 || secretLines.isEmpty) {
                if whole.count <= 5_000 { out.append(withTitle) }
                continue
            }
            for i in secretLines {
                if ownsLabel(lines[i]) {
                    out.append(lines[i])
                } else if let h = (0..<i).reversed().first(where: { !secret[$0] }) {
                    out.append(lines[h] + "\n" + lines[i])          // e.g. "Netflix" above "password: …"
                } else {
                    out.append(title + "\n" + lines[i])
                }
            }
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0).inserted }
    }

    /// Same Apple note + same text → same id, so importing twice doesn't duplicate anything.
    static func stableID(note: String, text: String) -> String {
        var b = Array(SHA256.hash(data: Data(("apple-notes\n" + note + "\n" + text).utf8)).prefix(16))
        b[6] = (b[6] & 0x0F) | 0x50   // version 5 style (name-based)
        b[8] = (b[8] & 0x3F) | 0x80
        let h = b.map { String(format: "%02x", $0) }.joined()
        let c = Array(h)
        return [c[0..<8], c[8..<12], c[12..<16], c[16..<20], c[20..<32]].map { String($0) }.joined(separator: "-")
    }

    /// Used only if the backend is too old to mask text: hide everything after a label.
    private static func fallbackMask(_ text: String) -> String {
        text.components(separatedBy: "\n").map { line in
            guard let r = line.range(of: ":") ?? line.range(of: "=") else { return line }
            return String(line[..<r.upperBound]) + " ••••••"
        }.joined(separator: "\n")
    }
}


// MARK: - Window

final class ImportWindowController {
    static let shared = ImportWindowController()
    private var window: NSWindow?
    private var importer: AppleNotesImporter?

    @MainActor func show() {
        if window == nil {
            let importer = AppleNotesImporter()
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 600),
                             styleMask: [.titled, .closable, .resizable],
                             backing: .buffered, defer: false)
            w.title = "Import passwords from Apple Notes"
            CapturePrivacy.apply(to: w)
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: ImportView(importer: importer) { [weak w] in w?.close() })
            w.center()
            window = w
            self.importer = importer
        }
        if case .done = importer?.phase { importer?.reset() }
        if case .failed = importer?.phase { importer?.reset() }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}

struct ImportView: View {
    @ObservedObject var importer: AppleNotesImporter
    var close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "key.fill").font(.system(size: 22)).foregroundStyle(.yellow)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Passwords in Apple Notes").font(.headline)
                    Text("Notchi looks through your notes on this Mac and lists the passwords, keys and logins it finds. Tick the ones to keep in Notchi: each goes into your Keychain and shows up under Passwords. Your notes in Apple Notes aren't changed.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(20)
        .frame(minWidth: 460, minHeight: 460)
    }

    @ViewBuilder private var content: some View {
        switch importer.phase {
        case .idle:
            VStack(spacing: 12) {
                Text("macOS will ask once whether Notchi may read Notes.")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Look through Apple Notes") { importer.scan() }
                    .buttonStyle(.borderedProminent).controlSize(.large)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .reading:
            ProgressView("Reading your notes…").frame(maxWidth: .infinity, maxHeight: .infinity)
        case .checking(let i, let n):
            ProgressView(value: Double(i), total: Double(max(n, 1))) {
                Text("Checking note \(i) of \(n)…")
            }
            .frame(maxWidth: 320).frame(maxWidth: .infinity, maxHeight: .infinity)
        case .review:
            review
        case .importing(let i, let n):
            ProgressView(value: Double(i), total: Double(max(n, 1))) {
                Text("Updating \(i) of \(n)…")
            }
            .frame(maxWidth: 320).frame(maxWidth: .infinity, maxHeight: .infinity)
        case .done(let imported, let removed, let failed):
            VStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 34)).foregroundStyle(.green)
                Text(doneTitle(imported, removed)).font(.title3.weight(.semibold))
                if failed > 0 {
                    Text("\(failed) couldn't be saved. Check that the Java backend is running and try again.")
                        .foregroundStyle(.secondary)
                }
                Text("Find them under Passwords in the island or the right-edge drawer. The originals are still in Apple Notes; delete them there once you've checked.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
                Button("Done", action: close).keyboardShortcut(.defaultAction).padding(.top, 6)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 28)).foregroundStyle(.orange)
                Text(message).multilineTextAlignment(.center).frame(maxWidth: 400)
                Button("Try again") { importer.scan() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private var review: some View {
        let skipped = importer.locked > 0 ? " · \(importer.locked) locked \(importer.locked == 1 ? "note" : "notes") skipped" : ""
        if importer.candidates.isEmpty && importer.stale.isEmpty {
            VStack(spacing: 8) {
                Text("No passwords found").font(.title3.weight(.semibold))
                Text("Checked \(importer.scanned) \(importer.scanned == 1 ? "note" : "notes")\(skipped).")
                    .foregroundStyle(.secondary)
                Button("Close", action: close).padding(.top, 6)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Found \(importer.candidates.count) in \(importer.scanned) notes\(skipped)")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("All") { setAll(true) }.buttonStyle(.link)
                    Button("None") { setAll(false) }.buttonStyle(.link)
                }
                List {
                    if !importer.candidates.isEmpty {
                        Section("Found in Apple Notes") { found }
                    }
                    if !importer.stale.isEmpty {
                        Section {
                            staleRows
                        } header: {
                            Text("From an earlier import, no longer look like passwords")
                        } footer: {
                            Text("Mostly lines of code an older version took for passwords. Ticked ones are removed from Notchi (Apple Notes isn't touched).")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                HStack {
                    Button("Cancel", action: close)
                    Spacer()
                    Button(applyTitle) { importer.apply() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(importer.selectedCount == 0 && importer.removeCount == 0)
                }
            }
        }
    }

    private var applyTitle: String {
        switch (importer.selectedCount, importer.removeCount) {
        case (let n, 0): return "Import \(n)"
        case (0, let m): return "Remove \(m)"
        case (let n, let m): return "Import \(n), remove \(m)"
        }
    }

    private func doneTitle(_ imported: Int, _ removed: Int) -> String {
        var parts: [String] = []
        if imported > 0 || removed == 0 { parts.append("Imported \(imported) \(imported == 1 ? "password" : "passwords")") }
        if removed > 0 { parts.append("removed \(removed)") }
        let s = parts.joined(separator: ", ")
        return s.prefix(1).uppercased() + s.dropFirst()
    }

    private var staleRows: some View {
        ForEach($importer.stale) { $o in
            Toggle(isOn: $o.selected) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(o.display).font(.system(.body, design: .monospaced)).lineLimit(3)
                    if o.stillSecret {
                        Text("Still looks like a password: probably grouped differently above. Keep it unless it's a duplicate.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 3)
            }
            .toggleStyle(.checkbox)
        }
    }

    private var found: some View {
        ForEach($importer.candidates) { $c in
            Toggle(isOn: $c.selected) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(c.masked).font(.system(.body, design: .monospaced)).lineLimit(3)
                    HStack(spacing: 6) {
                        Text("From “\(c.source)”").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        if c.alreadyImported {
                            Text("Already in Notchi").font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .background(Capsule().fill(.quaternary))
                        }
                    }
                }
                .padding(.vertical, 3)
            }
            .toggleStyle(.checkbox)
        }
    }

    private func setAll(_ on: Bool) {
        for i in importer.candidates.indices { importer.candidates[i].selected = on }
    }
}
