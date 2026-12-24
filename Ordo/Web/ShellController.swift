import Foundation
import WebKit
import UniformTypeIdentifiers
import NaturalLanguage
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The single web view that draws Ordo's whole interface (like Obsidian),
/// and the request handlers it calls via `request({type: …})`.
@MainActor
final class ShellController: WebController {
    weak var app: AppModel?
    /// Smaller versions from the last "compressPlan", written on "applyCompress".
    private var compressCache: [String: Data] = [:]
    #if DEBUG && os(macOS)
    private var savedClipboard: [[(NSPasteboard.PasteboardType, Data)]] = []
    #endif
    private let exporter = PDFExporter()

    init() {
        super.init(page: "app.html")
        #if os(macOS)
        (webView as? OrdoWebView)?.onHotkey = { [weak self] combo in self?.callJSON("ordo.host.hotkey", combo) }
        #endif
    }

    /// Runs a command of the web app (used by the native menu bar).
    func command(_ id: String) { callJSON("ordo.host.command", id) }

    /// Where a note ended up after a save / sort (the web side announces a move).
    /// "Name.pdf", or "Name 2.pdf" … if that is taken – an export never replaces a file that is already there.
    static func freeName(in dir: URL, _ base: String, ext: String) -> URL {
        var url = dir.appendingPathComponent(base + "." + ext)
        var i = 2
        while FileManager.default.fileExists(atPath: url.path) { url = dir.appendingPathComponent("\(base) \(i).\(ext)"); i += 1 }
        return url
    }

    #if os(macOS)
    /// A kept word as stored and with a capital first letter (older entries of Ordo's list are lowercase).
    nonisolated static func spellVariants(_ w: String) -> [String] {
        let cap = w.prefix(1).uppercased() + w.dropFirst()
        return cap == w ? [w] : [w, cap]
    }

    #endif

    static func moveResult(_ path: String, _ dest: String?) -> [String: Any] {
        ["path": dest ?? path, "moved": dest != nil, "from": path]
    }

