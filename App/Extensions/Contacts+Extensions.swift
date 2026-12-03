import Contacts

/// Maps the label names that contacts tools accept to the system labels Contacts localizes.
/// Other names, raw `_$!<…>!$_` labels included, are kept as custom labels.
enum CNContactLabel {
    static func from(string: String) -> String {
        switch string.lowercased() {
        case "mobile": return CNLabelPhoneNumberMobile
        case "iphone": return CNLabelPhoneNumberiPhone
        case "applewatch": return CNLabelPhoneNumberAppleWatch
        case "main": return CNLabelPhoneNumberMain
        case "home": return CNLabelHome
        case "work": return CNLabelWork
        case "school": return CNLabelSchool
        case "other": return CNLabelOther
        case "homefax": return CNLabelPhoneNumberHomeFax
        case "workfax": return CNLabelPhoneNumberWorkFax
        case "otherfax": return CNLabelPhoneNumberOtherFax
        case "pager": return CNLabelPhoneNumberPager
        case "icloud": return CNLabelEmailiCloud
        default: return string
        }
    }
}

extension CNMutableContact {
    /// The fields `populate(from:otherKeys:)` applies.
    static let editableFields = [
        "givenName", "familyName", "organizationName", "jobTitle",
        "phoneNumbers", "emailAddresses", "postalAddresses", "birthday",
    ]

    static let addressFields = ["street", "city", "state", "postalCode", "country"]

    /// The values one request puts under one label of a phone or email list.
    private struct LabelChange {
        let label: String
        let values: [String]
        /// Whether the values replace every entry with the label, or only the first one.
        let replacingAll: Bool
    }

    /// Applies the fields in `arguments` and leaves every field they omit as it is.
    /// Phone numbers, email addresses and postal addresses change only under the labels passed,
    /// because contacts_update promises a partial update and these lists sync to every linked account.
    /// Every argument is checked before anything changes, so an invalid one leaves the contact as it was.
    /// - Parameter otherKeys: Argument keys the calling tool reads itself, such as `identifier`.
    func populate(from arguments: [String: Value], otherKeys: Set<String> = []) throws {
        // A misspelled or read-side name such as `telephone` would otherwise be ignored
        // while the tool reports success.
        let accepted = Self.editableFields + otherKeys.sorted()
        if let unknown = arguments.keys.sorted().first(where: { !accepted.contains($0) }) {
            throw ToolInputError("Unknown field \(unknown). Use \(accepted.joined(separator: ", ")).")
        }
        let givenName = try Self.text(arguments, "givenName")
        let familyName = try Self.text(arguments, "familyName")
        let organizationName = try Self.text(arguments, "organizationName")
        let jobTitle = try Self.text(arguments, "jobTitle")
        let phoneChanges = try Self.labeledTexts(arguments["phoneNumbers"], field: "phoneNumbers")
        let emailChanges = try Self.labeledTexts(arguments["emailAddresses"], field: "emailAddresses")
        let addressChanges = try Self.labeledAddresses(arguments["postalAddresses"])
        let birthday = try Self.birthday(arguments["birthday"])

        if let givenName { self.givenName = givenName }
        if let familyName { self.familyName = familyName }
        if let organizationName { self.organizationName = organizationName }
        if let jobTitle { self.jobTitle = jobTitle }
        if !phoneChanges.isEmpty {
            phoneNumbers = phoneChanges.reduce(phoneNumbers) { entries, change in
                Self.merging(
                    entries,
                    label: change.label,
                    values: change.values.map { CNPhoneNumber(stringValue: $0) },
                    replacingAll: change.replacingAll
                )
            }
        }
        if !emailChanges.isEmpty {
            emailAddresses = emailChanges.reduce(emailAddresses) { entries, change in
                Self.merging(
                    entries,
                    label: change.label,
                    values: change.values.map { $0 as NSString },
                    replacingAll: change.replacingAll
                )
            }
        }
        if !addressChanges.isEmpty {
            postalAddresses = addressChanges.reduce(postalAddresses) { entries, change in
                Self.merging(entries, label: change.label, fields: change.fields)
            }
        }
        if let birthday { self.birthday = birthday }
    }

    private static func text(_ arguments: [String: Value], _ key: String) throws -> String? {
        switch arguments[key] {
        case nil, .null?: return nil
        case .string(let text)?: return text
        default: throw ToolInputError("\(key) must be a string.")
        }
    }

    /// Splits `{label: value}` into entries sorted by key, each with its Contacts label.
    /// Decoding has already lost the request's order, so sorting keeps the saved order the same on every run.
    private static func labeledEntries(
        _ value: Value?,
        field: String
    ) throws -> [(key: String, label: String, value: Value)] {
        switch value {
        case nil, .null?:
            return []
        case .object(let entries)?:
            var seen = Set<String>()
            return try entries.sorted { $0.key < $1.key }.map { key, entry in
                let label = CNContactLabel.from(string: key)
                // "mobile" and "Mobile" name the same label, and which one should win is unclear.
                guard seen.insert(label).inserted else {
                    throw ToolInputError("\(field) names the label \(key) twice.")
                }
                return (key, label, entry)
            }
        default:
            throw ToolInputError("\(field) must be an object keyed by label.")
        }
    }

