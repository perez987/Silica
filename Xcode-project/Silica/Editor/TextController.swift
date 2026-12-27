import AppKit
import SwiftUI

/// Owns the NSTextView for one buffer. Kept alive per tab so undo history,
/// selection and scroll position survive switching tabs.
final class TextController: NSObject, NSTextViewDelegate {
    /// What goes in the editor card: the scroll view, with the minimap beside it.
    let view: EditorContainerView
    let scrollView: NSScrollView
    let textView: EditorTextView
    weak var buffer: EditorBuffer?
    private var highlighter: SyntaxHighlighter?
    private var lineNumbers: LineNumberRulerView?
    private var minimap: MinimapView!
    /// What's folded in the text.
    private let folding: CodeFolding

    init(text: String, language: SyntaxLanguage?) {
        // Built by hand: `EditorTextView.scrollableTextView()` returned a TextKit 1 view,
        // and the gutter and indent guides draw through TextKit 2.
        scrollView = EditorScrollView()
        textView = EditorTextView(usingTextLayoutManager: true)
        view = EditorContainerView(scrollView: scrollView)
        // A text view made for TextKit 2 has one.
        folding = CodeFolding(contentStorage: textView.textContentStorage!)
        super.init()

        folding.style = Self.foldingStyle(for: language)
        folding.didChange = { [weak self] in self?.foldingDidChange() }

        let contentSize = scrollView.contentSize
        textView.frame = NSRect(origin: .zero, size: contentSize)
        textView.minSize = .zero
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: .greatestFiniteMagnitude
        )
        textView.isVerticallyResizable = true
        scrollView.documentView = textView

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false

        textView.drawsBackground = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.smartInsertDeleteEnabled = false
        let fontSize = EditorSettings.shared.fontSize
        textView.font = Self.font(ofSize: fontSize)
        textView.textColor = .labelColor
        textView.textContainerInset = NSSize(width: 8, height: 12)

        textView.string = text
        textView.language = language
        textView.lineEnding = Self.lineEnding(of: text)
        applyParagraphStyle(for: textView.font!)
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.delegate = self
        textView.folding = folding
        textView.onToggleFold = { [weak self] in self?.toggleFold($0) }

        let ruler = LineNumberRulerView(
            textView: textView,
            scrollView: scrollView,
            editorFontSize: fontSize
        )
        scrollView.verticalRulerView = ruler
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = ruler.showsNumbers || ruler.showsRibbon
        lineNumbers = ruler

        minimap = MinimapView(controller: self)
        view.minimap = minimap
        view.showsMinimap = EditorSettings.shared.showsMinimap

