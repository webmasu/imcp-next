import Foundation
import JSONSchema

final class MessageService: Service {
    /// Sending and changing Messages are new in iMCP Next, so they start off.
    var writesEnabledByDefault: Bool { false }

    /// Deleting chats and messages, unsending, and leaving or removing from groups start off
    /// even while changes are allowed.
    var toolsOffByDefault: Set<String> { ImsgToolCatalog.removalToolNames }

    static let shared = MessageService()

    private let limit = JSONSchema.integer(description: "Maximum rows (1 to 100)", minimum: 1, maximum: 100)
    private let chatID = JSONSchema.integer(description: "Numeric chat ID from messages_chats", minimum: 1)

    var tools: [Tool] { return basicTools + ImsgToolCatalog.tools }

    @ToolBuilder private var basicTools: [Tool] {
        Tool(
            name: "messages_chats",
            description: "List conversations via imsg. Use a returned chat ID to read its history.",
            inputSchema: .object(
                properties: [
                    "limit": limit,
                    "unread_only": .boolean(description: "Only return chats with unread messages"),
                ],
                additionalProperties: false
            ),
            annotations: .init(title: "List Conversations", readOnlyHint: true)
        ) { try await ImsgConnection.current.call("chats.list", $0) }

        Tool(
            name: "messages_history",
            description: "Read messages in one conversation, newest first. Attachments are returned as metadata.",
            inputSchema: .object(
                properties: [
                    "chat_id": chatID, "limit": limit,
                    "start": .string(description: "Start of date range (ISO 8601)"),
                    "end": .string(description: "End of date range (ISO 8601)"),
                    "participants": .array(description: "Phone numbers or email handles", items: .string()),
                    "attachments": .boolean(description: "Include attachment metadata"),
                ],
                required: ["chat_id"],
                additionalProperties: false
            ),
            annotations: .init(title: "Read Conversation", readOnlyHint: true)
        ) { try await ImsgConnection.current.call("messages.history", $0) }

        Tool(
            name: "messages_search",
            description: "Search message text across conversations via imsg.",
            inputSchema: .object(
                properties: [
                    "query": .string(description: "Text to search for"),
                    "match": .string(description: "contains (default) or exact"), "limit": limit,
                ],
                required: ["query"],
                additionalProperties: false
            ),
            annotations: .init(title: "Search Messages", readOnlyHint: true)
        ) { try await ImsgConnection.current.call("messages.search", $0) }

        Tool(
            name: "messages_send",
            description:
                "Send text, an attachment or both. Supply one recipient or chat selector. The user approves each send in a window on the Mac. Check history after an uncertain result before sending again.",
            inputSchema: .object(
                properties: [
                    "to": .string(description: "Recipient phone number or email"),
                    "chat_id": chatID,
                    "text": .string(description: "Message body"),
                    "file": .string(
                        description:
                            "Absolute path. For imsg and imsg-vm, a file inside the folder chosen in Settings > Messages. For SSH, a file on the remote Mac."
                    ),
                    "chat_identifier": .string(), "chat_guid": .string(), "region": .string(),
                    "allow_sms_fallback": .boolean(),
                    "service": .string(description: "For a direct recipient: auto, imessage, or sms"),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Send Text and Attachments",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false,
                openWorldHint: true
            )
        ) { try await Self.send("messages_send", action: "Send Message", method: "send", $0, fields: Self.sendFields) }
    }

    /// The fields of `messages_send`, in the order that its confirmation shows them.
    private static let sendFields = [
        "to", "chat_id", "chat_identifier", "chat_guid", "service", "region", "allow_sms_fallback", "file", "text",
    ]
}

// MARK: - Sending to another person

extension MessageService {
    /// Sends something to another person once the person approves it in a window.
    ///
    /// The helper checks the request first, so the person is never asked about a send that would fail
    /// those checks, and the window shows a file at the path that the helper resolved.
    /// The tool's switches are checked again after the window, which can stay up for 50 seconds.
    static func send(
        _ tool: String,
        action: String,
        method: String,
        _ arguments: [String: Value],
        fields: [String],
        catalogDigest: String? = nil
    ) async throws -> Value {
        let connection = ImsgConnection.current
        let checked = try await connection.call(method, arguments, catalogDigest: catalogDigest, checkOnly: true)
        guard let checked = checked.objectValue else {
            throw LocalScriptError(message: "The imsg helper returned nothing to confirm, so nothing was sent.")
        }
        let request = confirmation(
            action: action,
            arguments: checked,
            isNative: arguments["native_params"] != nil,
            fields: fields,
            clientName: ToolCallContext.clientName
        )
        return try await OutboundConfirmers.shared.approve(request) {
            try ToolSettings.checkWrite(tool, of: shared)
            return try await connection.call(method, arguments, catalogDigest: catalogDigest)
        }
    }

    /// What the person approves: each argument on its own line in the tool's field order,
    /// and the text as the body.
    ///
    /// Native parameters are shown whole, as JSON, since their keys differ by method.
    static func confirmation(
        action: String,
        arguments: [String: Value],
        isNative: Bool,
        fields: [String],
        clientName: String?
    ) -> OutboundConfirmationRequest {
        if isNative {
            return OutboundConfirmationRequest(
                action: action,
                clientName: clientName,
                details: [],
                body: json(.object(arguments))
            )
        }
        let bodyField = ["text", "new_text", "question", "parts"].first { arguments[$0]?.stringValue != nil }
        // The helper refuses fields that the tool doesn't list; any that it returns are shown anyway.
        let order = fields + arguments.keys.filter { !fields.contains($0) }.sorted()
        let details = order.filter { $0 != bodyField }.flatMap { field -> [OutboundConfirmationRequest.Detail] in
            guard let value = arguments[field] else { return [] }
            let label = field.prefix(1).uppercased() + field.dropFirst().replacingOccurrences(of: "_", with: " ")
            // One line per item, so an item that contains a comma can't look like two.
            return (value.arrayValue ?? [value]).map { .init(label: label, value: text($0)) }
        }
        return OutboundConfirmationRequest(
            action: action,
            clientName: clientName,
            details: details,
            body: bodyField.flatMap { arguments[$0]?.stringValue }
        )
    }

    private static func text(_ value: Value) -> String {
        switch value {
        case .string(let string): string
        case .bool(let flag): flag ? "Yes" : "No"
        case .int(let number): String(number)
        case .double(let number): String(number)
        default: json(value)
        }
    }

    private static func json(_ value: Value) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        // Fall back to a plain description, so the window never hides what is sent.
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? String(describing: value)
    }
}
