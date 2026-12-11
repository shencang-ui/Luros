import Foundation
import LurosCore
import LurosProtocol
import UIKit

/// Serves sibling static assets (`.js`, `.css`, images, fonts) for multi-file plugin UIs
/// over `luros-plugin://<panelHostID>/...` inside the app process so in-process `UIWebView`
/// (`WebKitLegacy`) pages resolve relative assets without escaping the plugin directory.
private final class PluginPanelURLProtocol: URLProtocol {
    static let scheme = "luros-plugin"

    private static let lock = NSLock()
    private static var registered = false
    private static var roots: [String: (rootURL: URL, canonicalRootPath: String)] = [:]

    static func registerRoot(_ rootURL: URL, for hostID: String) {
        let canonical = realpathString(rootURL.path) ?? rootURL.standardizedFileURL.path
        lock.lock()
        if !registered {
            URLProtocol.registerClass(PluginPanelURLProtocol.self)
            registered = true
        }
        roots[hostID.lowercased()] = (rootURL, canonical)
        lock.unlock()
    }

    static func unregisterRoot(for hostID: String) {
        lock.lock()
        roots.removeValue(forKey: hostID.lowercased())
        lock.unlock()
    }

    private static func lookupRoot(for hostID: String) -> (rootURL: URL, canonicalRootPath: String)? {
        lock.lock()
        let entry = roots[hostID.lowercased()]
        lock.unlock()
        return entry
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.scheme?.lowercased() == scheme
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url,
              let host = url.host,
              let entry = Self.lookupRoot(for: host)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        var relPath = url.path
        while relPath.hasPrefix("/") {
            relPath.removeFirst()
        }
        if relPath.isEmpty {
            relPath = "ui/index.html"
        }

        let candidate = entry.rootURL.appendingPathComponent(relPath)
        guard let resolved = Self.realpathString(candidate.path),
              resolved == entry.canonicalRootPath || resolved.hasPrefix(entry.canonicalRootPath + "/"),
              let data = try? Data(contentsOf: URL(fileURLWithPath: resolved))
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }

        let (mime, encoding) = Self.mimeAndEncoding(for: URL(fileURLWithPath: resolved).pathExtension.lowercased())
        let response = URLResponse(
            url: url,
            mimeType: mime,
            expectedContentLength: data.count,
            textEncodingName: encoding
        )
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func realpathString(_ path: String) -> String? {
        guard !path.contains("\0"), let ptr = realpath(path, nil) else { return nil }
        defer { free(ptr) }
        return String(cString: ptr)
    }

    private static func mimeAndEncoding(for ext: String) -> (String, String?) {
        switch ext {
        case "html", "htm": return ("text/html", "utf-8")
        case "js", "mjs": return ("application/javascript", "utf-8")
        case "css": return ("text/css", "utf-8")
        case "json": return ("application/json", "utf-8")
        case "svg": return ("image/svg+xml", "utf-8")
        case "png": return ("image/png", nil)
        case "jpg", "jpeg": return ("image/jpeg", nil)
        case "gif": return ("image/gif", nil)
        case "webp": return ("image/webp", nil)
        case "woff2": return ("font/woff2", nil)
        case "woff": return ("font/woff", nil)
        case "ttf": return ("font/ttf", nil)
        default: return ("application/octet-stream", nil)
        }
    }
}

/// In-process `UIWebView` (`WebKitLegacy`) host for a plugin's standalone UI panel (`ui/index.html`).
///
/// Luros keeps `com.apple.private.security.no-sandbox`, under which out-of-process `WKWebView`
/// `WebContent` XPC services cannot launch (`xpc_error=[159]`). `UIWebView` renders in-process,
/// exposes the same `window.luros.invoke(method, payload)` Promise bridge over `luros-bridge://drain`,
/// and injects theme CSS variables into `<head>`.
final class PluginWebPanelController: UIViewController, UIWebViewDelegate {
    private static let bridgeScheme = "luros-bridge"