        if let language {
            setHighlighter(for: language)
        } else {
            folding.analyzePlainText()
        }
        applyWrapping()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(fontSizeDidChange),
            name: .editorFontSizeDidChange,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applyWrapping),
            name: .editorWrapDidChange,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(settingsDidChange),
            name: .editorSettingsDidChange,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(syntaxThemeDidChange),
            name: .syntaxThemeDidChange,
            object: nil
        )
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(updateGutterMask),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
    }

    private func setHighlighter(for language: SyntaxLanguage) {
        let highlighter = SyntaxHighlighter(
            textView: textView,
            language: language
        )
        highlighter.didTokenize = { [weak self] text, tokens in
            self?.folding.analyze(text, tokens: tokens)
        }
        self.highlighter = highlighter
        highlighter.highlightNow()
    }

    /// `\r\n` if the file's first line break is one, else `\n` (or `\r` for old Mac files).
    private static func lineEnding(of text: String) -> String {
        let string = text as NSString
        let newline = string.range(of: "\n")
        if newline.location != NSNotFound {
            return newline.location > 0
                && string.character(at: newline.location - 1) == 0x0D
                ? "\r\n" : "\n"
        }
        return string.range(of: "\r").location != NSNotFound ? "\r" : "\n"
    }

    var lineEnding: String { textView.lineEnding }

    /// Switches highlighting and comment markers, e.g. after a rename changes the extension.
    func setLanguage(_ language: SyntaxLanguage?) {
        guard language != textView.language else { return }
        textView.language = language
        folding.style = Self.foldingStyle(for: language)
        if let language {
            setHighlighter(for: language)
        } else {
            highlighter = nil
            folding.analyzePlainText()
            if let storage = textView.textStorage {
                storage.addAttribute(
                    .foregroundColor,
                    value: NSColor.labelColor,
                    range: NSRange(location: 0, length: storage.length)
                )
            }
        }
    }

    // MARK: Folding

    /// A file of no known language folds by its indentation.
    private static func foldingStyle(for language: SyntaxLanguage?)
        -> FoldingStyle?
    {
        guard let language else { return .indentation }
        return language.foldingStyle
    }

    private func toggleFold(_ region: FoldingRegion) {
        let isFolding = !folding.isFolded(region)
        finishFoldAnimation()
        if isFolding { textView.moveSelection(outOf: region.hidden) }
        let before =
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? nil : snapshot(of: region, isExpanded: isFolding)
        folding.toggle(region)
        // Folded from further down: its line is above the view, and all that was in the
        // view may be gone.
        let line = lineNumber(at: region.header)
        if folding.isFolded(region), topVisibleLine() > line {
            scroll(toLine: line)
        }
        if let before {
            animateFold(of: region, from: before, isFolding: isFolding)
        }
    }

    private weak var foldAnimation: FoldAnimation?

    /// How the editor looks now, and how tall the lines `region` hides are when they're shown.
    private func snapshot(of region: FoldingRegion, isExpanded: Bool) -> (
        FoldAnimation.Snapshot, hiddenHeight: CGFloat
    )? {
        guard textView.window != nil,
            let snapshot = FoldAnimation.Snapshot(
                of: textView,
                region: region,
                in: view
            )
        else { return nil }
        return (
            snapshot,
            isExpanded
                ? FoldAnimation.hiddenHeight(of: region, in: textView) : 0
        )
    }

    /// Plays the change from how the editor looked to how it is now.
    private func animateFold(
        of region: FoldingRegion,
        from old: (FoldAnimation.Snapshot, hiddenHeight: CGFloat),
        isFolding: Bool
    ) {
        // The view takes its new height, and any scrolling that comes with it, on its own
        // a moment later: too late for the picture of where things end up.
        textView.sizeToFit()
        textView.textLayoutManager?.textViewportLayoutController
            .layoutViewport()
        guard let new = snapshot(of: region, isExpanded: !isFolding) else {
            return
        }
        let animation = FoldAnimation(
            over: view,
            covering: [textView] + (lineNumbers.map { [$0] } ?? []),
            expanded: isFolding ? old.0 : new.0,
            collapsed: isFolding ? new.0 : old.0,
            hiddenHeight: max(old.hiddenHeight, new.hiddenHeight),
            isFolding: isFolding
        )
        foldAnimation = animation
    }

    /// Cuts the animation short, for anything that changes what's under it.
    private func finishFoldAnimation() {
        foldAnimation?.finish()
    }

    /// Lines were hidden or shown, or what can be folded changed.
    private func foldingDidChange() {
        finishFoldAnimation()
        // One that isn't on screen is laid out when it's shown.
        if textView.window != nil {
            textView.textLayoutManager?.textViewportLayoutController
                .layoutViewport()
        }
        textView.needsDisplay = true
        lineNumbers?.setNeedsRedraw()
        minimap.needsDisplay = true
    }

    /// Finds what can be folded again, with the text as it is.
    private func findFoldingRegions() {
        if let highlighter {
            highlighter.highlightNow()
        } else {
            folding.analyzePlainText()
        }
    }

    /// The lines that aren't folded away.
    var visibleLines: VisibleLines {
        let hidden = folding.hidden.map { fold in
            lineNumber(at: fold.location)..<lineNumber(at: NSMaxRange(fold) - 1)
                + 1
        }
        return VisibleLines(lineCount: lineCount, hidden: hidden)
    }

    // MARK: Wrapping

    /// Wraps lines to the view's width, or lets them run on and scroll sideways.
    @objc private func applyWrapping() {
        // The gutter floats over the scrolling area, so it isn't counted out of contentSize.
        let gutter =
            scrollView.rulersVisible ? (lineNumbers?.ruleThickness ?? 0) : 0
        let width = max(0, scrollView.contentSize.width - gutter)
        if EditorSettings.shared.wrapsLines {
            textView.isHorizontallyResizable = false
            textView.autoresizingMask = [.width]
            textView.textContainer?.widthTracksTextView = true
            textView.frame.size.width = width
            textView.textContainer?.containerSize = NSSize(
                width: width,
                height: .greatestFiniteMagnitude
            )
            // Back to the left edge if the view had scrolled sideways. (The text view's
            // own x = 0, which sits right of the gutter.)
            textView.scroll(NSPoint(x: 0, y: textView.visibleRect.minY))
        } else {
            textView.textContainer?.widthTracksTextView = false
            textView.textContainer?.containerSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: .greatestFiniteMagnitude
            )
            textView.isHorizontallyResizable = true
            textView.autoresizingMask = []
        }
        textView.sizeToFit()
        textView.needsDisplay = true
        lineNumbers?.setNeedsRedraw()
        // Keep the cursor in view; the layout under it just changed.
        if textView.window != nil {
            DispatchQueue.main.async { [textView] in
                textView.scrollRangeToVisible(textView.selectedRange())
            }
        }
    }

    /// The line-number gutter floats over the left edge of the scrolling area, so text
    /// scrolled sideways (wrapping off) would show through it; hide that strip.
    @objc private func updateGutterMask() {
        // Called as the view scrolls.
        finishFoldAnimation()
        let gutter =
            scrollView.rulersVisible ? (lineNumbers?.ruleThickness ?? 0) : 0
        textView.maskOutGutter(
            startingAt: scrollView.contentView.bounds.minX + gutter
        )
    }

    // MARK: Restoring position

    /// A top line to scroll to once the view is on screen (from a restored session).
    private var pendingTopLine: Int?
    /// The top line when the view last left the screen (another tab was shown).
    private var lastTopLine: Int?
    /// A line or a match to go to once the view is on screen.
    private var pendingJump: (() -> Void)?

    /// Puts back a saved cursor and scroll position; the scroll waits until the view
    /// is shown.
    func restorePosition(cursor: Int?, topLine: Int?) {
        if let cursor {
            let length = (textView.string as NSString).length
            textView.setSelectedRange(
                NSRange(location: min(max(cursor, 0), length), length: 0)
            )
        }
        pendingTopLine = topLine
    }

    /// Called when the editor appears in the card.
    func didAppear() {
        if let jump = pendingJump {
            pendingJump = nil
            jump()
            return
        }
        guard let line = pendingTopLine else { return }
        pendingTopLine = nil
        scroll(toLine: line)
    }

    /// Runs `jump`, which goes to a place in the text, once the view is on screen:
    /// it may be about to take over from the preview. Any saved place gives way.
    private func jumpWhenShown(_ jump: @escaping () -> Void) {
        pendingTopLine = nil
        if view.window == nil { pendingJump = jump } else { jump() }
    }

    /// Called just before another tab's editor, or a preview, replaces this one.
    func willDisappear() {
        lastTopLine = topVisibleLine()
    }

    /// The top line to save, whether or not the editor is on screen.
    var savedTopLine: Int {
        if let pendingTopLine { return pendingTopLine }
        if scrollView.window == nil { return lastTopLine ?? 1 }
        return topVisibleLine()
    }

    var cursorLocation: Int {
        textView.selectedRange().location
    }

    // MARK: Navigation

    /// Moves the cursor to the start of the 1-based `line`.
    func goToLine(_ line: Int) {
        guard let lineNumbers else { return }
        jumpWhenShown { [weak self] in
            self?.textView.placeCursor(at: lineNumbers.offset(ofLine: line))
            self?.focus()
        }
    }

    /// Moves the cursor to the 1-based `line` and scrolls it to the top of the editor,
    /// with what it begins under it.
    func goToSection(atLine line: Int) {
        jumpWhenShown { [weak self] in
            guard let self else { return }
            // Opens any fold the line is in.
            textView.placeCursor(at: offset(ofLine: line))
            scroll(toTopPlace: Double(line))
            focus()
        }
    }

    /// Selects `range` (a search match) and scrolls to it.
    func reveal(_ range: NSRange) {
        jumpWhenShown { [weak self] in
            self?.textView.reveal(range)
            self?.focus()
        }
    }

    var lineCount: Int { lineNumbers?.lineCount ?? 1 }

    /// The 1-based line containing the UTF-16 `offset`.
    func lineNumber(at offset: Int) -> Int {
        lineNumbers?.lineNumber(at: offset) ?? 1
    }

    /// Where the 1-based `line` starts.
    func offset(ofLine line: Int) -> Int {
        lineNumbers?.offset(ofLine: line) ?? 0
    }

    // MARK: Scrolling (for the minimap)

    var scrollY: CGFloat { scrollView.contentView.bounds.minY }

    var maxScrollY: CGFloat {
        max(0, textView.frame.height - scrollView.contentView.bounds.height)
    }

    /// 0 at the top, 1 scrolled to the bottom.
    var scrollFraction: CGFloat {
        maxScrollY > 0 ? min(max(scrollY / maxScrollY, 0), 1) : 0
    }

    /// Scrolls vertically, keeping any sideways scroll.
    func setScrollY(_ y: CGFloat) {
        let clipView = scrollView.contentView
        clipView.scroll(
            to: NSPoint(x: clipView.bounds.minX, y: min(max(y, 0), maxScrollY))
        )
        scrollView.reflectScrolledClipView(clipView)
    }

    /// The 1-based lines at least partly on screen.
    func visibleLineRange() -> ClosedRange<Int> {
        guard let layoutManager = textView.textLayoutManager,
            let contentManager = layoutManager.textContentManager
        else { return 1...1 }
        let origin = textView.textContainerOrigin
        let visible = textView.visibleRect
        let documentStart = layoutManager.documentRange.location
        func line(atY y: CGFloat) -> Int? {
            guard
                let fragment = layoutManager.textLayoutFragment(
                    for: CGPoint(x: 0, y: max(0, y - origin.y))
                )
            else { return nil }
            // A layout fragment is one paragraph, so one logical line however it wraps.
            return lineNumber(
                at: contentManager.offset(
                    from: documentStart,
                    to: fragment.rangeInElement.location
                )
            )
        }
        let first = line(atY: visible.minY + 1) ?? 1
        let last = line(atY: visible.maxY - 1) ?? lineCount
        return first...max(first, last)
    }

    /// Scrolls so the 1-based `line` is in the middle of the editor.
    func center(line: Int) {
        guard let layoutManager = textView.textLayoutManager,
            let contentManager = layoutManager.textContentManager,
            let location = contentManager.location(
                layoutManager.documentRange.location,
                offsetBy: folding.visibleOffset(
                    for: offset(ofLine: line)
                )
            ),
            let range = NSTextRange(
                location: layoutManager.documentRange.location,
                end: location
            )
        else { return }
        layoutManager.ensureLayout(for: range)
        guard let fragment = layoutManager.textLayoutFragment(for: location)
        else { return }
        let frame = fragment.layoutFragmentFrame
        let midY =
            frame.minY + textView.textContainerOrigin.y + min(frame.height, 20)
            / 2
        setScrollY(midY - scrollView.contentView.bounds.height / 2)
    }

    // MARK: Scrolling with the preview

    /// How far the editor is scrolled, as a place in the text that the preview beside
    /// it can go to: see `PreviewScrollSync`. `nil` when all of the text fits.
    var syncPosition: Double? {
        guard maxScrollY > 0 else { return nil }
        let height = scrollView.contentView.bounds.height
        let end = Double(PreviewScrollSync.end(lineCount: lineCount))
        // The place that is as far down the view as it is down the text.
        var low = 0.0
        var high = 1.0
        for _ in 0..<16 {
            let middle = (low + high) / 2
            if position(atY: scrollY + height * middle) / end > middle {
                low = middle
            } else {
                high = middle
            }
        }
        return position(atY: scrollY + height * high)
    }

    /// Scrolls to a `syncPosition` the preview has gone to.
    func scroll(toSyncPosition position: Double) {
        scrollUntilSettled { [self] in
            y(atPosition: position) - scrollView.contentView.bounds.height
                * position / Double(PreviewScrollSync.end(lineCount: lineCount))
        }
    }

    /// Scrolls to the height `target` gives. Text that hasn't been laid out has an
    /// estimated height, and so has all that's under it: showing it there moves the
    /// lines, and the view takes its new height only later. So it takes a few tries.
    private func scrollUntilSettled(_ target: () -> CGFloat) {
        for _ in 0..<4 {
            if target() > maxScrollY - 1 { textView.sizeToFit() }
            setScrollY(target())
            if abs(min(max(target(), 0), maxScrollY) - scrollY) < 1 { return }
        }
    }

    /// The place at the top of the view. Unlike the scroll position, it's still the same
    /// text once the lines have wrapped to another width.
    var topPlace: Double {
        // The editor may be on its way to a line, as when it joins the preview.
        pendingTopLine.map(Double.init) ?? position(atY: scrollY)
    }

    func scroll(toTopPlace place: Double) {
        scrollUntilSettled { y(atPosition: place) }
    }

    private var resizeObserver: (any NSObjectProtocol)?

    /// Keeps the text at the top of the view there through the change of size that's
    /// about to come, as the preview takes its place beside the editor or leaves it.
    func holdPlaceThroughResize() {
        guard view.window != nil else { return }
        let place = topPlace
        let clipView = scrollView.contentView
        clipView.postsFrameChangedNotifications = true
        resizeObserver.map(NotificationCenter.default.removeObserver)
        let observer = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: clipView,
            queue: nil
        ) { [weak self] _ in
            // Once the text has been laid out again for the new width.
            DispatchQueue.main.async { self?.scroll(toTopPlace: place) }
        }
        resizeObserver = observer
        // The size comes in several steps, and the lines settle after the last.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            NotificationCenter.default.removeObserver(observer)
            guard let self, resizeObserver === observer else { return }
            resizeObserver = nil
            if view.window != nil { scroll(toTopPlace: place) }
        }
    }

    /// The place at a height in the text view: a line and how far through it.
    private func position(atY y: CGFloat) -> Double {
        let top = textView.textContainerOrigin.y
        if y < top { return Double(max(y, 0) / top) }
        guard let layoutManager = textView.textLayoutManager,
            let contentManager = layoutManager.textContentManager
        else { return 0 }
        let last = lastLineMinY
        if y >= last {
            let rest = textView.frame.height - last
            return Double(lineCount)
                + (rest > 0 ? 2 * Double(min((y - last) / rest, 1)) : 0)
        }
        guard
            let fragment = layoutManager.textLayoutFragment(
                for: CGPoint(x: 0, y: y - top)
            )
        else { return Double(lineCount) }
        // A layout fragment is one paragraph, so one logical line however it wraps.
        let line = lineNumber(
            at: contentManager.offset(
                from: layoutManager.documentRange.location,
                to: fragment.rangeInElement.location
            )
        )
        let frame = fragment.layoutFragmentFrame.offsetBy(dx: 0, dy: top)
        return Double(line)
            + (frame.height > 0
                ? Double(min((y - frame.minY) / frame.height, 1)) : 0)
    }

    /// The reverse, laying out the text down to there.
    private func y(atPosition position: Double) -> CGFloat {
        let top = textView.textContainerOrigin.y
        if position < 1 { return top * max(position, 0) }
        guard let layoutManager = textView.textLayoutManager,
            let contentManager = layoutManager.textContentManager
        else { return 0 }
        let start = layoutManager.documentRange.location
        let line = min(Int(position), lineCount)
        guard
            let location = contentManager.location(
                start,
                offsetBy: folding.visibleOffset(
                    for: offset(ofLine: line)
                )
            ),
            let range = NSTextRange(location: start, end: location)
        else { return 0 }
        layoutManager.ensureLayout(for: range)
        if line == lineCount {
            let last = lastLineMinY
            return last + (textView.frame.height - last)
                * min((position - Double(line)) / 2, 1)
        }
        guard
            let frame = layoutManager.textLayoutFragment(for: location)?
                .layoutFragmentFrame
        else { return 0 }
        return top + frame.minY + frame.height * (position - Double(line))
    }

    /// Where the last line starts. It counts for the margin under it too, up to
    /// `PreviewScrollSync.end(lineCount:)`, as the last block of the preview does.
    private var lastLineMinY: CGFloat {
        guard let layoutManager = textView.textLayoutManager,
            let contentManager = layoutManager.textContentManager
        else { return 0 }
        let offset = folding.visibleOffset(
            for: offset(ofLine: lineCount)
        )
        let location = contentManager.location(
            layoutManager.documentRange.location,
            offsetBy: offset
        )
        // The empty line after a last line break has no fragment of its own.
        let minY =
            location.flatMap { layoutManager.textLayoutFragment(for: $0) }?
            .layoutFragmentFrame.minY
            ?? layoutManager.usageBoundsForTextContainer.maxY
        return minY + textView.textContainerOrigin.y
    }

    private func focus() {
        textView.window?.makeFirstResponder(textView)
    }

    // MARK: Status

    private var isStatusUpdateScheduled = false

    /// Coalesced, so a burst of edits or selection changes updates the status bar once.
    private func scheduleStatusUpdate() {
        guard !isStatusUpdateScheduled else { return }
        isStatusUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.isStatusUpdateScheduled = false
            self?.updateStatus()
        }
    }

    func updateStatus() {
        guard let buffer, let lineNumbers else { return }
        let selection = textView.selectedRange()
        let status = EditorBuffer.CursorStatus(
            line: lineNumbers.lineNumber(at: selection.location),
            column: textView.visualColumn(at: selection.location) + 1,
            selectedLength: selection.length
        )
        if buffer.cursor != status { buffer.cursor = status }
        let indentation = textView.indentation
        if buffer.indentation != indentation {
            buffer.indentation = indentation
        }
    }

    private static func font(ofSize size: CGFloat) -> NSFont {
        EditorSettings.shared.editorFont(ofSize: size)
    }

    /// Line spacing, plus tab stops every `EditorTextView.tabWidth` columns of the
    /// monospaced font, so tabs line up with space indentation and the indent guides.
    private func applyParagraphStyle(for font: NSFont) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineHeightMultiple = 1.15
        paragraph.tabStops = []
        paragraph.defaultTabInterval =
            (" " as NSString).size(withAttributes: [.font: font]).width
            * CGFloat(EditorTextView.tabWidth)
        textView.defaultParagraphStyle = paragraph
        textView.typingAttributes[.paragraphStyle] = paragraph
        if let storage = textView.textStorage {
            // Directly on the storage, so it isn't an undoable edit.
            storage.addAttribute(
                .paragraphStyle,
                value: paragraph,
                range: NSRange(location: 0, length: storage.length)
            )
        }
    }

    /// Restyles the text in place; this doesn't touch undo or mark the file dirty.
    @objc private func fontSizeDidChange() {
        let size = EditorSettings.shared.fontSize
        let font = Self.font(ofSize: size)
        textView.font = font
        textView.typingAttributes[.font] = font
        applyParagraphStyle(for: font)
        lineNumbers?.setEditorFontSize(size)
        textView.needsDisplay = true
    }

    /// Font family, tab width, line numbers or indent guides changed in Settings.
    @objc private func syntaxThemeDidChange() {
        highlighter?.highlightNow()
    }

    @objc private func settingsDidChange() {
        let settings = EditorSettings.shared
        fontSizeDidChange()
        textView.showsIndentGuides = settings.showsIndentGuides
        // A new tab width changes the width of tab indentation.
        textView.redetectIndentation()
        if let lineNumbers,
            lineNumbers.showsNumbers != settings.showsLineNumbers
                || lineNumbers.showsRibbon != settings.showsFoldingRibbon
        {
            lineNumbers.showsNumbers = settings.showsLineNumbers
            lineNumbers.showsRibbon = settings.showsFoldingRibbon
            scrollView.rulersVisible =
                settings.showsLineNumbers || settings.showsFoldingRibbon
            applyWrapping()
        }
        if folding.isEnabled != settings.showsFoldingRibbon {
            folding.isEnabled = settings.showsFoldingRibbon
            // Without the ribbon nothing would show what's folded, or open it.
            if !settings.showsFoldingRibbon { folding.unfoldAll() }
            findFoldingRegions()
        }
        if view.showsMinimap != settings.showsMinimap {
            view.showsMinimap = settings.showsMinimap
            // The text's width changed; rewrap and keep the cursor in view.
            view.layoutSubtreeIfNeeded()
            applyWrapping()
        }
        minimap.needsDisplay = true
        updateGutterMask()
        scheduleStatusUpdate()
    }

    func textDidChange(_ notification: Notification) {
        folding.layOut()
        if let highlighter {
            highlighter.textDidChange()
        } else {
            folding.analyzePlainText(after: .milliseconds(120))
        }
        lineNumbers?.textDidChange()
        finishFoldAnimation()
        if !isReplacingText, buffer?.isDirty == false {
            buffer?.isDirty = true
        }
        buffer?.textDidChange()
        scheduleStatusUpdate()
    }

    private var isReplacingText = false

    /// Swaps in new text (the file as changed on disk) as one undoable edit that
    /// leaves the buffer clean. Only the differing middle is replaced, so the
    /// selection and scroll position stay put when the change is elsewhere.
    func replaceText(with newText: String) {
        let old = textView.string as NSString
        let new = newText as NSString
        let shared = min(old.length, new.length)
        var prefix = 0
        while prefix < shared,
            old.character(at: prefix) == new.character(at: prefix)
        { prefix += 1 }
        // Don't cut a surrogate pair in half.
        if prefix > 0, prefix < shared,
            UTF16.isLeadSurrogate(old.character(at: prefix - 1))
        {
            prefix -= 1
        }
        var suffix = 0
        while suffix < shared - prefix,
            old.character(at: old.length - 1 - suffix)
                == new.character(at: new.length - 1 - suffix)
        { suffix += 1 }
        if suffix > 0, suffix < shared - prefix,
            UTF16.isTrailSurrogate(old.character(at: old.length - suffix))
        {
            suffix -= 1
        }

        let range = NSRange(
            location: prefix,
            length: old.length - prefix - suffix
        )
        let replacement = new.substring(
            with: NSRange(
                location: prefix,
                length: new.length - prefix - suffix
            )
        )
        guard range.length > 0 || !replacement.isEmpty else { return }

        isReplacingText = true
        defer { isReplacingText = false }
        textView.redetectIndentation()
        if textView.shouldChangeText(in: range, replacementString: replacement)
        {
            textView.replaceCharacters(in: range, with: replacement)
            textView.didChangeText()
            textView.undoManager?.setActionName("Revert")
        }
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        folding.reveal(textView.selectedRange())
        lineNumbers?.setNeedsRedraw()
        scheduleStatusUpdate()
    }

    // MARK: Lines (shared with the preview)

    /// The 1-based line shown at the top of the editor.
    func topVisibleLine() -> Int {
        guard let layoutManager = textView.textLayoutManager,
            let contentManager = layoutManager.textContentManager
        else { return 1 }
        // A point into the view, so pixel rounding at a line boundary doesn't pick the
        // line above.
        let y = max(
            0,
            textView.visibleRect.minY - textView.textContainerOrigin.y + 1
        )
        guard
            let fragment = layoutManager.textLayoutFragment(
                for: CGPoint(x: 0, y: y)
            )
        else { return 1 }
        let offset = contentManager.offset(
            from: layoutManager.documentRange.location,
            to: fragment.rangeInElement.location
        )
        let text = textView.string as NSString
        var line = 1
        var index = 0
        while index < min(offset, text.length) {
            let range = text.lineRange(for: NSRange(location: index, length: 0))
            guard NSMaxRange(range) <= offset else { break }
            line += 1
            index = NSMaxRange(range)
        }
        return line
    }

    /// Scrolls so `line` (1-based) is at the top.
    func scroll(toLine line: Int) {
        let text = textView.string as NSString
        var offset = 0
        var current = 1
        while current < line, offset < text.length {
            offset = NSMaxRange(
                text.lineRange(for: NSRange(location: offset, length: 0))
            )
            current += 1
        }
        offset = folding.visibleOffset(for: offset)
        guard let layoutManager = textView.textLayoutManager,
            let contentManager = layoutManager.textContentManager,
            let location = contentManager.location(
                layoutManager.documentRange.location,
                offsetBy: offset
            ),
            let range = NSTextRange(
                location: layoutManager.documentRange.location,
                end: location
            )
        else { return }
        layoutManager.ensureLayout(for: range)
        if let fragment = layoutManager.textLayoutFragment(for: location) {
            // Fragment frames don't include the text container's inset; the view does.
            // Matches `topVisibleLine()`, so saving and restoring doesn't drift.
            textView.scroll(
                NSPoint(
                    x: 0,
                    y: fragment.layoutFragmentFrame.minY
                        + textView.textContainerOrigin.y
                )
            )
        }
    }
}

