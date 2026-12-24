import Foundation
import WebKit
import SwiftUI

#if os(macOS)
/// Web view of the app shell. Handles window dragging on the (web-drawn) title
/// bar and delivers bound keyboard shortcuts to the web app reliably.
final class OrdoWebView: WKWebView {
    /// Rects (web coordinates) that behave like a title bar.
    var dragRects: [CGRect] = []
    /// pageZoom: web coordinates are scaled by it.
    var zoom: CGFloat = 1
    /// Shortcuts the web app has bound, e.g. "Mod+N", "Ctrl+T".
    var boundHotkeys: Set<String> = []
    var onHotkey: ((String) -> Void)?

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let webPoint = CGPoint(x: p.x, y: isFlipped ? p.y : bounds.height - p.y)
        let cssPoint = CGPoint(x: webPoint.x / zoom, y: webPoint.y / zoom)
        if dragRects.contains(where: { $0.contains(cssPoint) }), let window {
            // #24: a double-click only counts when its first click was on the bar too (not on a button or tab that moved away)
            let isDouble = event.clickCount == 2 && lastDragClick.map { event.timestamp - $0.time <= NSEvent.doubleClickInterval && abs($0.point.x - p.x) < 6 && abs($0.point.y - p.y) < 6 } == true
            lastDragClick = (event.timestamp, p)
            if isDouble {
                lastDragClick = nil
                switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {   // System Settings › Desktop & Dock: what a title-bar double-click does
                case "None": break
                case "Minimize": window.miniaturize(nil)
                default: window.performZoom(nil)
                }
            } else { window.performDrag(with: event) }
            return
        }
        lastDragClick = nil
        super.mouseDown(with: event)
    }
    private var lastDragClick: (time: TimeInterval, point: NSPoint)?

    #if DEBUG
    /// automated UI checks run in a window behind the user's apps: its clicks must count without activating Ordo
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        ProcessInfo.processInfo.environment["ORDO_DEBUG_SCRIPT"] != nil || super.acceptsFirstMouse(for: event)
    }
    #endif

    /// Trackpad: holding or pressing a click a bit longer is a Force Click; AppKit then sends "Nachschlagen" (quickLook),
    /// WebKit zooms the element under the pointer (a picture, a button) and the click / the resize drag is lost.
    /// Ordo has no use for it – the dictionary stays available from the context menu.
    override func quickLook(with event: NSEvent) {}
    override func pressureChange(with event: NSEvent) {}

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, let combo = Self.combo(for: event), boundHotkeys.contains(combo) {
            onHotkey?(combo)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    static func combo(for event: NSEvent) -> String? {
        let f = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var parts: [String] = []
        if f.contains(.command) { parts.append("Mod") }
        if f.contains(.control) { parts.append("Ctrl") }
        if f.contains(.option) { parts.append("Alt") }
        if f.contains(.shift) { parts.append("Shift") }
        guard f.contains(.command) || f.contains(.control) else { return nil }
        let special: [UInt16: String] = [48: "Tab", 36: "Enter", 51: "Backspace", 53: "Escape", 123: "ArrowLeft", 124: "ArrowRight", 125: "ArrowDown", 126: "ArrowUp", 49: "Space"]
        let key: String
        if let s = special[event.keyCode] { key = s }
        else if let ch = event.characters(byApplyingModifiers: []), !ch.isEmpty { key = ch.uppercased() }
        else { return nil }
        return (parts + [key]).joined(separator: "+")
    }
}
#endif

