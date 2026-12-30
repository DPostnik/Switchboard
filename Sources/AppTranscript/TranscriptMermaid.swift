import AppKit
import AppCore
import WebKit

/// Result of rendering one Mermaid diagram client-side via bundled Mermaid JS.
/// Created and consumed exclusively on `@MainActor`.
public enum MermaidRenderResult: @unchecked Sendable {
    case rendered(image: NSImage, svg: String, size: NSSize)
    case failed(String)
}

/// Client-side Mermaid renderer backed by a single lazy, offscreen `WKWebView`
/// executing the bundled `mermaid.min.js` with `securityLevel: 'strict'` and no network access.
@MainActor public final class MermaidRenderer: NSObject, WKNavigationDelegate {
    public static let shared = MermaidRenderer()

    struct CacheKey: Hashable {
        let source: String
        let themeID: String
        let widthBucket: Int
    }

    private struct Job {
        let key: CacheKey
        let theme: AppTheme
        let maxWidth: CGFloat
    }

    private static let maxCacheEntries = 64
    private var cache: [CacheKey: MermaidRenderResult] = [:]
    private var cacheOrder: [CacheKey] = []
    private var callbacks: [CacheKey: [@MainActor (MermaidRenderResult) -> Void]] = [:]
    private var queue: [Job] = []
    private var activeJob: Job?

    private var hostWindow: NSWindow?
    private var webView: WKWebView?
    private var isHostLoaded = false
    private var hostLoadError: String?

    /// Resolves the bundled `mermaid.min.js` from the app bundle or the repo `Assets/Mermaid` folder during tests.
    public static func bundledScriptURL() -> URL? {
        if let url = Bundle.main.url(forResource: "mermaid.min", withExtension: "js", subdirectory: "Mermaid"),
           FileManager.default.fileExists(atPath: url.path) {
            return url
        }
        let repoRelative = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AppTranscript
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("Assets/Mermaid/mermaid.min.js")
        if FileManager.default.fileExists(atPath: repoRelative.path) {
            return repoRelative
        }
        return nil
    }

    static func widthBucket(for width: CGFloat) -> Int {
        max(240, min(1400, Int((width / 40).rounded()) * 40))
    }

    static func cacheKey(source: String, theme: AppTheme, maxWidth: CGFloat) -> CacheKey {
        CacheKey(source: source, themeID: theme.rawValue, widthBucket: widthBucket(for: maxWidth))
    }

    public func cachedResult(for source: String, theme: AppTheme, maxWidth: CGFloat) -> MermaidRenderResult? {
        let key = Self.cacheKey(source: source, theme: theme, maxWidth: maxWidth)
        guard let result = cache[key] else { return nil }
        touchCache(key)
        return result
    }

    public func clearCache() {
        cache.removeAll()
        cacheOrder.removeAll()
    }

    func seedCacheForTesting(source: String, theme: AppTheme, maxWidth: CGFloat, result: MermaidRenderResult) {
        storeResult(result, for: Self.cacheKey(source: source, theme: theme, maxWidth: maxWidth))
    }

    public func requestRender(source: String, theme: AppTheme, maxWidth: CGFloat,
                              completion: @escaping @MainActor (MermaidRenderResult) -> Void) {
        let key = Self.cacheKey(source: source, theme: theme, maxWidth: maxWidth)
        if let hit = cache[key] {
            touchCache(key)
            completion(hit)
            return
        }
        if callbacks[key] != nil {
            callbacks[key]?.append(completion)
            return
        }
        callbacks[key] = [completion]
        queue.append(Job(key: key, theme: theme, maxWidth: CGFloat(key.widthBucket)))
        pumpQueue()
    }

    /// Renders a diagram directly for callers like `TranscriptMermaidWindow` using async/await.
    public func render(source: String, theme: AppTheme, maxWidth: CGFloat) async -> MermaidRenderResult {
        await withCheckedContinuation { continuation in
            requestRender(source: source, theme: theme, maxWidth: maxWidth) { result in
                continuation.resume(returning: result)
            }
        }
    }

    private func touchCache(_ key: CacheKey) {
        if cacheOrder.last == key { return }
        cacheOrder.removeAll { $0 == key }
        cacheOrder.append(key)
    }

    private func storeResult(_ result: MermaidRenderResult, for key: CacheKey) {
        cache[key] = result
        touchCache(key)
        while cacheOrder.count > Self.maxCacheEntries, let oldest = cacheOrder.first {
            cacheOrder.removeFirst()
            cache.removeValue(forKey: oldest)
        }
    }

    private func finishJob(_ job: Job, result: MermaidRenderResult) {
        storeResult(result, for: job.key)
        let handlers = callbacks.removeValue(forKey: job.key) ?? []
        activeJob = nil
        for handler in handlers { handler(result) }
        pumpQueue()
    }

    private func pumpQueue() {
        guard activeJob == nil, !queue.isEmpty else { return }
        if let hostLoadError {
            let job = queue.removeFirst()
            activeJob = job
            finishJob(job, result: .failed(hostLoadError))
            return
        }
        ensureHostWebView()
        guard isHostLoaded else { return }
        let job = queue.removeFirst()
        activeJob = job
        executeJob(job)
    }

