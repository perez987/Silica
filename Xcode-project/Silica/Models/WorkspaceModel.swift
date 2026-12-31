import AppKit
import Foundation
import Observation
import SwiftUI

/// State for an editor window, with an explorer tree when a project is open.
@Observable
final class WorkspaceModel {
    let rootURL: URL
    let root: FileNode
    let isStandalone: Bool

    var selection: URL?
    /// The last file asked to be shown in the tree; `revealCount` changes on every
    /// request so the tree scrolls even when the same file is revealed twice.
    private(set) var revealedURL: URL?
    private(set) var revealCount = 0
    private var treeSelection = TreeSelection()
    var isSidebarVisible = true
    /// What the sidebar shows: the file tree or Find in Project.
    var sidebarMode: SidebarMode = .explorer
    var isRightSidebarVisible = false
    /// What the right sidebar shows about the active tab's file.
    var rightSidebarMode: RightSidebarMode = .info
    /// Goes up when the project is read from disk again, for what the File Info shows
    /// that no open tab keeps track of: a file's tags, or who may write to it.
    private(set) var refreshCount = 0
    let search: ProjectSearchModel
    /// A rename or new file/folder name being typed in the tree.
    var treeEdit: TreeEdit?

    /// Text in the explorer's filter field; the tree shows only matching names.
    var treeFilter = "" {
        didSet { if treeFilter != oldValue { scheduleTreeFilter() } }
    }
    /// Project-relative paths the filtered tree shows; `nil` when not filtering.
    private(set) var treeFilterResult: TreeFilter.Result?
    /// Bumped to put the cursor in the filter field (⌥⌘J).
    var treeFilterFocusRequest = 0
    @ObservationIgnored private var treeFilterItems: [QuickOpenItem]?
    @ObservationIgnored private var treeFilterTask: Task<Void, Never>?
    private(set) var isQuickOpenVisible = false
    let quickOpen: QuickOpenModel
    private(set) var openTabs: [URL] = [] {
        didSet {
            if let passingTab, !openTabs.contains(passingTab) {
                self.passingTab = nil
            }
            scheduleSessionSave()
            if isStandalone { watchOpenFiles() }
        }
    }
    /// The tab of a file the arrow keys passed in the tree, if it's still there: the
    /// next file they reach takes its place. One of `openTabs`.
    private(set) var passingTab: URL?
    private(set) var activeTab: URL? {
        didSet {
            scheduleSessionSave()
            showPreferredView()
        }
    }
    private(set) var buffers: [URL: EditorBuffer] = [:]

    /// The project's terminals, in the order of their tabs. They keep running while
    /// their card is hidden.
    private(set) var terminals: [TerminalSession] = []
    /// The terminal the card shows: one of `terminals`, as long as there are any.
    private(set) var terminal: TerminalSession?
    private(set) var isTerminalVisible = false

    /// The project's window, to bring forward when a file is opened in it from outside.
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private var isAccessingScope: Bool
    @ObservationIgnored private var watcher: ProjectWatcher?
    /// Without a project, the files `watcher` watches: those open in tabs.
    @ObservationIgnored private var watchedFiles: Set<URL> = []
    @ObservationIgnored private var terminationObserver: NSObjectProtocol?
    @ObservationIgnored private var isRestoringSession = false
    @ObservationIgnored private var sessionSaveTask: Task<Void, Never>?

    var name: String {
        isStandalone
            ? (activeBuffer?.name ?? String(localized: "Untitled")) : root.name
    }

    var activeBuffer: EditorBuffer? {
        activeTab.flatMap { buffers[$0] }
    }

    var hasUnsavedChanges: Bool {
        buffers.values.contains { $0.needsSaving }
    }

    convenience init() {
        self.init(
            rootURL: FileManager.default.homeDirectoryForCurrentUser,
            isStandalone: true
        )
    }

