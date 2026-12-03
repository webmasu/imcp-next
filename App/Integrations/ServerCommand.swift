import AppKit

/// The server command that STDIO clients start.
enum ServerCommand {
    static var path: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/imcp-server").path
    }

    static func copy() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(path, forType: .string)
        _ = NSSound.play(.pop)
    }
}