    private func ensureHostWebView() {
        guard webView == nil else { return }
        guard let scriptURL = Self.bundledScriptURL(),
              let scriptSource = try? String(contentsOf: scriptURL, encoding: .utf8) else {
            hostLoadError = L10n.text("Не найден встроенный скрипт Mermaid", "Bundled Mermaid script not found")
            pumpQueue()
            return
        }
        let controller = WKUserContentController()
        controller.addUserScript(WKUserScript(source: scriptSource, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let config = WKWebViewConfiguration()
        config.userContentController = controller
        config.websiteDataStore = .nonPersistent()
        let initialFrame = NSRect(x: 0, y: 0, width: 720, height: 480)
        let web = WKWebView(frame: initialFrame, configuration: config)
        web.navigationDelegate = self
        web.setValue(false, forKey: "drawsBackground")

        // Attach to a hidden offscreen window so WebKit lays out `<foreignObject>` and fonts reliably.
        let window = NSWindow(contentRect: initialFrame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        window.alphaValue = 0
        window.contentView = web
        window.orderOut(nil)

        self.hostWindow = window
        self.webView = web
        web.loadHTMLString(Self.renderHostHTML(), baseURL: nil)
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isHostLoaded = true
        pumpQueue()
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        hostLoadError = error.localizedDescription
        pumpQueue()
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        hostLoadError = error.localizedDescription
        pumpQueue()
    }

    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        // Strict offline boundary: allow only the initial local `about:blank` HTML load.
        let url = navigationAction.request.url?.absoluteString ?? ""
        if navigationAction.navigationType == .other, url == "about:blank" || url.isEmpty {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
        }
    }

    private func executeJob(_ job: Job) {
        guard let webView else {
            finishJob(job, result: .failed(L10n.text("Рендерер Mermaid недоступен", "Mermaid renderer unavailable")))
            return
        }
        let themeJSON = Self.themeVariablesJSON(for: job.theme)
        let arguments: [String: Any] = [
            "source": job.key.source,
            "themeVarsJSON": themeJSON,
            "maxWidth": Double(job.maxWidth)
        ]
        let js = """
        return await window.__renderMermaid(source, themeVarsJSON, maxWidth);
        """
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let raw = try await webView.callAsyncJavaScript(js, arguments: arguments, in: nil, contentWorld: .page)
                guard let dict = raw as? [String: Any] else {
                    self.finishJob(job, result: .failed(L10n.text("Некорректный ответ Mermaid", "Invalid Mermaid render response")))
                    return
                }
                if let ok = dict["ok"] as? Bool, ok,
                   let svg = dict["svg"] as? String,
                   let width = dict["width"] as? Double,
                   let height = dict["height"] as? Double {
                    let clampedSize = NSSize(
                        width: max(120, min(1400, ceil(width))),
                        height: max(48, min(1400, ceil(height)))
                    )
                    await self.captureDiagram(webView: webView, size: clampedSize, svg: svg, job: job)
                } else {
                    let message = Self.cleanErrorMessage(dict["error"] as? String ?? "")
                    self.finishJob(job, result: .failed(message))
                }
            } catch {
                self.finishJob(job, result: .failed(Self.cleanErrorMessage(error.localizedDescription)))
            }
        }
    }

    /// Draws the page as PDF: in a window that is never on screen WebKit paints only the first `takeSnapshot`,
    /// and every later diagram would come out blank.
    private func captureDiagram(webView: WKWebView, size: NSSize, svg: String, job: Job) async {
        hostWindow?.setContentSize(size)
        webView.frame = NSRect(origin: .zero, size: size)
        let config = WKPDFConfiguration()
        config.rect = NSRect(origin: .zero, size: size)
        let result: MermaidRenderResult
        do {
            if let image = NSImage(data: try await webView.pdf(configuration: config)) {
                image.size = size
                result = .rendered(image: image, svg: svg, size: size)
            } else {
                result = .failed(L10n.text("Не удалось создать изображение диаграммы", "Could not draw the diagram"))
            }
        } catch {
            result = .failed(Self.cleanErrorMessage(error.localizedDescription))
        }
        finishJob(job, result: result)
    }

    public static func cleanErrorMessage(_ raw: String) -> String {
        let firstLine = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        if firstLine.isEmpty {
            return L10n.text("Синтаксическая ошибка в диаграмме Mermaid", "Mermaid syntax error")
        }
        return firstLine.count > 180 ? String(firstLine.prefix(177)) + "…" : firstLine
    }

    public static func hexColor(_ color: NSColor) -> String {
        let srgb = color.usingColorSpace(.sRGB) ?? color
        let r = Int(round(max(0, min(1, srgb.redComponent)) * 255))
        let g = Int(round(max(0, min(1, srgb.greenComponent)) * 255))
        let b = Int(round(max(0, min(1, srgb.blueComponent)) * 255))
        return String(format: "#%02x%02x%02x", r, g, b)
    }