    init(rootURL: URL, isStandalone: Bool = false) {
        self.rootURL = rootURL
        self.isStandalone = isStandalone
        self.isAccessingScope =
            !isStandalone && rootURL.startAccessingSecurityScopedResource()
        self.root = FileNode(root: rootURL)
        self.quickOpen = QuickOpenModel(rootURL: rootURL)
        self.search = ProjectSearchModel(rootURL: rootURL)
        isSidebarVisible = !isStandalone
        if !isStandalone {
            root.isExpanded = true
            root.loadChildrenIfNeeded()
        }
        search.unsavedTexts = { [weak self] in
            guard let self else { return [:] }
            var texts: [URL: String] = [:]
            for (url, buffer) in self.buffers
            where buffer.isDirty && !buffer.isUntitled {
                texts[url] = buffer.textController?.textView.string
            }
            return texts
        }
        // Keep the tree and open files in step with changes made by other apps.
        if !isStandalone {
            watcher = ProjectWatcher(url: rootURL) { [weak self] in
                self?.refresh()
            }
            restoreSession()
        }
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveSession() }
        }
    }

    func close() {
        saveSession()
        if let terminationObserver {
            NotificationCenter.default.removeObserver(terminationObserver)
            self.terminationObserver = nil
        }
        replaceTask?.cancel()
        watcher?.stop()
        watcher = nil
        for terminal in terminals { terminal.close() }
        terminals = []
        terminal = nil
        if isAccessingScope {
            rootURL.stopAccessingSecurityScopedResource()
            isAccessingScope = false
        }
    }

    // MARK: Explorer

    /// What moved the tree's selection.
    enum SelectionSource {
        /// The arrow keys, or typing a name.
        case keyboard
        case click
        /// Not the list itself: another tab was selected, or a file revealed.
        case elsewhere
    }

    func handleSelectionChange(from source: SelectionSource) {
        guard let url = selection else {
            treeSelection.reset()
            return
        }
        switch treeSelection.select(
            url,
            withKeyboard: source == .keyboard,
            expandsFolders: EditorSettings.shared.expandsFoldersWithArrowKeys
        ) {
        case .toggleFolder:
            if let node = node(for: url) { toggleExpansion(of: node) }
        case .openFile:
            // The selection following the active tab isn't a request for the file.
            if source != .elsewhere || url != activeTab { open(url) }
        case .showFile:
            open(url, isPassing: true)
        case nil:
            break
        }
    }

    /// A click on a row of the tree. Most only select it; on the row the arrow keys
    /// went to, which is selected already, it does what selecting it with a click does.
    func treeRowWasClicked(_ url: URL) {
        guard selection == url else { return }
        keepTab(url)
        guard treeSelection.passedRow == url else { return }
        let node = url.hasDirectoryPath ? node(for: url) : nil
        let wasExpanded = node?.isExpanded
        // Once the click has been through the list: on the folder's chevron, it has
        // toggled the folder by then.
        DispatchQueue.main.async { [self] in
            guard selection == url else { return }
            switch treeSelection.click(url) {
            case .toggleFolder:
                if let node, node.isExpanded == wasExpanded {
                    toggleExpansion(of: node)
                }
            case .openFile:
                open(url)
                focusContent()
            case .showFile, nil:
                break
            }
        }
    }

    /// Whether the file is on show because the arrow keys reached it in the tree,
    /// which still has the keyboard to go on to the next one. Once the keyboard has
    /// gone elsewhere, what the card shows takes it as usual.
    func keepsKeyboardInTree(for url: URL) -> Bool {
        treeSelection.passedRow == url && window?.firstResponder is NSTableView
    }

    func toggleExpansion(of node: FileNode) {
        withAnimation(.snappy(duration: 0.2)) { node.isExpanded.toggle() }
    }

    /// Expands or collapses the selected folder; returns `false` if nothing changed.
    func setSelectedFolderExpanded(_ expanded: Bool) -> Bool {
        guard let url = selection, url.hasDirectoryPath,
            let node = node(for: url),
            node.isExpanded != expanded
        else { return false }
        toggleExpansion(of: node)
        return true
    }

    func toggleSidebar() {
        guard !isStandalone else { return }
        withAnimation(.snappy) { isSidebarVisible.toggle() }
    }

    // MARK: Right sidebar

    enum RightSidebarMode: String {
        case info, outline
    }

    func toggleRightSidebar() {
        withAnimation(.snappy) { isRightSidebarVisible.toggle() }
    }

    /// File Info and Outline in the View menu.
    func showRightSidebar(_ mode: RightSidebarMode) {
        if !isRightSidebarVisible { toggleRightSidebar() }
        rightSidebarMode = mode
    }

    /// Goes to something in the outline, in what the editor card shows of the file:
    /// its text, its preview, or both.
    func goToOutlineItem(_ item: OutlineItem, in buffer: EditorBuffer) {
        guard buffer === activeBuffer, let controller = buffer.textController
        else { return }
        if buffer.previewFormat == .markdown,
            buffer.viewMode == .preview
        {
            // The cursor goes along, for the outline to show where that is, and for
            // the text to be there when it's gone back to.
            controller.restorePosition(
                cursor: controller.offset(ofLine: item.line),
                topLine: item.line
            )
            buffer.preview?.scroll(toLine: item.line)
            return
        }
        showText(of: buffer)
        DispatchQueue.main.async { controller.goToSection(atLine: item.line) }
    }

    // MARK: Terminal

    /// ⌃`: shows the terminal and gives it the keyboard. From the terminal, hides it
    /// and goes back to the editor.
    func toggleTerminal() {
        if isTerminalVisible, terminal?.isFocused == true {
            hideTerminal()
        } else {
            showTerminal()
        }
    }

    func showTerminal() {
        guard let terminal = terminal ?? makeTerminal() else { return }
        if !isTerminalVisible {
            withAnimation(.snappy(duration: 0.2)) { isTerminalVisible = true }
        }
        terminal.view.focus()
    }

    /// Hides the card. The shells and whatever runs in them carry on.
    func hideTerminal() {
        guard isTerminalVisible else { return }
        let hadFocus = terminal?.isFocused == true
        withAnimation(.snappy(duration: 0.2)) { isTerminalVisible = false }
        if hadFocus { focusEditor() }
    }

    /// New Terminal (⌃⇧`): another shell, in a tab after the ones there are.
    func newTerminal() {
        guard makeTerminal() != nil else { return }
        showTerminal()
    }

    /// Brings a terminal's tab forward and gives it the keyboard.
    func selectTerminal(_ terminal: TerminalSession) {
        guard terminals.contains(where: { $0 === terminal }) else { return }
        self.terminal = terminal
        showTerminal()
    }

    /// The terminal `offset` tabs along from the one that's showing, going round
    /// from either end to the other.
    func selectTerminal(offsetBy offset: Int) {
        let count = terminals.count
        guard count > 1,
            let index = terminals.firstIndex(where: { $0 === terminal })
        else { return }
        selectTerminal(terminals[((index + offset) % count + count) % count])
    }

    /// Puts a terminal's tab at another place in the row (dragging it there).
    func moveTerminal(_ terminal: TerminalSession, to index: Int) {
        guard let current = terminals.firstIndex(where: { $0 === terminal })
        else { return }
        let target = min(max(index, 0), terminals.count - 1)
        guard target != current else { return }
        var moved = terminals
        moved.remove(at: current)
        moved.insert(terminal, at: target)
        terminals = moved
    }

    /// Select Next Tab / Select Previous Tab: through the terminal's tabs when the
    /// terminal has the keyboard and others beside it, and the editor's otherwise.
    func selectTab(offsetBy offset: Int) {
        if stepsThroughTerminals {
            selectTerminal(offsetBy: offset)
        } else {
            activateTab(offsetBy: offset)
        }
    }

    /// Whether Select Next Tab and Select Previous Tab have another tab to go to.
    var canSelectOtherTab: Bool {
        openTabs.count > 1 || stepsThroughTerminals
    }

    private var stepsThroughTerminals: Bool {
        terminals.count > 1 && isTerminalVisible && terminal?.isFocused == true
    }

    /// Ends a terminal's shell and closes its tab: the one that's showing, unless
    /// another is named. Its neighbor takes its place; without one the card goes,
    /// and the next ⌃` starts a new shell.
    func closeTerminal(_ closing: TerminalSession? = nil) {
        guard let closing = closing ?? terminal,
            let index = terminals.firstIndex(where: { $0 === closing })
        else { return }
        let hadFocus = closing.isFocused
        terminals.remove(at: index)
        if closing === terminal {
            terminal =
                terminals.isEmpty
                ? nil : terminals[min(index, terminals.count - 1)]
            if let terminal {
                if hadFocus { terminal.view.focus() }
            } else {
                withAnimation(.snappy(duration: 0.2)) {
                    isTerminalVisible = false
                }
                if hadFocus { focusEditor() }
            }
        }
        closing.close()
    }

    /// Starts a terminal in a new last tab, and makes it the one the card shows.
    private func makeTerminal() -> TerminalSession? {
        guard let terminal = TerminalSession(directory: terminalDirectory) else {
            let alert = NSAlert()
            alert.messageText = String(localized: "Can’t Open Terminal")
            alert.informativeText = String(
                localized: "Silica couldn’t initialize the terminal emulator."
            )
            alert.runModal()
            return nil
        }
        // The shell was exited, with "exit" or ⌃D.
        terminal.onExit = { [weak self, weak terminal] in
            if let terminal { self?.closeTerminal(terminal) }
        }
        // Links to files open here, like Quick Open's results.
        terminal.onOpenFile = { [weak self] url, line in
            self?.open(url, preferSource: line != nil)
            self?.reveal(url)
            if let line { self?.goToLine(line) }
        }
        terminals.append(terminal)
        self.terminal = terminal
        return terminal
    }

    /// Where a new shell starts: the project's folder or, without one, the folder of
    /// the file on show.
    private var terminalDirectory: URL {
        guard isStandalone, let activeTab, !activeTab.isUntitled else {
            return rootURL
        }
        return activeTab.deletingLastPathComponent()
    }

    private func focusEditor() {
        if let textView = activeBuffer?.textController?.textView {
            textView.window?.makeFirstResponder(textView)
        }
    }

    /// Gives the keyboard to what the editor card shows. An image or a file that can't
    /// be shown has nothing in it that would take the keyboard from the tree.
    private func focusContent() {
        guard let window, let buffer = activeBuffer else { return }
        let view: NSView? =
            if buffer.viewMode == .preview {
                buffer.preview?.webView
            } else if case .pdf(let file) = buffer.content, !file.isLocked {
                file.view
            } else {
                buffer.textController?.textView
            }
        // A view that isn't in the window yet takes the keyboard when it gets there.
        guard let view, view.window === window else { return }
        window.makeFirstResponder(view)
    }

    // MARK: Sidebar modes

    enum SidebarMode {
        case explorer, search
    }

    func showExplorer() {
        guard !isStandalone else { return }
        if !isSidebarVisible { toggleSidebar() }
        sidebarMode = .explorer
    }

    /// Find in Project: shows the search sidebar and focuses its field.
    func showSearch() {
        guard !isStandalone else { return }
        if !isSidebarVisible { toggleSidebar() }
        sidebarMode = .search
        search.focusRequest += 1
    }

    /// Opens a search result with the match selected.
    func openSearchMatch(_ url: URL, range: NSRange) {
        open(url, preferSource: true)
        guard let buffer = buffers[url] else { return }
        showText(of: buffer)
        // Once the editor for the file is in the window.
        DispatchQueue.main.async {
            buffer.textController?.reveal(range)
        }
    }

    // MARK: Replace in Project

    @ObservationIgnored private var replaceTask: Task<Void, Never>?

    /// Shows Find in Project with its Replace field.
    func showReplace() {
        search.showsReplace = true
        showSearch()
    }

    /// Replaces one match from the search results, in its file's editor, where it can
    /// be undone. The file is opened if it isn't yet, as it is by selecting the match.
    func replaceSearchMatch(_ match: SearchMatch, in url: URL) {
        guard let request = search.replaceListedRequest else { return }
        open(url, preferSource: true)
        guard let buffer = buffers[url],
            buffer.replaceMatch(at: match.range, request)
        else {
            // The file has changed since it was searched: look again.
            NSSound.beep()
            search.refresh()
            return
        }
        search.removeReplaced(match, in: url)
        showReplacement(request, at: match.range, in: url)
        search.refresh()
    }

    /// Replaces every match in one file, in its editor too.
    func replaceSearchMatches(in url: URL) {
        guard let request = search.replaceListedRequest else { return }
        open(url, preferSource: true)
        if let first = buffers[url]?.replaceAll(request).first {
            showReplacement(request, at: first, in: url)
        } else {
            NSSound.beep()
        }
        search.refresh()
    }

    /// Selects what a match was replaced with. The editor has focus then, so ⌘Z takes
    /// the replacement back, and not what was typed in the sidebar's fields.
    private func showReplacement(
        _ request: ProjectReplace.Request,
        at range: NSRange,
        in url: URL
    ) {
        openSearchMatch(
            url,
            range: NSRange(
                location: range.location,
                length: (request.replacement as NSString).length
            )
        )
    }

    /// Replaces every match in the project, once asked: files open in a tab in their
    /// editors, left unsaved, and the others on disk.
    func replaceAllInProject() {
        guard let request = search.replaceAllRequest else { return }
        // What another app has just changed counts, in open files too.
        syncOpenFilesWithDisk()
        search.isReplacing = true
        let root = rootURL
        let overrides = search.unsavedTexts()
        let openFiles = Set(
            buffers.filter { $0.value.textController != nil }.keys
        )
        replaceTask = Task { [weak self] in
            // Counted afresh: the results list stops at a number of matches, and may be
            // behind what was typed last.
            let plan = await Task.detached(priority: .userInitiated) {
                ProjectReplace.plan(
                    root: root,
                    request: request,
                    overrides: overrides,
                    openFiles: openFiles
                )
            }.value
            guard let self, !Task.isCancelled else { return }
            self.search.isReplacing = false
            guard !plan.files.isEmpty else {
                self.search.notice =
                    plan.outsideFileCount == 0
                    ? String(localized: "Nothing to replace")
                    : String(
                        localized:
                            "Nothing to replace in the project’s own files"
                    )
                self.search.refresh()
                return
            }
            self.confirm(
                plan.question,
                plan.explanation(of: request),
                button: String(localized: "Replace All")
            ) { [weak self] in
                self?.replaceAll(request, in: plan.files)
            }
        }
    }

    private func replaceAll(
        _ request: ProjectReplace.Request,
        in files: [ProjectReplace.File]
    ) {
        search.isReplacing = true
        var edited = ProjectReplace.Outcome()
        var closedFiles: [ProjectReplace.File] = []
        for file in files {
            // By what is open now, which can have changed while the question was up.
            if let buffer = buffers[file.url], buffer.textController != nil {
                edited.add(matches: buffer.replaceAll(request).count)
            } else {
                closedFiles.append(file)
            }
        }
        // Not `replaceTask`, which closing the window cancels: the files are all written.
        Task { [weak self, closedFiles] in
            let written = await Task.detached(priority: .userInitiated) {
                ProjectReplace.write(closedFiles, request: request)
            }.value
            guard let self else { return }
            self.search.isReplacing = false
            let fileCount = edited.fileCount + written.fileCount
            self.search.notice =
                fileCount == 0
                ? nil
                : ProjectReplace.summary(
                    matchCount: edited.matchCount + written.matchCount,
                    fileCount: fileCount
                )
            self.refresh()
            guard !written.failures.isEmpty else { return }
            let count = written.failures.count
            var lines = written.failures.prefix(5).map {
                "\($0.path): \($0.reason)"
            }
            if count > 5 {
                lines.append(
                    String(localized: "And \((count - 5).formatted()) more.")
                )
            }
            self.showAlert(
                count == 1
                    ? String(localized: "1 file couldn’t be changed.")
                    : String(
                        localized:
                            "\(count.formatted()) files couldn’t be changed."
                    ),
                info: lines.joined(separator: "\n")
            )
        }
    }

    // MARK: Quick Open

    func toggleQuickOpen() {
        guard !isStandalone else { return }
        if isQuickOpenVisible {
            hideQuickOpen()
        } else {
            showQuickOpen(query: "")
        }
    }

    /// Go to Line (⌘L): Quick Open with ":" typed, as in VS Code.
    func showGoToLine() {
        guard activeBuffer?.textController != nil else { return }
        showQuickOpen(query: ":")
    }

    private func showQuickOpen(query: String) {
        quickOpen.prepareForPresentation(
            activeFile: activeTab,
            query: query,
            indexProject: !isStandalone
        )
        if !isQuickOpenVisible {
            withAnimation(.snappy(duration: 0.18)) { isQuickOpenVisible = true }
        }
    }

    /// Lines in the active file, for the Go to Line prompt.
    var activeLineCount: Int? {
        activeBuffer?.textController?.lineCount
    }

    func goToLineFromQuickOpen(_ line: Int) {
        hideQuickOpen()
        goToLine(line)
    }

    private func goToLine(_ line: Int) {
        guard let buffer = activeBuffer, let controller = buffer.textController
        else { return }
        showText(of: buffer)
        DispatchQueue.main.async { controller.goToLine(line) }
    }

    func hideQuickOpen() {
        guard isQuickOpenVisible else { return }
        withAnimation(.snappy(duration: 0.18)) { isQuickOpenVisible = false }
        focusEditor()
    }

    /// Opens a Quick Open result; "name:42" also jumps to line 42.
    func openFromQuickOpen(_ url: URL, line: Int? = nil) {
        hideQuickOpen()
        open(url, preferSource: line != nil)
        reveal(url)
        if let line { goToLine(line) }
    }

    /// Expands the folders above `url` so its row exists, selects it and asks the
    /// tree to scroll to it.
    func reveal(_ url: URL) {
        guard !isStandalone else { return }
        let rootComponents = rootURL.standardizedFileURL.pathComponents
        let components = url.standardizedFileURL.pathComponents
        guard components.starts(with: rootComponents) else { return }
        var current = root
        for name in components.dropFirst(rootComponents.count).dropLast() {
            var next = current.children?.first { $0.name == name }
            if next == nil {
                // The folder may have appeared since the tree last read the disk.
                current.reload()
                next = current.children?.first { $0.name == name }
            }
            guard let folder = next, folder.isDirectory else { return }
            if !folder.isExpanded { folder.isExpanded = true }
            current = folder
        }
        if current.children?.contains(where: { $0.url == url }) == false {
            current.reload()
        }
        selection = url
        revealedURL = url
        revealCount += 1
    }

    func contains(_ url: URL) -> Bool {
        guard !isStandalone else { return false }
        let rootComponents = rootURL.standardizedFileURL.pathComponents
        let components = url.standardizedFileURL.pathComponents
        guard url.isFileURL, components.dropLast().starts(with: rootComponents)
        else { return false }
        return !components.dropFirst(rootComponents.count).contains {
            FileNode.hiddenNames.contains($0)
        }
    }

    func revealInTree(_ url: URL) {
        activate(url)
        showExplorer()
        if isFilteringTree {
            let path = relativePath(of: url)
            let query = trimmedTreeFilter.lowercased()
            let matchesQuery = path.split(separator: "/").contains {
                $0.lowercased().contains(query)
            }
            if !matchesQuery
                || treeFilterResult?.visiblePaths.contains(path) != true
            {
                treeFilter = ""
            }
        }
        reveal(url)
    }

    /// Re-reads the tree and checks open files against the disk.
    func refresh() {
        refreshCount &+= 1
        if isStandalone {
            syncOpenFilesWithDisk()
            return
        }
        root.reload()
        FolderIcons.shared.reload()
        syncOpenFilesWithDisk()
        search.refresh()
        // Files may have come or gone: filter a fresh list.
        treeFilterItems = nil
        if treeFilterResult != nil {
            scheduleTreeFilter(after: .milliseconds(300))
        }
    }

    // MARK: Tree filter

    var isFilteringTree: Bool { !trimmedTreeFilter.isEmpty }

    private var trimmedTreeFilter: String {
        treeFilter.trimmingCharacters(in: .whitespaces)
    }

    /// Filter Files (⌥⌘J): shows the explorer and focuses its filter field.
    func focusTreeFilter() {
        showExplorer()
        treeFilterFocusRequest += 1
    }

    private func scheduleTreeFilter(after delay: Duration = .milliseconds(120))
    {
        treeFilterTask?.cancel()
        let query = trimmedTreeFilter
        guard !query.isEmpty else {
            treeFilterResult = nil
            return
        }
        let root = rootURL
        let cached = treeFilterItems
        treeFilterTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            let (items, result) = await Task.detached(priority: .userInitiated)
            {
                let items = cached ?? ProjectFileIndex.scan(root: root)
                return (items, TreeFilter.filter(items, by: query))
            }.value
            guard let self, !Task.isCancelled else { return }
            self.treeFilterItems = items
            self.loadFolders(in: result.visiblePaths)
            self.treeFilterResult = result
        }
    }

    /// Reads the folders a filtered tree passes through, without expanding them, so
    /// clearing the filter brings back the tree as it was.
    private func loadFolders(in paths: Set<String>) {
        for path in paths.sorted(by: { $0.count < $1.count }) {
            var current = root
            for name in path.split(separator: "/") {
                current.loadChildrenIfNeeded()
                guard
                    let next = current.children?.first(where: {
                        $0.name == name
                    })
                else { break }
                current = next
            }
            if current.isDirectory { current.loadChildrenIfNeeded() }
        }
    }

    /// Without a project folder to watch, keeps an eye on the open files alone: their
    /// folder may be the home folder, or one as busy. Those just opened, or notes just
    /// saved, go in the recents, where a project's files have their project instead.
    private func watchOpenFiles() {
        let tabs = openTabs.filter { !$0.isUntitled }
        let files = Set(tabs)
        guard files != watchedFiles else { return }
        for file in tabs where !watchedFiles.contains(file) {
            _ = try? RecentsStore.shared.register(file, isFile: true)
        }
        watchedFiles = files
        watcher?.stop()
        watcher =
            files.isEmpty
            ? nil
            : ProjectWatcher(files: Array(files)) { [weak self] in
                self?.refresh()
            }
    }

    private func syncOpenFilesWithDisk() {
        for url in openTabs {
            guard let buffer = buffers[url], buffer.syncWithDisk() else {
                continue
            }
            // An image or other non-text file changed: read it again.
            buffers[url] = makeBuffer(for: url)
        }
    }

    func collapseAll() {
        root.collapseAll()
    }

    func relativePath(of url: URL) -> String {
        let rootPath = rootURL.path(percentEncoded: false).trimmingTrailingSlash
        let path = url.path(percentEncoded: false)
        guard path.hasPrefix(rootPath + "/") else { return path }
        return String(path.dropFirst(rootPath.count + 1))
    }

    private func node(for url: URL) -> FileNode? {
        let rootComponents = rootURL.standardizedFileURL.pathComponents
        let components = url.standardizedFileURL.pathComponents
        guard components.starts(with: rootComponents) else { return nil }
        var current = root
        for name in components.dropFirst(rootComponents.count) {
            guard let next = current.children?.first(where: { $0.name == name })
            else { return nil }
            current = next
        }
        return current
    }

    // MARK: Tabs

    /// Markdown opens as it was last chosen to be shown, unless `preferSource` is
    /// set: something in the text is about to be gone to, or typed.
    ///
    /// A file the arrow keys are passing in the tree (`isPassing`) leaves the keyboard
    /// there, and its tab is the next such file's unless something keeps it.
    func open(_ url: URL, preferSource: Bool = false, isPassing: Bool = false) {
        if buffers[url] == nil {
            let buffer = makeBuffer(for: url)
            buffer.awaitsPreferredView = true
            buffers[url] = buffer
        }
        if preferSource { buffers[url]?.awaitsPreferredView = false }
        if !openTabs.contains(url) {
            if isPassing {
                insertPassingTab(url)
            } else {
                insertTab(url)
            }
        }
        activate(url, keepsTab: !isPassing, keepsKeyboardInTree: isPassing)
    }

    /// Adds a tab after the active one.
    private func insertTab(_ url: URL) {
        if let active = activeTab, let index = openTabs.firstIndex(of: active) {
            openTabs.insert(url, at: index + 1)
        } else {
            openTabs.append(url)
        }
    }

    /// Adds a tab in the place of the last one the arrow keys passed.
    private func insertPassingTab(_ url: URL) {
        if let last = passingTab, buffers[last]?.needsSaving != true,
            let index = openTabs.firstIndex(of: last)
        {
            openTabs[index] = url
            buffers[last] = nil
        } else {
            insertTab(url)
        }
        passingTab = url
    }

    /// The file is wanted (it was clicked, edited or asked for): its tab isn't reused.
    private func keepTab(_ url: URL) {
        guard passingTab == url else { return }
        passingTab = nil
        scheduleSessionSave()
    }

    /// A click landed in the editor card.
    func contentWasClicked() {
        if !isQuickOpenVisible, let activeTab { keepTab(activeTab) }
    }

    /// Gives a tab that's shown for the first time the last chosen view. Not before
    /// then: a session can bring back many tabs, and each preview is a web view.
    private func showPreferredView() {
        guard let buffer = activeBuffer, buffer.awaitsPreferredView else {
            return
        }
        buffer.awaitsPreferredView = false
        // A conflict is settled in the source, where its markers are.
        let mode = EditorSettings.shared.markdownViewMode
        guard buffer.previewFormat == .markdown, mode != .source,
            !buffer.hasConflictMarkers
        else { return }
        buffer.setViewMode(mode)
    }

    /// Switches a file between its source, its preview and both, and remembers the
    /// choice for the next Markdown file.
    func setViewMode(_ mode: EditorBuffer.ViewMode, of buffer: EditorBuffer) {
        if buffer.previewFormat == .markdown {
            EditorSettings.shared.markdownViewMode = mode
        }
        buffer.setViewMode(mode)
    }

    func togglePreview() {
        guard let buffer = activeBuffer, buffer.previewFormat != nil else {
            return
        }
        setViewMode(buffer.isShowingPreview ? .source : .preview, of: buffer)
    }

    /// Editor and Preview Side by Side. Turned off, it leaves the text.
    func toggleSideBySidePreview() {
        guard let buffer = activeBuffer,
            buffer.previewFormat?.allowsSideBySide == true
        else { return }
        setViewMode(
            buffer.viewMode == .sideBySide ? .source : .sideBySide,
            of: buffer
        )
    }

    /// Shows a file's text, if its preview is in its place: a line or a match is about
    /// to be gone to.
    private func showText(of buffer: EditorBuffer) {
        if buffer.viewMode == .preview {
            buffer.setViewMode(.source, keepingPlace: false)
        }
    }

    private func makeBuffer(for url: URL) -> EditorBuffer {
        let buffer = EditorBuffer(url: url)
        buffer.projectURL = isStandalone ? nil : rootURL
        buffer.onEdit = { [weak self, weak buffer] in
            if let url = buffer?.url { self?.keepTab(url) }
        }
        // Links in a preview open other project files here, like Quick Open.
        buffer.openFile = { [weak self] target in
            self?.open(target)
            self?.reveal(target)
        }
        return buffer
    }

    func activate(
        _ url: URL,
        keepsTab: Bool = true,
        keepsKeyboardInTree: Bool = false
    ) {
        if keepsTab { keepTab(url) }
        if !keepsKeyboardInTree { treeSelection.reset() }
        activeTab = url
        // An untitled file has no row in the tree or place in Quick Open.
        if url.isUntitled {
            selection = nil
            return
        }
        if !isStandalone { quickOpen.noteOpened(url) }
        if selection != url {
            selection = url
        }
    }

    /// Select Next Tab / Select Previous Tab: the tab `offset` places along the bar from the
    /// active one, going round from either end to the other.
    func activateTab(offsetBy offset: Int) {
        let count = openTabs.count
        guard count > 1, let activeTab,
            let index = openTabs.firstIndex(of: activeTab)
        else { return }
        activate(
            openTabs[((index + offset) % count + count) % count],
            keepsTab: false
        )
    }

    /// New File (⌘N): an empty "Untitled-N" tab, saved somewhere only when asked.
    func newUntitledFile() {
        let taken = Set(openTabs.filter(\.isUntitled).map(\.lastPathComponent))
        var number = 1
        var name = String(localized: "Untitled-\(number)")
        while taken.contains(name) {
            number += 1
            name = String(localized: "Untitled-\(number)")
        }
        let buffer = EditorBuffer(untitledName: name)
        buffers[buffer.url] = buffer
        insertTab(buffer.url)
        activate(buffer.url)
    }

    /// Puts a tab at another place in the tab bar (dragging it there).
    func moveTab(_ url: URL, to index: Int) {
        guard let current = openTabs.firstIndex(of: url) else { return }
        let target = min(max(index, 0), openTabs.count - 1)
        guard target != current else { return }
        var tabs = openTabs
        tabs.remove(at: current)
        tabs.insert(url, at: target)
        openTabs = tabs
    }

    func closeActiveTab() {
        if let activeTab { closeTab(activeTab) }
    }

    func closeOtherTabs(than url: URL) {
        for other in openTabs where other != url {
            closeTab(other)
        }
    }

    func closeTab(_ url: URL) {
        guard let index = openTabs.firstIndex(of: url) else { return }
        if let buffer = buffers[url], buffer.needsSaving,
            !confirmDiscardOrSave(buffer)
        {
            return
        }

        openTabs.remove(at: index)
        buffers[url] = nil

        if activeTab == url {
            if openTabs.isEmpty {
                activeTab = nil
                selection = nil
            } else {
                activate(
                    openTabs[min(index, openTabs.count - 1)],
                    keepsTab: false
                )
            }
        }
        // Without a project the window is there for its files, and goes with the last.
        // A turn later, as this can be in the middle of an animated change.
        if isStandalone, openTabs.isEmpty {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.openTabs.isEmpty else { return }
                self.window?.performClose(nil)
            }
        }
    }

    // MARK: File operations

    enum TreeEdit: Equatable {
        case rename(URL)
        case create(in: URL, isDirectory: Bool)
    }

    /// Starts naming a new file or folder in the tree: inside the selected folder,
    /// next to the selected file, or at the top of the project.
    func beginNewItem(isDirectory: Bool, in folder: URL? = nil) {
        let target =
            folder ?? selection.map {
                $0.hasDirectoryPath ? $0 : $0.deletingLastPathComponent()
            } ?? rootURL
        let node = node(for: target) ?? root
        if !node.isExpanded { node.isExpanded = true }
        showExplorer()
        treeEdit = .create(in: node.url, isDirectory: isDirectory)
    }

    func beginRename(_ url: URL) {
        showExplorer()
        treeEdit = .rename(url)
    }

    func cancelTreeEdit() {
        treeEdit = nil
    }

    /// Creates the file or folder named in the tree. A name with slashes creates the
    /// folders in between, as in VS Code.
    func createItem(named rawName: String, in folder: URL, isDirectory: Bool) {
        treeEdit = nil
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let url = Self.normalized(
            folder.appending(path: name),
            isDirectory: isDirectory
        )
        guard
            !FileManager.default.fileExists(
                atPath: url.path(percentEncoded: false)
            )
        else {
            showAlert(
                String(localized: "“\(url.lastPathComponent)” already exists."),
                info: String(localized: "Choose a different name.")
            )
            return
        }
        do {
            let fileManager = FileManager.default
            if isDirectory {
                try fileManager.createDirectory(
                    at: url,
                    withIntermediateDirectories: true
                )
            } else {
                try fileManager.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try Data().write(to: url, options: .withoutOverwriting)
            }
        } catch {
            NSAlert(error: error).runModal()
            return
        }
        refresh()
        reveal(url)
        // It's empty: there's nothing to preview, only text to type.
        if !isDirectory { open(url, preferSource: true) }
    }

    /// Renames in place; open tabs for the item (or anything inside a renamed folder)
    /// follow it, keeping their edits.
    func rename(_ url: URL, to rawName: String) {
        treeEdit = nil
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != url.lastPathComponent else { return }
        guard !name.contains("/"), !name.contains(":") else {
            showAlert(
                String(localized: "“\(name)” can’t be used as a name."),
                info: String(localized: "Names can’t contain “/” or “:”.")
            )
            return
        }
        let isDirectory = url.hasDirectoryPath
        let destination = Self.normalized(
            url.deletingLastPathComponent().appending(path: name),
            isDirectory: isDirectory
        )
        // A case-only change is the same file on a case-insensitive disk.
        let isCaseChange =
            name.lowercased() == url.lastPathComponent.lowercased()
        guard
            isCaseChange
                || !FileManager.default.fileExists(
                    atPath: destination.path(percentEncoded: false)
                )
        else {
            showAlert(
                String(localized: "“\(name)” already exists."),
                info: String(localized: "Choose a different name.")
            )
            return
        }
        do {
            try FileManager.default.moveItem(at: url, to: destination)
        } catch {
            NSAlert(error: error).runModal()
            return
        }
        retargetBuffers(from: url, to: destination)
        refresh()
        reveal(destination)
    }

    /// Copies the item next to itself as "name copy", like Finder.
    func duplicate(_ url: URL) {
        let isDirectory = url.hasDirectoryPath
        let folder = url.deletingLastPathComponent()
        let ext = isDirectory ? "" : url.pathExtension
        let base =
            ext.isEmpty
            ? url.lastPathComponent
            : url.deletingPathExtension().lastPathComponent
        var copy: URL
        var number = 1
        repeat {
            let suffix = number == 1 ? " copy" : " copy \(number)"
            let name = base + suffix + (ext.isEmpty ? "" : "." + ext)
            copy = Self.normalized(
                folder.appending(path: name),
                isDirectory: isDirectory
            )
            number += 1
        } while FileManager.default.fileExists(
            atPath: copy.path(percentEncoded: false)
        )
        do {
            try FileManager.default.copyItem(at: url, to: copy)
        } catch {
            NSAlert(error: error).runModal()
            return
        }
        refresh()
        reveal(copy)
    }

    /// Moves the item to the Trash. Unedited tabs for it close; edited ones stay
    /// open, marked as deleted, so nothing typed is lost.
    func moveToTrash(_ url: URL) {
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        } catch {
            NSAlert(error: error).runModal()
            return
        }
        for tab in openTabs
        where Self.url(tab, isInside: url) && buffers[tab]?.isDirty != true {
            closeTab(tab)
        }
        if let selection, Self.url(selection, isInside: url) {
            self.selection = nil
        }
        refresh()
    }

    /// Save As (⇧⌘S): writes the text to a new file, which takes the tab's place. The
    /// original file keeps what was last saved.
    func saveActiveAs() {
        guard let buffer = activeBuffer, buffer.textController != nil,
            let window = NSApp.keyWindow ?? NSApp.mainWindow
        else { return }
        let panel = savePanel(for: buffer)
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.save(buffer, as: url)
        }
    }

    /// Starts in the file's folder, or the project for an untitled file. Without a
    /// project, that's wherever the last one was saved.
    private func savePanel(for buffer: EditorBuffer) -> NSSavePanel {
        let panel = NSSavePanel()
        panel.directoryURL =
            buffer.isUntitled
            ? (isStandalone ? nil : rootURL)
            : buffer.url.deletingLastPathComponent()
        panel.nameFieldStringValue =
            buffer.isUntitled ? buffer.name + ".txt" : buffer.name
        panel.canCreateDirectories = true
        return panel
    }

    /// The second half of Save As, once a destination is chosen. Returns `true` if
    /// the file was written.
    @discardableResult
    func save(_ buffer: EditorBuffer, as url: URL) -> Bool {
        let destination =
            openTab(sameFileAs: url) ?? Self.normalized(url, isDirectory: false)
        let source = buffer.url
        guard destination != source else {
            return save(buffer)
        }
        // The save panel only asks about the file on disk, not what's typed in its tab.
        if let open = buffers[destination], open.isDirty,
            !confirmDiscardingEdits(in: open)
        {
            return false
        }
        do {
            try buffer.write(to: destination)
        } catch {
            NSAlert(error: error).runModal()
            return false
        }
        // A tab already open on the destination now shows stale text; drop it.
        if buffers[destination] != nil {
            openTabs.removeAll { $0 == destination }
            buffers[destination] = nil
        }
        buffers[source] = nil
        let saved = makeBuffer(for: destination)
        // Typing goes on where it was, as after any other save.
        if let controller = buffer.textController {
            saved.textController?.restorePosition(
                cursor: controller.cursorLocation,
                topLine: controller.savedTopLine
            )
        }
        buffers[destination] = saved
        if let index = openTabs.firstIndex(of: source) {
            openTabs[index] = destination
        } else {
            openTabs.append(destination)
        }
        activate(destination)
        refresh()
        reveal(destination)
        return true
    }

    /// The tab open on the file at `url`, however its path is written: the save panel
    /// gives /tmp for the tree's /private/tmp, or goes through a link.
    private func openTab(sameFileAs url: URL) -> URL? {
        let path = url.resolvingSymlinksInPath().path(percentEncoded: false)
        return buffers.first { tab, buffer in
            !buffer.isUntitled
                && tab.resolvingSymlinksInPath().path(percentEncoded: false)
                    == path
        }?.key
    }

    /// Asks before Save As takes the place of a file that's edited in another tab.
    private func confirmDiscardingEdits(in buffer: EditorBuffer) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(
            localized: "“\(buffer.name)” has unsaved changes in another tab."
        )
        alert.informativeText = String(
            localized:
                "If you replace the file, that tab closes and its changes are lost."
        )
        let replace = alert.addButton(withTitle: String(localized: "Replace"))
        replace.hasDestructiveAction = true
        replace.keyEquivalent = ""
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Points tabs at their new location after a rename.
    private func retargetBuffers(from old: URL, to new: URL) {
        let oldPath = old.path(percentEncoded: false).trimmingTrailingSlash
        let newPath = new.path(percentEncoded: false).trimmingTrailingSlash
        func moved(_ url: URL) -> URL? {
            let path = url.path(percentEncoded: false)
            guard path == oldPath || path.hasPrefix(oldPath + "/") else {
                return nil
            }
            return Self.normalized(
                URL(filePath: newPath + path.dropFirst(oldPath.count)),
                isDirectory: url.hasDirectoryPath
            )
        }
        for (url, buffer) in buffers {
            guard let target = moved(url) else { continue }
            buffers[url] = nil
            buffers[target] = buffer
            buffer.move(to: target)
        }
        let passing = passingTab.map { moved($0) ?? $0 }
        openTabs = openTabs.map { moved($0) ?? $0 }
        passingTab = passing
        if let activeTab, let target = moved(activeTab) {
            self.activeTab = target
        }
        if let selection, let target = moved(selection) {
            self.selection = target
        }
        quickOpen.noteMoved { moved($0) }
    }

    /// The tree's form of a URL: a plain file path, with a trailing slash for folders.
    private static func normalized(_ url: URL, isDirectory: Bool) -> URL {
        // Not `standardizedFileURL`: it turns /private/tmp into /tmp, and the tree keeps
        // paths as listed.
        URL(
            filePath: url.path(percentEncoded: false).trimmingTrailingSlash,
            directoryHint: isDirectory ? .isDirectory : .notDirectory
        )
    }

    private static func url(_ url: URL, isInside container: URL) -> Bool {
        let path = url.path(percentEncoded: false).trimmingTrailingSlash
        let containerPath = container.path(percentEncoded: false)
            .trimmingTrailingSlash
        return path == containerPath || path.hasPrefix(containerPath + "/")
    }

    /// Asks before something that can't be taken back, in a sheet on the window.
    /// Return doesn't choose it; it has to be clicked.
    private func confirm(
        _ title: String,
        _ text: String,
        button: String,
        then proceed: @escaping () -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = text
        let action = alert.addButton(withTitle: button)
        action.hasDestructiveAction = true
        action.keyEquivalent = ""
        alert.addButton(withTitle: String(localized: "Cancel"))
        let respond: (NSApplication.ModalResponse) -> Void = { response in
            if response == .alertFirstButtonReturn { proceed() }
        }
        if let window {
            alert.beginSheetModal(for: window, completionHandler: respond)
        } else {
            respond(alert.runModal())
        }
    }

    private func showAlert(_ message: String, info: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = info
        alert.runModal()
    }

    // MARK: Session

    /// Reopens the tabs the project had last time, with their cursor and scroll
    /// positions (unless turned off in Settings).
    private func restoreSession() {
        guard EditorSettings.shared.restoresTabs,
            let session = ProjectSessionStore.session(for: rootURL)
        else { return }
        isRestoringSession = true
        defer { isRestoringSession = false }

        isSidebarVisible = session.isSidebarVisible
        isRightSidebarVisible = session.isRightSidebarVisible ?? false
        rightSidebarMode =
            session.rightSidebarMode.flatMap(RightSidebarMode.init(rawValue:))
            ?? .info
        for tab in session.tabs {
            let url = sessionURL(for: tab.path)
            var isDirectory: ObjCBool = false
            guard !openTabs.contains(url),
                FileManager.default.fileExists(
                    atPath: url.path(percentEncoded: false),
                    isDirectory: &isDirectory
                ),
                !isDirectory.boolValue
            else { continue }
            let buffer = makeBuffer(for: url)
            buffer.awaitsPreferredView = true
            buffers[url] = buffer
            openTabs.append(url)
            buffer.textController?.restorePosition(
                cursor: tab.cursor,
                topLine: tab.topLine
            )
        }
        let active =
            session.activeTab.map(sessionURL(for:)).flatMap {
                openTabs.contains($0) ? $0 : nil
            } ?? openTabs.first
        passingTab = session.passingTab.map(sessionURL(for:)).flatMap {
            openTabs.contains($0) ? $0 : nil
        }
        if let active {
            activate(active, keepsTab: false)
            reveal(active)
        }
    }

    /// Remembers the open tabs; called on changes (batched), on close and on quit.
    func saveSession() {
        sessionSaveTask?.cancel()
        sessionSaveTask = nil
        guard !isStandalone else { return }
        // Untitled tabs have nothing on disk to reopen.
        let tabs = openTabs.filter { !$0.isUntitled }.map { url in
            let controller = buffers[url]?.textController
            return ProjectSession.Tab(
                path: relativePath(of: url),
                cursor: controller?.cursorLocation,
                topLine: controller?.savedTopLine
            )
        }
        let session = ProjectSession(
            tabs: tabs,
            activeTab: activeTab.flatMap {
                $0.isUntitled ? nil : relativePath(of: $0)
            },
            passingTab: passingTab.map(relativePath(of:)),
            isSidebarVisible: isSidebarVisible,
            isRightSidebarVisible: isRightSidebarVisible,
            rightSidebarMode: rightSidebarMode.rawValue,
            savedAt: .now
        )
        ProjectSessionStore.save(session, for: rootURL)
    }

    private func scheduleSessionSave() {
        guard !isStandalone, !isRestoringSession else { return }
        sessionSaveTask?.cancel()
        sessionSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.saveSession()
        }
    }

    /// A saved path: relative to the project, or absolute.
    private func sessionURL(for path: String) -> URL {
        let absolute =
            path.hasPrefix("/")
            ? path
            : rootURL.path(percentEncoded: false).trimmingTrailingSlash + "/"
                + path
        return URL(filePath: absolute, directoryHint: .notDirectory)
    }

    // MARK: Saving

    func saveActive() {
        guard let buffer = activeBuffer else { return }
        if buffer.isUntitled {
            saveActiveAs()
        } else {
            save(buffer)
        }
    }

    /// Saves every edited file. Untitled ones are left for their own Save, since each
    /// needs a name.
    func saveAll() {
        for buffer in buffers.values where buffer.isDirty && !buffer.isUntitled
        {
            save(buffer)
        }
    }

    @discardableResult
    private func save(_ buffer: EditorBuffer) -> Bool {
        // Untitled: ask where, in a panel of its own (this runs inside other prompts).
        if buffer.isUntitled {
            let panel = savePanel(for: buffer)
            guard panel.runModal() == .OK, let url = panel.url else {
                return false
            }
            return save(buffer, as: url)
        }
        if case .modified = buffer.diskChange(), !confirmOverwrite(buffer) {
            return false
        }
        do {
            try buffer.save()
            return true
        } catch {
            NSAlert(error: error).runModal()
            return false
        }
    }

    /// The file changed on disk while it had unsaved edits here. Returns `true` to
    /// write Silica's version over it.
    private func confirmOverwrite(_ buffer: EditorBuffer) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(
            localized: "“\(buffer.name)” was changed by another app."
        )
        alert.informativeText = String(
            localized:
                "Saving replaces those changes with yours. Revert discards your unsaved edits and shows the file as it is on disk (you can undo it)."
        )
        alert.addButton(withTitle: String(localized: "Save Anyway"))
        alert.addButton(withTitle: String(localized: "Revert"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return true
        case .alertSecondButtonReturn:
            buffer.revertToDisk()
            return false
        default:
            return false
        }
    }

    /// Returns `true` if the tab may be closed.
    private func confirmDiscardOrSave(_ buffer: EditorBuffer) -> Bool {
        let alert = NSAlert()
        alert.messageText = String(
            localized:
                "Do you want to save the changes you made to “\(buffer.name)”?"
        )
        alert.informativeText = String(
            localized: "Your changes will be lost if you don’t save them."
        )
        alert.addButton(withTitle: String(localized: "Save"))
        addDontSaveButton(to: alert)
        alert.addButton(withTitle: String(localized: "Cancel"))
        switch alert.runModal() {
        case .alertFirstButtonReturn: return save(buffer)
        case .alertSecondButtonReturn: return true
        default: return false
        }
    }

    // MARK: Closing the window

    /// Edited files, in tab order.
    var unsavedBuffers: [EditorBuffer] {
        openTabs.compactMap { buffers[$0] }.filter(\.needsSaving)
    }

    /// Asks, in a sheet on `window`, whether to save edited files before the window
    /// closes or the app quits. `completion(true)` means go ahead: everything was
    /// saved, or the user chose not to save.
    func confirmClosing(
        in window: NSWindow,
        completion: @escaping (Bool) -> Void
    ) {
        let unsaved = unsavedBuffers
        guard !unsaved.isEmpty else {
            completion(true)
            return
        }
        hideQuickOpen()

        let alert = NSAlert()
        if unsaved.count == 1 {
            alert.messageText = String(
                localized:
                    "Do you want to save the changes you made to “\(unsaved[0].name)”?"
            )
            alert.informativeText = String(
                localized: "Your changes will be lost if you don’t save them."
            )
            alert.addButton(withTitle: String(localized: "Save"))
        } else {
            alert.messageText =
                isStandalone
                ? String(
                    localized:
                        "Do you want to save the changes you made to \(unsaved.count) files?"
                )
                : String(
                    localized:
                        "Do you want to save the changes you made to \(unsaved.count) files in “\(name)”?"
                )
            let names = unsaved.prefix(5).map(\.name).formatted(
                .list(type: .and)
            )
            let more =
                unsaved.count > 5
                ? String(localized: " and \(unsaved.count - 5) more") : ""
            let warning = String(
                localized: "Your changes will be lost if you don’t save them."
            )
            alert.informativeText = "\(names)\(more)\n\n\(warning)"
            alert.addButton(withTitle: String(localized: "Save All"))
        }
        addDontSaveButton(to: alert)
        alert.addButton(withTitle: String(localized: "Cancel"))

        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return completion(true) }
            switch response {
            case .alertFirstButtonReturn:
                // Stop at the first file that fails to save (or whose save is cancelled).
                let saved = unsaved.allSatisfy {
                    !$0.needsSaving || self.save($0)
                }
                completion(saved)
            case .alertSecondButtonReturn:
                completion(true)
            default:
                completion(false)
            }
        }
    }

    private func addDontSaveButton(to alert: NSAlert) {
        let button = alert.addButton(withTitle: String(localized: "Don’t Save"))
        button.keyEquivalent = "d"
        button.keyEquivalentModifierMask = .command
    }
}
