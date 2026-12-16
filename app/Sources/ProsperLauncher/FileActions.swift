import AppKit
import ProsperCore

/// Native file actions for the `f ` finder (and any extension list row that opts
/// in). These are the mission-critical, OS-integrated operations — open, reveal,
/// Quick Look, copy, trash, open-with — so they live in native Swift behind the
/// `host.files` API rather than in a Lua extension. Irreversible ones (trash) are
/// deliberately native and explicit.
///
/// A row declares which of these it offers via `ListItem.actions` (reserved ids
/// below); the runner maps each id here and runs it on the main actor.
package enum FileActions {

    /// Reserved built-in action ids the runner dispatches natively. An extension
    /// puts these in a list item's `actions` to surface them (Open is the default
    /// primary). Anything else is treated as a custom, extension-handled action.
    package enum ID {
        package static let open = "file.open"
        package static let reveal = "file.reveal"
        package static let quickLook = "file.quicklook"
        package static let copyPath = "file.copyPath"
        package static let copyFile = "file.copyFile"
        package static let openWith = "file.openWith"
        package static let enclosingFolder = "file.enclosingFolder"
        package static let trash = "file.trash"
        /// #1106 "Open in Prosper": the text viewer, offered only on Markdown and plain-text rows.
        package static let view = "file.view"

        /// All reserved ids — used to tell built-in (native) from custom actions.
        package static let all: Set<String> = [
            open, reveal, quickLook, copyPath, copyFile, openWith, enclosingFolder, trash, view,
        ]
    }

    /// #2686 seam: hands a text document to the app's viewer (`viewable`: the row was marked viewable, so the
    /// document rule is skipped) and answers whether it ran. Set at launch by the app; unset, nothing is viewed.
    @MainActor package static var viewText: (_ url: URL, _ viewable: Bool) -> Bool = { _, _ in false }

    /// #2686 seam: the board copyPath and copyFile write, set at launch by the app to its own (the scratch one
    /// under XCTest). Unset (nil), neither copies and both answer not handled.
    @MainActor package static var copyBoard: () -> NSPasteboard? = { nil }

    /// True if `id` is a built-in file action this type handles natively.
    package static func isBuiltIn(_ id: String) -> Bool { ID.all.contains(id) }

    /// The extension command a row action must be dispatched back to, or nil when
    /// the runner handles it natively. A custom (non-`file.*`) action id belongs to
    /// the extension whose list built the row; rows carrying custom actions come
    /// only from `.extView`, which only a locked `.ext` mode produces — so the mode
    /// carries the owning command id and nothing extra has to be plumbed onto the row.
    package static func extensionTarget(actionID: String, mode: RunnerMode) -> String? {
        guard !isBuiltIn(actionID), case .ext(let commandID, _, _, _) = mode,
              !commandID.isEmpty else { return nil }
        return commandID
    }

    /// Engagements that count toward frecency ranking (actively using a file),
    /// as opposed to incidental ones (copy/trash).
    package static let engagementIDs: Set<String> = [ID.open, ID.reveal, ID.openWith, ID.enclosingFolder, ID.quickLook, ID.view]

    /// Whether running `id` should dismiss the runner. Quick Look overlays the
    /// runner and keeps it open (preview-then-act); everything else completes and
    /// dismisses, matching Raycast.
    package static func dismissesRunner(_ id: String) -> Bool { id != ID.quickLook }

    /// #1164: the mark the runner's row activation passes. The runner callback holds only (id, path), not the hit;
    /// the built-in file search lists file.view only for a hit it marked viewable (files/init.lua:60), but any
    /// extension's row may list file.view, and any extension may declare the command id files.run. So the mark
    /// holds only when the mode's command is owned (`owner`: the registry's record for that id) by the bundled
    /// extension: id com.prosper.files AND a system record (installs land in a folder named by their id, so a
    /// third-party copy of that id is never a system record).
    package static func runnerMark(id: String, mode: RunnerMode,
                           owner: (_ commandID: String) -> (extensionID: String, isSystem: Bool)?) -> Bool {
        guard id == ID.view, case .ext("files.run", _, _, _) = mode,
              let record = owner("files.run") else { return false }
        return record.extensionID == "com.prosper.files" && record.isSystem
    }

    /// Runs a built-in action against `path`. Returns true if it was a recognized
    /// built-in (so the caller can record frecency / dismiss). Unknown / missing
    /// path → false (caller routes custom actions elsewhere), and so does file.view on a path
    /// that is not a text document (nothing ran). `viewable` (#1164): the caller is a row the search marked
    /// viewable, so file.view trusts the path and the viewer's own refusal answers for a non-text file.
    @discardableResult
    @MainActor
    package static func perform(_ id: String, path: String, viewable: Bool = false) -> Bool {
        guard isBuiltIn(id), !path.isEmpty else { return false }
        let url = URL(fileURLWithPath: path)
        // Re-check existence: the index can lag a delete between search and act. Nothing ran, so
        // not handled: the dispatcher records no frecency for a path that is gone (#1143).
        guard id == ID.copyPath || FileManager.default.fileExists(atPath: path) else { return false }

        switch id {
        case ID.open:
            NSWorkspace.shared.open(url)
        case ID.reveal, ID.enclosingFolder:
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case ID.quickLook:
            QuickLook.preview(path)
        case ID.view:
            // host.files.act can name any path: only a text document reaches the viewer; anything
            // else is not handled, so the dispatcher records no frecency for it (#1130). A viewable-marked
            // row skips the Launch Services read (it can disagree with Spotlight on a name with no extension).
            // #2686: the viewer is the app's; it answers through the `viewText` seam (unset: nothing ran).
            guard viewText(url, viewable) else { return false }
        case ID.copyPath:
            // #2686: the app's scratch-safe board through the `copyBoard` seam (unset: nothing ran).
            guard let pb = copyBoard() else { return false }
            pb.clearContents()
            pb.setString(path, forType: .string)
        case ID.copyFile:
            guard let pb = copyBoard() else { return false }
            pb.clearContents()
            pb.writeObjects([url as NSURL])
        case ID.openWith:
            // Reveal the app picker by opening the enclosing folder + selecting the
            // file; a full "Open With" submenu is a follow-up (needs UI). Fall back
            // to a plain open so the action is never a dead end.
            NSWorkspace.shared.open(url)
        case ID.trash:
            try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
        default:
            return false
        }
        return true
    }
}