    override func handle(_ type: String, _ body: [String: Any]) async throws -> Any? {
        guard let app else { return nil }
        let str = { (k: String) in body[k] as? String ?? "" }

        // requests that work without a vault
        switch type {
        case "boot":
            return app.bootInfo()
        case "log":
            NSLog("JS %@", str("message"))
            return nil
        case "pickVault":
            #if os(macOS)
            Platform.chooseFolder { app.openVault($0) }
            #else
            app.showFolderPicker = true
            #endif
            return nil
        case "openVault":
            // only folders the user picked before or Obsidian knows – never any path the page names
            let url = URL(fileURLWithPath: str("path"), isDirectory: true)
            if let rec = VaultAccess.recent.first(where: { $0.path == url.path }), let resolved = VaultAccess.resolve(rec) {
                app.openVault(resolved)
            } else if ObsidianImport.knownVaults().contains(where: { $0.standardizedFileURL.path == url.standardizedFileURL.path }) {
                app.openVault(url)
            } else {
                throw HostError(message: "Unbekannter Ordner – bitte über „Ordner öffnen“ wählen.")
            }
            return nil
        case "closeVault":
            app.closeVault()
            return nil
        case "forgetVault":
            if let rec = VaultAccess.recent.first(where: { $0.path == str("path") }) { VaultAccess.forget(rec) }
            return app.bootInfo()
        case "external":
            if let url = URL(string: str("url")) { openExternal(url) }
            return nil
        case "fonts":
            #if os(macOS)
            return NSFontManager.shared.availableFontFamilies.sorted()
            #else
            return UIFont.familyNames.sorted()
            #endif
        case "textChecking":
            // grammar: WebKit (after a restart of Ordo) · autocorrect: our own, see "correct"
            for (js, key) in [("grammar", "WebGrammarCheckingEnabled"), ("autocorrect", "OrdoAutocorrect")] {
                if let v = body[js] as? Bool { UserDefaults.standard.set(v, forKey: key) }
            }
            return ["grammar": UserDefaults.standard.bool(forKey: "WebGrammarCheckingEnabled"),
                    "autocorrect": UserDefaults.standard.bool(forKey: "OrdoAutocorrect")]
        case "spelling":
            // misspelled words of the visible text (underlined in the editor), languages detected by macOS
            #if os(macOS)
            let text = str("text"), ns = text as NSString
            guard ns.length > 0, ns.length <= 60_000 else { return [] }
            let results = NSSpellChecker.shared.check(text, range: NSRange(location: 0, length: ns.length), types: NSTextCheckingResult.CheckingType.spelling.rawValue,
                                                      options: nil, inSpellDocumentWithTag: 0, orthography: nil, wordCount: nil)
            return results.prefix(2000).map { [$0.range.location, $0.range.length] }
            #else
            return []
            #endif
        case "spellGuesses":
            // right click on an underlined word: suggestions of macOS (language of the sentence)
            #if os(macOS)
            let text = str("text"), ns = text as NSString
            let from = body["from"] as? Int ?? -1, to = body["to"] as? Int ?? -1
            guard ns.length <= 2000, from >= 0, to > from, to <= ns.length else { return [] }
            let lang = NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue ?? NSSpellChecker.shared.language()
            return Array((NSSpellChecker.shared.guesses(forWordRange: NSRange(location: from, length: to - from), in: text, language: lang, inSpellDocumentWithTag: 0) ?? []).prefix(6))
            #else
            return []
            #endif
        case "learnWord":
            // "Zum Wörterbuch hinzufügen": the user's macOS dictionary (same as in other Mac apps); one plain word only
            #if os(macOS)
            let word = str("word")
            guard (1...64).contains(word.count), word.allSatisfy({ $0.isLetter || $0 == "-" || $0 == "'" || $0 == "’" }) else { return false }
            NSSpellChecker.shared.learnWord(word)
            return true
            #else
            return false
            #endif
        case "unlearnWord":
            // Settings › Wörterbuch: remove a word Ordo added to the macOS dictionary
            #if os(macOS)
            let word = str("word")
            guard (1...64).contains(word.count) else { return false }
            let learned = Self.spellVariants(word).filter { NSSpellChecker.shared.hasLearnedWord($0) }
            learned.forEach { NSSpellChecker.shared.unlearnWord($0) }
            return !learned.isEmpty
            #else
            return false
            #endif
        case "learnedWords":
            // which of Ordo's kept words are in the macOS dictionary (macOS has no API to list them all)
            #if os(macOS)
            let words = (body["words"] as? [String] ?? []).prefix(2000).filter { (1...64).contains($0.count) }
            return words.filter { Self.spellVariants($0).contains { NSSpellChecker.shared.hasLearnedWord($0) } }
            #else
            return [String]()
            #endif
        case "correct":
            // autocorrect of the word just typed (WebKit's own does not reach the CodeMirror editor):
            // macOS spell checker, language of the sentence, only for a word it marks as misspelled
            #if os(macOS)
            guard UserDefaults.standard.bool(forKey: "OrdoAutocorrect") else { return nil }
            let text = str("text"), ns = text as NSString
            let from = body["from"] as? Int ?? -1, to = body["to"] as? Int ?? -1
            guard ns.length <= 2000, from >= 0, to > from, to <= ns.length else { return nil }
            let range = NSRange(location: from, length: to - from)
            let checker = NSSpellChecker.shared
            let lang = NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue ?? checker.language()
            let miss = checker.checkSpelling(of: ns.substring(with: range), startingAt: 0, language: lang, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil)
            guard miss.location != NSNotFound else { return nil }
            // only when it is very sure: one typo (swapped, missing, extra or wrong letter), same first letter,
            // at least 4 letters, and no other suggestion that is just as close
            let word = ns.substring(with: range)
            guard word.count >= 4, let fix = checker.correction(forWordRange: range, in: text, language: lang, inSpellDocumentWithTag: 0),
                  fix.first?.lowercased() == word.first?.lowercased(), TypoDistance.of(word.lowercased(), fix.lowercased()) == 1 else { return nil }
            let guesses = checker.guesses(forWordRange: range, in: text, language: lang, inSpellDocumentWithTag: 0) ?? []
            let rivals = guesses.filter { $0.lowercased() != fix.lowercased() && TypoDistance.of(word.lowercased(), $0.lowercased()) <= 1 }
            return rivals.isEmpty ? fix : nil
            #else
            return nil
            #endif
        case "setLanguage":
            app.lang = str("lang") == "en" ? "en" : "de"
            UserDefaults.standard.set(app.lang, forKey: "lang")
            return nil
        case "setZoom":
            let z = max(0.6, min(1.6, body["zoom"] as? Double ?? 1))
            webView.pageZoom = z
            #if os(macOS)
            (webView as? OrdoWebView)?.zoom = z
            #endif
            return nil
        case "hotkeys":
            #if os(macOS)
            (webView as? OrdoWebView)?.boundHotkeys = Set(body["combos"] as? [String] ?? [])
            #endif
            return nil
        case "dragRegions":
            #if os(macOS)
            let rects = (body["rects"] as? [[Double]] ?? []).filter { $0.count == 4 }.map { CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) }
            (webView as? OrdoWebView)?.dragRects = rects
            #endif
            return nil
        case "fetchText":
            // community theme browser: download a stylesheet / list
            guard let url = URL(string: str("url")), url.scheme == "https", url.host == "raw.githubusercontent.com" else { throw HostError(message: "Ungültige Adresse") }
            let (data, response) = try await URLSession.shared.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200, response.url?.host == url.host else { throw HostError(message: "Nicht gefunden") }
            guard data.count < 8_000_000 else { throw HostError(message: "Datei zu groß") }
            return String(decoding: data, as: UTF8.self)
        default: break
        }

