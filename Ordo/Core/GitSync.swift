#if os(macOS)
import Foundation
import CryptoKit

/// Git-Sync: the vault stays in iCloud (Mac ↔ iPhone); git keeps a history and a
/// backup on a remote. The repository data lives outside iCloud in Application
/// Support (`--git-dir`), the vault folder is only the work tree — so iCloud never
/// syncs git internals and no file exists twice.
@MainActor
final class GitSync {
    enum State: String { case off, idle, working, error }

    let root: URL
    let gitDir: URL
    private(set) var state: State = .idle
    private(set) var message = ""
    private(set) var uncommitted = 0
    private(set) var unpushed = 0
    var onChange: (() -> Void)?
    /// Called for each note changed since the last backup, with its text in that backup.
    var checkChanged: ((String, String) -> Void)?
    private var busy = false
    /// Backing up, uploading or fetching right now (quitting would cut it off).
    var isBusy: Bool { busy }

    private var defaultsKey: String { "git:" + root.path }
    var lastCommit: Date? { get { UserDefaults.standard.object(forKey: defaultsKey + ":commit") as? Date } set { UserDefaults.standard.set(newValue, forKey: defaultsKey + ":commit") } }
    var lastPush: Date? { get { UserDefaults.standard.object(forKey: defaultsKey + ":push") as? Date } set { UserDefaults.standard.set(newValue, forKey: defaultsKey + ":push") } }
    var lastPull: Date? { get { UserDefaults.standard.object(forKey: defaultsKey + ":pull") as? Date } set { UserDefaults.standard.set(newValue, forKey: defaultsKey + ":pull") } }
    private var lastAutoUpload: Date? { get { UserDefaults.standard.object(forKey: defaultsKey + ":auto") as? Date } set { UserDefaults.standard.set(newValue, forKey: defaultsKey + ":auto") } }

    /// "Einmal am Tag hochladen": no upload yet today → back up and upload. At most one try a day,
    /// so a declined Touch ID or a missing network doesn't come back every time Ordo is opened.
    func dailyUploadIfDue() async {
        let today = { (d: Date?) in d.map { Calendar.current.isDateInToday($0) } ?? false }
        guard !busy, !today(lastPush), !today(lastAutoUpload) else { return }
        lastAutoUpload = Date()
        _ = await backupAndUpload()
    }

    /// Commits, then pushes only if there is something the server doesn't have yet –
    /// no push (and so no Touch-ID prompt) when everything is already uploaded.
    /// nil: nothing to upload.
    func backupAndUpload() async -> Bool? {
        await commit()
        if state == .error { return false }
        guard unpushed > 0 else { return nil }
        return await push()
    }

    init(root: URL) {
        self.root = root
        gitDir = VaultStore.supportURL(root, folder: "git", ext: ".git")
    }

    // MARK: running git

    struct Result { var code: Int32; var out: String; var err: String; var data = Data(); var ok: Bool { code == 0 } }