/// Performs a built-in file action against a path. Abstracted so the runner's
/// action dispatch can be tested with a mock that records calls instead of hitting
/// the real OS (mocked UI interaction).
package protocol FileActionPerforming: Sendable {
    @MainActor @discardableResult func perform(_ id: String, path: String) -> Bool
    /// #1164: `viewable` marks a row the search offered file.view on. Default: ignored.
    @MainActor @discardableResult func perform(_ id: String, path: String, viewable: Bool) -> Bool
}

extension FileActionPerforming {
    @MainActor @discardableResult package func perform(_ id: String, path: String, viewable: Bool) -> Bool {
        perform(id, path: path)
    }
}

/// Production performer: the real `FileActions` OS operations.
package struct LiveFileActionPerformer: FileActionPerforming {
    package init() {}
    @MainActor package func perform(_ id: String, path: String) -> Bool { FileActions.perform(id, path: path) }
    @MainActor package func perform(_ id: String, path: String, viewable: Bool) -> Bool {
        FileActions.perform(id, path: path, viewable: viewable)
    }
}

/// Couples a file action to its side effects: run it through the performer, and
/// record a frecency engagement for the usage actions (open / reveal / quick look
/// / …). This is the shared logic behind both the runner's row activation and the
/// `host.files.act` host call, so a single unit covers "what an action does".
@MainActor
package final class FileActionDispatcher {
    package static let live = FileActionDispatcher()

    private let performer: FileActionPerforming
    private let frecency: FrecencyStore

    package init(performer: FileActionPerforming = LiveFileActionPerformer(),
         frecency: FrecencyStore = .shared) {
        self.performer = performer
        self.frecency = frecency
    }

    /// Runs `id` against `path`; on a handled engagement, bumps frecency. Returns
    /// whether the action was a recognized built-in (so callers can branch).
    @discardableResult
    package func run(id: String, path: String, viewable: Bool = false,
             now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        let handled = viewable ? performer.perform(id, path: path, viewable: true) : performer.perform(id, path: path)
        if handled, FileActions.engagementIDs.contains(id) {
            frecency.record(path: path, now: now)
        }
        return handled
    }
}

/// Inline Quick Look for the finder. Uses `qlmanage -p`, the documented Quick Look
/// CLI, rather than `QLPreviewPanel`: the runner is a non-activating panel that
/// never becomes the preview panel's controlling responder (the responder-chain
/// `*PreviewPanelControl` handshake never fires), and `qlmanage` previews from any
/// context without that dance. The window is visually the standard Quick Look.
package enum QuickLook {
    /// Opens a Quick Look preview for `path`. Fire-and-forget; `qlmanage`'s noisy
    /// stdout/stderr is discarded.
    @MainActor
    package static func preview(_ path: String) {
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return }
        NSApp.activate(ignoringOtherApps: true)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/qlmanage")
        proc.arguments = ["-p", path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
    }
}
