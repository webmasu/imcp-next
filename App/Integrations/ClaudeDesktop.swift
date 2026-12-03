import AppKit
import Foundation
import OSLog

private let log = Logger.integration("claude-desktop")
private let defaultConfigURL = ClaudeDesktopSettings.defaultURL()
private let configBookmarkKey = "me.mattt.iMCP.claudeConfigBookmark"

enum ClaudeDesktop {
    enum Error: LocalizedError {
        case noLocationSelected
        case settingsFolderMissing
        case wrongLocation

        var errorDescription: String? {
            switch self {
            case .noLocationSelected:
                return "No location selected to save config"
            case .settingsFolderMissing:
                return "Claude Desktop has not created its settings folder yet. "
                    + "Open Claude Desktop once, then set up iMCP again."
            case .wrongLocation:
                return "Claude Desktop reads its servers only from \(defaultConfigURL.path), "
                    + "so iMCP did not save its settings anywhere else. Choose that file to set up iMCP."
            }
        }
    }

    @MainActor
    static func showConfigurationPanel() {
        do {
            let bookmarkedURL = bookmarkedConfigURL()
            let configURL = bookmarkedURL ?? defaultConfigURL
            let alert = NSAlert()
            alert.messageText = "Set Up iMCP Server"
            // The command shows which copy of iMCP the client will start.
            alert.informativeText = """
                This will set up the iMCP server in Claude Desktop. \
                iMCP identifies Claude Desktop by its code signature.

                Location: \(configURL.path)
                Server command: \(ServerCommand.path)

                Your other servers won't be affected. \
                An iMCP entry that is already there, including one from another copy of iMCP, \
                will start this copy.
                """

            alert.addButton(withTitle: "Set Up")
            alert.addButton(withTitle: "Cancel")

            NSApp.activate(ignoringOtherApps: true)

            let alertResponse = alert.runModal()
            if alertResponse == .alertFirstButtonReturn {
                log.debug("User clicked Save, updating configuration")

                try updateConfig(at: configURL, hasBookmark: bookmarkedURL != nil) { url in
                    try ClaudeDesktopSettings.update(
                        at: url,
                        command: ServerCommand.path
                    )
                }
                log.notice("Configuration updated successfully")
            } else {
                log.debug("User cancelled configuration update")
            }
        } catch ClaudeDesktop.Error.noLocationSelected {
            // Cancelling the panel is the person's choice, not an error.
            log.debug("User cancelled the save panel")
        } catch {
            log.error("Error configuring Claude Desktop: \(error.localizedDescription)")
            let alert = NSAlert()
            alert.messageText = "Configuration Error"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .critical
            alert.runModal()
        }
    }
}

private func getSecurityScopedConfigURL() throws -> URL? {
    log.debug("Attempting to get security-scoped config URL")
    guard let bookmarkData = UserDefaults.standard.data(forKey: configBookmarkKey) else {
        log.debug("No bookmark data found in UserDefaults")
        return nil
    }

    var isStale = false
    let url = try URL(
        resolvingBookmarkData: bookmarkData,
        options: .withSecurityScope,
        relativeTo: nil,
        bookmarkDataIsStale: &isStale
    )

    if isStale {
        log.debug("Bookmark data is stale but URL was resolved: \(url.path). Attempting to use it.")
        // We will still return the URL and let the caller try to use it and refresh the bookmark.
    }

    log.debug("Successfully retrieved security-scoped URL: \(url.path)")
    return url
}

/// The bookmarked configuration file, when it is Claude Desktop's own file.
///
/// Earlier versions bookmarked any location chosen in the save panel,
/// and every later setup wrote there without asking.
/// A bookmark to another file is removed, so that setup asks for the right one again.
private func bookmarkedConfigURL() -> URL? {
    guard let url = try? getSecurityScopedConfigURL() else { return nil }
    guard ClaudeDesktopSettings.isDefaultLocation(url) else {
        log.notice("Removing the bookmark to a file that Claude Desktop does not read: \(url.path)")
        UserDefaults.standard.removeObject(forKey: configBookmarkKey)
        return nil
    }
    return url
}

private func saveSecurityScopedAccess(for url: URL) throws {
    log.debug("Creating security-scoped bookmark for URL: \(url.path)")
    let bookmarkData = try url.bookmarkData(
        options: .withSecurityScope,
        includingResourceValuesForKeys: nil,
        relativeTo: nil
    )
    UserDefaults.standard.set(bookmarkData, forKey: configBookmarkKey)
    log.debug("Successfully saved security-scoped bookmark")
}

@MainActor
private func updateConfig(at url: URL, hasBookmark: Bool, write: (URL) throws -> Void) throws {
    let accessing = hasBookmark && url.startAccessingSecurityScopedResource()
    defer {
        if accessing { url.stopAccessingSecurityScopedResource() }
    }

    func save(to destination: URL) throws {
        try write(destination)
        do {
            try saveSecurityScopedAccess(for: destination)
        } catch {
            log.error("Saved configuration but could not save its bookmark: \(error.localizedDescription)")
        }
    }

    if accessing || FileManager.default.isWritableFile(atPath: url.path) {
        do {
            try save(to: url)
            return
        } catch let error as CocoaError
            where error.code == .fileWriteNoPermission || error.code == .fileReadNoPermission
        {
            log.debug("Requesting permission to access the configuration")
        }
    }

    // A panel cannot open in a folder that does not exist yet,
    // and a file saved anywhere else does nothing for Claude Desktop.
    guard FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path) else {
        throw ClaudeDesktop.Error.settingsFolderMissing
    }

    let savePanel = NSSavePanel()
    // For an existing file, macOS asks whether to replace it, though iMCP only adds its server.
    savePanel.message =
        FileManager.default.fileExists(atPath: url.path)
        ? "Click Set Up. When macOS asks whether to replace the file, click Replace: "
            + "iMCP adds its server to the file and keeps your other servers."
        : "Click Set Up to create the file that Claude Desktop reads."
    savePanel.prompt = "Set Up"
    savePanel.allowedContentTypes = [.json]
    savePanel.directoryURL = url.deletingLastPathComponent()
    savePanel.nameFieldStringValue = url.lastPathComponent
    savePanel.canCreateDirectories = true
    savePanel.showsHiddenFiles = false

    guard savePanel.runModal() == .OK, let selectedURL = savePanel.url else {
        log.debug("No location selected to save configuration")
        throw ClaudeDesktop.Error.noLocationSelected
    }
    guard ClaudeDesktopSettings.isDefaultLocation(selectedURL) else {
        log.error("Refusing to save the configuration to \(selectedURL.path)")
        throw ClaudeDesktop.Error.wrongLocation
    }

    try save(to: selectedURL)
}