    /// Reads `{label: string or [string]}`. A blank string or null removes the label.
    private static func labeledTexts(_ value: Value?, field: String) throws -> [LabelChange] {
        try labeledEntries(value, field: field).map { key, label, entry in
            switch entry {
            case .null:
                return LabelChange(label: label, values: [], replacingAll: true)
            case .string(let text):
                let isBlank = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                return LabelChange(label: label, values: isBlank ? [] : [text], replacingAll: isBlank)
            case .array(let items):
                let texts = try items.map { item in
                    guard case .string(let text) = item,
                        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    else { throw ToolInputError("\(field).\(key) must list nonempty strings.") }
                    return text
                }
                return LabelChange(label: label, values: texts, replacingAll: true)
            default:
                throw ToolInputError("\(field).\(key) must be a string or an array of strings.")
            }
        }
    }

    /// Reads `{label: {street, city, …} or null}`. Null removes the label.
    /// An empty object is refused: it would read as "change nothing", but it named no field to change.
    private static func labeledAddresses(_ value: Value?) throws -> [(label: String, fields: [String: String])] {
        try labeledEntries(value, field: "postalAddresses").map { key, label, entry in
            switch entry {
            case .null:
                return (label, [:])
            case .object(let data):
                guard !data.isEmpty else {
                    throw ToolInputError("postalAddresses.\(key) names no field. Pass null to remove the address.")
                }
                var fields: [String: String] = [:]
                for (name, field) in data.sorted(by: { $0.key < $1.key }) {
                    guard addressFields.contains(name) else {
                        throw ToolInputError(
                            "postalAddresses.\(key) has no field \(name). Use \(addressFields.joined(separator: ", "))."
                        )
                    }
                    switch field {
                    case .null: fields[name] = ""
                    case .string(let text): fields[name] = text
                    default: throw ToolInputError("postalAddresses.\(key).\(name) must be a string.")
                    }
                }
                return (label, fields)
            default:
                throw ToolInputError("postalAddresses.\(key) must be an object or null.")
            }
        }
    }

    private static func birthday(_ value: Value?) throws -> DateComponents? {
        guard let value, value != .null else { return nil }
        guard case .object(let data) = value,
            case .int(let day)? = data["day"], (1 ... 31).contains(day),
            case .int(let month)? = data["month"], (1 ... 12).contains(month)
        else {
            throw ToolInputError("birthday needs a whole-number day from 1 to 31 and month from 1 to 12.")
        }
        var components = DateComponents()
        components.day = day
        components.month = month
        switch data["year"] {
        case nil, .null?: break
        case .int(let year)?: components.year = year
        default: throw ToolInputError("birthday.year must be a whole number.")
        }
        return components
    }

    /// Puts `values` under `label` and keeps every other entry with its identifier and position.
    /// With `replacingAll`, entries with the label beyond the given values are removed;
    /// otherwise only the first entry with the label changes. Values without an entry are appended.
    private static func merging<V: NSCopying & NSSecureCoding>(
        _ entries: [CNLabeledValue<V>],
        label: String,
        values: [V],
        replacingAll: Bool
    ) -> [CNLabeledValue<V>] {
        var result = entries
        let matches = result.indices.filter { result[$0].label == label }
        for (index, value) in zip(matches, values) {
            result[index] = result[index].settingValue(value)
        }
        if replacingAll {
            for index in matches.dropFirst(values.count).reversed() {
                result.remove(at: index)
            }
        }
        result += values.dropFirst(matches.count).map { CNLabeledValue<V>(label: label, value: $0) }
        return result
    }

    /// Changes the given fields of the first address with `label`, or adds an address.
    /// Empty `fields` removes every address with the label.
    private static func merging(
        _ entries: [CNLabeledValue<CNPostalAddress>],
        label: String,
        fields: [String: String]
    ) -> [CNLabeledValue<CNPostalAddress>] {
        guard !fields.isEmpty else { return entries.filter { $0.label != label } }
        let index = entries.firstIndex { $0.label == label }
        if index == nil, fields.values.allSatisfy(\.isEmpty) { return entries }
        // Starting from the stored address keeps the fields the request leaves out,
        // including ones tools cannot set, such as subLocality.
        let address =
            index.flatMap { entries[$0].value.mutableCopy() as? CNMutablePostalAddress }
            ?? CNMutablePostalAddress()
        if let street = fields["street"] { address.street = street }
        if let city = fields["city"] { address.city = city }
        if let state = fields["state"] { address.state = state }
        if let postalCode = fields["postalCode"] { address.postalCode = postalCode }
        if let country = fields["country"], country != address.country {
            address.country = country
            // The stored ISO code would contradict the new country name.
            address.isoCountryCode = ""
        }
        var result = entries
        if let index {
            result[index] = result[index].settingValue(address)
        } else {
            result.append(CNLabeledValue(label: label, value: address))
        }
        return result
    }
}
