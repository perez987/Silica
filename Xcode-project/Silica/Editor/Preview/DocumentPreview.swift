import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// The rendered view of one Markdown, CSV, TSV or HTML buffer, kept alive with its tab.
///
/// Markdown and table previews use generated HTML without document scripts. HTML
/// files use WebKit's file access rules and run their own scripts. Silica's own small
/// script (scroll position, updates while typing) has a script world of its own.
final class DocumentPreview: NSObject, WKNavigationDelegate {
    let webView: PreviewWebView

    /// Opens another file in the project (a link to it was clicked).
    var onOpenFile: ((URL) -> Void)?
    /// A character was typed; switch to the source and insert it.
    var onType: ((String) -> Void)?
    /// Keeps the editor beside the preview at the same place, while there is one.
    weak var scrollSync: PreviewScrollSync?

    private let fileURL: URL
    private let format: PreviewFormat
    private let readAccessURL: URL
    private var pendingLine: Int?
    private var renderTask: Task<Void, Never>?
    private var pendingHTML: String?
    private var accessNavigation: WKNavigation?
    private var hasReadAccess = false
    private var pageNavigation: WKNavigation?
    private var isStartingPage = false
    private var pendingScroll: CGPoint?
    private var savedScroll: CGPoint?
    private var isUnloaded = false
    private var pageRequest = 0
    /// The page of a format Silica renders is there, for `update(_:)` to change in place.
    private var isPageLoaded = false
    private var baseURL: URL {
        URL(
            string: Self.scheme + "://local"
                + Self.encodedPath(
                    fileURL.deletingLastPathComponent().path(
                        percentEncoded: false
                    )
                )
        )!
    }

    static let scheme = "silica-preview"

