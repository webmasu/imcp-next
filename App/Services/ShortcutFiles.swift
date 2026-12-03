import Foundation

/// The folder that the person chose in Settings for `shortcuts_run` file input and output,
/// and the checks that keep a client's paths inside it.
///
/// Without these checks a path could name any file that the sandbox lets iMCP read or create,
/// such as the files in iMCP's own container or a folder that another tool has open at the time.
enum ShortcutFiles {
    static let key = "shortcutsFilesBookmark"

    static func folder(_ bookmark: Data) throws -> URL? {
        guard !bookmark.isEmpty else { return nil }
        var stale = false
        return try URL(
            resolvingBookmarkData: bookmark,
            options: [.withSecurityScope, .withoutUI],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        )
    }

    /// Opens the chosen folder for this call; the caller stops accessing it when done.
    static func access() throws -> URL {
        guard let data = UserDefaults.standard.data(forKey: key), let url = try folder(data) else {
            throw ToolInputError(
                "No folder is chosen for shortcut files. Choose one in iMCP's Shortcuts settings first, or leave out inputPath and outputPath."
            )
        }
        guard url.startAccessingSecurityScopedResource() else {
            throw ToolInputError("Choose the shortcut files folder again in Settings.")
        }
        return url
    }

    /// The file at `path` with every symbolic link resolved, if it is inside `folder`.
    ///
    /// A missing file and a file elsewhere get the same error,
    /// so a client can't use this to learn which files exist outside the folder.
    static func input(_ path: String, inside folder: URL) throws -> URL {
        guard let root = FilesAccess.realPath(folder.path), let resolved = FilesAccess.realPath(path),
            isInside(resolved, root)
        else {
            throw ToolInputError("inputPath must be an existing file inside \(folder.path).")
        }
        return URL(fileURLWithPath: resolved)
    }

    /// Where to write the output for `path`: a new name in an existing folder inside `folder`,
    /// with the folder's symbolic links resolved.
    static func output(_ path: String, inside folder: URL) throws -> URL {
        let requested = URL(fileURLWithPath: path)
        let name = requested.lastPathComponent
        var isDirectory: ObjCBool = false
        guard !path.hasSuffix("/"), ![".", "..", "/"].contains(name),
            let root = FilesAccess.realPath(folder.path),
            let parent = FilesAccess.realPath(requested.deletingLastPathComponent().path),
            isInside(parent, root),
            FileManager.default.fileExists(atPath: parent, isDirectory: &isDirectory), isDirectory.boolValue
        else {
            throw ToolInputError("outputPath must be a new file in an existing folder inside \(folder.path).")
        }
        let destination = URL(fileURLWithPath: parent).appendingPathComponent(name)
        // A dangling symbolic link counts, so the copy can't write through it.
        guard !FilesAccess.lexists(destination.path) else {
            throw ToolInputError("The output file already exists.")
        }
        return destination
    }

    /// Whether `path` is `folder` or below it, comparing whole components so `/a/bc` is not inside `/a/b`.
    /// Both paths must already be canonical.
    static func isInside(_ path: String, _ folder: String) -> Bool {
        URL(fileURLWithPath: path).pathComponents.starts(with: URL(fileURLWithPath: folder).pathComponents)
    }
}
