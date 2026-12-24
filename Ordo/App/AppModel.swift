import Foundation
import Observation
import SwiftUI
import PhotosUI

/// Native side of Ordo: owns the open vault and the web shell, and provides
/// what a web page cannot do itself (files, iCloud, pickers, PDF, sharing).
@MainActor
@Observable
final class AppModel {
    var vault: VaultStore?

    // native pickers driven by the web shell
    var showFolderPicker = false
    var showPhotoPicker = false
    var photoSelection: [PhotosPickerItem] = []
    var shareURLs: [URL] = []
    /// Interface language of the web shell ("de" / "en"), mirrored for the native menu bar.
    var lang: String = UserDefaults.standard.string(forKey: "lang") ?? (Locale.preferredLanguages.first?.hasPrefix("de") == true ? "de" : "en")

    /// Translates the native menu titles.
    func L(_ de: String, _ en: String) -> String { lang == "en" ? en : de }

    @ObservationIgnored let shell = ShellController()
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var lastRevision = -1
    @ObservationIgnored private var lastPurge = Date()
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var retries = 0
    #if os(macOS)
    @ObservationIgnored private var watcher: FileWatcher?
    #endif
    @ObservationIgnored var photoContinuation: CheckedContinuation<[(Data, String)], Never>?

    init() {
        shell.app = self
    }

    // MARK: vault lifecycle