        guard let v = app.vault else { throw HostError(message: "Kein Vault geöffnet") }
        switch type {
        case "index":
            await v.untilLoaded()
            return v.indexSnapshot()
        case "read":
            return v.text(str("path")) ?? ""
        case "write":
            let path = str("path")
            v.write(path, text: str("text"))
            let dest = (body["typingTag"] as? Bool ?? false) ? nil : v.autoSort(path)
            app.pushIndexIfNeeded()
            return Self.moveResult(path, dest)
        case "sort":
            let path = str("path")
            let dest = v.autoSort(path)
            app.pushIndexIfNeeded()
            return Self.moveResult(path, dest)
        case "restoreReplaced":
            let ok = v.restoreReplaced(str("path"))
            if ok { app.pushIndexIfNeeded() }
            return ok
        case "leave":
            let path = str("path")
            let dest = v.autoSort(path, leaving: true)
            app.pushIndexIfNeeded()
            return Self.moveResult(path, dest)
        case "noteOpened":
            v.noteOpened(str("path"))
            return nil
        case "create":
            let folder = body["folder"] as? String
            let path = v.createNote(in: folder, title: body["title"] as? String, text: str("text"))
            app.pushIndexIfNeeded()
            return path
        case "createFolder":
            let path = v.uniquePath(str("path"))
            v.createFolder(path)
            app.pushIndexIfNeeded()
            return path
        case "rename":
            let path = str("path")
            let dest = Paths.isNote(path) ? try v.renameNote(path, to: str("name")) : try renameOther(v, path, str("name"))
            app.pushIndexIfNeeded()
            return dest
        case "move":
            let path = str("path"), folder = str("folder")
            var dest = path
            if v.notes[path] != nil { dest = try v.moveNote(path, toFolder: folder, manual: body["manual"] as? Bool ?? true) }
            else if v.folders.contains(path) { try v.moveFolder(path, into: folder); dest = Paths.join(folder, Paths.file(path)) }
            else { try v.moveFile(path, toFolder: folder); dest = Paths.join(folder, Paths.file(path)) }
            app.pushIndexIfNeeded()
            return dest
        case "endDemo":
            try app.endDemo(keep: body["keep"] as? Bool ?? false)
            return nil
        case "trash":
            try v.trash(str("path"))
            app.pushIndexIfNeeded()
            return nil
        case "copyToClipboard":
            // "Kopieren als …": plain text and optionally formatted HTML (pictures embedded) – only strings, nothing runs
            let plain = str("plain")
            let html = body["html"] as? String
            guard plain.utf8.count < 5_000_000, (html?.utf8.count ?? 0) < 80_000_000 else { throw HostError(message: "Zu groß zum Kopieren") }
            #if os(macOS)
            // one item: HTML with every picture (Word, Pages, Mail) and the text. No picture of its own: with one,
            // chats (Claude, Signal) paste only the picture and drop the text (#22).
            let item = NSPasteboardItem()
            if let html { item.setString(html, forType: .html) }
            item.setString(plain, forType: .string)
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects([item])
            #else
            var item: [String: Any] = [UTType.utf8PlainText.identifier: plain]
            if let html { item[UTType.html.identifier] = html }
            UIPasteboard.general.items = [item]
            #endif
            return nil
        #if DEBUG && os(macOS)
        case "debugSaveClipboard":   // automated checks: keep the user's clipboard, give it back afterwards
            let pb = NSPasteboard.general
            savedClipboard = pb.pasteboardItems?.map { item in item.types.compactMap { t in item.data(forType: t).map { (t, $0) } } } ?? []
            return nil
        case "debugReadClipboard":
            let pb = NSPasteboard.general
            let items = pb.pasteboardItems ?? []
            return ["types": pb.types?.map(\.rawValue) ?? [], "html": pb.string(forType: .html) ?? "", "plain": pb.string(forType: .string) ?? "",
                    "items": items.count, "pngs": items.filter { $0.data(forType: .png) != nil }.count]
        case "debugRestoreClipboard":
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects(savedClipboard.map { pairs in let it = NSPasteboardItem(); for (t, d) in pairs { it.setData(d, forType: t) }; return it })
            return nil
        case "debugPaste":
            // automated checks: a real ⌘V with the given clipboard; the user's clipboard is restored afterwards
            let pb = NSPasteboard.general
            let saved = pb.pasteboardItems?.map { item in item.types.compactMap { t in item.data(forType: t).map { (t, $0) } } } ?? []
            pb.clearContents()
            if let html = body["html"] as? String { pb.setString(html, forType: .html) }
            if let plain = body["plain"] as? String { pb.setString(plain, forType: .string) }
            webView.window?.makeKeyAndOrderFront(nil); webView.window?.makeFirstResponder(webView); NSApp.sendAction(#selector(NSText.paste(_:)), to: webView, from: nil)
            try await Task.sleep(nanoseconds: 300_000_000)
            pb.clearContents()
            pb.writeObjects(saved.map { pairs in let it = NSPasteboardItem(); for (t, d) in pairs { it.setData(d, forType: t) }; return it })
            return nil
        case "debugCopy":
            let pb = NSPasteboard.general
            let saved = pb.pasteboardItems?.map { item in item.types.compactMap { t in item.data(forType: t).map { (t, $0) } } } ?? []
            webView.window?.makeKeyAndOrderFront(nil); webView.window?.makeFirstResponder(webView)
            NSApp.sendAction(#selector(NSText.copy(_:)), to: webView, from: nil)
            try await Task.sleep(nanoseconds: 300_000_000)
            let got = ["types": pb.types?.map(\.rawValue) ?? [], "html": pb.string(forType: .html) ?? "", "plain": pb.string(forType: .string) ?? ""] as [String: Any]
            if body["paste"] as? Bool == true {   // paste it right back (round trip inside Ordo)
                NSApp.sendAction(#selector(NSText.paste(_:)), to: webView, from: nil)
                try await Task.sleep(nanoseconds: 300_000_000)
            }
            pb.clearContents()
            pb.writeObjects(saved.map { pairs in let it = NSPasteboardItem(); for (t, d) in pairs { it.setData(d, forType: t) }; return it })
            return got
        #endif
        case "discardMarkedText":
            // a dead key (´ `) was used to wrap a selection: forget it, otherwise macOS
            // combines it with the next key (a → á) or adds another ` on space
            #if os(macOS)
            webView.inputContext?.discardMarkedText()
            #endif
            return nil
        case "trashList":
            return ["items": v.listTrash(), "days": v.settings.trashDays]
        case "trashRestore":
            let path = try await v.restoreFromTrash(str("name"))
            app.pushIndexIfNeeded()
            return path
        case "trashDelete":
            try v.deleteFromTrash(str("name"))
            return nil
        case "trashEmpty":
            try v.emptyTrash()
            return nil
        case "setPinned":
            let path = str("path")
            let dest = v.setPinned(path, body["pinned"] as? Bool ?? true)
            app.pushIndexIfNeeded()
            return Self.moveResult(path, dest)
        case "sortInfo":
            let path = str("path")
            return [
                "autoSort": v.settings.autoSort,
                "pinned": v.isPinned(path),
                "target": (v.targetFolder(for: path) ?? "") as Any,
                "resolvedTarget": (v.targetFolder(for: path).map { v.resolveFolder($0) } ?? "") as Any,
            ]
        case "sortAllPlan":
            return v.sortAllPlan().map { ["path": $0.path, "target": $0.target] }
        case "applySortAll":
            let items = (body["items"] as? [[String: String]] ?? []).compactMap { d -> (path: String, target: String)? in
                guard let p = d["path"], let t = d["target"] else { return nil }
                return (p, t)
            }
            let n = v.applySortAll(items)
            app.pushIndexIfNeeded()
            return n
        case "getSettings":
            return v.settingsJSON()
        case "setSettings":
            #if os(macOS)
            let before = (v.settings.gitEnabled, v.settings.gitRemote)
            #endif
            let oldDays = v.settings.trashDays
            if let s = body["settings"] { v.applySettingsJSON(s) }
            if v.settings.trashDays != oldDays { v.purgeTrash() }
            #if os(macOS)
            if before != (v.settings.gitEnabled, v.settings.gitRemote) {   // switched on/off or new remote
                // an address typed in right now is the user's consent; only switching Git-Sync on is not
                // (the vault may have brought an address with it) – then Ordo asks
                if v.settings.gitRemote != before.1 { GitSync.setConsent(true, v.settings.gitRemote, root: v.root) }
                else if v.settings.gitEnabled { GitSync.forgetDenial(root: v.root) }
                app.startGit()
            }
            #endif
            return v.settingsJSON()
        case "readNote":
            guard let path = v.resolve(MarkdownParsing.linkTarget(str("target")), from: str("from")),
                  Paths.isNote(path), let text = v.text(path) else { return nil }
            return ["path": path, "text": text]
        case "saveAttachment":
            guard let data = Data(base64Encoded: str("data")) else { throw HostError(message: "Ungültige Daten") }
            let res = try v.saveAttachment(data: data, mime: str("mime"), suggestedName: body["name"] as? String, notePath: str("notePath"))
            app.pushIndexIfNeeded()
            return ["path": res.path, "link": res.link]
        case "saveImage":
            guard let data = Data(base64Encoded: str("data")) else { throw HostError(message: "Ungültige Daten") }
            let written = v.saveEditedImage(path: str("path"), data: data, mime: str("mime"), copy: body["copy"] as? Bool ?? false)
            app.pushIndexIfNeeded()
            return ["path": written]
        case "gitStatus":
            #if os(macOS)
            app.pushGitStatus()
            return app.git?.statusJSON ?? ["state": v.settings.gitEnabled && !GitSync.gitAvailable() ? "nogit" : "off"]
            #else
            return ["state": "off"]
            #endif
        case "gitTest":
            #if os(macOS)
            let g = app.git ?? GitSync(root: v.root)
            let r = await g.test(remote: str("remote"))
            return ["ok": r.ok, "message": r.message]
            #else
            return ["ok": false, "message": "Nur am Mac"]
            #endif
        case "gitSync":
            #if os(macOS)
            guard let g = app.git else { return false }
            guard let ok = await g.backupAndUpload() else { return "nothing" }
            return ok
            #else
            return false
            #endif
        case "gitPull":
            #if os(macOS)
            guard let g = app.git else { return false }
            let ok = await g.pull()
            if ok { app.refreshNow() }
            return ok
            #else
            return false
            #endif
        case "versionNotes":
            #if os(macOS)
            guard let g = app.git else { return [String]() }
            return await g.historyNotes().map { ["path": $0, "exists": v.notes[$0] != nil] }
            #else
            return [String]()
            #endif
        case "versionList":
            #if os(macOS)
            guard let g = app.git else { return [String]() }
            return await g.versions(str("path")).map { ["commit": $0.commit, "date": $0.date, "path": $0.path] }
            #else
            return [String]()
            #endif
        case "versionText":
            #if os(macOS)
            return await app.git?.versionText(commit: str("commit"), path: str("path")) ?? ""
            #else
            return ""
            #endif
        case "versionRestore":
            // the old text goes back into the note; what is there now is backed up first, so the restore can be undone too
            #if os(macOS)
            guard let g = app.git, let text = await g.versionText(commit: str("commit"), path: str("path")) else { throw HostError(message: "Version nicht gefunden") }
            let target = str("target")
            guard GitSync.isNotePath(target), v.url(target) != FolderRules.blocked else { throw HostError(message: "Ungültiger Pfad") }
            guard !g.isBusy else { throw HostError(message: "Ordo sichert gerade – bitte gleich noch einmal.") }
            await g.commit()
            if g.state == .error { throw HostError(message: "Sichern fehlgeschlagen: " + g.message) }
            let dest = v.notes[target] != nil ? target : v.uniquePath(target)
            v.write(dest, text: text)
            v.onExternalChange?(dest, text)
            app.pushIndexIfNeeded()
            return dest
            #else
            throw HostError(message: "Nur am Mac")
            #endif
        case "compressPlan":
            let plan = await v.compressPlan(maxDim: body["maxDim"] as? Int ?? v.settings.maxImageDimension, targetWidth: body["targetWidth"] as? Int ?? 0, paths: body["paths"] as? [String])
            compressCache = Dictionary(plan.map { ($0.path, $0.shrunk.data) }, uniquingKeysWith: { a, _ in a })
            return plan.map { ["path": $0.path, "old": $0.old, "new": $0.shrunk.data.count,
                               "w0": $0.shrunk.oldSize.w, "h0": $0.shrunk.oldSize.h, "w1": $0.shrunk.newSize.w, "h1": $0.shrunk.newSize.h] as [String: Any] }
        case "applyCompress":
            let paths = body["paths"] as? [String] ?? []
            v.writeCompressed(paths.compactMap { p in compressCache[p].map { (path: p, new: $0) } })
            compressCache = [:]
            return paths.count
        case "pickAttachments":
            return try await pickAttachments(v, note: str("notePath"))
        case "search":
            return await v.search(str("query"), caseSensitive: body["caseSensitive"] as? Bool ?? false)
        case "appearance":
            return v.appearance()
        case "saveAppearance":
            if let obj = body["appearance"] as? [String: Any] { v.saveAppearance(obj) }
            return nil
        case "themes":
            return v.themes()
        case "themeCSS":
            return v.themeCSS(str("name"))
        case "installTheme":
            v.installTheme(name: str("name"), css: str("css"))
            return v.themes()
        case "snippets":
            return v.snippets()
        case "snippetCSS":
            return v.snippetCSS(str("name"))
        case "styleSettings":
            return v.styleSettings()
        case "saveCustomCSS":
            v.saveCustomCSS(str("css"))
            return nil
        case "openSnippetsFolder":
            let dir = v.folderSnippetsPath()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            Platform.reveal(dir)
            return nil
        case "copyFile":
            // a note, picture or folder as a file on the clipboard: ⌘V in the Finder puts a copy there
            let url = v.url(str("path"))
            guard url != FolderRules.blocked, FileManager.default.fileExists(atPath: url.path) else { throw HostError(message: "Datei nicht gefunden") }
            #if os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([url as NSURL])
            #else
            UIPasteboard.general.url = url
            #endif
            return nil
        case "reveal":
            Platform.reveal(v.url(str("path")))
            return nil
        case "workspace":
            return UserDefaults.standard.string(forKey: "workspace:" + v.root.path)
        case "saveWorkspace":
            UserDefaults.standard.set(str("json"), forKey: "workspace:" + v.root.path)
            return nil
        case "export":
            return try await export(v, body)
        default:
            return nil
        }
    }

    private func renameOther(_ v: VaultStore, _ path: String, _ name: String) throws -> String {
        if v.folders.contains(path) {
            try v.renameFolder(path, to: name)
            return Paths.join(Paths.folder(path), FolderRules.sanitize(name))
        }
        let ext = Paths.ext(path)
        let base = (name as NSString).pathExtension.isEmpty ? name + "." + ext : name
        let dest = v.uniquePath(Paths.join(Paths.folder(path), FolderRules.sanitize(base)))
        try VaultStore.coordinatedMove(from: v.url(path), to: v.url(dest))
        Task { await v.refresh(); app?.pushIndexIfNeeded() }
        return dest
    }

    // MARK: attachments via native pickers

    private func pickAttachments(_ v: VaultStore, note: String) async throws -> [String] {
        var items: [(Data, String, String?)] = []
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image, .pdf]
        guard panel.runModal() == .OK else { return [] }
        for url in panel.urls {
            if let data = try? Data(contentsOf: url) {
                items.append((data, UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "", url.lastPathComponent))
            }
        }
        #else
        guard let model = app else { return [] }
        items = await model.pickPhotos().map { ($0.0, $0.1, nil) }
        #endif
        var links: [String] = []
        for (data, mime, name) in items {
            if let res = try? v.saveAttachment(data: data, mime: mime, suggestedName: name, notePath: note) { links.append(res.link) }
        }
        app?.pushIndexIfNeeded()
        return links
    }

    // MARK: PDF export

    private func export(_ v: VaultStore, _ body: [String: Any]) async throws -> Any? {
        let paths = body["paths"] as? [String] ?? []
        let o = body["options"] as? [String: Any] ?? [:]
        var options = ExportOptions()
        if let pageObj = o["page"], let data = try? JSONSerialization.data(withJSONObject: pageObj),
           let page = try? JSONDecoder().decode(PageSettings.self, from: data) { options.page = page }
        options.tableOfContents = o["toc"] as? Bool ?? true
        options.titleHeadings = o["titles"] as? Bool ?? true
        options.imageRefWidth = min(max((o["imageRef"] as? Double) ?? 0, 0), 10_000)
        let combined = o["combined"] as? Bool ?? true
        let name = ((o["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? v.name).replacingOccurrences(of: "/", with: "-")

        var files: [(String, Data)] = []
        if combined {
            files.append((name, try await exporter.export(paths: paths, vault: v, options: options) { [weak self] p in
                self?.callJSON("ordo.host.exportProgress", p)
            }))
        } else {
            for (i, p) in paths.enumerated() {
                files.append((Paths.noteName(p), try await exporter.export(paths: [p], vault: v, options: options)))
                callJSON("ordo.host.exportProgress", Double(i + 1) / Double(max(1, paths.count)))
            }
        }
        #if DEBUG && os(macOS)
        // automated checks: write straight into a folder instead of asking
        if let dir = ProcessInfo.processInfo.environment["ORDO_DEBUG_EXPORT_DIR"] {
            for (n, data) in files { try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(FolderRules.sanitize(n) + ".pdf")) }
            return true
        }
        #endif
        #if os(macOS)
        if files.count == 1 {
            return Platform.save(data: files[0].1, suggestedName: files[0].0 + ".pdf") != nil
        }
        var target: URL?
        Platform.chooseFolder(prompt: "Hier speichern", message: "Ordner für \(files.count) PDFs wählen") { target = $0 }
        guard let dir = target else { return false }
        for (n, data) in files { try data.write(to: Self.freeName(in: dir, FolderRules.sanitize(n), ext: "pdf"), options: .withoutOverwriting) }
        return true
        #else
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Ordo-Export-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        app?.shareURLs = try files.map { n, data in
            let url = dir.appendingPathComponent(FolderRules.sanitize(n) + ".pdf")
            try data.write(to: url)
            return url
        }
        return true
        #endif
    }
}
