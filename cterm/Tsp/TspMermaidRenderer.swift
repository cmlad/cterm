import AppKit
import WebKit

/// Renders fenced ```mermaid diagrams into crisp Retina `NSImage` + SVG using a single shared
/// offscreen `WKWebView` backed by the bundled `mermaid.min.js.zlib` resource (100% offline).
@MainActor
final class TspMermaidRenderer: NSObject, WKNavigationDelegate {
    struct RenderResult {
        let svg: String
        let image: NSImage
        let size: NSSize
    }

    static let shared = TspMermaidRenderer()

    private static let maxCacheEntries = 128
    private static let diagramPadding: CGFloat = 12

    private struct Waiter {
        weak var owner: AnyObject?
        let hasOwner: Bool
        let callback: @MainActor (RenderResult?) -> Void
        var isAlive: Bool { !hasOwner || owner != nil }
    }

    private var cache: [String: RenderResult] = [:]
    private var cacheOrder: [String] = []
    private var waiters: [String: [Waiter]] = [:]
    private var queue: [String] = []
    private var activeSource: String?

    private var offscreenWindow: NSWindow?
    private var webView: WKWebView?
    private var isWebViewReady = false
    private var isLoadingWebView = false
    private var loadFailed = false
    private var renderCounter: Int = 0
    private(set) var lastRenderError: String?

