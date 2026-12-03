import Foundation

/// The confirmation window's contents for a Messages tool that sends something to another person.
enum MessagesConfirmation {
    /// The fields that name who receives something, shown first so that nothing can push them out of view.
    private static let recipientFields = [
        "to", "chat", "chat_id", "chat_guid", "chat_identifier", "address", "addresses", "participants",
    ]

    /// What the person approves: each argument on its own line, recipients first,
    /// then the tool's fields in order, and the text as the body.
    ///
    /// Native parameters are shown the same way, one sanitized line per key,
    /// so their text can't draw lines that look like a recipient.
    static func request(
        action: String,
        arguments: [String: Value],
        fields: [String],
        clientName: String?
    ) -> OutboundConfirmationRequest {
        let bodyField = ["text", "new_text", "question", "parts"].first { arguments[$0]?.stringValue != nil }
        // The helper refuses fields that the tool doesn't list; any that it returns are shown anyway.
        let known = recipientFields + fields.filter { !recipientFields.contains($0) }
        let order = known + arguments.keys.filter { !known.contains($0) }.sorted()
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