    private let record: InstalledPluginRecord
    private let panelEntry: String
    private let onSendPrompt: ((String) -> Void)?
    private let panelHostID = UUID().uuidString.lowercased()
    private var webView: UIWebView!
    private var eventObserverToken: UUID?
    private var showingErrorPage = false
    private var keyboardOverlap: CGFloat = 0

    @MainActor
    static func present(
        record: InstalledPluginRecord,
        from presenter: UIViewController,
        onSendPrompt: ((String) -> Void)? = nil
    ) {
        let panel = PluginWebPanelController(record: record, onSendPrompt: onSendPrompt)
        if record.manifest.ui?.prefersFullScreen == true {
            presenter.presentPageFullScreen(panel)
        } else {
            presenter.presentPageAsFormSheet(panel)
        }
    }

    init(
        record: InstalledPluginRecord,
        entry: String? = nil,
        onSendPrompt: ((String) -> Void)? = nil
    ) {
        self.record = record
        self.panelEntry = entry ?? record.manifest.ui?.entry ?? "ui/index.html"
        self.onSendPrompt = onSendPrompt
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        if let token = eventObserverToken {
            PluginRuntimeEngine.shared.removeUIEventObserver(token)
        }
        PluginPanelURLProtocol.unregisterRoot(for: panelHostID)
        webView?.delegate = nil
        webView?.stopLoading()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = record.manifest.localizedName()
        view.backgroundColor = .systemBackground

        PluginPanelURLProtocol.registerRoot(record.directory, for: panelHostID)

        navigationItem.rightBarButtonItems = [
            UIBarButtonItem(
                image: UIImage(systemName: "arrow.clockwise"),
                style: .plain,
                target: self,
                action: #selector(reloadPluginAndPage)
            ).then { $0.accessibilityLabel = String(localized: "Reload Plugin") },
            UIBarButtonItem(
                image: UIImage(systemName: "doc.text.magnifyingglass"),
                style: .plain,
                target: self,
                action: #selector(openLogs)
            ).then { $0.accessibilityLabel = String(localized: "Plugin Logs") },
        ]

        let initialBounds = view.bounds.width > 0 && view.bounds.height > 0
            ? view.bounds
            : UIScreen.main.bounds
        webView = UIWebView(frame: initialBounds)
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.isOpaque = false
        webView.backgroundColor = .systemBackground
        webView.scrollView.backgroundColor = .systemBackground
        webView.dataDetectorTypes = []
        webView.allowsInlineMediaPlayback = true
        webView.delegate = self
        view.addSubview(webView)

        eventObserverToken = PluginRuntimeEngine.shared.addUIEventObserver { [weak self] pluginID, _, payload in
            guard let self, pluginID == self.record.manifest.id else { return }
            let encoded = Self.escapeForInlineJS(
                (try? String(decoding: JSONEncoder().encode(payload), as: UTF8.self)) ?? "null"
            )
            Task { @MainActor [weak self] in
                _ = self?.webView?.stringByEvaluatingJavaScript(
                    from: "window.__lurosEmitEvent && window.__lurosEmitEvent(\(encoded));"
                )
            }
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleKeyboardNotification(_:)),
            name: UIResponder.keyboardWillChangeFrameNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleKeyboardNotification(_:)),
            name: UIResponder.keyboardWillHideNotification,
            object: nil
        )

        loadPanel()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutWebView()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        pushViewportMetricsToWebView()
    }

    private func layoutWebView() {
        guard let webView, view.bounds.width > 0, view.bounds.height > 0 else { return }
        let targetHeight = max(120, view.bounds.height - keyboardOverlap)
        let targetFrame = CGRect(x: 0, y: 0, width: view.bounds.width, height: targetHeight)
        if webView.frame != targetFrame {
            webView.frame = targetFrame
        }
        pushViewportMetricsToWebView()
    }

    private func pushViewportMetricsToWebView() {
        guard let webView, view.bounds.height > 0 else { return }
        let top = Int(round(view.safeAreaInsets.top))
        let bottom = keyboardOverlap > 0 ? 0 : Int(round(view.safeAreaInsets.bottom))
        let kb = Int(round(keyboardOverlap))
        let h = Int(round(webView.frame.height))
        _ = webView.stringByEvaluatingJavaScript(
            from: "window.__lurosApplyInsets && window.__lurosApplyInsets(\(top), \(bottom), \(kb), \(h));"
        )
    }

    @objc private func handleKeyboardNotification(_ notification: Notification) {
        guard isViewLoaded, view.window != nil else { return }
        let isHide = notification.name == UIResponder.keyboardWillHideNotification
        let newOverlap: CGFloat
        if isHide {
            newOverlap = 0
        } else if let endFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect {
            let converted = view.convert(endFrame, from: nil)
            let intersection = view.bounds.intersection(converted)
            if intersection.isNull || intersection.isEmpty {
                newOverlap = 0
            } else {
                newOverlap = max(0, view.bounds.maxY - intersection.minY)
            }
        } else {
            return
        }

        let duration = (notification.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
        let curveRaw = (notification.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt) ?? 7
        let options = UIView.AnimationOptions(rawValue: (curveRaw << 16) | UIView.AnimationOptions.beginFromCurrentState.rawValue)

        keyboardOverlap = newOverlap
        UIView.animate(withDuration: max(0, duration), delay: 0, options: options) {
            self.layoutWebView()
        } completion: { _ in
            self.pushViewportMetricsToWebView()
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        guard traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) else { return }
        let isDark = traitCollection.userInterfaceStyle == .dark
        _ = webView?.stringByEvaluatingJavaScript(
            from: "window.__lurosApplyTheme && window.__lurosApplyTheme(\(isDark ? "true" : "false"));"
        )
    }

    private func loadPanel() {
        showingErrorPage = false
        let cleanEntry = panelEntry.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let entryURL = record.directory.appendingPathComponent(cleanEntry)
        guard FileManager.default.fileExists(atPath: entryURL.path) else {
            renderErrorPage(message: "UI entry file not found: \(panelEntry)")
            return
        }
        guard let rawHTML = try? String(contentsOf: entryURL, encoding: .utf8) else {
            renderErrorPage(message: "Unable to read UI entry: \(panelEntry)")
            return
        }

        let entryDir = entryURL.deletingLastPathComponent()
        let siblingFiles = (try? FileManager.default.contentsOfDirectory(atPath: entryDir.path)) ?? []
        let hasSiblingAssets = siblingFiles.contains { name in
            name != entryURL.lastPathComponent && !name.hasPrefix(".")
        }

        var baseURL: URL?
        if hasSiblingAssets {
            let relDir = (cleanEntry as NSString).deletingLastPathComponent
            var comps = URLComponents()
            comps.scheme = PluginPanelURLProtocol.scheme
            comps.host = panelHostID
            comps.path = relDir.isEmpty ? "/" : "/\(relDir)/"
            baseURL = comps.url
        }

        let isDark = traitCollection.userInterfaceStyle == .dark
        let bridge = Self.bridgeScript(
            pluginID: record.manifest.id,
            pluginName: record.manifest.localizedName(),
            version: record.manifest.version,
            dark: isDark
        )
        let html = Self.injectHeadAssets(into: rawHTML, bridgeScript: bridge, dark: isDark)
        webView.loadHTMLString(html, baseURL: baseURL)
    }

    private func renderErrorPage(message: String) {
        guard !showingErrorPage else { return }
        showingErrorPage = true
        let fallback = """
        <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1"></head>
        <body style="font-family:-apple-system;padding:24px;background:var(--luros-bg,#f4f5f7);color:var(--luros-fg,#141519);">
        <h3>\(Self.escapeHTML(record.manifest.localizedName()))</h3>
        <p style="opacity:0.75;word-break:break-word;">\(Self.escapeHTML(message))</p>
        </body></html>
        """
        webView.loadHTMLString(fallback, baseURL: nil)
    }

    @objc private func reloadPluginAndPage() {
        Task { [weak self] in
            guard let self else { return }
            _ = try? await PluginHostClient.shared.reload(pluginID: record.manifest.id)
            await MainActor.run {
                self.loadPanel()
            }
        }
    }

    @objc private func openLogs() {
        let controller = PluginLogsController(pluginID: record.manifest.id, pluginTitle: record.manifest.localizedName())
        navigationController?.pushViewController(controller, animated: true)
    }

    // MARK: - Bridge Dispatch

    private func drainBridgeMessages(from webView: UIWebView) {
        guard let raw = webView.stringByEvaluatingJavaScript(from: "window.__lurosDrain && window.__lurosDrain()"),
              !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let batch = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else {
            return
        }

        for entry in batch {
            guard let callID = (entry["id"] as? NSNumber)?.intValue else { continue }
            let body = (entry["body"] as? [String: Any]) ?? [:]
            Task { @MainActor [weak self] in
                guard let self else { return }
                let (result, errorMessage) = await self.handleBridgeMessage(body)
                let resultJS = Self.encodeJSValue(result)
                let errorJS = errorMessage.map { Self.jsonString($0) } ?? "null"
                _ = self.webView?.stringByEvaluatingJavaScript(
                    from: "window.__lurosResolve && window.__lurosResolve(\(callID), \(resultJS), \(errorJS));"
                )
            }
        }
    }

    private func handleBridgeMessage(_ body: [String: Any]) async -> (Any?, String?) {
        guard let action = body["action"] as? String else {
            return (nil, "Invalid bridge payload")
        }

        switch action {
        case "invoke":
            guard let method = body["method"] as? String else {
                return (nil, "Missing method")
            }
            let payload = Self.anyToJSONValue(body["payload"])
            do {
                let result = try await PluginHostClient.shared.invokeUIMessage(
                    pluginID: record.manifest.id,
                    method: method,
                    payload: payload
                )
                return (PluginJSContext.jsonValueToJSObject(result), nil)
            } catch {
                return (nil, error.localizedDescription)
            }

        case "reload":
            do {
                let targetID = (body["pluginId"] as? String) ?? record.manifest.id
                let summary = try await PluginHostClient.shared.reload(pluginID: targetID)
                let reply: [String: Any] = ["state": summary.state.rawValue, "error": summary.lastError ?? NSNull()]
                return (reply, nil)
            } catch {
                return (nil, error.localizedDescription)
            }

        case "listPlugins":
            let summaries = await PluginHostClient.shared.listSummaries()
            let list: [[String: Any]] = summaries.map { s in
                [
                    "id": s.manifest.id,
                    "name": s.manifest.localizedName(),
                    "version": s.manifest.version,
                    "enabled": s.enabled,
                    "state": s.state.rawValue,
                    "error": s.lastError ?? NSNull(),
                    "tools": s.toolNames,
                    "hooks": s.hookNames,
                ]
            }
            return (list, nil)

        case "getLogs":
            let targetID = body["pluginId"] as? String
            let limit = (body["limit"] as? Int) ?? 80
            let logs = await PluginHostClient.shared.recentLogs(pluginID: targetID, limit: limit)
            let list: [[String: Any]] = logs.map {
                ["timestamp": $0.timestamp, "level": $0.level, "pluginID": $0.pluginID, "message": $0.message]
            }
            return (list, nil)

        case "sendPrompt":
            if let text = body["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                await MainActor.run {
                    self.onSendPrompt?(text)
                }
                return (["ok": true], nil)
            }
            return (nil, "Empty prompt")

        default:
            return (nil, "Unsupported bridge action: \(action)")
        }
    }

    // MARK: - UIWebViewDelegate

    func webView(
        _ webView: UIWebView,
        shouldStartLoadWith request: URLRequest,
        navigationType: UIWebView.NavigationType
    ) -> Bool {
        guard let url = request.url else {
            return true
        }
        let scheme = url.scheme?.lowercased()
        if scheme == Self.bridgeScheme {
            drainBridgeMessages(from: webView)
            return false
        }
        if scheme == PluginPanelURLProtocol.scheme
            || url.isFileURL
            || scheme == "about"
            || scheme == "data"
        {
            return true
        }
        if navigationType == .linkClicked {
            UIApplication.shared.open(url)
            return false
        }
        return true
    }

    func webViewDidFinishLoad(_ webView: UIWebView) {
        let isDark = traitCollection.userInterfaceStyle == .dark
        _ = webView.stringByEvaluatingJavaScript(
            from: "window.__lurosApplyTheme && window.__lurosApplyTheme(\(isDark ? "true" : "false"));"
        )
        pushViewportMetricsToWebView()
    }

    func webView(_: UIWebView, didFailLoadWithError loadError: Error) {
        let nsError = loadError as NSError
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain", nsError.code == 102 { return }
        renderErrorPage(message: loadError.localizedDescription)
    }

    // MARK: - HTML & Bridge Helpers

    private static func injectHeadAssets(into html: String, bridgeScript: String, dark: Bool) -> String {
        let style = """
        <style id="luros-theme-vars">:root{--luros-bg:\(dark ? "#0e0f12" : "#f4f5f7");--luros-card:\(dark ? "#1a1c22" : "#ffffff");--luros-fg:\(dark ? "#f2f3f7" : "#141519");--luros-muted:\(dark ? "#9aa0ae" : "#656c7a");--luros-accent:\(dark ? "#4da3ff" : "#007aff");--luros-border:\(dark ? "rgba(255,255,255,0.12)" : "rgba(0,0,0,0.09)");}</style>
        """
        let script = "<script id=\"luros-bridge\">\n\(bridgeScript)\n</script>"
        let block = "\n" + style + "\n" + script + "\n"
        if let headRange = html.range(of: "<head\\b[^>]*>", options: [.regularExpression, .caseInsensitive]) {
            var insertionPoint = headRange.upperBound
            if let charsetRange = html.range(
                of: "<meta\\s+charset\\s*=[^>]*>",
                options: [.regularExpression, .caseInsensitive],
                range: headRange.upperBound ..< html.endIndex
            ), charsetRange.lowerBound <= html.index(headRange.upperBound, offsetBy: 256, limitedBy: html.endIndex) ?? html.endIndex {
                insertionPoint = charsetRange.upperBound
            }
            var copy = html
            copy.insert(contentsOf: block, at: insertionPoint)
            return copy
        }
        return block + html
    }

    static func bridgeScript(pluginID: String, pluginName: String, version: String, dark: Bool) -> String {
        let idJSON = jsonString(pluginID)
        let nameJSON = jsonString(pluginName)
        let verJSON = jsonString(version)
        return """
        (function() {
            var listeners = [];
            var seq = 0;
            var pending = {};
            var outbox = [];
            var draining = false;

            function poke() {
                if (draining) return;
                draining = true;
                var frame = document.createElement('iframe');
                frame.style.display = 'none';
                frame.src = '\(bridgeScheme)://drain';
                var host = document.documentElement || document.body;
                if (host) host.appendChild(frame);
                setTimeout(function() {
                    if (frame.parentNode) frame.parentNode.removeChild(frame);
                    draining = false;
                    if (outbox.length) poke();
                }, 0);
            }

            window.__lurosDrain = function() {
                var copy = outbox;
                outbox = [];
                return JSON.stringify(copy);
            };

            window.__lurosResolve = function(id, result, err) {
                var entry = pending[id];
                if (!entry) return;
                delete pending[id];
                if (err !== null && err !== undefined) {
                    entry.reject(new Error(String(err)));
                } else {
                    entry.resolve(result);
                }
            };

            function postBridge(body) {
                return new Promise(function(resolve, reject) {
                    var id = ++seq;
                    pending[id] = { resolve: resolve, reject: reject };
                    outbox.push({ id: id, body: body });
                    poke();
                });
            }

            window.__lurosEmitEvent = function(payload) {
                listeners.forEach(function(cb) { try { cb(payload); } catch (e) {} });
            };

            window.luros = {
                plugin: { id: \(idJSON), name: \(nameJSON), version: \(verJSON) },
                invoke: function(method, payload) {
                    return postBridge({
                        action: 'invoke',
                        method: String(method),
                        payload: payload === undefined ? null : payload
                    });
                },
                reload: function(pluginId) {
                    return postBridge({
                        action: 'reload',
                        pluginId: pluginId || \(idJSON)
                    });
                },
                listPlugins: function() {
                    return postBridge({ action: 'listPlugins' });
                },
                getLogs: function(pluginId, limit) {
                    return postBridge({
                        action: 'getLogs',
                        pluginId: pluginId || null,
                        limit: limit || 80
                    });
                },
                sendPrompt: function(text) {
                    return postBridge({
                        action: 'sendPrompt',
                        text: String(text || '')
                    });
                },
                onEvent: function(cb) {
                    if (typeof cb === 'function') listeners.push(cb);
                }
            };

            function applyTheme(isDark) {
                var root = document.documentElement;
                if (!root || !root.style) return;
                root.style.setProperty('--luros-bg', isDark ? '#0e0f12' : '#f4f5f7');
                root.style.setProperty('--luros-card', isDark ? '#1a1c22' : '#ffffff');
                root.style.setProperty('--luros-fg', isDark ? '#f2f3f7' : '#141519');
                root.style.setProperty('--luros-muted', isDark ? '#9aa0ae' : '#656c7a');
                root.style.setProperty('--luros-accent', isDark ? '#4da3ff' : '#007aff');
                root.style.setProperty('--luros-border', isDark ? 'rgba(255,255,255,0.12)' : 'rgba(0,0,0,0.09)');
                root.dataset.theme = isDark ? 'dark' : 'light';
            }
            window.__lurosNativeKeyboard = true;
            window.__lurosApplyInsets = function(top, bottom, kb, h) {
                var root = document.documentElement;
                if (root && root.style) {
                    root.style.setProperty('--luros-safe-top', top + 'px');
                    root.style.setProperty('--luros-safe-bottom', bottom + 'px');
                    root.style.setProperty('--luros-kb-height', kb + 'px');
                }
                window.__lurosInsets = { top: top, bottom: bottom, kb: kb, h: h };
                if (typeof window.__lurosOnInsets === 'function') {
                    try { window.__lurosOnInsets(window.__lurosInsets); } catch (e) {}
                }
            };

            window.__lurosApplyTheme = applyTheme;
            var initialDark = \(dark ? "true" : "false");
            if (document.documentElement) {
                applyTheme(initialDark);
            } else {
                document.addEventListener('DOMContentLoaded', function() { applyTheme(initialDark); }, { once: true });
            }
        })();
        """
    }

    private static func jsonString(_ text: String) -> String {
        if let data = try? JSONEncoder().encode(text), let s = String(data: data, encoding: .utf8) {
            return escapeForInlineJS(s)
        }
        return "\"\""
    }

    private static func encodeJSValue(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "null" }
        if let b = value as? Bool { return b ? "true" : "false" }
        if let n = value as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                return n.boolValue ? "true" : "false"
            }
            let d = n.doubleValue
            return d.isFinite ? String(describing: n) : "null"
        }
        if let s = value as? String {
            return jsonString(s)
        }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value),
           let s = String(data: data, encoding: .utf8)
        {
            return escapeForInlineJS(s)
        }
        return jsonString(String(describing: value))
    }

    private static func escapeForInlineJS(_ json: String) -> String {
        json
            .replacingOccurrences(of: "</", with: "<\\/")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func anyToJSONValue(_ obj: Any?) -> JSONValue {
        guard let obj, !(obj is NSNull) else { return .null }
        if let b = obj as? Bool { return .bool(b) }
        if let n = obj as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
            return .number(n.doubleValue)
        }
        if let s = obj as? String { return .string(s) }
        if let arr = obj as? [Any] { return .array(arr.map { anyToJSONValue($0) }) }
        if let dict = obj as? [String: Any] {
            var out: [String: JSONValue] = [:]
            for (k, v) in dict { out[k] = anyToJSONValue(v) }
            return .object(out)
        }
        return .string(String(describing: obj))
    }
}