    static func isMermaid(lang: String?, text: String) -> Bool {
        guard let lang = lang?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              lang == "mermaid" || lang == "mmd" else {
            return false
        }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func normalizedSource(_ source: String) -> String {
        source.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func cachedResult(for source: String) -> RenderResult? {
        cache[Self.normalizedSource(source)]
    }

    func render(
        source: String,
        owner: AnyObject? = nil,
        completion: @escaping @MainActor (RenderResult?) -> Void
    ) {
        let key = Self.normalizedSource(source)
        guard !key.isEmpty else {
            completion(nil)
            return
        }
        if let hit = cache[key] {
            completion(hit)
            return
        }
        if loadFailed {
            completion(nil)
            return
        }
        let waiter = Waiter(owner: owner, hasOwner: owner != nil, callback: completion)
        if waiters[key] != nil {
            waiters[key]?.append(waiter)
            return
        }
        waiters[key] = [waiter]
        queue.append(key)
        ensureWebViewLoaded()
        drainQueueIfReady()
    }

    private static func loadBundledMermaidJS() -> String? {
        let bundles = [Bundle(for: TspMermaidRenderer.self), Bundle.main]
        for bundle in bundles {
            if let url = bundle.url(forResource: "mermaid.min.js", withExtension: "zlib"),
               let compressed = try? Data(contentsOf: url),
               let raw = try? (compressed as NSData).decompressed(using: .zlib) as Data,
               let script = String(data: raw, encoding: .utf8) {
                return script
            }
            if let url = bundle.url(forResource: "mermaid.min", withExtension: "js"),
               let script = try? String(contentsOf: url, encoding: .utf8) {
                return script
            }
        }
        return nil
    }

    private func ensureWebViewLoaded() {
        guard webView == nil, !isLoadingWebView, !loadFailed else { return }
        guard let mermaidJS = Self.loadBundledMermaidJS() else {
            loadFailed = true
            failAllPending()
            return
        }
        isLoadingWebView = true

        let controller = WKUserContentController()
        controller.addUserScript(WKUserScript(
            source: mermaidJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))

        let config = WKWebViewConfiguration()
        config.userContentController = controller
        config.suppressesIncrementalRendering = false

        let initialRect = NSRect(x: 0, y: 0, width: 960, height: 600)
        let wv = WKWebView(frame: initialRect, configuration: config)
        wv.navigationDelegate = self
        wv.setValue(false, forKey: "drawsBackground")

        let win = OffscreenRenderWindow(
            contentRect: initialRect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        win.ignoresMouseEvents = true
        win.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        win.hasShadow = false
        win.isOpaque = false
        win.backgroundColor = .clear
        // WebKit snapshots paint in the web process, independent of window compositing: alpha 0
        // keeps the window invisible even if something drags it onto a screen.
        win.alphaValue = 0
        win.isExcludedFromWindowsMenu = true
        win.contentView = wv
        win.setFrameOrigin(OffscreenRenderWindow.origin)

        self.offscreenWindow = win
        self.webView = wv

        let html = """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <style>
          html, body {
            margin: 0;
            padding: 0;
            background: transparent;
            overflow: hidden;
            -webkit-font-smoothing: antialiased;
          }
          #stage {
            display: inline-block;
            padding: 12px;
            background: transparent;
          }
          #stage svg {
            display: block;
            max-width: none !important;
            background: transparent !important;
          }
        </style>
        </head>
        <body>
        <div id="stage"></div>
        <script>
          let __mermaidInitialized = false;
          function __ensureInit() {
            if (__mermaidInitialized) return;
            __mermaidInitialized = true;
            mermaid.initialize({
              startOnLoad: false,
              securityLevel: 'strict',
              suppressErrorRendering: true,
              theme: 'base',
              fontFamily: 'Geist, -apple-system, BlinkMacSystemFont, "Helvetica Neue", sans-serif',
              fontSize: 14.5,
              flowchart: {
                curve: 'basis',
                padding: 14,
                nodeSpacing: 36,
                rankSpacing: 46,
                useMaxWidth: false,
                htmlLabels: true
              },
              sequence: {
                useMaxWidth: false,
                mirrorActors: false
              },
              themeVariables: {
                darkMode: true,
                background: 'transparent',
                fontFamily: 'Geist, -apple-system, BlinkMacSystemFont, "Helvetica Neue", sans-serif',
                fontSize: '14.5px',
                primaryColor: '#1b1d23',
                primaryTextColor: '#e4e4e7',
                primaryBorderColor: '#3f4451',
                secondaryColor: '#14161b',
                secondaryTextColor: '#e4e4e7',
                secondaryBorderColor: '#333844',
                tertiaryColor: '#101216',
                tertiaryTextColor: '#d4d4d8',
                tertiaryBorderColor: '#2c303a',
                lineColor: '#8f96a3',
                textColor: '#e4e4e7',
                mainBkg: '#1b1d23',
                nodeBorder: '#3f4451',
                clusterBkg: '#12141a',
                clusterBorder: '#2e333e',
                defaultLinkColor: '#8f96a3',
                titleColor: '#e4e4e7',
                edgeLabelBackground: '#12141a',
                actorBkg: '#1b1d23',
                actorBorder: '#3f4451',
                actorTextColor: '#e4e4e7',
                actorLineColor: '#525866',
                signalColor: '#8f96a3',
                signalTextColor: '#e4e4e7',
                labelBoxBkgColor: '#14161b',
                labelBoxBorderColor: '#3f4451',
                labelTextColor: '#e4e4e7',
                loopTextColor: '#c4c9d4',
                noteBkgColor: '#1f232c',
                noteBorderColor: '#3f4451',
                noteTextColor: '#e4e4e7',
                activationBkgColor: '#252934',
                activationBorderColor: '#525866',
                sectionBkgColor: '#16181f',
                altSectionBkgColor: '#12141a',
                gridColor: '#2a2e38',
                cScale0: '#6b9df2',
                cScale1: '#5ec98f',
                cScale2: '#e5a93c',
                cScale3: '#c084fc',
                cScale4: '#f07178',
                cScale5: '#56d4dd'
              }
            });
          }

          window.__renderMermaid = async function(source, renderId) {
            __ensureInit();
            const stage = document.getElementById('stage');
            stage.innerHTML = '';
            const res = await mermaid.render(renderId, source);
            stage.innerHTML = res.svg;
            const svgEl = stage.querySelector('svg');
            if (!svgEl) {
              throw new Error('No SVG element produced');
            }
            svgEl.style.background = 'transparent';
            svgEl.style.maxWidth = 'none';
            let w = 0, h = 0;
            const vb = svgEl.viewBox && svgEl.viewBox.baseVal;
            if (vb && vb.width > 0 && vb.height > 0) {
              w = vb.width;
              h = vb.height;
            }
            const rect = svgEl.getBoundingClientRect();
            if (rect.width > 0 && rect.height > 0) {
              w = Math.max(w, rect.width);
              h = Math.max(h, rect.height);
            }
            w = Math.ceil(Math.max(64, Math.min(2000, w)));
            h = Math.ceil(Math.max(32, Math.min(2400, h)));
            svgEl.setAttribute('width', String(w));
            svgEl.setAttribute('height', String(h));
            const stageRect = stage.getBoundingClientRect();
            return {
              svg: res.svg,
              width: Math.ceil(Math.max(w + 24, stageRect.width)),
              height: Math.ceil(Math.max(h + 24, stageRect.height))
            };
          };

          window.__waitFrame = function() {
            const stage = document.getElementById('stage');
            if (stage) { void stage.offsetHeight; }
            return new Promise(resolve => setTimeout(() => resolve(true), 25));
          };
        </script>
        </body>
        </html>
        """
        wv.loadHTMLString(html, baseURL: nil)
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isLoadingWebView = false
            self.isWebViewReady = true
            self.drainQueueIfReady()
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isLoadingWebView = false
            self.loadFailed = true
            self.failAllPending()
        }
    }

    nonisolated func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: any Error
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isLoadingWebView = false
            self.loadFailed = true
            self.failAllPending()
        }
    }

    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Task { @MainActor [weak self, weak webView] in
            guard let self, self.webView === webView else { return }
            self.resetWebView()
            if !self.queue.isEmpty {
                self.ensureWebViewLoaded()
            }
        }
    }

    private func resetWebView() {
        webView?.navigationDelegate = nil
        webView = nil
        offscreenWindow?.orderOut(nil)
        offscreenWindow?.contentView = nil
        offscreenWindow = nil
        isWebViewReady = false
        isLoadingWebView = false
    }

    private func failAllPending() {
        let allWaiters = waiters
        waiters.removeAll()
        queue.removeAll()
        activeSource = nil
        for list in allWaiters.values {
            for waiter in list where waiter.isAlive { waiter.callback(nil) }
        }
    }

    private func drainQueueIfReady() {
        guard isWebViewReady, activeSource == nil, let webView else { return }
        while !queue.isEmpty {
            let source = queue.removeFirst()
            if let list = waiters[source], !list.contains(where: \.isAlive) {
                waiters.removeValue(forKey: source)
                continue
            }
            if let hit = cache[source] {
                finish(source: source, result: hit)
                continue
            }
            activeSource = source
            renderCounter &+= 1
            let renderId = "cterm_mmd_\(renderCounter)"

            Task { @MainActor [weak self, weak webView] in
                guard let self, let webView else { return }
                // Ordered in only while rendering (WebKit needs a live layer tree for snapshots); an
                // idle ordered-in window shows up in Cmd-` cycling and window switchers.
                self.offscreenWindow?.orderBack(nil)
                let result = await self.renderInWebView(webView, source: source, renderId: renderId)
                if self.queue.isEmpty { self.offscreenWindow?.orderOut(nil) }
                self.activeSource = nil
                self.finish(source: source, result: result)
                self.drainQueueIfReady()
            }
            return
        }
    }

    /// Resizes while keeping the window parked off every screen (re-pins the origin, which
    /// `setContentSize` would otherwise shift).
    private func resizeOffscreenWindow(to size: NSSize) {
        guard let win = offscreenWindow else { return }
        win.setFrame(
            NSRect(origin: OffscreenRenderWindow.origin, size: win.frameRect(forContentRect: NSRect(origin: .zero, size: size)).size),
            display: false
        )
    }

    private func renderInWebView(
        _ webView: WKWebView,
        source: String,
        renderId: String
    ) async -> RenderResult? {
        // Give Mermaid a wide layout viewport first so horizontal flowcharts never clip during measurement.
        let measureSize = NSSize(width: 2200, height: 1400)
        resizeOffscreenWindow(to: measureSize)
        webView.frame = NSRect(origin: .zero, size: measureSize)

        let rawObj: Any?
        do {
            rawObj = try await webView.callAsyncJavaScript(
                "return await window.__renderMermaid(source, renderId);",
                arguments: ["source": source, "renderId": renderId],
                in: nil,
                contentWorld: .page
            )
        } catch {
            let repaired = Self.repairFlowchartLabels(source)
            if repaired != source {
                do {
                    rawObj = try await webView.callAsyncJavaScript(
                        "return await window.__renderMermaid(source, renderId);",
                        arguments: ["source": repaired, "renderId": "\(renderId)_r"],
                        in: nil,
                        contentWorld: .page
                    )
                } catch let retryError {
                    lastRenderError = "js: \(retryError)"
                    return nil
                }
            } else {
                lastRenderError = "js: \(error)"
                return nil
            }
        }

        guard let dict = rawObj as? [String: Any],
              let svg = dict["svg"] as? String,
              let widthNum = dict["width"] as? NSNumber,
              let heightNum = dict["height"] as? NSNumber else {
            lastRenderError = "malformed result: \(String(describing: rawObj))"
            return nil
        }
        let targetW = max(64, min(2000, CGFloat(widthNum.doubleValue)))
        let targetH = max(32, min(2400, CGFloat(heightNum.doubleValue)))
        let targetSize = NSSize(width: ceil(targetW), height: ceil(targetH))

        resizeOffscreenWindow(to: targetSize)
        webView.frame = NSRect(origin: .zero, size: targetSize)

        _ = try? await webView.callAsyncJavaScript(
            "return await window.__waitFrame();",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )

        let snapConfig = WKSnapshotConfiguration()
        snapConfig.rect = NSRect(origin: .zero, size: targetSize)
        snapConfig.afterScreenUpdates = true
        let retinaWidth = min(4000, max(1, Int(ceil(targetSize.width * 2))))
        snapConfig.snapshotWidth = NSNumber(value: retinaWidth)

        let image: NSImage
        do {
            image = try await webView.takeSnapshot(configuration: snapConfig)
        } catch {
            lastRenderError = "snapshot: \(error)"
            return nil
        }
        lastRenderError = nil
        image.size = targetSize
        return RenderResult(svg: svg, image: image, size: targetSize)
    }

    private func finish(source: String, result: RenderResult?) {
        if let result {
            storeCache(source: source, result: result)
        }
        let list = waiters.removeValue(forKey: source) ?? []
        for waiter in list where waiter.isAlive {
            waiter.callback(result)
        }
    }

    /// Quotes unquoted Mermaid `flowchart`/`graph` node labels (e.g. `A[Run (prod)]` -> `A["Run (prod)"]`).
    /// Used only as a fallback when `mermaid.render()` throws a syntax error, so valid diagrams are never altered.
    static func repairFlowchartLabels(_ source: String) -> String {
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var headerIndex: Int?
        var inFrontmatter = false
        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if idx == 0 && trimmed == "---" {
                inFrontmatter = true
                continue
            }
            if inFrontmatter {
                if trimmed == "---" { inFrontmatter = false }
                continue
            }
            if trimmed.isEmpty || trimmed.hasPrefix("%%") { continue }
            let lower = trimmed.lowercased()
            if lower == "flowchart" || lower.hasPrefix("flowchart ") || lower.hasPrefix("flowchart\t")
                || lower == "graph" || lower.hasPrefix("graph ") || lower.hasPrefix("graph\t") {
                headerIndex = idx
            }
            break
        }
        guard let headerIndex else { return source }

        var out = lines
        for idx in (headerIndex + 1)..<lines.count {
            out[idx] = repairFlowchartLine(lines[idx])
        }
        return out.joined(separator: "\n")
    }

    private static func repairFlowchartLine(_ line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.hasPrefix("%%") { return line }
        let lower = trimmed.lowercased()
        for kw in ["classdef ", "class ", "style ", "linkstyle ", "click ", "direction ", "acctitle", "accdescr"] {
            if lower.hasPrefix(kw) { return line }
        }
        if lower == "end" { return line }

        let chars = Array(line)
        let n = chars.count
        var result = ""
        result.reserveCapacity(n + 16)
        var i = 0
        let isSubgraph = lower.hasPrefix("subgraph ") || lower.hasPrefix("subgraph\t")

        func isIdChar(_ c: Character) -> Bool {
            c.isASCII && (c.isLetter || c.isNumber || c == "_" || c == "-" || c == ".")
        }

        func matches(_ pos: Int, _ s: [Character]) -> Bool {
            guard pos + s.count <= n else { return false }
            for k in 0..<s.count where chars[pos + k] != s[k] { return false }
            return true
        }

        func isArrowAt(_ pos: Int) -> Bool {
            matches(pos, ["-", "-", ">"]) || matches(pos, ["-", "-", "-"])
                || matches(pos, ["=", "=", ">"]) || matches(pos, ["-", ".", "-"])
                || matches(pos, ["<", "-", "-"])
        }

        let multiShapes: [([Character], [Character])] = [
            (["(", "(", "("], [")", ")", ")"]),
            (["(", "("], [")", ")"]),
            (["(", "["], ["]", ")"]),
            (["[", "["], ["]", "]"]),
            (["[", "("], [")", "]"]),
            (["{", "{"], ["}", "}"]),
            (["[", "/"], ["/", "]"]),
            (["[", "/"], ["\\", "]"]),
            (["[", "\\"], ["\\", "]"]),
            (["[", "\\"], ["/", "]"]),
        ]
        let singleShapes: [(Character, Character)] = [
            ("[", "]"),
            ("(", ")"),
            ("{", "}"),
        ]

        func quoteInner(_ inner: String) -> String {
            let t = inner.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { return inner }
            if t.count >= 2 && t.first == "\"" && t.last == "\"" { return inner }
            let escaped = inner.replacingOccurrences(of: "\"", with: "#quot;")
            return "\"\(escaped)\""
        }

        func tryConsumeShape(at start: Int) -> Int? {
            // Try multi-character shape delimiters first; only accept if closed before an arrow.
            for (open, close) in multiShapes where matches(start, open) {
                var j = start + open.count
                var inQuote = false
                while j < n {
                    if chars[j] == "\"" { inQuote.toggle() }
                    if !inQuote && matches(j, close) {
                        let inner = String(chars[(start + open.count)..<j])
                        result.append(contentsOf: open)
                        result.append(quoteInner(inner))
                        result.append(contentsOf: close)
                        return j + close.count
                    }
                    if !inQuote && isArrowAt(j) { break }
                    j += 1
                }
            }
            // Fall back to single-character shape delimiters with same-kind nesting depth.
            for (open, close) in singleShapes where start < n && chars[start] == open {
                var j = start + 1
                var depth = 1
                var inQuote = false
                while j < n {
                    let c = chars[j]
                    if c == "\"" {
                        inQuote.toggle()
                    } else if !inQuote {
                        if c == open {
                            depth += 1
                        } else if c == close {
                            depth -= 1
                            if depth == 0 {
                                let inner = String(chars[(start + 1)..<j])
                                result.append(open)
                                result.append(quoteInner(inner))
                                result.append(close)
                                return j + 1
                            }
                        }
                    }
                    j += 1
                }
            }
            return nil
        }

        while i < n {
            let c = chars[i]
            // Preserve double-quoted strings verbatim.
            if c == "\"" {
                result.append(c)
                i += 1
                while i < n {
                    result.append(chars[i])
                    if chars[i] == "\"" { i += 1; break }
                    i += 1
                }
                continue
            }
            // Preserve pipe-delimited edge labels |...| verbatim.
            if c == "|" {
                result.append(c)
                i += 1
                while i < n {
                    result.append(chars[i])
                    if chars[i] == "|" { i += 1; break }
                    i += 1
                }
                continue
            }
            // Preserve inline edge labels `-- text -->`, `-. text .->`, `== text ==>` verbatim.
            if (matches(i, ["-", "-", " "]) || matches(i, ["-", ".", " "]) || matches(i, ["=", "=", " "]))
                && (i == 0 || chars[i - 1].isWhitespace) {
                let start = i
                i += 3
                var foundEnd = false
                while i < n {
                    if matches(i, ["-", "-", ">"]) || matches(i, ["-", "-", "-"])
                        || matches(i, [".", "-", ">"]) || matches(i, ["=", "=", ">"]) {
                        i += 3
                        foundEnd = true
                        break
                    }
                    i += 1
                }
                if foundEnd {
                    result.append(contentsOf: chars[start..<i])
                    continue
                }
                i = start
            }
            // Match a node identifier followed by a shape opener (allowing spaces before `[` on subgraph lines).
            if isIdChar(c) && (i == 0 || (!isIdChar(chars[i - 1]) && chars[i - 1] != ":")) {
                let idStart = i
                while i < n && isIdChar(chars[i]) { i += 1 }
                result.append(contentsOf: chars[idStart..<i])
                if isSubgraph {
                    let wsStart = i
                    while i < n && (chars[i] == " " || chars[i] == "\t") { i += 1 }
                    if i < n && chars[i] == "[" {
                        result.append(contentsOf: chars[wsStart..<i])
                        if let next = tryConsumeShape(at: i) {
                            i = next
                            continue
                        }
                    } else {
                        i = wsStart
                    }
                }
                if let next = tryConsumeShape(at: i) {
                    i = next
                }
                continue
            }
            result.append(c)
            i += 1
        }
        return result
    }

    private func storeCache(source: String, result: RenderResult) {
        if cache[source] == nil {
            cacheOrder.append(source)
        }
        cache[source] = result
        while cacheOrder.count > Self.maxCacheEntries {
            let evicted = cacheOrder.removeFirst()
            cache.removeValue(forKey: evicted)
        }
    }
}

