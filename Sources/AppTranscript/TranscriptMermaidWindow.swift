import AppKit
import AppCore
import WebKit

/// Interactive viewer window for a Mermaid diagram from an answer:
/// supports zoom in/out/reset/fit, pan/scroll, source toggle, and copy.
@MainActor final class TranscriptMermaidWindow: NSObject, NSWindowDelegate, WKNavigationDelegate {
    private(set) static var open: [TranscriptMermaidWindow] = []
    /// Tests keep the window off the screen.
    static var reveal: (NSWindow) -> Void = { $0.makeKeyAndOrderFront(nil) }
    let source: String
    private(set) var window: NSWindow?
    private var toolbarContainer: NSView?
    private var zoomLabelButton: NSButton?
    private var sourceToggleButton: NSButton?
    private var copyButton: NSButton?
    private(set) var webView: WKWebView?
    private var sourceScrollView: NSScrollView?
    private weak var sourceTextView: NSTextView?
    private var noticeField: NSTextField?
    private var themeObserver: NSObjectProtocol?
    private var copyResetTask: Task<Void, Never>?

    private var showingSource = false
    private var zoomScale: CGFloat = 1.0
    private var renderedSVG: String?
    private var renderError: String?

    static func show(_ source: String, relativeTo parent: NSWindow?) {
        let controller = TranscriptMermaidWindow(source: source)
        open.append(controller)
        controller.present(relativeTo: parent)
    }

    init(source: String) {
        self.source = source
        super.init()
    }

    private func present(relativeTo parent: NSWindow?) {
        let width: CGFloat = 920
        let height: CGFloat = 660
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = L10n.text("Диаграмма Mermaid", "Mermaid diagram")
        window.isReleasedWhenClosed = false
        window.delegate = self

        let root = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        root.autoresizingMask = [.width, .height]

        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.wantsLayer = true
        self.toolbarContainer = bar

        let zoomOut = makeToolbarButton(title: "−", tooltip: L10n.text("Уменьшить", "Zoom out"), action: #selector(zoomOutTapped))
        let zoomReset = makeToolbarButton(title: "100%", tooltip: L10n.text("Сбросить масштаб", "Reset zoom"), action: #selector(zoomResetTapped))
        let zoomIn = makeToolbarButton(title: "+", tooltip: L10n.text("Увеличить", "Zoom in"), action: #selector(zoomInTapped))
        let zoomFit = makeToolbarButton(title: L10n.text("По размеру", "Fit"), tooltip: L10n.text("Вписать в окно", "Fit to window"), action: #selector(zoomFitTapped))
        self.zoomLabelButton = zoomReset

        let toggle = makeToolbarButton(title: L10n.text("Исходник", "Source"),
                                       tooltip: L10n.text("Переключить между диаграммой и исходным кодом", "Toggle between diagram and source code"),
                                       action: #selector(toggleSourceTapped))
        self.sourceToggleButton = toggle

        let copy = makeToolbarButton(title: L10n.text("Копировать", "Copy"),
                                     tooltip: L10n.text("Скопировать исходный код Mermaid", "Copy Mermaid source code"),
                                     action: #selector(copyTapped))
        self.copyButton = copy

        let leftStack = NSStackView(views: [zoomOut, zoomReset, zoomIn, zoomFit])
        leftStack.orientation = .horizontal
        leftStack.spacing = 6
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        let rightStack = NSStackView(views: [toggle, copy])
        rightStack.orientation = .horizontal
        rightStack.spacing = 8
        rightStack.translatesAutoresizingMaskIntoConstraints = false

        bar.addSubview(leftStack)
        bar.addSubview(rightStack)

        let notice = NSTextField(wrappingLabelWithString: "")
        notice.translatesAutoresizingMaskIntoConstraints = false
        notice.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        notice.isHidden = true
        self.noticeField = notice

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: config)
        web.translatesAutoresizingMaskIntoConstraints = false
        web.navigationDelegate = self
        web.setValue(false, forKey: "drawsBackground")
        self.webView = web

        let scroll = NSTextView.scrollableTextView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.isHidden = true
        if let textView = scroll.documentView as? NSTextView {
            textView.isEditable = false
            textView.isSelectable = true
            textView.font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
            textView.textContainerInset = NSSize(width: 14, height: 14)
            textView.string = source
            self.sourceTextView = textView
        }
        self.sourceScrollView = scroll

        root.addSubview(bar)
        root.addSubview(notice)
        root.addSubview(web)
        root.addSubview(scroll)

        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: root.topAnchor),
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: 42),

            leftStack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
            leftStack.centerYAnchor.constraint(equalTo: bar.centerYAnchor),

            rightStack.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -12),
            rightStack.centerYAnchor.constraint(equalTo: bar.centerYAnchor),

            notice.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 8),
            notice.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            notice.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),

            web.topAnchor.constraint(equalTo: bar.bottomAnchor),
            web.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            web.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            scroll.topAnchor.constraint(equalTo: bar.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        window.contentView = root
        if let parent {
            let frame = parent.frame
            window.setFrameOrigin(NSPoint(x: frame.midX - width / 2, y: frame.midY - height / 2))
        } else {
            window.center()
        }
        self.window = window
        applyTheme()
        themeObserver = NotificationCenter.default.addObserver(forName: AppThemeStore.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.applyTheme()
                self?.loadDiagram()
            }
        }
        Self.reveal(window)
        loadDiagram()
    }