    init(fileURL: URL, format: PreviewFormat, readAccessURL: URL? = nil) {
        self.fileURL = fileURL
        self.format = format
        self.readAccessURL =
            readAccessURL ?? fileURL.deletingLastPathComponent()

        let configuration = WKWebViewConfiguration()
        if format == .html {
            configuration.defaultWebpagePreferences.allowsContentJavaScript =
                true
        } else {
            configuration.defaultWebpagePreferences.allowsContentJavaScript =
                false
            configuration.setURLSchemeHandler(
                LocalFileSchemeHandler(),
                forURLScheme: Self.scheme
            )
            configuration.userContentController.addUserScript(
                WKUserScript(
                    source: Self.script,
                    injectionTime: .atDocumentEnd,
                    forMainFrameOnly: true,
                    in: .defaultClient
                )
            )
        }
        webView = PreviewWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        if format.allowsSideBySide {
            // In Silica's own script world, so that nothing in the document can post to it.
            configuration.userContentController.add(
                ScrollMessageHandler(self),
                contentWorld: .defaultClient,
                name: "silicaScroll"
            )
        }

        guard format != .html else { return }
        webView.underPageBackgroundColor = .clear
        webView.setValue(false, forKey: "drawsBackground")
        webView.onType = { [weak self] characters in self?.onType?(characters) }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(syntaxThemeDidChange),
            name: .syntaxThemeDidChange,
            object: nil
        )
    }

    /// Swaps in the new code colors without reloading, so the scroll position stays.
    @objc private func syntaxThemeDidChange() {
        guard let data = try? JSONEncoder().encode(Self.css),
            let css = String(data: data, encoding: .utf8)
        else { return }
        webView.evaluateJavaScript(
            "{ const style = document.querySelector('head > style'); if (style) style.textContent = \(css); }",
            in: nil,
            in: .defaultClient
        ) { _ in }
    }

    /// Renders the file's `text` and, once loaded, scrolls to the block nearest `line`.
    func show(_ text: String, line: Int) {
        guard format != .html else {
            show(html: text)
            return
        }
        // Off the main actor, as a large file takes a while to turn into HTML. A newer
        // call takes over from one that is still rendering.
        renderTask?.cancel()
        renderTask = Task { [weak self, format] in
            let body = await Task.detached(priority: .userInitiated) {
                format.html(for: text)
            }.value
            guard let self, !Task.isCancelled else { return }
            // Set with the load it belongs to, not before: a page still loading from
            // an earlier call would take it when it finishes.
            self.pendingLine = line
            self.isPageLoaded = false
            self.webView.loadHTMLString(
                Self.page(body: body, isTable: format.isTable),
                baseURL: self.baseURL
            )
        }
    }

    /// Renders the file's `text` again into the page that's showing, which keeps its
    /// place and changes only the blocks that differ: loading the page anew, as
    /// `show(_:line:)` does, would blink with every pause in typing.
    func update(_ text: String) {
        renderTask?.cancel()
        renderTask = Task { [weak self, format] in
            let body = await Task.detached(priority: .userInitiated) {
                format.html(for: text)
            }.value
            guard let self, !Task.isCancelled else { return }
            guard isPageLoaded else {
                // Still loading an older text, or its process is gone.
                show(text, line: pendingLine ?? 1)
                return
            }
            webView.callAsyncJavaScript(
                "silica.update(body, css)",
                arguments: ["body": body, "css": Self.css],
                in: nil,
                in: .defaultClient
            ) { [weak self] _ in self?.scrollSync?.previewDidChange() }
        }
    }

    /// Scrolls to where the editor beside the preview is, a file of `lineCount` lines.
    func scroll(
        toSyncPosition position: Double,
        lineCount: Int,
        completion: @escaping () -> Void
    ) {
        webView.evaluateJavaScript(
            "silica.sync(\(position), \(PreviewScrollSync.end(lineCount: lineCount)))",
            in: nil,
            in: .defaultClient
        ) { _ in completion() }
    }

    /// Scrolls to the block nearest `line`, and the editor beside the preview with it.
    func scroll(toLine line: Int) {
        guard isPageLoaded else {
            pendingLine = line
            return
        }
        webView.evaluateJavaScript(
            "silica.goToLine(\(line))",
            in: nil,
            in: .defaultClient
        ) { _ in }
    }

    /// Hands the page's scroll messages on. The web view keeps its message handlers
    /// alive, and the preview keeps the web view: this breaks the circle.
    private final class ScrollMessageHandler: NSObject, WKScriptMessageHandler {
        private weak var preview: DocumentPreview?

        init(_ preview: DocumentPreview) {
            self.preview = preview
        }

        func userContentController(
            _ controller: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            guard let position = message.body as? Double else { return }
            preview?.scrollSync?.previewDidScroll(to: position)
        }
    }

    private func show(html: String) {
        isUnloaded = false
        pageRequest += 1
        let request = pageRequest
        scrollPosition { [weak self] position in
            guard let self, !isUnloaded, pageRequest == request else { return }
            pendingScroll = pendingScroll ?? savedScroll ?? position
            savedScroll = nil
            load(html: html)
        }
    }

    /// Stop the page while source is showing, preserving its scroll position.
    func unloadPage() {
        guard format == .html, !isUnloaded else { return }
        isUnloaded = true
        pageRequest += 1
        let request = pageRequest
        scrollPosition { [weak self] position in
            guard let self, isUnloaded, pageRequest == request else { return }
            savedScroll = pendingScroll ?? savedScroll ?? position
            pendingScroll = nil
            load(html: "")
        }
    }

    private func scrollPosition(_ completion: @escaping (CGPoint?) -> Void) {
        webView.evaluateJavaScript(
            "[window.scrollX, window.scrollY]",
            in: nil,
            in: .defaultClient
        ) { result in
            let offset = (try? result.get()) as? [Double]
            completion(
                offset.flatMap {
                    $0.count == 2 ? CGPoint(x: $0[0], y: $0[1]) : nil
                }
            )
        }
    }

    private func load(html: String) {
        if pendingHTML != nil {
            pendingHTML = html
        } else if hasReadAccess {
            loadPage(html)
        } else {
            hasReadAccess = true
            pendingHTML = html
            accessNavigation = webView.loadFileURL(
                fileURL,
                allowingReadAccessTo: readAccessURL
            )
        }
    }

    private func loadPage(_ html: String) {
        isStartingPage = true
        pageNavigation = webView.loadHTMLString(html, baseURL: fileURL)
    }

    private func showPendingHTML() {
        guard let html = pendingHTML else { return }
        pendingHTML = nil
        accessNavigation = nil
        loadPage(html)
    }

    private func accessDidFail(_ navigation: WKNavigation?) {
        guard let navigation, navigation === accessNavigation else { return }
        hasReadAccess = false
        showPendingHTML()
    }

    /// The 1-based source line of the first block visible at the top.
    func topVisibleLine(_ completion: @escaping (Int) -> Void) {
        webView.evaluateJavaScript(
            "silica.topLine()",
            in: nil,
            in: .defaultClient
        ) { result in
            completion((try? result.get()) as? Int ?? 1)
        }
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if format == .html {
            if let navigation, navigation === pageNavigation,
                let scroll = pendingScroll
            {
                pendingScroll = nil
                webView.evaluateJavaScript(
                    "window.scrollTo(\(scroll.x), \(scroll.y))",
                    in: nil,
                    in: .defaultClient
                ) { _ in }
            }
            return
        }
        isPageLoaded = true
        guard let line = pendingLine else { return }
        pendingLine = nil
        webView.evaluateJavaScript(
            "silica.scrollToLine(\(line))",
            in: nil,
            in: .defaultClient
        ) { [weak self] _ in
            self?.scrollSync?.previewDidChange()
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard let navigation else { return }
        if navigation === accessNavigation {
            showPendingHTML()
        } else if navigation === pageNavigation {
            isStartingPage = false
        }
    }

    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: any Error
    ) {
        if navigation === pageNavigation { isStartingPage = false }
        accessDidFail(navigation)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: any Error
    ) {
        if navigation === pageNavigation { isStartingPage = false }
        accessDidFail(navigation)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler:
            @escaping @MainActor (
                WKNavigationActionPolicy, WKWebpagePreferences
            ) -> Void
    ) {
        // Only the page itself loads in place (and subframes, e.g. an embedded video);
        // every other navigation is a link and is handled here instead.
        guard let url = navigationAction.request.url,
            navigationAction.targetFrame?.isMainFrame != false,
            url.absoluteString != baseURL.absoluteString, url.scheme != "about",
            !loadsInPlace(url, navigationAction.navigationType)
        else {
            if pendingHTML != nil {
                preferences.allowsContentJavaScript = false
            }
            decisionHandler(.allow, preferences)
            return
        }
        decisionHandler(.cancel, preferences)

        if format == .html {
            guard navigationAction.navigationType == .linkActivated else {
                return
            }
            if url.isFileURL {
                let target = URL(filePath: url.path(percentEncoded: false))
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(
                    atPath: target.path(percentEncoded: false),
                    isDirectory: &isDirectory
                ), !isDirectory.boolValue {
                    onOpenFile?(target)
                }
            } else if ["http", "https", "mailto"].contains(
                url.scheme?.lowercased()
            ) {
                NSWorkspace.shared.open(url)
            }
            return
        }

        if url.scheme == Self.scheme {
            let path = url.path(percentEncoded: false)
            if let fragment = url.fragment,
                path == baseURL.path(percentEncoded: false)
                    || path == fileURL.path(percentEncoded: false)
            {
                // An #anchor in this document.
                let id = fragment.replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "'", with: "\\'")
                webView.evaluateJavaScript(
                    "document.getElementById('\(id)')?.scrollIntoView()",
                    in: nil,
                    in: .defaultClient
                ) { _ in }
                return
            }
            let target = URL(filePath: path)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(
                atPath: target.path(percentEncoded: false),
                isDirectory: &isDirectory
            ), !isDirectory.boolValue {
                onOpenFile?(target)
            }
        } else if ["http", "https", "mailto"].contains(url.scheme?.lowercased())
        {
            NSWorkspace.shared.open(url)
        }
    }

    private func loadsInPlace(_ url: URL, _ type: WKNavigationType) -> Bool {
        guard format == .html, url.isFileURL, url.query == nil,
            url.standardizedFileURL.path(percentEncoded: false)
                == fileURL.standardizedFileURL.path(percentEncoded: false)
        else { return false }
        if url.fragment != nil { return true }
        return type == .other && (pendingHTML != nil || isStartingPage)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        hasReadAccess = false
        isPageLoaded = false
        pendingHTML = nil
        accessNavigation = nil
        isStartingPage = false
    }

    // MARK: Page

    private static func encodedPath(_ path: String) -> String {
        let directory = path.hasSuffix("/") ? path : path + "/"
        return directory.addingPercentEncoding(
            withAllowedCharacters: .urlPathAllowed
        ) ?? directory
    }

    private static func page(body: String, isTable: Bool) -> String {
        """
        <!doctype html>
        <html><head><meta charset="utf-8"><style>\(css)</style></head>
        <body\(isTable ? " class=\"csv\"" : "")><article>\(body)</article></body></html>
        """
    }

    private static func hex(_ value: UInt32) -> String {
        String(format: "#%06X", value)
    }

    private static var tokenCSS: (light: String, dark: String) {
        var light = ""
        var dark = ""
        let theme = EditorSettings.shared.syntaxTheme
        for kind in TokenKind.allCases {
            let pair = theme.hexPair(for: kind)
            light += ".tok-\(kind) { color: \(hex(pair.light)); }\n"
            dark += ".tok-\(kind) { color: \(hex(pair.dark)); }\n"
        }
        return (light, dark)
    }

    private static var css: String {
        let size = Int(EditorSettings.shared.fontSize) + 1
        // Code in the editor's font, when one is chosen in Settings.
        let codeFont =
            EditorSettings.shared.fontFamily.map {
                "\"\($0.replacingOccurrences(of: "\"", with: ""))\", "
            } ?? ""
        let link = EditorSettings.shared.syntaxTheme.linkPair
        let tokens = tokenCSS
        return """
            :root { color-scheme: light dark; }
            html, body { background: transparent; margin: 0; }
            body {
              font: \(size)px/1.6 -apple-system, BlinkMacSystemFont, sans-serif;
              color: rgba(0, 0, 0, 0.86);
              -webkit-font-smoothing: antialiased;
            }
            article { padding: 24px 32px 48px; }
            h1, h2, h3, h4, h5, h6 { line-height: 1.25; margin: 1.4em 0 0.6em; font-weight: 650; }
            h1 { font-size: 1.9em; } h2 { font-size: 1.45em; } h3 { font-size: 1.2em; }
            h1, h2 { padding-bottom: 0.3em; border-bottom: 1px solid rgba(128, 128, 128, 0.25); }
            article > :first-child { margin-top: 0; }
            p, ul, ol, blockquote, pre, table { margin: 0 0 1em; }
            a { color: \(hex(link.light)); text-decoration: none; }
            a:hover { text-decoration: underline; }
            code, pre { font-family: \(codeFont)ui-monospace, "SF Mono", Menlo, monospace; font-size: 0.88em; }
            :not(pre) > code { padding: 0.15em 0.35em; border-radius: 4px; background: rgba(128, 128, 128, 0.14); }
            pre { padding: 12px 14px; border-radius: 8px; background: rgba(128, 128, 128, 0.10); overflow-x: auto; line-height: 1.45; }
            blockquote { margin-left: 0; padding: 0 1em; border-left: 3px solid rgba(128, 128, 128, 0.35); color: rgba(0, 0, 0, 0.6); }
            ul, ol { padding-left: 1.6em; }
            li > p { margin: 0 0 0.4em; }
            li.task { list-style: none; margin-left: -1.3em; }
            li.task input { margin: 0 0.45em 0 0; vertical-align: -1px; }
            li.task > p:first-of-type { display: inline; }
            /* Leave a little room above whatever block the preview scrolls to. */
            [data-line] { scroll-margin-top: 20px; }
            /* No scroll bar, like the rest of Silica. */
            ::-webkit-scrollbar { display: none; }
            hr { border: none; border-top: 1px solid rgba(128, 128, 128, 0.3); margin: 1.6em 0; }
            table { border-collapse: collapse; display: block; overflow-x: auto; }
            th, td { border: 1px solid rgba(128, 128, 128, 0.3); padding: 6px 12px; }
            th { font-weight: 600; background: rgba(128, 128, 128, 0.08); }
            img { max-width: 100%; }
            /* CSV: a table as wide as its columns. The page scrolls both ways, under a
               header row that stays at the top. Borders are drawn per cell, as collapsed
               ones don't move with a sticky row. */
            .csv article { width: max-content; padding: 16px 20px 40px; }
            .csv table { display: table; overflow: visible; border-collapse: separate; border-spacing: 0; font-size: 0.92em; line-height: 1.45; }
            .csv th, .csv td { border-width: 0 1px 1px 0; padding: 5px 12px; vertical-align: top; }
            .csv th > div, .csv td > div { max-width: 32em; overflow: hidden; text-overflow: ellipsis; white-space: pre; }
            .csv tr > :first-child { border-left-width: 1px; }
            .csv th { position: sticky; top: 0; border-top-width: 1px; text-align: left; background: rgba(244, 244, 245, 0.94); -webkit-backdrop-filter: blur(12px); backdrop-filter: blur(12px); }
            .csv .num { text-align: right; font-variant-numeric: tabular-nums; }
            .note { color: rgba(0, 0, 0, 0.5); font-size: 0.92em; }
            ::selection { background: rgba(64, 120, 242, 0.25); }
            \(tokens.light)
            @media (prefers-color-scheme: dark) {
              body { color: rgba(255, 255, 255, 0.88); }
              a { color: \(hex(link.dark)); }
              blockquote { color: rgba(255, 255, 255, 0.6); }
              .csv th { background: rgba(44, 44, 46, 0.94); }
              .note { color: rgba(255, 255, 255, 0.5); }
              \(tokens.dark)
            }
            """
    }

    /// Runs in Silica's own script world, not the document's.
    private static let script = """
        window.silica = {
          blocks() { return Array.from(document.querySelectorAll('[data-line]')); },
          // A CSV table's header row stays at the top, over the rows scrolled under it.
          headerHeight() {
            const header = document.querySelector('.csv thead');
            return header ? header.getBoundingClientRect().height : 0;
          },
          scrollToLine(line) {
            let target = null;
            const blocks = this.blocks();
            for (const el of blocks) { if (+el.dataset.line <= line) target = el; else break; }
            const header = this.headerHeight();
            if (!target || target === blocks[0]) window.scrollTo(0, 0);
            else if (header) window.scrollTo(window.scrollX, window.scrollY + target.getBoundingClientRect().top - header);
            else target.scrollIntoView({ block: 'start' });
            this.settle();
          },
          topLine() {
            // At the top, the source starts from its first line too, not the first block's.
            if (window.scrollY < 1) return 1;
            const top = this.headerHeight() + 1;
            for (const el of this.blocks()) { if (el.getBoundingClientRect().bottom > top) return +el.dataset.line; }
            return 1;
          },

          // Scrolling with the editor beside the preview; see PreviewScrollSync.

          // The place at the end of the text: PreviewScrollSync.end(lineCount:).
          end: 1,
          // Where Silica last scrolled the page to, to tell that from the user's scrolling.
          settled: 0,
          // What's at the top, which stays there when the page is resized and wraps anew.
          topPlace: 0,
          settle() {
            this.settled = window.scrollY;
            this.topPlace = this.placeAt(window.scrollY);
          },
          didResize() {
            window.scrollTo(window.scrollX, this.heightOf(this.topPlace));
            this.settled = window.scrollY;
          },
          height() { return document.documentElement.scrollHeight; },
          // The blocks on either side of a place, as [source line, distance from the top]:
          // from the last block for which `isBefore`, to the first one on a later line.
          span(isBefore) {
            const blocks = this.blocks();
            const at = el => [+el.dataset.line, el.getBoundingClientRect().top + window.scrollY];
            let low = 0, high = blocks.length;
            while (low < high) {
              const middle = (low + high) >> 1;
              if (isBefore(...at(blocks[middle]))) low = middle + 1; else high = middle;
            }
            const start = low > 0 ? at(blocks[low - 1]) : [0, 0];
            while (low < blocks.length && +blocks[low].dataset.line <= start[0]) low++;
            return [start, low < blocks.length ? at(blocks[low]) : [Math.max(this.end, start[0] + 1), this.height()]];
          },
          placeAt(y) {
            const [[line, top], [nextLine, nextTop]] = this.span((_, top) => top <= y);
            return line + (nextTop > top ? Math.min((y - top) / (nextTop - top), 1) : 0) * (nextLine - line);
          },
          heightOf(place) {
            const [[line, top], [nextLine, nextTop]] = this.span(line => line <= place);
            return top + Math.min((place - line) / (nextLine - line), 1) * (nextTop - top);
          },
          sync(place, end) {
            this.end = end;
            const y = this.heightOf(place) - window.innerHeight * place / end;
            // Not for a rounding error, when it's the editor that has followed the page.
            if (Math.abs(y - window.scrollY) > 1.5) window.scrollTo(window.scrollX, y);
            this.settle();
          },
          place() {
            // The one as far down the window as it is down the text.
            let low = 0, high = 1;
            for (let i = 0; i < 16; i++) {
              const middle = (low + high) / 2;
              if (this.placeAt(window.scrollY + window.innerHeight * middle) / this.end > middle) low = middle; else high = middle;
            }
            return this.placeAt(window.scrollY + window.innerHeight * high);
          },
          didScroll() {
            if (Math.abs(window.scrollY - this.settled) < 2) return;
            this.settle();
            this.report();
          },
          report() { window.webkit.messageHandlers.silicaScroll?.postMessage(this.place()); },
          goToLine(line) {
            this.scrollToLine(line);
            this.report();
          },

          // Puts in the blocks that differ, and leaves the ones before and after them.
          update(body, css) {
            const style = document.querySelector('head > style');
            if (style.textContent !== css) style.textContent = css;
            const article = document.querySelector('article');
            const template = document.createElement('template');
            template.innerHTML = body;
            const old = Array.from(article.childNodes), fresh = Array.from(template.content.childNodes);
            const lined = node => node.nodeType === Node.ELEMENT_NODE
              ? [node, ...node.querySelectorAll('[data-line]')].filter(el => el.dataset.line) : [];
            // The same but for its place in the source, which the old one takes on.
            const matches = (a, b) => {
              const from = lined(b), to = lined(a);
              if (from.length !== to.length) return false;
              const lines = to.map(el => el.dataset.line);
              to.forEach((el, i) => { el.dataset.line = from[i].dataset.line; });
              if (a.isEqualNode(b)) return true;
              to.forEach((el, i) => { el.dataset.line = lines[i]; });
              return false;
            };
            let start = 0, end = 0;
            const shared = Math.min(old.length, fresh.length);
            while (start < shared && matches(old[start], fresh[start])) start++;
            while (end < shared - start && matches(old[old.length - 1 - end], fresh[fresh.length - 1 - end])) end++;
            const next = old[old.length - end] ?? null;
            for (const node of old.slice(start, old.length - end)) node.remove();
            for (const node of fresh.slice(start, fresh.length - end)) article.insertBefore(node, next);
            this.settle();
          }
        };
        window.addEventListener('scroll', () => silica.didScroll(), { passive: true });
        window.addEventListener('resize', () => silica.didResize());
        """
}