    /// `remember: false` for `--vault` launches (tests): they must not replace the vault the user last had open.
    func openVault(_ url: URL, remember: Bool = true) {
        closeVault(notify: false)
        _ = url.startAccessingSecurityScopedResource()
        let store = VaultStore(root: url)
        SchemeHandler.vaultRoot = url
        if remember { VaultAccess.remember(url) }
        store.onRename = { [weak self] old, new in self?.shell.callJSON("ordo.host.renamed", ["from": old, "to": new]) }
        store.onExternalChange = { [weak self] path, text in self?.shell.callJSON("ordo.host.externalChange", ["path": path, "text": text]) }
        store.onDelete = { [weak self] path in self?.shell.callJSON("ordo.host.deleted", path) }
        store.onForeignContent = { [weak self] path, source, canRestore in self?.shell.callJSON("ordo.host.foreignContent", ["path": path, "source": source, "canRestore": canRestore]) }
        #if os(macOS)
        // reads the backup directly: at launch this runs before Git-Sync starts (and backs up)
        store.backupText = { [weak store] path in
            guard let store else { return nil }
            guard store.settings.gitEnabled, GitSync.gitAvailable() else { return nil }
            return await GitSync(root: store.root).committedText(path)
        }
        #endif
        vault = store
        Task {
            await store.refresh()
            lastPurge = Date(); store.purgeTrash()   // old trash goes at start (and once a day after)
            lastRevision = store.revision
            shell.callJSON("ordo.host.vaultOpened", vaultInfo(store))
            retryIfUnreadable(store)
            #if os(macOS)
            startGit()
            #endif
        }
        #if os(macOS)
        // the Mac reports every change itself: no polling – unless the watcher can't start
        watcher = FileWatcher(path: url.path) { [weak self] in Task { @MainActor in self?.refreshNow() } }
        let poll: Duration? = watcher == nil ? .seconds(30) : nil
        #else
        let poll: Duration? = .seconds(3)   // iOS gets no file events for the iCloud folder
        #endif
        guard let poll else { return }
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: poll)
                guard let self, let v = self.vault, v === store else { return }
                await v.refresh()
                self.pushIndexIfNeeded()
                self.purgeTrashIfDue()
            }
        }
    }

    /// Old trash also goes while Ordo stays open for days – checked on activity, not on a timer.
    private func purgeTrashIfDue() {
        guard let v = vault, Date().timeIntervalSince(lastPurge) > 86_400 else { return }
        lastPurge = Date()
        v.purgeTrash()
    }

    #if os(macOS)
    // MARK: Git-Sync (Mac only; the iPhone gets everything through iCloud)

    @ObservationIgnored var git: GitSync?
    @ObservationIgnored private var gitTask: Task<Void, Never>?

    /// (Re)starts Git-Sync for the open vault. Nothing is uploaded or fetched on its own:
    /// every network step (and so every Touch-ID prompt) comes from "Jetzt sichern" / "Holen" –
    /// or, if switched on, from the daily upload (at most one try a day).
    /// There is no polling: the local status (the dot in the status bar) is checked again when
    /// a file changes and when Ordo comes to the front; the daily upload is due-checked then, too.
    func startGit() {
        gitTask?.cancel(); gitTask = nil; gitCheck?.cancel(); git = nil
        guard let store = vault, store.settings.gitEnabled, GitSync.gitAvailable() else { pushGitStatus(); return }
        let g = GitSync(root: store.root), remote = store.settings.gitRemote
        switch GitSync.consent(remote, root: store.root) {
        case .allowed: break
        case .denied: pushGitStatus(); return
        case .unknown:
            gitTask = Task { [weak self] in
                let known = await g.usedBefore(remote)
                guard !Task.isCancelled, let self, self.vault === store, store.settings.gitRemote == remote else { return }
                GitSync.setConsent(known || self.askForRemote(remote), remote, root: store.root)
                self.startGit()
            }
            return
        }
        git = g
        g.onChange = { [weak self] in self?.pushGitStatus() }
        g.checkChanged = { [weak store] path, old in store?.flagIfForeign(path, old: old) }
        gitTask = Task {
            guard await g.prepare(remote: remote) else { return }
            if store.settings.gitDailyUpload { await g.dailyUploadIfDue() }
            await g.refreshStatus()
        }
    }

    /// The vault brought a backup target this Mac doesn't know: only the user can allow it.
    private func askForRemote(_ remote: String) -> Bool {
        #if DEBUG
        if let answer = ProcessInfo.processInfo.environment["ORDO_DEBUG_GIT_CONSENT"] { NSLog("DBG consent %@", remote); return answer == "yes" }
        #endif
        // a repository on this Mac or a disk can run commands when something is pushed: only if typed in by the user
        guard let host = GitSync.host(remote), GitSync.isValidRemote(remote) else { return false }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("Dieser Vault will deine Notizen hochladen", "This vault wants to upload your notes")
        alert.informativeText = L("Server: \(host)\nZiel: \(remote)\n\nDie Adresse steht in den Einstellungen des Vaults. Erlaube sie nur, wenn du sie selbst eingetragen hast – sonst bekommt jemand Fremder alle Notizen aus diesem Ordner.",
                                  "Server: \(host)\nTarget: \(remote)\n\nThe address is stored in the vault's settings. Only allow it if you entered it yourself – otherwise a stranger gets every note in this folder.")
        alert.addButton(withTitle: L("Nicht erlauben", "Don't allow"))
        alert.addButton(withTitle: L("Erlauben", "Allow"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    @ObservationIgnored private var gitCheck: Task<Void, Never>?
    @ObservationIgnored private var gitAutoCommit: Task<Void, Never>?

    /// Checks the git status a moment after something happened (a burst of saves becomes one `git status`).
    func gitStatusSoon() {
        guard let g = git else { return }
        gitCheck?.cancel()
        gitCheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            await self?.gitTask?.value           // the repository must be set up first
            guard !Task.isCancelled, let self, self.git === g, !g.isBusy else { return }   // a backup refreshes the status itself
            await g.refreshStatus()
        }
        // a minute after the last change: a local backup (commit only – no upload, no Touch ID),
        // so every version can be brought back, not only the last uploaded one
        gitAutoCommit?.cancel()
        gitAutoCommit = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            await self?.gitTask?.value
            guard !Task.isCancelled, let self, self.git === g else { return }
            await g.commit()
        }
    }

    /// Ordo came to the front: is today's upload due (Ordo may have stayed open overnight), and is the dot current?
    func appBecameActive() {
        guard let g = git, let store = vault else { return }
        if store.settings.gitDailyUpload {
            Task { [weak self] in
                await self?.gitTask?.value
                guard self?.git === g else { return }
                await g.dailyUploadIfDue()
            }
        }
        gitStatusSoon()
    }

    func pushGitStatus() {
        shell.callJSON("ordo.host.gitStatus", git?.statusJSON ?? ["state": vault?.settings.gitEnabled == true && !GitSync.gitAvailable() ? "nogit" : "off"])
    }
    #endif

    func closeVault(notify: Bool = true) {
        #if os(macOS)
        watcher = nil
        gitTask?.cancel(); gitTask = nil; gitCheck?.cancel(); gitAutoCommit?.cancel(); git = nil
        #endif
        refreshTask?.cancel()
        retryTask?.cancel(); retryTask = nil; retries = 0
        if let v = vault { v.root.stopAccessingSecurityScopedResource() }
        vault = nil
        SchemeHandler.vaultRoot = nil
        lastRevision = -1
        if notify { shell.callJSON("ordo.host.vaultClosed", bootInfo()) }
    }

    func refreshNow() {
        guard let v = vault else { return }
        Task { await v.refresh(); pushIndexIfNeeded(); retryIfUnreadable(v) }
        purgeTrashIfDue()
        #if os(macOS)
        gitStatusSoon()
        #endif
    }

    /// The vault (or a folder in it) could not be read – iCloud busy, the Mac just woke up …:
    /// try again a few times, so the list catches up even without a new file event (#27).
    private func retryIfUnreadable(_ v: VaultStore) {
        guard v.scanFailed else { retries = 0; return }
        guard retryTask == nil, retries < 3 else { return }
        retries += 1
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self, self.vault === v else { return }
            self.retryTask = nil
            await v.refresh()
            self.pushIndexIfNeeded()
            self.retryIfUnreadable(v)
        }
    }

    func pushIndexIfNeeded() {
        guard let v = vault, v.revision != lastRevision else { return }
        lastRevision = v.revision
        shell.callJSON("ordo.host.index", v.indexSnapshot())
    }

    func vaultInfo(_ v: VaultStore) -> [String: Any] {
        [
            "name": v.name,
            "path": v.root.path,
            "importedFromObsidian": v.importedFromObsidian,
            "isObsidianVault": ObsidianImport.isObsidianVault(v.root),
            "isDemo": Self.isDemo(v.root),
        ]
    }

    /// `tools/demo/make_vault.py` leaves this file so the app can offer "enough seen".
    static func demoMarker(_ root: URL) -> URL { FolderRules.ownFolder(root, ".ordo").appendingPathComponent("demo") }
    /// A plain file inside the vault – not a folder, not something behind a symlink.
    static func isDemo(_ root: URL) -> Bool {
        let marker = demoMarker(root)
        return FolderRules.isInside(marker, root: root) && VaultStore.isRegularFile(marker)
    }

    /// Ends the demo: `keep` turns it into a normal vault, otherwise the whole folder
    /// goes to the system trash (removed only if there is none) and the picker shows.
    func endDemo(keep: Bool) throws {
        guard let v = vault else { return }
        let root = v.root
        // only a vault that really is the demo – never on the web page's word alone
        guard Self.isDemo(root) else { throw HostError(message: "Das ist kein Demo-Vault.") }
        if keep { try? FileManager.default.removeItem(at: Self.demoMarker(root)); return }
        closeVault(notify: false)
        if let rec = VaultAccess.recent.first(where: { $0.path == root.path }) { VaultAccess.forget(rec) }
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() }; shell.callJSON("ordo.host.vaultClosed", bootInfo()) }
        // only ever into the trash, never deleted for good (a vault could carry a stray demo marker)
        try FileManager.default.trashItem(at: root, resultingItemURL: nil)
    }

    func bootInfo() -> [String: Any] {
        #if os(macOS)
        let platform = "mac"
        let phone = false
        #else
        let platform = "ios"
        let phone = Platform.isPhone
        #endif
        return [
            "platform": platform,
            "isPhone": phone,
            "vault": vault.map(vaultInfo) ?? NSNull(),
            "recent": VaultAccess.recent.map { ["name": $0.name, "path": $0.path] },
            "obsidianVaults": ObsidianImport.knownVaults().map { ["name": $0.lastPathComponent, "path": $0.path] },
            "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
        ]
    }

    func openLastVaultIfPossible() {
        guard vault == nil else { return }
        // `Ordo --vault /path/to/folder` opens a folder directly
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--vault"), args.indices.contains(i + 1) {
            openVault(URL(fileURLWithPath: args[i + 1], isDirectory: true), remember: false)
            return
        }
        guard let last = VaultAccess.lastVault, let url = VaultAccess.resolve(last) else { return }
        openVault(url)
    }

    // MARK: photos (iOS) – the web shell awaits the result

    func pickPhotos() async -> [(Data, String)] {
        await withCheckedContinuation { c in
            photoContinuation = c
            photoSelection = []
            showPhotoPicker = true
        }
    }

    func photoPickerChanged(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty, let c = photoContinuation else { return }
        photoContinuation = nil
        Task {
            var out: [(Data, String)] = []
            for item in items {
                if let data = try? await item.loadTransferable(type: Data.self) {
                    out.append((data, item.supportedContentTypes.first?.preferredMIMEType ?? "image/jpeg"))
                }
            }
            c.resume(returning: out)
        }
    }

    func photoPickerDismissed() {
        // dismissed without a selection
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            if let c = photoContinuation, photoSelection.isEmpty { photoContinuation = nil; c.resume(returning: []) }
        }
    }
}