    private func makeToolbarButton(title: String, tooltip: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.toolTip = tooltip
        return button
    }

    private func loadDiagram() {
        let theme = AppThemeStore.shared.theme
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await MermaidRenderer.shared.render(source: self.source, theme: theme, maxWidth: 1200)
            switch result {
            case .rendered(_, let svg, _):
                self.renderedSVG = svg
                self.renderError = nil
                self.noticeField?.isHidden = true
                self.renderSVGIntoWebView()
            case .failed(let message):
                self.renderedSVG = nil
                self.renderError = message
                self.showingSource = true
                self.noticeField?.stringValue = L10n.text("Ошибка синтаксиса Mermaid: ", "Mermaid syntax error: ") + message
                self.noticeField?.isHidden = false
                self.updateModeVisibility()
            }
        }
    }

    private func renderSVGIntoWebView() {
        guard let svg = renderedSVG else { return }
        let bg = MermaidRenderer.hexColor(AppPalette.ns.canvas)
        let html = """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:;">
        <style>
          html, body { margin: 0; padding: 0; height: 100%; background: \(bg); }
          /* Auto margins center a small diagram; centering by the container puts the left part of a large one out of reach. */
          #wrap {
            width: max-content; min-width: 100%; min-height: 100%;
            display: flex; padding: 24px; box-sizing: border-box;
          }
          #canvas { flex: none; margin: auto; }
          #canvas svg { display: block; max-width: none; height: auto; }
        </style>
        </head>
        <body><div id="wrap"><div id="canvas" style="zoom: \(String(format: "%.3f", zoomScale))">\(svg)</div></div></body>
        </html>
        """
        webView?.loadHTMLString(html, baseURL: nil)
        updateModeVisibility()
    }

    private func updateModeVisibility() {
        let showCode = showingSource || renderedSVG == nil
        webView?.isHidden = showCode
        sourceScrollView?.isHidden = !showCode
        sourceToggleButton?.title = showCode ? L10n.text("Диаграмма", "Diagram") : L10n.text("Исходник", "Source")
        sourceToggleButton?.isEnabled = renderedSVG != nil
        zoomLabelButton?.title = "\(Int(round(zoomScale * 100)))%"
    }

    private func applyZoom(_ next: CGFloat) {
        zoomScale = max(0.25, min(4.0, next))
        zoomLabelButton?.title = "\(Int(round(zoomScale * 100)))%"
        webView?.evaluateJavaScript("document.getElementById('canvas').style.zoom = '\(String(format: "%.3f", zoomScale))';", completionHandler: nil)
    }

    @objc private func zoomOutTapped() { applyZoom(zoomScale - 0.25) }
    @objc private func zoomInTapped() { applyZoom(zoomScale + 0.25) }
    @objc private func zoomResetTapped() { applyZoom(1.0) }
    @objc private func zoomFitTapped() {
        webView?.evaluateJavaScript("""
        (function() {
          const svg = document.querySelector('#canvas svg');
          if (!svg) return 1;
          const rect = svg.getBoundingClientRect();
          const cur = parseFloat(document.getElementById('canvas').style.zoom || '1') || 1;
          const naturalW = rect.width / cur;
          const naturalH = rect.height / cur;
          if (!(naturalW > 0 && naturalH > 0)) return 1;
          const availW = Math.max(120, window.innerWidth - 48);
          const availH = Math.max(120, window.innerHeight - 48);
          return Math.min(availW / naturalW, availH / naturalH, 2.0);
        })()
        """) { [weak self] value, _ in
            Task { @MainActor [weak self] in
                if let scale = value as? Double, scale.isFinite, scale > 0 {
                    self?.applyZoom(CGFloat(scale))
                }
            }
        }
    }

    @objc private func toggleSourceTapped() {
        guard renderedSVG != nil else { return }
        showingSource.toggle()
        updateModeVisibility()
    }

    @objc private func copyTapped() {
        NSPasteboard.general.clearContents()
        let ok = NSPasteboard.general.setString(source, forType: .string)
        copyButton?.title = ok ? "✓ " + L10n.text("Скопировано", "Copied") : L10n.text("Ошибка", "Failed")
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            self?.copyButton?.title = L10n.text("Копировать", "Copy")
        }
    }

    private func applyTheme() {
        window?.appearance = AppThemeStore.shared.theme.nsAppearance
        window?.backgroundColor = AppPalette.ns.canvas
        toolbarContainer?.layer?.backgroundColor = AppPalette.ns.subtle.cgColor
        sourceScrollView?.backgroundColor = AppPalette.ns.canvas
        sourceTextView?.backgroundColor = AppPalette.ns.canvas
        sourceTextView?.textColor = AppPalette.ns.ink
        noticeField?.textColor = AppPalette.ns.problemInk
        sourceTextView?.needsDisplay = true
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        let url = navigationAction.request.url?.absoluteString ?? ""
        if navigationAction.navigationType == .other, url == "about:blank" || url.isEmpty {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
        }
    }

    func windowWillClose(_ notification: Notification) {
        copyResetTask?.cancel()
        copyResetTask = nil
        if let themeObserver {
            NotificationCenter.default.removeObserver(themeObserver)
            self.themeObserver = nil
        }
        Self.open.removeAll { $0 === self }
    }
}