/// The preview's web view: printable keys hand control back to the editor.
final class PreviewWebView: WKWebView {
    var onType: ((String) -> Void)?

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control])
        if let onType, modifiers.isEmpty, let characters = event.characters,
            !characters.isEmpty,
            characters.unicodeScalars.allSatisfy({
                !CharacterSet.whitespacesAndNewlines.contains($0)
                    && !CharacterSet.controlCharacters.contains($0)
                    && $0.value < 0xF700
            })
        {
            onType(characters)
            return
        }
        // Space, arrows and page keys keep scrolling the preview.
        super.keyDown(with: event)
    }
}

/// Serves local files (images next to the document) to the preview.
private final class LocalFileSchemeHandler: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask)
    {
        guard let url = urlSchemeTask.request.url,
            let data = try? Data(
                contentsOf: URL(filePath: url.path(percentEncoded: false))
            )
        else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let mimeType =
            UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
            ?? "application/octet-stream"
        urlSchemeTask.didReceive(
            URLResponse(
                url: url,
                mimeType: mimeType,
                expectedContentLength: data.count,
                textEncodingName: nil
            )
        )
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask)
    {}
}

/// Hosts a buffer's preview web view in the editor card.
struct PreviewHost: NSViewRepresentable {
    let preview: DocumentPreview
    /// Whether the preview takes the keyboard when it's put in the card.
    var takesFocus = true
    /// Whether this is still the host to show the preview, which another one may have.
    var isCurrent: () -> Bool = { true }

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        attach(to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        if preview.webView.superview !== container, isCurrent() {
            container.subviews.forEach { $0.removeFromSuperview() }
            attach(to: container)
        }
    }

    private func attach(to container: NSView) {
        let webView = preview.webView
        webView.removeFromSuperview()
        webView.frame = container.bounds
        webView.autoresizingMask = [.width, .height]
        container.addSubview(webView)
        guard takesFocus else { return }
        DispatchQueue.main.async {
            webView.window?.makeFirstResponder(webView)
        }
    }
}
