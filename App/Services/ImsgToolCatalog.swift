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
    }

    private struct Catalog: Decodable {
        let fields: [String: [String]]
        let tools: [String: Operation]
    }

    private static let data: Data? = Bundle.main.url(forResource: "imsg-tools", withExtension: "json")
        .flatMap { try? Data(contentsOf: $0) }

    private static let catalog: Catalog? = data.flatMap { try? JSONDecoder().decode(Catalog.self, from: $0) }

    /// The SHA-256 of the bundled catalog. The helper compares it with its installed copy,
    /// so a helper left from another build reports that it needs installing again.
    static let digest: String? = data.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }

    /// The catalog's tools that change Messages.
    static var changeToolNames: Set<String> {
        Set(catalog?.tools.filter { !$0.value.read }.keys.map { "messages_" + $0 } ?? [])
    }

    /// The catalog's tools that delete or remove, which start off (see `MessageService.toolsOffByDefault`).
    static let removalToolNames: Set<String> = [
        "messages_chat_delete", "messages_delete_message", "messages_unsend",
        "messages_chat_leave", "messages_chat_remove_member",
    ]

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
            if let method = operation.rpc {
                properties["native_params"] = .object(
                    description: "Use the native imsg RPC parameters for \(method) instead of CLI fields.",
                    properties: [:],
                    additionalProperties: true
                )
            }
            return Tool(
                name: "messages_" + key,
                description: operation.description,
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
                try await ImsgConnection.current.call("catalog." + key, args, catalogDigest: digest)
            }
        }
    }
}
