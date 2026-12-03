import Foundation

struct ImsgConnection {
    enum Mode: String {
        case vm = "imsg-vm"
        case local, ssh

        init?(rawValue: String) {
            switch rawValue {
            case "lume", "imsg-vm": self = .vm
            case "local": self = .local
            case "ssh": self = .ssh
            default: return nil
            }
        }
    }

    static let modeKey = "imsgConnectionMode"
    static let hostKey = "imsgSSHHost"
    static let localPathKey = "imsgLocalPath"
    /// The only folder whose files imsg and imsg-vm may read for a send.
    /// The bridge script enforces it, since it runs outside the App Sandbox.
    static let filesFolderKey = "imsgFilesFolder"
    let mode: Mode
    let target: String

    static var current: Self {
        let defaults = UserDefaults.standard
        let mode = defaults.string(forKey: modeKey).flatMap(Mode.init) ?? .vm
        return Self(mode: mode, target: defaults.string(forKey: mode == .local ? localPathKey : hostKey) ?? "")
    }

    func check() async throws -> String {
        let status = try await call("status", [:]).objectValue
        guard status?["protocol_version"]?.intValue == 1,
            status?["database"]?.objectValue?["ready"]?.boolValue == true
        else {
            throw LocalScriptError(message: "Connected, but imsg protocol v1 or the Messages database is unavailable.")
        }
        let version = status?["version"]?.stringValue ?? "unknown"
        let bridgeReady = status?["bridge"]?.objectValue?["ready"]?.boolValue == true
        return "imsg \(version) · database ready · bridge \(bridgeReady ? "ready" : "offline")"
    }

    /// Calls the helper. With `checkOnly`, the helper runs only its checks
    /// and returns the parameters that imsg would get, without running imsg.
    func call(
        _ method: String,
        _ params: [String: Value],
        catalogDigest: String? = nil,
        checkOnly: Bool = false
    ) async throws -> Value {
        try Self.checkInstalledHelper()
        var request: [String: Value] = [
            "method": .string((checkOnly ? "check:" : "") + method), "params": .object(params),
        ]
        if let catalogDigest { request["catalog_sha256"] = .string(catalogDigest) }
        if let folder = UserDefaults.standard.string(forKey: Self.filesFolderKey), !folder.isEmpty {
            request["files_folder"] = .string(folder)
        }
        return try await LocalScript.call("imcp-imsg", arguments: [mode.rawValue, target], request: .object(request))
    }

    /// Throws unless the installed helper is the one this build expects, before it can run.
    /// Every call checks, so Test Connection and the basic tools catch an outdated helper too.
    private static func checkInstalledHelper() throws {
        guard let files = ImsgToolCatalog.helperFiles,
            LocalScript.changedFiles(files, in: try LocalScript.directory()).isEmpty
        else {
            throw LocalScriptError(
                message:
                    "The imsg helper isn't installed or doesn't match this iMCP build. Run Scripts/install-imsg-connection.sh."
            )
        }
    }
}