/// Base for the long-lived web views: queues calls until the page reports
/// `ready`, answers requests from the page.
@MainActor
class WebController: NSObject, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
    let webView: WKWebView
    private var ready = false
    private var queue: [String] = []
    private let schemeHandler = SchemeHandler()

    init(page: String) {
        let proxy = MessageProxy()
        let config = SchemeHandler.configuration(handler: proxy, schemeHandler: schemeHandler)
        #if os(macOS)
        webView = OrdoWebView(frame: CGRect(x: 0, y: 0, width: 1200, height: 800), configuration: config)
        #else
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 800), configuration: config)
        #endif
        super.init()
        proxy.target = self
        webView.navigationDelegate = self
        #if DEBUG
        if #available(macOS 13.3, iOS 16.4, *) { webView.isInspectable = true }
        #endif
        #if os(macOS)
        webView.hideBackground()
        webView.allowsMagnification = false
        // no Force Click previews: a firm press on a picture, button or the resize handle otherwise dims the note,
        // zooms the element ("Nachschlagen") and swallows the click / the drag
        webView.allowsLinkPreview = false
        // trackpad: a firm press stays a normal click (no second "Force Click" stage that zooms / looks up and breaks the drag)
        webView.pressureConfiguration = NSPressureConfiguration(pressureBehavior: .primaryClick)
        for sub in webView.subviews { sub.pressureConfiguration = NSPressureConfiguration(pressureBehavior: .primaryClick) }
        #else
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.bounces = false
        webView.hideInputAccessoryBar()
        #endif
        webView.load(URLRequest(url: SchemeHandler.appURL(page)))
    }

    var isReady: Bool { ready }

    func call(_ js: String) {
        if ready { webView.evaluateJavaScript(js, completionHandler: nil) } else { queue.append(js) }
    }

    func callJSON(_ fn: String, _ arg: Any) {
        guard let data = try? JSONSerialization.data(withJSONObject: arg, options: [.fragmentsAllowed]),
              let json = String(data: data, encoding: .utf8) else { return }
        call("\(fn)(\(json))")
    }

    func markReady() {
        ready = true
        let pending = queue
        queue = []
        for js in pending { webView.evaluateJavaScript(js, completionHandler: nil) }
    }

    func handle(_ type: String, _ body: [String: Any]) async throws -> Any? { nil }
    func didBecomeReady() {}

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        // only the app's own top-level page may use the bridge – never a frame or a vault file
        guard message.frameInfo.isMainFrame, SchemeHandler.isAppPage(message.frameInfo.request.url) else { replyHandler(nil, "not allowed"); return }
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { replyHandler(nil, nil); return }
        if type == "ready" { markReady(); didBecomeReady(); replyHandler(nil, nil); return }
        Task { @MainActor in
            do { replyHandler(Self.jsonSafe(try await self.handle(type, body)), nil) }
            catch { replyHandler(nil, error.localizedDescription) }
        }
    }

    /// WebKit can only pass plist-like values back.
    static func jsonSafe(_ v: Any?) -> Any? {
        guard let v else { return nil }
        if v is NSNull { return nil }
        return v
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        ready = false
        webView.reload()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        // the shell never navigates away from its own pages (a vault .html would otherwise take over)
        // (and a link in a note never opens one of them in place of the app)
        if SchemeHandler.isAppPage(url), action.navigationType != .linkActivated { return .allow }
        if url.scheme == SchemeHandler.scheme { return .cancel }
        if action.navigationType == .linkActivated { openExternal(url) }
        return .cancel
    }
}

/// Avoids a retain cycle between WKUserContentController and the controller.
private final class MessageProxy: NSObject, WKScriptMessageHandlerWithReply {
    weak var target: WKScriptMessageHandlerWithReply?
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        target?.userContentController(ucc, didReceive: message, replyHandler: replyHandler)
    }
}

@MainActor
func openExternal(_ url: URL) {
    // only web and mail links leave the app – never file:, app schemes etc.
    guard ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") else { return }
    #if os(macOS)
    NSWorkspace.shared.open(url)
    #else
    UIApplication.shared.open(url)
    #endif
}

// MARK: - SwiftUI hosting

#if os(macOS)
final class WebContainer: NSView {
    override func layout() {
        super.layout()
        subviews.first?.frame = bounds
    }
}

struct WebViewHost: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WebContainer {
        let container = WebContainer()
        attach(to: container)
        return container
    }
    func updateNSView(_ view: WebContainer, context: Context) {
        if webView.superview !== view { attach(to: view) }
    }
    private func attach(to container: WebContainer) {
        webView.removeFromSuperview()
        container.addSubview(webView)
        webView.frame = container.bounds
        container.needsLayout = true
    }
}
#else
final class WebContainer: UIView {
    override func layoutSubviews() {
        super.layoutSubviews()
        subviews.first?.frame = bounds
    }
}

struct WebViewHost: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WebContainer {
        let container = WebContainer()
        container.backgroundColor = .clear
        attach(to: container)
        return container
    }
    func updateUIView(_ view: WebContainer, context: Context) {
        if webView.superview !== view { attach(to: view) }
    }
    private func attach(to container: WebContainer) {
        webView.removeFromSuperview()
        container.addSubview(webView)
        webView.frame = container.bounds
        container.setNeedsLayout()
    }
}
#endif

#if os(macOS)
extension WKWebView {
    /// Transparent background. There is no public API for it on the Mac; the private setter is
    /// checked first, so a future macOS without it only loses the transparency instead of crashing.
    func hideBackground() {
        guard responds(to: NSSelectorFromString("_setDrawsBackground:")) else { return }
        setValue(false, forKey: "drawsBackground")
    }
}
#endif

#if os(iOS)
extension WKWebView {
    /// Ordo shows its own formatting bar above the keyboard; drop Safari's ‹ › ✓ bar
    /// (same trick as Capacitor's hideFormAccessoryBar: a subclass of the content view without one).
    func hideInputAccessoryBar() {
        guard let content = scrollView.subviews.first(where: { String(describing: type(of: $0)).hasPrefix("WKContent") }),
              let base = object_getClass(content) else { return }
        let name = "\(base)_OrdoNoAccessory"
        var cls: AnyClass? = NSClassFromString(name)
        if cls == nil, let new = objc_allocateClassPair(base, name, 0) {
            let sel = #selector(getter: UIResponder.inputAccessoryView)
            let none: @convention(block) (AnyObject) -> AnyObject? = { _ in nil }
            if let m = class_getInstanceMethod(UIResponder.self, sel) {
                class_addMethod(new, sel, imp_implementationWithBlock(none), method_getTypeEncoding(m))
            }
            objc_registerClassPair(new)
            cls = new
        }
        if let cls { object_setClass(content, cls) }
    }
}
#endif
