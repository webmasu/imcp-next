import AppKit
import Foundation
import OSLog

private let log = Logger.integration("chatgpt")
private let codexDirectoryURL = FileManager.userHomeDirectoryURL.appendingPathComponent(".codex")
private let defaultConfigURL = codexDirectoryURL.appendingPathComponent("config.toml")

/// One-click setup for the ChatGPT desktop app, through the file that it reads.
///
/// OpenAI documents that the desktop app, the CLI, and the IDE extension share
/// `~/.codex/config.toml`, where each MCP server is a `[mcp_servers.<name>]` table
/// with a `command`. The app's own `codex` URL scheme has no documented
/// add-server form, so no deep link is used.
///
/// The edit itself is in `ChatGPTConfig`: parse with swift-toml, edit the text
/// as little as possible, and parse the result again before writing.
/// swift-toml encodes and decodes Codable values, but it has no
/// format-preserving document, so re-serializing the file would lose its
/// comments and formatting. The text edit keeps them.
///
/// iMCP is sandboxed, so the person picks the `.codex` folder in a panel that
/// opens in it. A grant for the file alone would not cover a new backup next to it,
/// and a file panel would accept any file, including an earlier backup.
/// An edit that changes nothing writes nothing.
/// Otherwise the original is copied to a new backup next to it,
/// `config.toml.imcp-backup` or a numbered copy, and the new contents go in
/// with an atomic write.
/// The file is read once more just before it is replaced,
/// and the edit stops when it changed.
enum ChatGPT {
    enum Error: LocalizedError {
        case noLocationSelected
        case codexFolderMissing

        var errorDescription: String? {
            switch self {
            case .noLocationSelected: "No location selected to save config"
            case .codexFolderMissing:
                "The ~/.codex folder does not exist yet, so iMCP cannot add its server there. "
                    + "Open a Codex conversation in ChatGPT once, then set up iMCP again. "
                    + "Or add iMCP in ChatGPT instead: open ChatGPT Settings > MCP servers, "
                    + "add a STDIO server named iMCP, and paste the server command."
            }
        }
    }

    static func showConfigurationPanel() {
        let alert = NSAlert()
        alert.messageText = "Set Up iMCP in ChatGPT"
        // The command shows which copy of iMCP the client will start.
        alert.informativeText = """
            This will add the iMCP server to the configuration file that ChatGPT reads.

            Location: \(defaultConfigURL.path)
            Server command: \(ServerCommand.path)

            Your other servers won't be affected. An iMCP entry that is already there, including one from another copy of iMCP, will start this copy. iMCP first keeps a copy of the file as config.toml.imcp-backup, or as a numbered copy when that backup already exists. Next, choose the .codex folder so that iMCP can edit the file.
            """
        alert.addButton(withTitle: "Set Up")
        alert.addButton(withTitle: "Cancel")

        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else {
            log.debug("User cancelled ChatGPT configuration")
            return
        }

        do {
            let (configURL, result) = try chooseAndWriteConfig()
            log.notice("ChatGPT configuration updated successfully")
            showResult(result, at: configURL)
        } catch Error.noLocationSelected {
            // Cancelling the panel is the person's choice, not an error.
            log.debug("User cancelled the folder panel")
        } catch {
            log.error("Error configuring ChatGPT: \(error.localizedDescription)")
            let errorAlert = NSAlert()
            errorAlert.messageText = "Configuration Error"
            errorAlert.alertStyle = .critical
            if error is ChatGPTConfig.ConfigError || (error as? Error) == .codexFolderMissing {
                // Point to ChatGPT's own settings, with the command ready to paste.
                errorAlert.informativeText =
                    "\(error.localizedDescription)\n\nServer command:\n\(ServerCommand.path)"
                errorAlert.addButton(withTitle: "Copy Server Command")
                errorAlert.addButton(withTitle: "OK")
                if errorAlert.runModal() == .alertFirstButtonReturn {
                    ServerCommand.copy()
                }
            } else {
                errorAlert.informativeText = error.localizedDescription
                errorAlert.runModal()
            }
        }
    }

    /// Edits `config.toml` in the folder that the person chooses.
    private static func chooseAndWriteConfig() throws -> (URL, ChatGPTConfig.FileUpdate) {
        let folderURL = try pickCodexFolder()
        let scoped = folderURL.startAccessingSecurityScopedResource()
        defer { if scoped { folderURL.stopAccessingSecurityScopedResource() } }
        let configURL = folderURL.appendingPathComponent(defaultConfigURL.lastPathComponent)
        let result = try ChatGPTConfig.updateFile(at: configURL, command: ServerCommand.path)
        log.debug("ChatGPT configuration result: \(String(describing: result))")
        return (configURL, result)
    }

    /// Asks for the `.codex` folder in a panel that opens in it, so that Set Up chooses it.
    private static func pickCodexFolder() throws -> URL {
        // A panel cannot open in a folder that does not exist yet,
        // and a file anywhere else does nothing for ChatGPT.
        guard FileManager.default.fileExists(atPath: codexDirectoryURL.path) else {
            throw Error.codexFolderMissing
        }
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.message = "Click Set Up to let iMCP edit config.toml in this .codex folder."
        panel.prompt = "Set Up"
        panel.directoryURL = codexDirectoryURL
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.showsHiddenFiles = true
        guard panel.runModal() == .OK, let url = panel.url else {
            throw Error.noLocationSelected
        }
        let isCodexFolder = url.resolvingSymlinksInPath().path == codexDirectoryURL.resolvingSymlinksInPath().path
        guard isCodexFolder || confirmOtherFolder(url) else {
            throw Error.noLocationSelected
        }
        return url
    }

    /// Whether the person still wants another folder, for example one that CODEX_HOME names.
    private static func confirmOtherFolder(_ url: URL) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Use Another Folder?"
        alert.informativeText = """
            ChatGPT reads \(defaultConfigURL.path). \
            iMCP would edit \(url.appendingPathComponent(defaultConfigURL.lastPathComponent).path) instead, \
            which ChatGPT reads only when CODEX_HOME names that folder.
            """
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Use This Folder")
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// Names the file that changed, and its backup, so that the person sees where the edit went.
    private static func showResult(_ result: ChatGPTConfig.FileUpdate, at url: URL) {
        let alert = NSAlert()
        switch result {
        case .unchanged:
            alert.messageText = "iMCP Is Already Set Up"
            alert.informativeText = """
                \(url.path) already starts this copy of iMCP, so iMCP left it unchanged. \
                If ChatGPT does not list iMCP, restart ChatGPT.
                """
        case .updated(let backup):
            alert.messageText = "iMCP Is Set Up in ChatGPT"
            var text = "iMCP added its server to \(url.path)."
            if let backup {
                text += "\n\nThe earlier file is kept as \(backup.path)."
            }
            text += "\n\nRestart ChatGPT so that it starts iMCP."
            alert.informativeText = text
        }
        alert.runModal()
    }
}