/// Hosts whichever buffer's scroll view is active.
struct TextViewHost: NSViewRepresentable {
    let controller: TextController
    /// Whether the editor takes the keyboard when it's put in the card.
    var takesFocus = true

    func makeNSView(context: Context) -> HostView {
        HostView()
    }

    func updateNSView(_ nsView: HostView, context: Context) {
        nsView.show(controller, takesFocus: takesFocus)
    }

    final class HostView: NSView {
        private weak var current: TextController?

        func show(_ controller: TextController, takesFocus: Bool) {
            guard current !== controller else { return }
            current?.willDisappear()
            current?.view.removeFromSuperview()
            let editorView = controller.view
            editorView.frame = bounds
            editorView.autoresizingMask = [.width, .height]
            addSubview(editorView)
            // Sized now, so that a line gone to before the next layout pass is scrolled to.
            if window != nil { editorView.layoutSubtreeIfNeeded() }
            current = controller
            DispatchQueue.main.async { [weak self] in
                if takesFocus {
                    self?.window?.makeFirstResponder(controller.textView)
                }
                // Before then an editor that hasn't been shown has no size to scroll in.
                if self?.window != nil { controller.didAppear() }
            }
        }

        /// A preview takes the whole card, and this view with the editor out of it.
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            guard window != nil, newWindow == nil, let current,
                current.view.superview === self
            else { return }
            current.willDisappear()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            // Once the view has been laid out there.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, let current,
                    current.view.superview === self
                else { return }
                current.didAppear()
            }
        }
    }
}

