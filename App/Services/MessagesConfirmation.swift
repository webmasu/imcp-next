import Foundation

/// The confirmation window's contents for a Messages tool that sends something to another person.
enum MessagesConfirmation {
    /// Refuses arguments that the window couldn't show as they will be sent.
    static func checkArguments(_ arguments: [String: Value]) throws {
        // The helper treats a null as no native parameters, so only an object switches to them.
        if let native = arguments["native_params"], native.objectValue == nil {
            throw ToolInputError("native_params must be an object.")
        }
        // The window can't show text that the helper reads from a file.
        if arguments["parts_file"] != nil {
            throw ToolInputError("Pass the parts inline as parts, so that they can be shown before sending.")
        }
    }

    /// One part of a multipart message, decoded as imsg will decode it,
    /// so that JSON escapes can't hide what the recipient gets.
    enum Part: Equatable {
        case text(String)
        case file(String)
    }

    /// The parts of a multipart message: text with optional formatting, or a file alone.
    /// Anything else, such as a mention, is refused, since the window couldn't show it.
    static func multipartParts(_ parts: String) throws -> [Part] {
        let refusal = ToolInputError(
            "parts must be a JSON array of objects, each with text and optionally text_formatting, or with file alone."
        )
        guard let array = try? JSONDecoder().decode([[String: Value]].self, from: Data(parts.utf8)), !array.isEmpty
        else { throw refusal }
        return try array.map { part in
            if Set(part.keys) == ["file"], let path = part["file"]?.stringValue { return .file(path) }
            guard let text = part["text"]?.stringValue, Set(part.keys).isSubset(of: ["text", "text_formatting"]) else {
                throw refusal
            }
            return .text(text)
        }
    }

    /// The fields that name who receives something, shown first so that nothing can push them out of view.
    private static let recipientFields = [
        "to", "chat", "chat_id", "chat_guid", "chat_identifier", "address", "addresses", "participants",
    ]

    /// What the person approves: each argument on its own line, recipients first,
    /// then the tool's fields in order, and the text as the body.
    ///
    /// Native parameters are shown the same way, one sanitized line per key,
    /// so their text can't draw lines that look like a recipient.
    /// A multipart message's text parts make up the body, and each file part is a line of its own,
    /// numbered by its place in the message.
    /// A URL with no text, such as an app balloon's payload, is the body, so it's shown whole.
    static func request(
        action: String,
        arguments: [String: Value],
        fields: [String],
        clientName: String?
    ) throws -> OutboundConfirmationRequest {
        let bodyField = ["text", "new_text", "question", "parts", "url"].first { arguments[$0]?.stringValue != nil }
        let parts = try bodyField == "parts" ? arguments["parts"]?.stringValue.map(multipartParts) : nil
        // The helper refuses fields that the tool doesn't list; any that it returns are shown anyway.
        let known = recipientFields + fields.filter { !recipientFields.contains($0) }
        let order = known + arguments.keys.filter { !known.contains($0) }.sorted()
        let details = order.flatMap { field -> [OutboundConfirmationRequest.Detail] in
            if field == "parts", let parts { return fileDetails(parts) }
            guard field != bodyField, let value = arguments[field] else { return [] }
            let label = field.prefix(1).uppercased() + field.dropFirst().replacingOccurrences(of: "_", with: " ")
            // One line per item, so an item that contains a comma can't look like two.
            return (value.arrayValue ?? [value]).map { .init(label: label, value: text($0)) }
        }
        var body = bodyField.flatMap { arguments[$0]?.stringValue }
        if let parts {
            let texts = parts.compactMap { part -> String? in
                guard case .text(let text) = part else { return nil }
                return text
            }
            body = texts.isEmpty ? nil : texts.joined(separator: "\n\n———\n\n")
        }
        return OutboundConfirmationRequest(action: action, clientName: clientName, details: details, body: body)
    }

    private static func fileDetails(_ parts: [Part]) -> [OutboundConfirmationRequest.Detail] {
        parts.enumerated().compactMap { index, part in
            guard case .file(let path) = part else { return nil }
            return .init(label: "Part \(index + 1) file", value: path)
        }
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
