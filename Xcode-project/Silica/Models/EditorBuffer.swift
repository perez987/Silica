import AppKit
import CryptoKit
import Foundation
import ImageIO
import Observation
import PDFKit
import UniformTypeIdentifiers

/// One open file. Text files own a live `TextController` so each tab keeps
/// its own undo history, selection and scroll position.
@Observable
final class EditorBuffer: Identifiable {
    enum Content {
        case text(TextController)
        case image(ImageFile)
        case pdf(PDFFile)
        case binary
        case tooLarge(Int64)
        case unreadable(String)
    }

    private(set) var url: URL
    let content: Content
    /// A new file (⌘N) that hasn't been saved anywhere yet; `url` is a placeholder.
    let isUntitled: Bool
    private(set) var encoding: String.Encoding
    /// The file begins with UTF-8's byte order mark, which the text is saved with again.
    @ObservationIgnored private var hasByteOrderMark = false

    var isDirty = false {
        didSet { if isDirty, !oldValue { onEdit?() } }
    }
    /// Called when a file without unsaved edits gets some.
    @ObservationIgnored var onEdit: (() -> Void)?
    /// The file was deleted or moved away after it was opened. The tab keeps its
    /// text; saving writes the file again.
    private(set) var isMissingOnDisk = false
    /// The file on disk as Silica last read or wrote it, to tell when another app
    /// changes it.
    @ObservationIgnored private var diskSnapshot: DiskSnapshot? {
        didSet { diskRevision &+= 1 }
    }
    /// Goes up whenever the file on disk is read or written again, for what is
    /// worked out from the file there and has to be worked out again.
    private(set) var diskRevision = 0
    /// Goes up with every edit to the text, for what is worked out from the text
    /// and shouldn't be worked out again when only the cursor has moved.
    private(set) var textRevision = 0
    /// The outline's items whose insides are hidden, by their `id`.
    var collapsedOutlineItems: Set<String> = []

    /// Where the cursor is, for the status bar.
    struct CursorStatus: Equatable {
        var line = 1
        var column = 1
        var selectedLength = 0
    }

    var cursor = CursorStatus()
    var indentation = EditorTextView.Indentation(usesTabs: false, width: 4)

    /// Markdown, CSV, TSV and HTML files can switch between source and preview;
    /// `nil` for every other kind of file.
    private(set) var previewFormat: PreviewFormat?
    /// What a file with a preview shows: its text, the preview, or the two together.
    enum ViewMode: String {
        case source, preview, sideBySide
    }

    private(set) var viewMode = ViewMode.source
    /// The preview is in view, alone or with the text.
    var isShowingPreview: Bool { viewMode != .source }
    /// The file hasn't been shown yet; when it is, it's in the view last chosen
    /// for its format.
    @ObservationIgnored var awaitsPreferredView = false
    /// Created the first time the preview is shown, then kept with the tab.
    @ObservationIgnored private(set) var preview: DocumentPreview?
    /// Opens a project file a preview link points to.
    @ObservationIgnored var openFile: ((URL) -> Void)?
    @ObservationIgnored var projectURL: URL?

    var id: URL { url }
    var name: String { url.lastPathComponent }

    var textController: TextController? {
        if case .text(let controller) = content { controller } else { nil }
    }

    /// A decoded image shown read-only in the editor card.
    struct ImageFile {
        let image: NSImage
        let pixelSize: CGSize
        let byteCount: Int64
        /// e.g. "PNG", "JPEG", "WebP".
        let format: String
    }

    /// A PDF shown read-only in the editor card. The tab owns the view, so it keeps
    /// its place and zoom while other tabs are shown.
    @Observable
    final class PDFFile {
        let view: PDFView
        let byteCount: Int64
        /// A password-protected PDF has no pages to show until it's unlocked.
        private(set) var isLocked: Bool
        private(set) var pageCount: Int
        private let document: PDFDocument

        init(document: PDFDocument, byteCount: Int64) {
            self.document = document
            self.byteCount = byteCount
            isLocked = document.isLocked
            pageCount = document.pageCount
            view = PDFView()
            view.displayMode = .singlePageContinuous
            // Fits the page width to the card until the reader zooms.
            view.autoScales = true
            // The pages lie on the card's glass, like images do.
            view.backgroundColor = .clear
            // The view gets a locked document only once it's unlocked, so what a
            // protected PDF shows is Silica's own prompt and never an empty card.
            if !document.isLocked { view.document = document }
        }