/// The editor's scroll view. The find bar floats over the top of the text and insets
/// it, but AppKit leaves the scroll position alone, so opening the bar at the top of a
/// file would cover the first line. Text within a bar's height of the top moves with
/// the bar instead; further down, the view stays where it is.
final class EditorScrollView: NSScrollView {
    /// Runs `change`, which shows, hides or resizes the find bar.
    private func keepingTopLinesInView(_ change: () -> Void) {
        let oldInset = contentView.contentInsets.top
        let distanceFromTop = contentView.bounds.minY + oldInset
        change()
        let newInset = contentView.contentInsets.top
        guard newInset != oldInset, distanceFromTop < max(oldInset, newInset)
        else { return }
        let y = distanceFromTop - newInset
        guard contentView.bounds.minY != y else { return }
        contentView.scroll(to: NSPoint(x: contentView.bounds.minX, y: y))
        reflectScrolledClipView(contentView)
    }

    override var isFindBarVisible: Bool {
        get { super.isFindBarVisible }
        set { keepingTopLinesInView { super.isFindBarVisible = newValue } }
    }

    /// Showing the replace field makes the bar taller.
    override func findBarViewDidChangeHeight() {
        keepingTopLinesInView { super.findBarViewDidChangeHeight() }
    }
}

/// The scroll view, and the minimap in a strip down its right side when shown.
/// The text wraps short of the minimap rather than running under it.
final class EditorContainerView: NSView {
    let scrollView: NSScrollView

    var minimap: MinimapView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let minimap { addSubview(minimap) }
            needsLayout = true
        }
    }

    var showsMinimap = true {
        didSet { needsLayout = true }
    }

    init(scrollView: NSScrollView) {
        self.scrollView = scrollView
        super.init(frame: .zero)
        addSubview(scrollView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let minimapWidth =
            showsMinimap && minimap != nil ? MinimapView.width : 0
        scrollView.frame = NSRect(
            x: 0,
            y: 0,
            width: max(0, bounds.width - minimapWidth),
            height: bounds.height
        )
        minimap?.isHidden = minimapWidth == 0
        minimap?.frame = NSRect(
            x: bounds.width - minimapWidth,
            y: 0,
            width: minimapWidth,
            height: bounds.height
        )
    }
}
