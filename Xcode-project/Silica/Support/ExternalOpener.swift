import AppKit
import SwiftUI

/// Opens what's handed to Silica from outside the project tree: Finder's Open With,
/// files dropped on the Dock icon or the welcome window, the Open panel, `open -a`.
///
/// A folder opens as a project. A file opens as a tab in the open project that
/// contains it; otherwise in a window for the git repository it belongs to (see
/// `ProjectLocator`), or else in one without a project, as new files made while no
/// project is open do.
final class ExternalOpener {
    static let shared = ExternalOpener()
    private init() {}

    /// SwiftUI's window opener, handed over by the menu commands (which exist even
    /// with no window open, as when Finder launches Silica with a file) and by the
    /// windows: the app delegate, where Finder's requests arrive, has no environment
    /// to read it from.
    var openWindow: OpenWindowAction? {
        // Later, as this can be set while SwiftUI is building the menus.
        didSet { DispatchQueue.main.async { self.flush() } }
    }

    /// For the menu commands, whose body runs on every update: sets the opener
    /// only the first time.
    func provide(_ openWindow: OpenWindowAction) {
        if self.openWindow == nil { self.openWindow = openWindow }
    }

    /// Requests that came in before any window could open others (at launch).
    private var queued: [URL] = []
    /// Files to open once their project's window has loaded.
    private var pendingFiles: [RecentItem.ID: [URL]] = [:]
    /// Files that windows without a project are to show once they have loaded.
    private var pendingFileWindows: [UUID: [URL]] = [:]
    private var workspaces: [WeakWorkspace] = []

    private struct WeakWorkspace {
        weak var workspace: WorkspaceModel?
    }

    func open(_ urls: [URL]) {
        queued += urls
        flush()
    }

    // MARK: Windows

    /// Called by a project window once its workspace has loaded; opens the files
    /// that were waiting for it.
    func workspaceDidOpen(
        _ workspace: WorkspaceModel,
        projectID: RecentItem.ID
    ) {
        note(workspace)
        for url in pendingFiles.removeValue(forKey: projectID) ?? [] {
            open(url, in: workspace)
        }
    }

    /// The workspace for a window without a project: with the files it was opened for,
    /// or else a new one.
    func makeFileWorkspace(windowID: UUID?) -> WorkspaceModel {
        let files =
            windowID.flatMap { pendingFileWindows.removeValue(forKey: $0) }
            ?? []
        let workspace = WorkspaceModel()
        note(workspace)
        for url in files { workspace.open(url) }
        if files.isEmpty { workspace.newUntitledFile() }
        return workspace
    }

    private func note(_ workspace: WorkspaceModel) {
        workspaces.removeAll { $0.workspace == nil }
        workspaces.append(WeakWorkspace(workspace: workspace))
    }

    func workspaceDidClose(_ workspace: WorkspaceModel) {
        workspaces.removeAll {
            $0.workspace == nil || $0.workspace === workspace
        }
    }

    // MARK: Opening

    private func flush() {
        guard let openWindow, !queued.isEmpty else { return }
        let urls = queued
        queued = []
        // Files without a project that are opened together share a window.
        let loose = urls.filter { !open($0, openWindow: openWindow) }
        guard !loose.isEmpty else { return }
        let windowID = UUID()
        pendingFileWindows[windowID] = loose
        openWindow(id: WindowID.untitled, value: windowID)
    }

    /// Returns `false` for a file that has no project to open in.
    private func open(_ url: URL, openWindow: OpenWindowAction) -> Bool {
        let isDirectory =
            (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory)
            ?? false
        if isDirectory {
            ProjectOpener(openWindow: openWindow).open(url: url)
            return true
        }
        // One that's open on its own is gone to there, whatever has been opened since:
        // it may have unsaved edits.
        if let (workspace, tab) = fileWindow(showing: url) {
            workspace.open(tab)
            _ = try? RecentsStore.shared.register(tab, isFile: true)
            workspace.window?.makeKeyAndOrderFront(nil)
            return true
        }
        if let workspace = openWorkspace(containing: url) {
            open(url, in: workspace)
            workspace.window?.makeKeyAndOrderFront(nil)
            return true
        }
        let folder = ProjectLocator.projectFolder(
            for: url,
            recents: RecentsStore.shared.projects.map {
                URL(filePath: $0.path, directoryHint: .isDirectory)
            },
            home: URL(filePath: RealHome.path, directoryHint: .isDirectory)
        )
        guard let folder else { return false }
        do {
            let project = try RecentsStore.shared.register(folder)
            pendingFiles[project.id, default: []].append(url)
            openWindow(id: WindowID.workspace, value: project.id)
        } catch {
            NSAlert(error: error).runModal()
        }
        return true
    }

    /// Opens `url` as a tab, spelled the way the project spells its own files
    /// (e.g. `/tmp` vs `/private/tmp`) so it matches the tree's rows and other tabs.
    private func open(_ url: URL, in workspace: WorkspaceModel) {
        var target = url
        if let relative = ProjectLocator.relativeComponents(
            of: url,
            in: workspace.rootURL
        ) {
            target = relative.reduce(workspace.rootURL) {
                $0.appending(path: $1, directoryHint: .notDirectory)
            }
        }
        workspace.open(target)
        workspace.reveal(target)
    }

    /// The open project with the deepest root above `url`.
    private func openWorkspace(containing url: URL) -> WorkspaceModel? {
        workspaces
            .compactMap(\.workspace)
            .filter {
                !$0.isStandalone
                    && ProjectLocator.relativeComponents(of: url, in: $0.rootURL)
                        != nil
            }
            .max {
                ProjectLocator.components($0.rootURL).count
                    < ProjectLocator.components($1.rootURL).count
            }
    }

    /// The window without a project that has `url` open, and the tab it's in.
    private func fileWindow(showing url: URL) -> (WorkspaceModel, tab: URL)? {
        let components = ProjectLocator.components(url)
        for case let workspace? in workspaces.map(\.workspace)
        where workspace.isStandalone {
            let tab = workspace.openTabs.first {
                !$0.isUntitled && ProjectLocator.components($0) == components
            }
            if let tab { return (workspace, tab) }
        }
        return nil
    }
}