        /// Returns whether the password was right; the pages show once it is.
        func unlock(with password: String) -> Bool {
            guard document.unlock(withPassword: password) else { return false }
            view.document = document
            pageCount = document.pageCount
            isLocked = false
            return true
        }
    }

    private static let maxFileSize: Int64 = 20 * 1024 * 1024
    /// For images and PDFs, which are shown rather than loaded into the editor.
    private static let maxPreviewSize: Int64 = 200 * 1024 * 1024

    /// An empty, untitled file, e.g. "Untitled-1".
    init(untitledName name: String) {
        url = URL.untitled(name)
        isUntitled = true
        encoding = .utf8
        let controller = TextController(text: "", language: nil)
        content = .text(controller)
        controller.buffer = self
        controller.updateStatus()
    }

    /// Whether closing it should ask to save: edited files, and untitled ones with
    /// any text (an empty untitled tab just closes).
    var needsSaving: Bool {
        if isUntitled {
            return textController?.textView.string.isEmpty == false
        }
        return isDirty
    }

    init(url: URL) {
        self.url = url
        isUntitled = false
        previewFormat = PreviewFormat(url: url)

        // From the file system, not URL's resource cache, which can be stale when a
        // changed file is opened again.
        let attributes = Self.attributes(of: url)
        let size = Int64(attributes?.size ?? 0)

        let isImage = Self.isImage(url)
        if isImage || Self.isPDF(url) {
            encoding = .utf8
            diskSnapshot = attributes.map {
                DiskSnapshot(attributes: $0, digest: nil)
            }
            if size > Self.maxPreviewSize {
                content = .tooLarge(size)
            } else if isImage {
                content =
                    Self.loadImage(url, byteCount: size).map(Content.image)
                    ?? .unreadable(
                        String(
                            localized:
                                "“\(url.lastPathComponent)” couldn’t be decoded as an image."
                        )
                    )
            } else {
                content =
                    Self.loadPDF(url, byteCount: size).map(Content.pdf)
                    ?? .unreadable(
                        String(
                            localized:
                                "“\(url.lastPathComponent)” couldn’t be read as a PDF."
                        )
                    )
            }
            return
        }

        if size > Self.maxFileSize {
            content = .tooLarge(size)
            encoding = .utf8
            diskSnapshot = attributes.map {
                DiskSnapshot(attributes: $0, digest: nil)
            }
            return
        }

        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            content = .unreadable(error.localizedDescription)
            encoding = .utf8
            return
        }
        diskSnapshot = attributes.map {
            DiskSnapshot(attributes: $0, digest: Self.digest(of: data))
        }

        guard !TextFile.looksBinary(data),
            let (text, encoding) = TextFile.decode(data)
        else {
            content = .binary
            encoding = .utf8
            return
        }

