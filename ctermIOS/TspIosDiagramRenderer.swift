import SwiftUI
import UIKit
import WebKit

/// Shared SVG helper utilities matching macOS `TspSvgRenderer` (theme variable substitution,
/// detection, and intrinsic viewBox/dimension parsing).
enum TspIosSvgHelper {
    private static let themeColors: [String: String] = [
        "fg": "#e0e0e0",
        "muted": "#8f96a3",
        "border": "#383d47",
        "surface": "#1c1e24",
        "accent": "#7aa2f7",
        "success": "#4ecb71",
        "warning": "#e5a93c",
        "error": "#e05a5a",
        "c1": "#6b9df2",
        "c2": "#5ec98f",
        "c3": "#e5a93c",
        "c4": "#c084fc",
        "c5": "#f07178",
        "c6": "#56d4dd",
    ]

    static func isSvg(lang: String?, text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("<svg") && trimmed.contains("</svg>") else { return false }
        if let lang = lang?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           lang == "svg" || lang == "image/svg+xml" {
            return true
        }
        return trimmed.hasPrefix("<svg")
    }

    static func isMermaid(lang: String?, text: String) -> Bool {
        guard let lang = lang?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              lang == "mermaid" || lang == "mmd" else {
            return false
        }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func resolveThemeVariables(in svg: String) -> String {
        var result = svg.trimmingCharacters(in: .whitespacesAndNewlines)
        if !result.contains("xmlns=") {
            result = result.replacingOccurrences(
                of: "<svg",
                with: #"<svg xmlns="http://www.w3.org/2000/svg""#,
                options: [],
                range: result.range(of: "<svg")
            )
        }
        if let regex = try? NSRegularExpression(pattern: #"var\(\s*--([A-Za-z0-9_-]+)\s*(?:,\s*([^)]+))?\)"#) {
            let ns = result as NSString
            let matches = regex.matches(in: result, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                let name = ns.substring(with: match.range(at: 1))
                let fallback = match.range(at: 2).location != NSNotFound
                    ? ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                    : nil
                let replacement = themeColors[name] ?? fallback ?? "#e0e0e0"
                if let swiftRange = Range(match.range, in: result) {
                    result.replaceSubrange(swiftRange, with: replacement)
                }
            }
        }
        result = result.replacingOccurrences(of: "currentColor", with: "#e0e0e0")
        return result
    }

    static func parseIntrinsicSize(from svg: String) -> CGSize? {
        if let vbRegex = try? NSRegularExpression(pattern: #"viewBox\s*=\s*["']([^"']+)["']"#),
           let m = vbRegex.firstMatch(in: svg, range: NSRange(location: 0, length: (svg as NSString).length)),
           m.range(at: 1).location != NSNotFound {
            let raw = (svg as NSString).substring(with: m.range(at: 1))
            let nums = raw.split(whereSeparator: { $0 == "," || $0.isWhitespace }).compactMap { Double($0) }
            if nums.count == 4, nums[2] > 0, nums[3] > 0 {
                return CGSize(width: nums[2], height: nums[3])
            }
        }
        func attrNumber(_ attr: String) -> Double? {
            guard let rx = try? NSRegularExpression(pattern: #"\b"# + attr + #"\s*=\s*["']([0-9]+(?:\.[0-9]+)?)"#),
                  let m = rx.firstMatch(in: svg, range: NSRange(location: 0, length: (svg as NSString).length)),
                  m.range(at: 1).location != NSNotFound else { return nil }
            return Double((svg as NSString).substring(with: m.range(at: 1)))
        }
        if let w = attrNumber("width"), let h = attrNumber("height"), w > 0, h > 0 {
            return CGSize(width: w, height: h)
        }
        return nil
    }
}

/// Renders SVG and fenced Mermaid diagrams into crisp Retina `UIImage` snapshots using a single
/// shared offscreen `WKWebView` (100% offline via the bundled `mermaid.min.js.zlib`).
@MainActor
final class TspIosDiagramRenderer: NSObject, WKNavigationDelegate {
    enum Kind: Hashable {
        case svg
        case mermaid
    }

    struct RenderKey: Hashable {
        let kind: Kind
        let source: String
    }

    struct RenderResult {
        let image: UIImage
        let size: CGSize
    }

    static let shared = TspIosDiagramRenderer()

    private static let maxCacheEntries = 128

    private var cache: [RenderKey: RenderResult] = [:]
    private var cacheOrder: [RenderKey] = []
    private var waiters: [RenderKey: [(RenderResult?) -> Void]] = [:]
    private var queue: [RenderKey] = []
    private var activeKey: RenderKey?

    private var webView: WKWebView?
    private var hasMermaidJS = false
    private var isWebViewReady = false
    private var isLoadingWebView = false
    private var loadFailed = false
    private var renderCounter: Int = 0

    func cachedResult(kind: Kind, source: String) -> RenderResult? {
        cache[RenderKey(kind: kind, source: source.trimmingCharacters(in: .whitespacesAndNewlines))]
    }

    func render(kind: Kind, source: String, completion: @escaping @MainActor (RenderResult?) -> Void) {
        let normalized = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            completion(nil)
            return
        }
        let key = RenderKey(kind: kind, source: normalized)
        if let hit = cache[key] {
            completion(hit)
            return
        }
        if loadFailed {
            completion(nil)
            return
        }
        if waiters[key] != nil {
            waiters[key]?.append(completion)
            return
        }
        waiters[key] = [completion]
        queue.append(key)
        ensureWebViewLoaded()
        drainQueueIfReady()
    }

    private static func loadBundledMermaidJS() -> String? {
        let bundles = [Bundle(for: TspIosDiagramRenderer.self), Bundle.main]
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
        isLoadingWebView = true

        let controller = WKUserContentController()
        if let mermaidJS = Self.loadBundledMermaidJS() {
            hasMermaidJS = true
            controller.addUserScript(WKUserScript(
                source: mermaidJS,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            ))
        }

        let config = WKWebViewConfiguration()
        config.userContentController = controller
        config.suppressesIncrementalRendering = false

        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 960, height: 600), configuration: config)
        wv.navigationDelegate = self
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.scrollView.backgroundColor = .clear
        wv.scrollView.isScrollEnabled = false
        self.webView = wv

        let html = """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0">
        <style>
          html, body {
            margin: 0;
            padding: 0;
            background: transparent;
            overflow: hidden;
            -webkit-font-smoothing: antialiased;
            color: #e0e0e0;
            font-family: -apple-system, BlinkMacSystemFont, "Helvetica Neue", sans-serif;
          }
          #stage {
            display: inline-block;
            padding: 8px;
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
            if (__mermaidInitialized || typeof mermaid === 'undefined') return;
            __mermaidInitialized = true;
            mermaid.initialize({
              startOnLoad: false,
              securityLevel: 'strict',
              suppressErrorRendering: true,
              theme: 'base',
              fontFamily: '-apple-system, BlinkMacSystemFont, "Helvetica Neue", sans-serif',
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
                fontFamily: '-apple-system, BlinkMacSystemFont, "Helvetica Neue", sans-serif',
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

          window.__renderSvg = function(svgSource, fallbackW, fallbackH) {
            const stage = document.getElementById('stage');
            stage.innerHTML = svgSource;
            const svgEl = stage.querySelector('svg');
            if (!svgEl) {
              throw new Error('No SVG element');
            }
            svgEl.style.background = 'transparent';
            svgEl.style.maxWidth = 'none';
            let w = fallbackW || 0;
            let h = fallbackH || 0;
            const vb = svgEl.viewBox && svgEl.viewBox.baseVal;
            if (vb && vb.width > 0 && vb.height > 0) {
              w = vb.width;
              h = vb.height;
            }
            const rect = svgEl.getBoundingClientRect();
            if (w <= 0 && rect.width > 0) w = rect.width;
            if (h <= 0 && rect.height > 0) h = rect.height;
            w = Math.ceil(Math.max(48, Math.min(1800, w || 600)));
            h = Math.ceil(Math.max(24, Math.min(2000, h || 240)));
            svgEl.setAttribute('width', String(w));
            svgEl.setAttribute('height', String(h));
            const stageRect = stage.getBoundingClientRect();
            return {
              width: Math.ceil(Math.max(w + 16, stageRect.width)),
              height: Math.ceil(Math.max(h + 16, stageRect.height))
            };
          };

          window.__renderMermaid = async function(source, renderId) {
            if (typeof mermaid === 'undefined') {
              throw new Error('mermaid unavailable');
            }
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
            w = Math.ceil(Math.max(64, Math.min(1800, w)));
            h = Math.ceil(Math.max(32, Math.min(2000, h)));
            svgEl.setAttribute('width', String(w));
            svgEl.setAttribute('height', String(h));
            const stageRect = stage.getBoundingClientRect();
            return {
              width: Math.ceil(Math.max(w + 16, stageRect.width)),
              height: Math.ceil(Math.max(h + 16, stageRect.height))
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
            self.webView?.navigationDelegate = nil
            self.webView?.removeFromSuperview()
            self.webView = nil
            self.isWebViewReady = false
            self.isLoadingWebView = false
            if !self.queue.isEmpty {
                self.ensureWebViewLoaded()
            }
        }
    }

    private func failAllPending() {
        let allWaiters = waiters
        waiters.removeAll()
        queue.removeAll()
        activeKey = nil
        for callbacks in allWaiters.values {
            for cb in callbacks { cb(nil) }
        }
    }

    private func drainQueueIfReady() {
        guard isWebViewReady, activeKey == nil, !queue.isEmpty, let webView else { return }
        let key = queue.removeFirst()
        if let hit = cache[key] {
            finish(key: key, result: hit)
            drainQueueIfReady()
            return
        }
        if key.kind == .mermaid && !hasMermaidJS {
            finish(key: key, result: nil)
            drainQueueIfReady()
            return
        }
        activeKey = key
        renderCounter &+= 1
        let renderId = "cterm_ios_diag_\(renderCounter)"

        Task { @MainActor [weak self, weak webView] in
            guard let self, let webView else { return }
            let result = await self.renderInWebView(webView, key: key, renderId: renderId)
            self.activeKey = nil
            self.finish(key: key, result: result)
            self.drainQueueIfReady()
        }
    }

    private func renderInWebView(
        _ webView: WKWebView,
        key: RenderKey,
        renderId: String
    ) async -> RenderResult? {
        webView.frame = CGRect(x: 0, y: 0, width: 1600, height: 1200)

        let rawObj: Any?
        do {
            switch key.kind {
            case .svg:
                let resolved = TspIosSvgHelper.resolveThemeVariables(in: key.source)
                let parsed = TspIosSvgHelper.parseIntrinsicSize(from: resolved)
                rawObj = try await webView.callAsyncJavaScript(
                    "return window.__renderSvg(svgSource, fallbackW, fallbackH);",
                    arguments: [
                        "svgSource": resolved,
                        "fallbackW": Double(parsed?.width ?? 0),
                        "fallbackH": Double(parsed?.height ?? 0),
                    ],
                    in: nil,
                    contentWorld: .page
                )
            case .mermaid:
                do {
                    rawObj = try await webView.callAsyncJavaScript(
                        "return await window.__renderMermaid(source, renderId);",
                        arguments: ["source": key.source, "renderId": renderId],
                        in: nil,
                        contentWorld: .page
                    )
                } catch {
                    let repaired = Self.repairFlowchartLabels(key.source)
                    guard repaired != key.source else { return nil }
                    rawObj = try await webView.callAsyncJavaScript(
                        "return await window.__renderMermaid(source, renderId);",
                        arguments: ["source": repaired, "renderId": "\(renderId)_r"],
                        in: nil,
                        contentWorld: .page
                    )
                }
            }
        } catch {
            return nil
        }

        guard let dict = rawObj as? [String: Any],
              let widthNum = dict["width"] as? NSNumber,
              let heightNum = dict["height"] as? NSNumber else {
            return nil
        }
        let targetW = max(48, min(1800, CGFloat(widthNum.doubleValue)))
        let targetH = max(24, min(2000, CGFloat(heightNum.doubleValue)))
        let targetSize = CGSize(width: ceil(targetW), height: ceil(targetH))
        webView.frame = CGRect(origin: .zero, size: targetSize)

        _ = try? await webView.callAsyncJavaScript(
            "return await window.__waitFrame();",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )

        let snapCfg = WKSnapshotConfiguration()
        snapCfg.rect = CGRect(origin: .zero, size: targetSize)
        snapCfg.afterScreenUpdates = true

        guard let snapshot = try? await webView.takeSnapshot(configuration: snapCfg) else {
            return nil
        }
        return RenderResult(image: snapshot, size: targetSize)
    }

    /// Quotes unquoted Mermaid `flowchart`/`graph` node labels as a fallback on parse failure.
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
        let singleShapes: [(Character, Character)] = [("[", "]"), ("(", ")"), ("{", "}")]

        func quoteInner(_ inner: String) -> String {
            let t = inner.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { return inner }
            if t.count >= 2 && t.first == "\"" && t.last == "\"" { return inner }
            let escaped = inner.replacingOccurrences(of: "\"", with: "#quot;")
            return "\"\(escaped)\""
        }

        func tryConsumeShape(at start: Int) -> Int? {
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

    private func finish(key: RenderKey, result: RenderResult?) {
        if let result {
            cache[key] = result
            cacheOrder.removeAll { $0 == key }
            cacheOrder.append(key)
            if cacheOrder.count > Self.maxCacheEntries {
                let evicted = cacheOrder.removeFirst()
                cache.removeValue(forKey: evicted)
            }
        }
        let callbacks = waiters.removeValue(forKey: key) ?? []
        for cb in callbacks {
            cb(result)
        }
    }
}

/// SwiftUI view for an inline SVG or Mermaid diagram with tap-to-enlarge lightbox and Copy menu.
struct TspIosDiagramView: View {
    let kind: TspIosDiagramRenderer.Kind
    let source: String
    let fallbackLang: String?

    @State private var rendered: TspIosDiagramRenderer.RenderResult?
    @State private var failed = false
    @State private var showLightbox = false

    var body: some View {
        Group {
            if let result = rendered ?? TspIosDiagramRenderer.shared.cachedResult(kind: kind, source: source) {
                let ratio = result.size.width > 0 ? (result.size.height / result.size.width) : 0.5
                Image(uiImage: result.image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: result.size.width)
                    .aspectRatio(1 / max(0.05, ratio), contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .contentShape(Rectangle())
                    .onTapGesture {
                        showLightbox = true
                    }
                    .contextMenu {
                        Button {
                            UIPasteboard.general.image = result.image
                        } label: {
                            Label("Copy Image", systemImage: "doc.on.doc")
                        }
                        Button {
                            UIPasteboard.general.string = source
                        } label: {
                            Label(kind == .svg ? "Copy SVG" : "Copy Source", systemImage: "chevron.left.forwardslash.chevron.right")
                        }
                    }
                    .fullScreenCover(isPresented: $showLightbox) {
                        TspIosImageLightbox(image: result.image, copySource: source)
                    }
            } else if failed {
                TspIosStaticCodeBlockView(code: source, lang: fallbackLang ?? (kind == .svg ? "svg" : "mermaid"))
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(TspIosPalette.muted)
                    Text(kind == .svg ? "Rendering SVG…" : "Rendering diagram…")
                        .font(TspIosPalette.bodyFont(size: 12.5))
                        .foregroundStyle(TspIosPalette.muted)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(TspIosPalette.codeBg)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(TspIosPalette.borderMuted, lineWidth: 1)
                )
            }
        }
        .task(id: "\(kind):\(source)") {
            if let hit = TspIosDiagramRenderer.shared.cachedResult(kind: kind, source: source) {
                rendered = hit
                failed = false
                return
            }
            failed = false
            TspIosDiagramRenderer.shared.render(kind: kind, source: source) { result in
                if let result {
                    rendered = result
                    failed = false
                } else {
                    failed = true
                }
            }
        }
    }
}

/// Full-screen pinch-to-zoom lightbox shared by `image`, SVG, and Mermaid views.
struct TspIosImageLightbox: View {
    let image: UIImage
    var copySource: String? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()

            ScrollView([.horizontal, .vertical], showsIndicators: false) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .frame(
                        minWidth: UIScreen.main.bounds.width,
                        minHeight: UIScreen.main.bounds.height * 0.85
                    )
                    .gesture(
                        MagnificationGesture()
                            .onChanged { value in
                                scale = max(1, min(6, lastScale * value))
                            }
                            .onEnded { _ in
                                lastScale = scale
                            }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.easeOut(duration: 0.2)) {
                            scale = scale > 1.2 ? 1 : 2.5
                            lastScale = scale
                        }
                    }
            }

            HStack(spacing: 10) {
                Button {
                    UIPasteboard.general.image = image
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Color.white.opacity(0.16))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)

                if let copySource {
                    Button {
                        UIPasteboard.general.string = copySource
                    } label: {
                        Image(systemName: "chevron.left.forwardslash.chevron.right")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(Color.white.opacity(0.16))
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Color.white.opacity(0.16))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 54)
            .padding(.trailing, 16)
        }
    }
}