    public static func themeVariablesJSON(for theme: AppTheme) -> String {
        let p = AppThemeNS.palette(for: theme)
        let vars: [String: Any] = [
            "darkMode": p.isDark,
            "background": hexColor(p.code),
            "fontFamily": "-apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif",
            "fontSize": "13px",
            "primaryColor": hexColor(p.surface),
            "primaryTextColor": hexColor(p.ink),
            "primaryBorderColor": hexColor(p.borderStrong),
            "secondaryColor": hexColor(p.subtle),
            "secondaryTextColor": hexColor(p.ink),
            "secondaryBorderColor": hexColor(p.borderStrong),
            "tertiaryColor": hexColor(p.accentWash),
            "tertiaryTextColor": hexColor(p.ink),
            "tertiaryBorderColor": hexColor(p.accentDeep),
            "lineColor": hexColor(p.muted),
            "textColor": hexColor(p.ink),
            "mainBkg": hexColor(p.surface),
            "nodeBorder": hexColor(p.borderStrong),
            "clusterBkg": hexColor(p.subtle),
            "clusterBorder": hexColor(p.borderStrong),
            "titleColor": hexColor(p.ink),
            "edgeLabelBackground": hexColor(p.code),
            "actorBkg": hexColor(p.surface),
            "actorBorder": hexColor(p.borderStrong),
            "actorTextColor": hexColor(p.ink),
            "actorLineColor": hexColor(p.borderStrong),
            "signalColor": hexColor(p.ink),
            "signalTextColor": hexColor(p.ink),
            "labelBoxBkgColor": hexColor(p.subtle),
            "labelBoxBorderColor": hexColor(p.borderStrong),
            "labelTextColor": hexColor(p.ink),
            "loopTextColor": hexColor(p.ink),
            "noteBkgColor": hexColor(p.accentWash),
            "noteBorderColor": hexColor(p.accentDeep),
            "noteTextColor": hexColor(p.ink)
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: vars, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return "{}" }
        return json
    }

    public static func renderHostHTML() -> String {
        """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:;">
        <style>
          html, body { margin: 0; padding: 0; background: transparent; overflow: hidden; }
          #stage { display: inline-block; padding: 12px; box-sizing: border-box; }
          #stage svg { display: block; max-width: none; height: auto; }
        </style>
        </head>
        <body>
        <div id="stage"></div>
        <script>
        (function() {
          let seq = 0;
          window.__renderMermaid = async function(source, themeVarsJSON, maxWidth) {
            const stage = document.getElementById('stage');
            stage.innerHTML = '';
            if (typeof window.mermaid === 'undefined') {
              return { ok: false, error: 'Mermaid runtime not loaded' };
            }
            try {
              const themeVariables = JSON.parse(themeVarsJSON || '{}');
              window.mermaid.initialize({
                startOnLoad: false,
                securityLevel: 'strict',
                theme: 'base',
                themeVariables: themeVariables,
                suppressErrorRendering: true,
                flowchart: { useMaxWidth: false },
                sequence: { useMaxWidth: false },
                state: { useMaxWidth: false }
              });
              seq += 1;
              const id = 'sb-mermaid-' + seq;
              const rendered = await window.mermaid.render(id, source);
              stage.innerHTML = rendered.svg;
              const svgEl = stage.querySelector('svg');
              if (!svgEl) {
                return { ok: false, error: 'Mermaid produced empty SVG' };
              }
              let w = 0, h = 0;
              const vb = svgEl.getAttribute('viewBox');
              if (vb) {
                const parts = vb.trim().split(/[\\s,]+/).map(Number);
                if (parts.length === 4 && parts[2] > 0 && parts[3] > 0) {
                  w = parts[2];
                  h = parts[3];
                }
              }
              const rect = svgEl.getBoundingClientRect();
              if (!(w > 0 && h > 0)) {
                w = rect.width || 400;
                h = rect.height || 240;
              }
              // Some chart types are sized "100%" of their container; the viewer window needs the natural size to zoom.
              svgEl.setAttribute('width', w);
              svgEl.setAttribute('height', h);
              svgEl.style.maxWidth = 'none';
              const svg = svgEl.outerHTML;
              const pad = 24;
              const limitW = Math.max(240, Number(maxWidth) || 720);
              let outW = w + pad;
              let outH = h + pad;
              if (outW > limitW) {
                const scale = (limitW - pad) / w;
                svgEl.style.width = Math.round(w * scale) + 'px';
                svgEl.style.height = Math.round(h * scale) + 'px';
                outW = limitW;
                outH = Math.ceil(h * scale) + pad;
              } else {
                svgEl.style.width = Math.ceil(w) + 'px';
                svgEl.style.height = Math.ceil(h) + 'px';
              }
              // The host window is never on screen, so WebKit runs no animation frames here; waiting for one never ends.
              return { ok: true, svg: svg, width: Math.ceil(outW), height: Math.ceil(outH) };
            } catch (err) {
              stage.innerHTML = '';
              const message = (err && (err.message || String(err))) || 'Mermaid syntax error';
              return { ok: false, error: message };
            }
          };
        })();
        </script>
        </body>
        </html>
        """
    }
}