/// Hidden host for the renderer's `WKWebView`. Ordered in only during a render (so WebKit keeps a
/// live layer tree for snapshots), fully transparent, and never onscreen: a plain `NSWindow` is pulled
/// back onto a display by `constrainFrameRect` on screen changes.
private final class OffscreenRenderWindow: NSWindow {
    static let origin = NSPoint(x: -20000, y: -20000)

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// Native AppKit view displaying a rendered ```mermaid diagram (with dark code-block fallback while
/// rendering or when syntax is incomplete/invalid during streaming).
final class TspMermaidContainerView: NSView {
    let mermaidSource: String
    private(set) var renderedSvg: String?
    private(set) var intrinsicDiagramSize: NSSize?
    private(set) var imageView: NSImageView?
    private var fallbackView: NSView?
    var onRendered: (() -> Void)?

    init(mermaidSource: String, fallbackView: NSView, onRendered: (() -> Void)? = nil) {
        self.mermaidSource = mermaidSource
        self.onRendered = onRendered
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.cornerRadius = 8
        layer?.borderWidth = 0
        setContentCompressionResistancePriority(.init(1), for: .horizontal)

        if let cached = TspMermaidRenderer.shared.cachedResult(for: mermaidSource) {
            installRenderedDiagram(cached)
        } else {
            installFallback(fallbackView)
            TspMermaidRenderer.shared.render(source: mermaidSource, owner: self) { [weak self] result in
                guard let self, let result else { return }
                self.installRenderedDiagram(result)
                self.onRendered?()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }

    var isRendered: Bool { imageView != nil }

    private func installFallback(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        fallbackView = view
        addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    private func installRenderedDiagram(_ result: TspMermaidRenderer.RenderResult) {
        fallbackView?.removeFromSuperview()
        fallbackView = nil
        imageView?.removeFromSuperview()

        renderedSvg = result.svg
        intrinsicDiagramSize = result.size

        let iv = NSImageView(image: result.image)
        iv.translatesAutoresizingMaskIntoConstraints = false
        iv.imageScaling = .scaleProportionallyUpOrDown
        iv.imageAlignment = .alignTopLeft
        iv.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        iv.setContentHuggingPriority(.init(1), for: .horizontal)
        addSubview(iv)
        imageView = iv

        let maxWidth = iv.widthAnchor.constraint(lessThanOrEqualToConstant: max(1, result.size.width))
        let preferredWidth = iv.widthAnchor.constraint(equalTo: widthAnchor)
        preferredWidth.priority = .defaultHigh
        let ratio = result.size.width > 0 ? (result.size.height / result.size.width) : 0.5
        let aspect = iv.heightAnchor.constraint(equalTo: iv.widthAnchor, multiplier: ratio)

        NSLayoutConstraint.activate([
            iv.leadingAnchor.constraint(equalTo: leadingAnchor),
            iv.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            iv.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            iv.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            maxWidth,
            preferredWidth,
            aspect,
        ])
        needsLayout = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0 else { return nil }
        if isRendered {
            let local = superview.map { convert(point, from: $0) } ?? point
            return bounds.contains(local) ? self : nil
        }
        return super.hitTest(point)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        makeCopyMermaidMenu()
    }

    func makeCopyMermaidMenu() -> NSMenu {
        let menu = NSMenu()
        if isRendered {
            let copyImg = NSMenuItem(title: "Copy", action: #selector(copyImage(_:)), keyEquivalent: "")
            copyImg.target = self
            menu.addItem(copyImg)
            if renderedSvg != nil {
                let copySvg = NSMenuItem(title: "Copy SVG", action: #selector(copySvg(_:)), keyEquivalent: "")
                copySvg.target = self
                menu.addItem(copySvg)
            }
        }
        let copySrc = NSMenuItem(title: "Copy Mermaid", action: #selector(copyMermaid(_:)), keyEquivalent: "")
        copySrc.target = self
        menu.addItem(copySrc)
        return menu
    }

    @objc func copyImage(_ sender: Any?) {
        if copyImage(to: .general) {
            flashCopyFeedback()
        }
    }

    @discardableResult
    func copyImage(to pasteboard: NSPasteboard) -> Bool {
        guard let image = imageView?.image, let size = intrinsicDiagramSize else { return false }
        let scale = max(window?.backingScaleFactor ?? 2.0, 2.0)
        guard let (pngData, tiffData) = TspSvgRenderer.rasterizeImage(
            image: image,
            size: size,
            scale: scale,
            backgroundColor: NSColor(srgbRed: 0.07, green: 0.07, blue: 0.07, alpha: 1)
        ) else {
            return false
        }
        pasteboard.clearContents()
        var types: [NSPasteboard.PasteboardType] = [.png]
        if tiffData != nil { types.append(.tiff) }
        pasteboard.declareTypes(types, owner: nil)
        pasteboard.setData(pngData, forType: .png)
        if let tiffData {
            pasteboard.setData(tiffData, forType: .tiff)
        }
        return true
    }

    @objc func copySvg(_ sender: Any?) {
        guard let renderedSvg else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(renderedSvg, forType: .string)
        flashCopyFeedback()
    }

    @objc func copyMermaid(_ sender: Any?) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(mermaidSource, forType: .string)
        flashCopyFeedback()
    }

    private func flashCopyFeedback() {
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(srgbRed: 0.36, green: 0.80, blue: 0.56, alpha: 1).cgColor
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.layer?.borderWidth = 0
            self?.layer?.borderColor = nil
        }
    }
}
