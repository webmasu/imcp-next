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
        // The helper treats a null as no native parameters, so only an object switches to them.
        if let native = arguments["native_params"], native.objectValue == nil {
            throw ToolInputError("native_params must be an object.")
        }
        // The window can't show text that the helper reads from a file.
        if arguments["parts_file"] != nil {
            throw ToolInputError("Pass the parts inline as parts, so that they can be shown before sending.")
        }
        let connection = ImsgConnection.current
        let checked = try await connection.call(method, arguments, catalogDigest: catalogDigest, checkOnly: true)
        guard let checked = checked.objectValue else {
            throw LocalScriptError(message: "The imsg helper returned nothing to confirm, so nothing was sent.")
        }
        let request = confirmation(
            action: action,
            arguments: checked,
            fields: fields,
            clientName: ToolCallContext.clientName
        )
        return try await OutboundConfirmers.shared.approve(request) {
            try ToolSettings.checkWrite(tool, of: shared)
            return try await connection.call(method, arguments, catalogDigest: catalogDigest)
        }
    }

    /// What the person approves. See `MessagesConfirmation`.
    static func confirmation(
        action: String,
        arguments: [String: Value],
        fields: [String],
        clientName: String?
    ) -> OutboundConfirmationRequest {
        MessagesConfirmation.request(action: action, arguments: arguments, fields: fields, clientName: clientName)
    }
}
