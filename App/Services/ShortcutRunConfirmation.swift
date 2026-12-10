import Foundation

/// What `shortcuts_run` asks before it runs a shortcut.
///
/// A shortcut can do anything that Shortcuts can,
/// so the person approves each run in iMCP's confirmation window.
/// The text input is the window's body, shown whole, as the shortcut will get it.
enum ShortcutRunConfirmation {
    static func request(
        name: String,
        input: String?,
        inputPath: String?,
        outputPath: String?,
        clientName: String?
    ) -> OutboundConfirmationRequest {
        var details: [OutboundConfirmationRequest.Detail] = [.init(label: "Shortcut", value: name)]
        if let inputPath {
            details.append(.init(label: "Input File", value: inputPath, isIdentifier: true))
        }
        if let outputPath {
            details.append(.init(label: "Output File", value: outputPath, isIdentifier: true))
        }
        return OutboundConfirmationRequest(
            action: "Run Shortcut",
            clientName: clientName,
            details: details,
            body: input?.isEmpty == false ? input : nil
        )
    }
}
