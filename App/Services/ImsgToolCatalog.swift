import CryptoKit
import Foundation
import JSONSchema
import OrderedCollections

enum ImsgToolCatalog {

    private struct Operation: Decodable {
        let read: Bool
        let description: String
        let fields: [String]
        let required: [String]?
        let rpc: String?
        /// For a tool that sends something to another person,
        /// what the person approves first, such as "Send Message".
        let outbound: String?
        /// Whether the tool deletes or removes something.
        let removes: Bool?
    }

    private struct Catalog: Decodable {
        let fields: [String: [String]]
        let tools: [String: Operation]
        /// The SHA-256 of each script that Scripts/install-imsg-connection.sh installs.
        let helper: [String: String]
    }

    /// The fields that name a file for imsg to read, as in the helper's `FILE_FIELDS`.
    private static let fileFields: Set<String> = ["file", "photo", "parts_file", "format_file"]

    private static let data: Data? = Bundle.main.url(forResource: "imsg-tools", withExtension: "json")
        .flatMap { try? Data(contentsOf: $0) }

    private static let catalog: Catalog? = data.flatMap { try? JSONDecoder().decode(Catalog.self, from: $0) }

    /// The SHA-256 of the bundled catalog. The helper compares it with its installed copy,
    /// so a helper left from another build reports that it needs installing again.
    static let digest: String? = data.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }

    /// The files that Scripts/install-imsg-connection.sh installs, with the SHA-256 that this build expects.
    ///
    /// The app checks them before it starts the helper:
    /// a helper from another build could lack a check, such as the folder that limits files to send,
    /// so it can't be trusted to report that it's out of date.
    static let helperFiles: [String: String]? = catalog.flatMap { catalog in
        digest.map { catalog.helper.merging(["imsg-tools.json": $0]) { $1 } }
    }

    /// The catalog's tools that change Messages.
    static var changeToolNames: Set<String> { names { !$0.read } }

    /// The catalog's tools that delete or remove, which start off (see `MessageService.toolsOffByDefault`).
    /// The catalog marks them, so a tool added with a new imsg can't start on by being left off a list here.
    static let removalToolNames: Set<String> = names { $0.removes == true }

    private static func names(where include: (Operation) -> Bool) -> Set<String> {
        Set(catalog?.tools.filter { include($0.value) }.keys.map { "messages_" + $0 } ?? [])
    }

    static var tools: [Tool] {
        guard let catalog else { return [] }
        return catalog.tools.keys.sorted().compactMap { key -> Tool? in
            guard let operation = catalog.tools[key] else { return nil }
            var properties = OrderedDictionary<String, JSONSchema>()
            for field in operation.fields {
                guard let info = catalog.fields[field], info.count == 2 else { return nil }
                let description = info[1]
                switch info[0] {
                case "string": properties[field] = .string(description: description)
                case "boolean": properties[field] = .boolean(description: description)
                case "integer": properties[field] = .integer(description: description)
                case "number": properties[field] = .number(description: description)
                case "array": properties[field] = .array(description: description, items: .string())
                default: return nil
                }
            }
            var description = operation.description
            if let method = operation.rpc {
                // The helper refuses native_params for these with imsg and imsg-vm,
                // since a native method's own keys could name a file outside the chosen folder.
                let sendsFiles = !fileFields.isDisjoint(with: operation.fields)
                properties["native_params"] = .object(
                    description: "Use the native imsg RPC parameters for \(method) instead of CLI fields."
                        + (sendsFiles ? " Only over SSH: with imsg and imsg-vm, use the typed fields." : ""),
                    properties: [:],
                    additionalProperties: true
                )
                // The schema can't mark these required, since native_params may replace them.
                if let required = operation.required, !required.isEmpty {
                    description += " Requires \(required.joined(separator: ", ")) unless native_params is used."
                }
            }
            if operation.outbound != nil {
                description += " The user approves it in a window on the Mac first."
            }
            let name = "messages_" + key
            let method = "catalog." + key
            let action = operation.outbound
            let fields = operation.fields
            return Tool(
                name: name,
                description: description,
                inputSchema: .object(
                    properties: properties,
                    required: operation.rpc == nil ? operation.required ?? [] : [],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "imsg " + key.replacingOccurrences(of: "_", with: " "),
                    readOnlyHint: operation.read,
                    destructiveHint: operation.read ? false : nil,
                    openWorldHint: !operation.read
                )
            ) { args in
                guard let action else {
                    return try await ImsgConnection.current.call(method, args, catalogDigest: digest)
                }
                return try await MessageService.send(
                    name,
                    action: action,
                    method: method,
                    args,
                    fields: fields,
                    catalogDigest: digest
                )
            }
        }
    }
}