        self.encoding = encoding
        hasByteOrderMark = TextFile.hasByteOrderMark(data)
        let controller = TextController(
            text: text,
            language: SyntaxLanguage(url: url)
        )
        content = .text(controller)
        controller.buffer = self
        controller.updateStatus()
    }

    /// The text has a complete set of git's conflict markers.
    var hasConflictMarkers: Bool {
        guard let text = textController?.textView.string,
            let start = text.range(of: "<<<<<<< ", options: .anchored)
                ?? text.range(of: "\n<<<<<<< "),
            let middle = text.range(
                of: "\n=======",
                range: start.upperBound..<text.endIndex
            )
        else { return false }
        return text.range(
            of: "\n>>>>>>> ",
            range: middle.upperBound..<text.endIndex
        ) != nil
    }

    // MARK: Status

    var language: SyntaxLanguage? { SyntaxLanguage(url: url) }

    /// e.g. "UTF-8", for the status bar.
    var encodingName: String {
        switch encoding {
        case .utf8: "UTF-8"
        case .utf16, .utf16BigEndian, .utf16LittleEndian: "UTF-16"
        case .ascii: "ASCII"
        case .isoLatin1: "ISO Latin 1"
        case .windowsCP1252: "Windows 1252"
        case .macOSRoman: "Mac Roman"
        case .shiftJIS: "Shift JIS"
        default: String.localizedName(of: encoding)
        }
    }

    /// "LF", "CRLF" or "CR".
    var lineEndingName: String {
        switch textController?.lineEnding {
        case "\r\n": "CRLF"
        case "\r": "CR"
        default: "LF"
        }
    }

    // MARK: Renaming

    /// Follows a rename or move made in Silica: same text, edits and undo history,
    /// new location (and language, if the extension changed).
    func move(to newURL: URL) {
        url = newURL
        let newFormat = PreviewFormat(url: newURL)
        previewFormat = newFormat
        // The preview resolves images relative to the old place, and renders the old
        // format; make a new one when needed.
        if newFormat == nil
            || viewMode == .sideBySide && newFormat?.allowsSideBySide != true
        {
            viewMode = .source
        }
        preview = nil
        if isShowingPreview, let newFormat, let controller = textController {
            let preview = makePreview(for: controller, format: newFormat)
            self.preview = preview
            preview.show(
                controller.textView.string,
                line: controller.topVisibleLine()
            )
        }
        textController?.setLanguage(SyntaxLanguage(url: newURL))
    }

    /// Writes the text to another file (Save As), leaving this buffer as it is.
    func write(to destination: URL) throws {
        guard let controller = textController else { return }
        let data = try encodedText(of: controller, for: destination)
        try data.write(
            to: destination.resolvingSymlinksInPath(),
            options: .atomic
        )
    }

    /// The text as the bytes to write to `destination`, which an error names.
    private func encodedText(
        of controller: TextController,
        for destination: URL
    ) throws -> Data {
        guard
            let data = TextFile.encode(
                controller.textView.string,
                as: encoding,
                withByteOrderMark: hasByteOrderMark
            )
        else {
            throw CocoaError(
                .fileWriteInapplicableStringEncoding,
                userInfo: [NSURLErrorKey: destination]
            )
        }
        return data
    }

    // MARK: Preview

    /// Switches between source, preview and both, keeping roughly the same place in the
    /// document. Without `keepingPlace` the editor comes back where it was: it's
    /// about to go somewhere else.
    func setViewMode(_ mode: ViewMode, keepingPlace: Bool = true) {
        guard let format = previewFormat, let controller = textController,
            mode != viewMode,
            mode != .sideBySide || format.allowsSideBySide
        else { return }
        // The editor gives the preview room or gets it back.
        if viewMode != .preview, mode != .preview {
            controller.holdPlaceThroughResize()
        }
        switch (viewMode, mode) {
        case (.source, _):
            let preview =
                self.preview ?? makePreview(for: controller, format: format)
            self.preview = preview
            // The saved line: a file can open in its preview, its editor not shown yet.
            preview.show(
                controller.textView.string,
                line: controller.savedTopLine
            )
            viewMode = mode
        case (.sideBySide, _):
            // Both are at the same place already.
            viewMode = mode
        case (.preview, _) where format == .html:
            viewMode = mode
            preview?.unloadPage()
        case (.preview, _) where !keepingPlace:
            viewMode = mode
        case (.preview, _):
            preview?.topVisibleLine { [weak self] line in
                // Gone to once the editor is back in the card, in place of any line
                // it still had to go to.
                controller.restorePosition(cursor: nil, topLine: line)
                self?.viewMode = mode
            }
        }
    }

    /// The text was edited.
    func textDidChange() {
        textRevision &+= 1
        // Only beside the text is the preview in view while typing.
        guard viewMode == .sideBySide else { return }
        previewRefresh?.cancel()
        previewRefresh = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self, viewMode == .sideBySide,
                let controller = textController
            else { return }
            preview?.update(controller.textView.string)
        }
    }

    @ObservationIgnored private var previewRefresh: Task<Void, Never>?

    private func makePreview(
        for controller: TextController,
        format: PreviewFormat
    ) -> DocumentPreview {
        let readAccessURL = projectURL.flatMap { project in
            url.standardizedFileURL.pathComponents.dropLast().starts(
                with: project.standardizedFileURL.pathComponents
            ) ? project : nil
        }
        let preview = DocumentPreview(
            fileURL: url,
            format: format,
            readAccessURL: readAccessURL
        )
        preview.onOpenFile = { [weak self] url in self?.openFile?(url) }
        preview.onType = { [weak self] characters in
            guard let self else { return }
            if self.viewMode == .sideBySide {
                // The editor is there already, and only needs the keyboard.
                let textView = controller.textView
                textView.window?.makeFirstResponder(textView)
                textView.insertText(
                    characters,
                    replacementRange: textView.selectedRange()
                )
                return
            }
            self.viewMode = .source
            // Once the editor is back in the card, type the character there.
            DispatchQueue.main.async {
                controller.textView.insertText(
                    characters,
                    replacementRange: controller.textView.selectedRange()
                )
            }
        }
        return preview
    }

    // MARK: Replace in Project

    /// Replaces everything `request` finds in the text, as one undoable edit that is
    /// left unsaved. Returns where the matches were.
    func replaceAll(_ request: ProjectReplace.Request) -> [NSRange] {
        guard let textView = textController?.textView else { return [] }
        let ranges = request.ranges(in: textView.string as NSString)
        textView.applyEdits(
            in: ranges,
            with: request.replacement,
            actionName: String(localized: "Replace All")
        )
        return ranges
    }

    /// Replaces the match at `range`, if it's still there: the text may have been
    /// edited since it was searched.
    func replaceMatch(at range: NSRange, _ request: ProjectReplace.Request)
        -> Bool
    {
        guard let textView = textController?.textView,
            request.query.matches(at: range, in: textView.string as NSString)
        else { return false }
        textView.applyEdits(
            in: [range],
            with: request.replacement,
            actionName: String(localized: "Replace")
        )
        return true
    }

    func save() throws {
        guard !isUntitled, let controller = textController else { return }
        let data = try encodedText(of: controller, for: url)
        // Through a symlink to its target: an atomic write to the link itself would
        // swap it for a regular file and leave the real file unchanged.
        try data.write(to: url.resolvingSymlinksInPath(), options: .atomic)
        noteInStepWithDisk(data)
    }

    // MARK: Changes on disk

    enum DiskChange {
        case unchanged
        case modified(Data?)
        case deleted
    }

    /// Compares the file on disk with what Silica last read or wrote. A new
    /// modification date with the same bytes (a `touch`, a checkout of the same
    /// content) counts as unchanged.
    func diskChange() -> DiskChange {
        guard let attributes = Self.attributes(of: url) else { return .deleted }
        guard let snapshot = diskSnapshot else { return .modified(nil) }
        if snapshot.matches(attributes) { return .unchanged }
        // Images and other files that aren't kept as text are compared by date and size only.
        guard snapshot.digest != nil else { return .modified(nil) }
        guard let data = try? Data(contentsOf: url) else { return .deleted }
        if Self.digest(of: data) == snapshot.digest {
            diskSnapshot = DiskSnapshot(
                attributes: attributes,
                digest: snapshot.digest
            )
            return .unchanged
        }
        return .modified(data)
    }

    /// Notes whether the file still exists and, for unedited text, takes in changes
    /// made by other apps. Returns `true` if the buffer can't follow the change itself
    /// (it isn't text) and should be opened again.
    func syncWithDisk() -> Bool {
        guard !isUntitled else { return false }
        switch diskChange() {
        case .unchanged:
            if isMissingOnDisk { isMissingOnDisk = false }
            return false
        case .deleted:
            if !isMissingOnDisk { isMissingOnDisk = true }
            return false
        case .modified(let data):
            if isMissingOnDisk { isMissingOnDisk = false }
            guard textController != nil else { return true }
            // Edited here too: keep the edits; saving asks which version wins.
            if !isDirty, let data { revert(to: data) }
            return false
        }
    }

    /// Replaces the text with the file on disk, discarding unsaved edits. It's one
    /// undoable change, so ⌘Z brings the edits back.
    func revertToDisk() {
        guard let data = try? Data(contentsOf: url) else { return }
        revert(to: data)
    }

    private func revert(to data: Data) {
        guard let controller = textController, !TextFile.looksBinary(data),
            let (text, newEncoding) = TextFile.decode(data)
        else { return }
        encoding = newEncoding
        hasByteOrderMark = TextFile.hasByteOrderMark(data)
        controller.replaceText(with: text)
        noteInStepWithDisk(data)
        if isShowingPreview, let preview {
            if viewMode == .sideBySide {
                preview.update(controller.textView.string)
            } else if previewFormat == .html {
                preview.show(controller.textView.string, line: 1)
            } else {
                preview.topVisibleLine { [weak self] line in
                    guard let self, self.isShowingPreview,
                        self.preview === preview
                    else { return }
                    preview.show(controller.textView.string, line: line)
                }
            }
        }
    }

    /// The text and the file on disk, which holds `data`, are the same now.
    private func noteInStepWithDisk(_ data: Data) {
        diskSnapshot = Self.attributes(of: url).map {
            DiskSnapshot(attributes: $0, digest: Self.digest(of: data))
        }
        isDirty = false
        isMissingOnDisk = false
    }

    struct DiskSnapshot {
        let modificationDate: Date?
        let size: Int?
        /// SHA-256 of the bytes, for text files.
        let digest: Data?

        init(attributes: FileAttributes, digest: Data?) {
            modificationDate = attributes.modificationDate
            size = attributes.size
            self.digest = digest
        }

        func matches(_ attributes: FileAttributes) -> Bool {
            modificationDate == attributes.modificationDate
                && size == attributes.size
        }
    }

    struct FileAttributes {
        let modificationDate: Date?
        let size: Int?
    }

    /// The file's own date and size; for a symlink, its target's, so edits made
    /// through the link (or to the target directly) are noticed.
    private static func attributes(of url: URL) -> FileAttributes? {
        let path = url.resolvingSymlinksInPath().path(percentEncoded: false)
        guard
            let attributes = try? FileManager.default.attributesOfItem(
                atPath: path
            )
        else {
            return nil
        }
        return FileAttributes(
            modificationDate: attributes[.modificationDate] as? Date,
            size: (attributes[.size] as? NSNumber)?.intValue
        )
    }

    private static func digest(of data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    /// Raster image formats ImageIO can decode. SVG stays text so it can be edited.
    private static func isImage(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else {
            return false
        }
        return type.conforms(to: .image) && !type.conforms(to: .svg)
    }

    private static func loadImage(_ url: URL, byteCount: Int64) -> ImageFile? {
        guard let image = NSImage(contentsOf: url), image.isValid else {
            return nil
        }
        var pixelSize = image.size
        var format = url.pathExtension.uppercased()
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
            if let properties = CGImageSourceCopyPropertiesAtIndex(
                source,
                0,
                nil
            ) as? [CFString: Any],
                let width = properties[kCGImagePropertyPixelWidth] as? Int,
                let height = properties[kCGImagePropertyPixelHeight] as? Int
            {
                pixelSize = CGSize(width: width, height: height)
            }
            if let typeID = CGImageSourceGetType(source) as String?,
                let name = UTType(typeID)?.preferredFilenameExtension
            {
                format = name == "webp" ? "WebP" : name.uppercased()
            }
        }
        return ImageFile(
            image: image,
            pixelSize: pixelSize,
            byteCount: byteCount,
            format: format
        )
    }

    private static func isPDF(_ url: URL) -> Bool {
        UTType(filenameExtension: url.pathExtension)?.conforms(to: .pdf) == true
    }

    private static func loadPDF(_ url: URL, byteCount: Int64) -> PDFFile? {
        PDFDocument(url: url).map {
            PDFFile(document: $0, byteCount: byteCount)
        }
    }

}

extension URL {
    /// The placeholder location of an untitled file.
    static func untitled(_ name: String) -> URL {
        URL(
            string: "untitled:///"
                + (name.addingPercentEncoding(
                    withAllowedCharacters: .urlPathAllowed
                ) ?? name)
        )!
    }

    /// A placeholder for a file that hasn't been saved yet: there's nothing on disk.
    var isUntitled: Bool { scheme == "untitled" }
}