    nonisolated static func gitAvailable() -> Bool {
        // /usr/bin/git is only a stub until the command line tools are installed
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        p.arguments = ["-p"]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus == 0 } catch { return false }
    }

    /// A remote in a folder on this Mac (USB disk …) – only after the user allowed exactly that address.
    private var localRemote = false

    /// On every call: nothing from a repository *inside* the vault may run. Git reads the settings of nested
    /// repositories (`Folder/.git/config`), and some of them name a command (`core.fsmonitor`, filters).
    nonisolated private static let safety = ["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-c", "submodule.recurse=false", "-c", "diff.ignoreSubmodules=all"]

    private func git(_ args: [String], workTree: Bool = true) async -> Result {
        let gitDir = self.gitDir.path, root = self.root.path, protocols = localRemote ? "https:ssh:file" : "https:ssh"
        return await Task.detached(priority: .utility) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = Self.safety + ["--git-dir=\(gitDir)"] + (workTree ? ["--work-tree=\(root)"] : []) + args
            p.currentDirectoryURL = URL(fileURLWithPath: root)
            var env = ProcessInfo.processInfo.environment
            env["GIT_TERMINAL_PROMPT"] = "0"          // never hang waiting for a password
            env["GIT_SSH_COMMAND"] = env["GIT_SSH_COMMAND"] ?? "ssh -o BatchMode=yes -o ConnectTimeout=15"
            env["GIT_ALLOW_PROTOCOL"] = protocols
            p.environment = env
            let out = Pipe(), err = Pipe()
            p.standardOutput = out; p.standardError = err
            do { try p.run() } catch { return Result(code: -1, out: "", err: error.localizedDescription) }
            let (o, e) = Self.finish(p, out, err)
            return Result(code: p.terminationStatus, out: String(decoding: o, as: UTF8.self), err: String(decoding: e, as: UTF8.self), data: o)
        }.value
    }

    /// Reads both outputs at once (many warnings would otherwise fill one pipe and block git forever) and waits for the end.
    /// Not async on purpose: `waitUntilExit` must run on the thread that started git – after an `await` it may wait forever.
    nonisolated private static func finish(_ p: Process, _ out: Pipe, _ err: Pipe) -> (Data, Data) {
        final class Box: @unchecked Sendable { var data = Data() }
        let e = Box(), done = DispatchSemaphore(value: 0), handle = err.fileHandleForReading
        Thread.detachNewThread { e.data = handle.readDataToEndOfFile(); done.signal() }
        let o = out.fileHandleForReading.readDataToEndOfFile()
        done.wait()
        p.waitUntilExit()
        return (o, e.data)
    }

    private func set(_ s: State, _ msg: String = "") { state = s; message = msg; onChange?() }

    // MARK: setup

    /// Only real repository addresses: https, ssh (`git@host:repo`, `ssh://`), or a local path.
    /// The remote comes from the vault's settings file, so it must never smuggle in a git option
    /// (`--upload-pack=…` runs a command) or a transport helper (`ext::…`).
    nonisolated static func isValidRemote(_ remote: String) -> Bool {
        let r = remote.trimmingCharacters(in: .whitespaces)
        guard !r.isEmpty, r.count <= 300, !r.hasPrefix("-"), !r.contains("::"),
              r.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else { return false }
        // git decodes file://…%20… itself: only plain paths, so what was checked is what git uses
        if r.hasPrefix("file://") { return r.hasPrefix("file:///") && !r.contains("%") }
        if r.hasPrefix("/") { return true }
        if r.hasPrefix("https://") || r.hasPrefix("ssh://") { return host(r) != nil }
        return r.range(of: #"^[A-Za-z0-9._-]+@[A-Za-z0-9.-]+:[A-Za-z0-9._~/-]+$"#, options: .regularExpression) != nil
    }

    /// The server the notes would go to. `https://github.com%2Fme…@evil.example/x.git` leads to evil.example,
    /// so anything unusual before the first `/` has none.
    nonisolated static func host(_ remote: String) -> String? {
        let r = remote.trimmingCharacters(in: .whitespaces)
        guard localPath(r) == nil, let m = r.contains("://")
            ? r.firstMatch(of: /^(?:https|ssh):\/\/(?:[A-Za-z0-9._~:-]+@)?([A-Za-z0-9.-]+|\[[0-9A-Fa-f:.]+\])(?::[0-9]*)?(?:\/|$)/)
            : r.firstMatch(of: /^[A-Za-z0-9._-]+@([A-Za-z0-9.-]+):/) else { return nil }
        return String(m.1)
    }

    /// The folder of a local remote (`/Volumes/USB/x.git`, `file:///…`), nil for a server.
    nonisolated static func localPath(_ remote: String) -> String? {
        let r = remote.trimmingCharacters(in: .whitespaces)
        return r.hasPrefix("file://") ? String(r.dropFirst(7)) : r.hasPrefix("/") ? r : nil
    }

    /// A repository that lies in the vault came with the vault – and pushing to a local repository
    /// runs commands from its settings and hooks. Never a target.
    nonisolated static func liesInVault(_ remote: String, root: URL) -> Bool {
        localPath(remote).map { let u = URL(fileURLWithPath: $0); return FolderRules.isInside(u, root: root) || FolderRules.isInsideByIdentity(u, root: root) } ?? false
    }

    // MARK: which remote may be used

    /// The remote stands in the vault (`.ordo/settings.json`), so whoever made the vault could name their own
    /// server – and Ordo would upload every note there. It only counts once the user allowed it on this Mac.
    enum Consent: Equatable { case allowed, denied, unknown }

    nonisolated private static func consentKey(_ root: URL, _ kind: String) -> String { "git:" + root.path + ":" + kind }

    nonisolated static func consent(_ remote: String, root: URL) -> Consent {
        let r = remote.trimmingCharacters(in: .whitespaces)
        if r.isEmpty { return .allowed }   // only local backups, nothing leaves the Mac
        if liesInVault(r, root: root) { return .denied }
        if UserDefaults.standard.string(forKey: consentKey(root, "allowed")) == r { return .allowed }
        if UserDefaults.standard.string(forKey: consentKey(root, "denied")) == r { return .denied }
        return .unknown
    }

    nonisolated static func setConsent(_ allowed: Bool, _ remote: String, root: URL) {
        let r = remote.trimmingCharacters(in: .whitespaces)
        UserDefaults.standard.set(r, forKey: consentKey(root, allowed ? "allowed" : "denied"))
        UserDefaults.standard.removeObject(forKey: consentKey(root, allowed ? "denied" : "allowed"))
    }

    nonisolated static func forgetDenial(root: URL) { UserDefaults.standard.removeObject(forKey: consentKey(root, "denied")) }

    /// Set up with an older Ordo: this Mac has already uploaded to exactly this server.
    func usedBefore(_ remote: String) async -> Bool {
        guard Self.localPath(remote) == nil, lastPush != nil,
              FileManager.default.fileExists(atPath: gitDir.appendingPathComponent("HEAD").path) else { return false }
        let r = await git(["remote", "get-url", "origin"])
        return r.ok && r.out.trimmingCharacters(in: .whitespacesAndNewlines) == remote.trimmingCharacters(in: .whitespaces)
    }

    /// What never belongs into the history.
    private static let excluded = """
        .DS_Store
        .*.icloud
        .trash/
        .ordo/state.json
        .ordo/settings.broken.json
        .ordo/demo
        .obsidian/workspace*.json
        .obsidian/cache

        """

    /// Folders in the vault that are git repositories of their own: git would only store a link to them and ask
    /// *their* git for the status, with their settings. Ordo takes them out and leaves them alone.
    private func dropNestedRepositories() async {
        let list = await git(["ls-files", "-s", "-z"])
        let links = Set(list.out.split(separator: "\0").filter { $0.hasPrefix("160000 ") }
            .compactMap { $0.split(separator: "\t", maxSplits: 1).last.map(String.init) })
        guard !links.isEmpty else { return }
        let file = gitDir.appendingPathComponent("info/exclude")
        var lines = (try? String(contentsOf: file, encoding: .utf8)) ?? Self.excluded
        for path in links {
            _ = await git(["update-index", "--force-remove", "--", path])
            let line = "/" + path.map { "\\*?[".contains($0) ? "\\\($0)" : String($0) }.joined() + "/\n"
            if path.rangeOfCharacter(from: .newlines) == nil, !lines.contains("\n" + line) { lines += line }
        }
        try? lines.write(to: file, atomically: true, encoding: .utf8)
    }

    /// git reads these files itself. As a pipe (from someone else's vault) they would block it forever.
    nonisolated static func blockingFile(_ root: URL) -> String? {
        guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileResourceTypeKey], options: [], errorHandler: { _, _ in true }) else { return nil }
        for case let u as URL in en {
            let type = (try? u.resourceValues(forKeys: [.fileResourceTypeKey]))?.fileResourceType
            guard type != .regular, type != .directory, type != .symbolicLink else { continue }
            let parts = u.pathComponents.dropFirst(root.pathComponents.count).map { $0.lowercased() }
            if parts.contains(".git") || [".gitignore", ".gitattributes", ".gitmodules"].contains(parts.last ?? "") { return u.lastPathComponent }
        }
        return nil
    }
    private func pipe() async -> String? {
        let root = self.root
        return await Task.detached(priority: .utility) { Self.blockingFile(root) }.value.map { "„\($0)“ ist keine normale Datei – bitte aus dem Vault entfernen." }
    }

    /// `git add` without ever entering a nested repository.
    private func stageAll(except missing: [String] = []) async -> Result {
        if let bad = await pipe() { return Result(code: -1, out: "", err: bad) }
        await dropNestedRepositories()
        let r = await git(["add", "-A", "--", "."] + missing.map { ":(exclude,literal)" + $0 })
        await dropNestedRepositories()   // new ones were just added as links
        return r
    }

    /// Creates the repository (outside iCloud) and points `origin` at the remote.
    func prepare(remote: String) async -> Bool {
        guard Self.consent(remote, root: root) == .allowed else { set(.error, "Dieses Ziel ist auf diesem Mac nicht erlaubt."); return false }
        localRemote = Self.localPath(remote) != nil
        if !FileManager.default.fileExists(atPath: gitDir.appendingPathComponent("HEAD").path) {
            try? FileManager.default.createDirectory(at: gitDir.deletingLastPathComponent(), withIntermediateDirectories: true)
            let r = await git(["init", "-b", "main"])
            guard r.ok else { set(.error, r.err); return false }
        }
        try? FileManager.default.createDirectory(at: gitDir.appendingPathComponent("info"), withIntermediateDirectories: true)
        try? Self.excluded.write(to: gitDir.appendingPathComponent("info/exclude"), atomically: true, encoding: .utf8)
        // a pulled symlink (e.g. ".trash → ~/Documents") is checked out as a plain text file
        _ = await git(["config", "core.symlinks", "false"])
        // commits need a name; use the global git identity if there is one
        if !(await git(["config", "user.name"])).ok { _ = await git(["config", "user.name", "Ordo"]) }
        if !(await git(["config", "user.email"])).ok { _ = await git(["config", "user.email", "ordo@localhost"]) }
        let current = await git(["remote", "get-url", "origin"])
        let url = remote.trimmingCharacters(in: .whitespaces)
        if !url.isEmpty, !Self.isValidRemote(url) {
            if current.ok { _ = await git(["remote", "remove", "origin"]) }
            set(.error, "Ungültige Repository-Adresse")
            return false
        }
        if url.isEmpty { if current.ok { _ = await git(["remote", "remove", "origin"]) } }
        else if !current.ok { _ = await git(["remote", "add", "origin", url]) }
        else if current.out.trimmingCharacters(in: .whitespacesAndNewlines) != url { _ = await git(["remote", "set-url", "origin", url]) }
        return true
    }

    /// Can the remote be reached with the Mac's git login (SSH key / credential helper)?
    func test(remote: String) async -> (ok: Bool, message: String) {
        guard Self.isValidRemote(remote) else { return (false, "Ungültige Adresse – erlaubt sind https://…, git@host:… oder ssh://…") }
        guard !Self.liesInVault(remote, root: root) else { return (false, "Das Repository darf nicht im Vault selbst liegen.") }
        let before = localRemote
        localRemote = Self.localPath(remote) != nil   // typed into the settings by the user
        defer { localRemote = before }
        let r = await git(["ls-remote", "--heads", remote.trimmingCharacters(in: .whitespaces)], workTree: false)
        return r.ok ? (true, "") : (false, Self.explain(r.err))
    }

    // MARK: status

    func refreshStatus() async {
        if let bad = await pipe() { set(.error, bad); return }
        let st = await git(["status", "--porcelain", "--ignore-submodules=all"])
        uncommitted = st.ok ? st.out.split(separator: "\n").count : 0
        // commits not on the server yet (before the first push: all of them)
        let hasRemoteBranch = (await git(["rev-parse", "--verify", "-q", "origin/main"])).ok
        let ahead = await git(["rev-list", "--count", hasRemoteBranch ? "origin/main..main" : "main"])
        unpushed = ahead.ok ? Int(ahead.out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 : 0
        if state != .error && state != .working { set(.idle, message) } else { onChange?() }
    }

    // MARK: commit / push / pull

    /// iCloud keeps some files only in the cloud; git cannot read them ("short read while indexing").
    /// Asks iCloud to download them and waits up to a minute. Returns what is still missing –
    /// those files are left out of this backup and come along next time.
    private func downloadFromICloud() async -> [String] {
        let root = self.root
        let base = root.standardizedFileURL.path + "/"
        func rel(_ urls: [URL]) -> [String] { urls.map { String($0.standardizedFileURL.path.dropFirst(base.count)) } }
        var left = await Task.detached(priority: .utility) { Self.notDownloaded(root) }.value
        for u in left { try? FileManager.default.startDownloadingUbiquitousItem(at: u) }
        // the same files didn't come down last time either: don't wait for them again
        guard !left.isEmpty, !Set(rel(left)).isSubset(of: stuck) else { stuck = Set(rel(left)); return rel(left) }
        set(.working, left.count == 1 ? "Lade „\(left[0].lastPathComponent)“ aus iCloud …" : "Lade \(left.count) Dateien aus iCloud …")
        // wait while files keep arriving (at most a minute); give up after 10 s without progress
        var idle = 0
        for _ in 0..<60 where !left.isEmpty && idle < 10 {
            try? await Task.sleep(for: .seconds(1))
            let now = await Task.detached(priority: .utility) { Self.notDownloaded(root) }.value
            idle = now.count < left.count ? 0 : idle + 1
            left = now
        }
        set(.working, "Sichern …")
        stuck = Set(rel(left))
        return rel(left)
    }

    /// Files iCloud did not download during the last backup.
    private var stuck: Set<String> = []

    /// Files in the vault that are only in iCloud, not on this Mac. (".downloaded" – a local copy
    /// with a newer one in iCloud – is readable for git, so it does not count.)
    nonisolated static func notDownloaded(_ root: URL) -> [URL] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .ubiquitousItemDownloadingStatusKey]
        guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in true }) else { return [] }
        var out: [URL] = []
        for case let u as URL in en {
            let v = try? u.resourceValues(forKeys: Set(keys))
            if v?.isDirectory == true { if u.lastPathComponent == ".trash" { en.skipDescendants() }; continue }
            if v?.ubiquitousItemDownloadingStatus == .notDownloaded { out.append(u) }
        }
        return out
    }

    /// Commits what changed. Files iCloud only has as placeholders are never committed as deleted.
    @discardableResult
    func commit() async -> Int {
        guard !busy else { return 0 }
        busy = true; defer { busy = false }
        set(.working, "Sichern …")
        let missing = await downloadFromICloud()
        let add = await stageAll(except: missing)
        if !add.ok { set(.error, Self.explain(add.err)); return 0 }
        let deleted = await git(["diff", "--cached", "--name-only", "--diff-filter=D", "-z"])
        for path in deleted.out.split(separator: "\0").map(String.init) where !path.isEmpty {
            let u = root.appendingPathComponent(path)
            let placeholder = u.deletingLastPathComponent().appendingPathComponent("." + u.lastPathComponent + ".icloud")
            if FileManager.default.fileExists(atPath: placeholder.path) {
                _ = await git(["reset", "-q", "--", path])
                try? FileManager.default.startDownloadingUbiquitousItem(at: u)
            }
        }
        // a note that suddenly holds another note's text gets a warning (the old text stays in the history)
        if let check = checkChanged {
            let modified = await git(["diff", "--cached", "--name-only", "--diff-filter=M", "-z"])
            for path in modified.out.split(separator: "\0").map(String.init) where path.lowercased().hasSuffix(".md") {
                let old = await git(["show", "HEAD:" + path])
                if old.ok { check(path, old.out) }
            }
        }
        let staged = await git(["diff", "--cached", "--name-only", "-z"])   // -z: names with umlauts unquoted
        let paths = staged.out.split(separator: "\0").map(String.init).filter { !$0.isEmpty }
        let n = paths.count
        if n > 0 {
            let first = !(await git(["rev-parse", "--verify", "-q", "HEAD"])).ok
            let r = await git(["commit", "-q", "-m", first ? "Ordo: erste Sicherung (\(n) Dateien)" : Self.commitMessage(paths)])
            if !r.ok { set(.error, Self.explain(r.err)); return 0 }
            lastCommit = Date()
        }
        set(.idle)
        await refreshStatus()
        return n
    }

    /// "Ordo: Integralrechnung", "Ordo: ACID, Java Basics", "Ordo: ACID, Ideen, Willkommen +4 weitere" –
    /// the note names instead of only a count, so the history says what changed.
    nonisolated static func commitMessage(_ paths: [String]) -> String {
        let names = paths.map { p -> String in
            let file = (p as NSString).lastPathComponent
            return file.lowercased().hasSuffix(".md") ? String(file.dropLast(3)) : file
        }
        let shown = names.prefix(3).joined(separator: ", ")
        return "Ordo: " + shown + (names.count > 3 ? " +\(names.count - 3) weitere" : "")
    }

    /// A note's text in the last backup (nil: no backup of it).
    func committedText(_ path: String) async -> String? {
        let r = await git(["show", "HEAD:" + path])
        return r.ok ? r.out : nil
    }

    // MARK: versions (Einstellungen → Versionen)

    /// Every note in the backups – deleted ones too – most recently changed first.
    func historyNotes() async -> [String] {
        let r = await git(["log", "--format=", "--name-only", "-z", "--", "*.md"])
        var seen = Set<String>(), out: [String] = []
        for p in r.out.split(whereSeparator: { $0 == "\0" || $0 == "\n" }).map(String.init) where !p.isEmpty && seen.insert(p).inserted { out.append(p) }
        return out
    }

    /// The backed-up versions of one note, newest first – across renames and moves (`--follow`).
    /// `path` is the note's name in that backup.
    func versions(_ path: String) async -> [(commit: String, date: Int, path: String)] {
        guard Self.isNotePath(path) else { return [] }
        let r = await git(["log", "--follow", "--format=%x1e%H %ct", "--name-status", "-z", "--", path])
        var out: [(commit: String, date: Int, path: String)] = []
        for rec in r.out.split(separator: "\u{1e}") {
            let parts = rec.split(separator: "\0", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            let head = parts.first?.split(separator: " ") ?? []
            guard head.count == 2, let date = Int(head[1]), parts.count >= 3 else { continue }
            let status = parts[1]
            if status.hasPrefix("D") { continue }                                  // deleted here: nothing to show
            let p = status.hasPrefix("R") || status.hasPrefix("C") ? (parts.count > 3 ? parts[3] : "") : parts[2]
            if Self.isNotePath(p) { out.append((String(head[0]), date, p)) }
        }
        return out
    }

    /// A note's text in one backup (nil: not there).
    func versionText(commit: String, path: String) async -> String? {
        guard Self.isCommit(commit), Self.isNotePath(path) else { return nil }
        let r = await git(["show", commit + ":" + path])
        return r.ok ? r.out : nil
    }

    nonisolated static func isCommit(_ s: String) -> Bool {
        s.count == 40 && s.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    /// A relative `.md` path, nothing that git could read as an option or a hidden folder.
    nonisolated static func isNotePath(_ p: String) -> Bool {
        !p.isEmpty && p.lowercased().hasSuffix(".md") && !p.hasPrefix("/") && !p.hasPrefix(":")
            && !p.split(separator: "/").contains(where: { $0.hasPrefix(".") || $0.hasPrefix("-") })
            && p.rangeOfCharacter(from: .controlCharacters) == nil
    }

    func push() async -> Bool {
        guard !busy else { return false }
        guard (await git(["remote", "get-url", "origin"])).ok else { set(.error, "Kein Remote eingetragen"); return false }
        busy = true; defer { busy = false }
        set(.working, "Hochladen …")
        let r = await git(["push", "-q", "-u", "origin", "main"])
        if !r.ok { set(.error, Self.explain(r.err)); return false }
        lastPush = Date()
        set(.idle)
        await refreshStatus()
        return true
    }

    /// Gets changes from the remote. If the same note changed on both sides, nothing is
    /// lost: the other version is saved next to it as "Name (Konflikt).md".
    func pull() async -> Bool {
        guard !busy else { return false }
        guard (await git(["remote", "get-url", "origin"])).ok else { return false }
        busy = true; defer { busy = false }
        set(.working, "Holen …")
        // commit local work first so the merge has something to work with
        let staged = await stageAll()
        guard staged.ok else { set(.error, Self.explain(staged.err)); return false }
        if !(await git(["diff", "--cached", "--quiet"])).ok {
            let first = !(await git(["rev-parse", "--verify", "-q", "HEAD"])).ok
            _ = await git(["commit", "-q", "-m", first ? "Ordo: erste Sicherung" : "Ordo: vor dem Holen gesichert"])
            lastCommit = Date()
        }
        let fetch = await git(["fetch", "-q", "origin"])
        if !fetch.ok { set(.error, Self.explain(fetch.err)); return false }
        guard (await git(["rev-parse", "--verify", "-q", "origin/main"])).ok else { lastPull = Date(); set(.idle); return true }  // empty remote
        let merge = await git(["merge", "--no-edit", "-q", "origin/main"])
        if !merge.ok {
            await dropNestedRepositories()
            let conflicted = await git(["diff", "--name-only", "--diff-filter=U", "-z"])
            let files = conflicted.out.split(separator: "\0").map(String.init).filter { !$0.isEmpty }
            if files.isEmpty { _ = await git(["merge", "--abort"]); set(.error, Self.explain(merge.err)); return false }
            for path in files {
                let theirs = await git(["show", ":3:\(path)"])
                let ns = path as NSString
                // raw bytes (pictures stay intact); an older conflict copy is never overwritten
                let ext = ns.pathExtension.isEmpty ? "" : "." + ns.pathExtension
                var copy = ns.deletingPathExtension + " (Konflikt)" + ext
                var i = 2
                while FileManager.default.fileExists(atPath: root.appendingPathComponent(copy).path) {
                    copy = ns.deletingPathExtension + " (Konflikt \(i))" + ext; i += 1
                }
                let dest = root.appendingPathComponent(copy)
                if theirs.ok, FolderRules.isInside(dest, root: root) { try? theirs.data.write(to: dest, options: .atomic) }
                _ = await git(["checkout", "--ours", "--", path])
                _ = await git(["add", "--", path, copy])
            }
            _ = await git(["commit", "-q", "-m", "Ordo: Konflikte gesichert (\(files.count))"])
        }
        lastPull = Date()
        set(.idle)
        await refreshStatus()
        return true
    }

    /// Short German explanation of the usual git errors.
    nonisolated static func explain(_ err: String) -> String {
        let e = err.lowercased()
        if e.contains("permission denied") || e.contains("authentication") || e.contains("could not read username") || e.contains("403") {
            return "Anmeldung fehlgeschlagen – richte auf dem Mac einen SSH-Schlüssel oder die GitHub CLI ein (siehe Einstellungen › Git-Sync)."
        }
        if e.contains("could not resolve host") || e.contains("timed out") || e.contains("network") { return "Keine Verbindung zum Server." }
        if e.contains("repository not found") || e.contains("does not appear to be a git repository") { return "Repository nicht gefunden – stimmt die Adresse?" }
        if e.contains("rejected") || e.contains("non-fast-forward") { return "Auf dem Server gibt es neuere Änderungen – erst holen, dann hochladen." }
        return err.split(separator: "\n").last.map(String.init) ?? "Git-Fehler"
    }

    var statusJSON: [String: Any] {
        [
            "state": state.rawValue, "message": message, "uncommitted": uncommitted, "unpushed": unpushed,
            "lastCommit": lastCommit?.timeIntervalSince1970 ?? 0, "lastPush": lastPush?.timeIntervalSince1970 ?? 0, "lastPull": lastPull?.timeIntervalSince1970 ?? 0,
        ]
    }
}
#endif
