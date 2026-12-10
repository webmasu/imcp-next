import Contacts
import Foundation
import JSONSchema
import OSLog
import Ontology
import OrderedCollections

private let log = Logger.service("contacts")

private let contactKeys =
    [
        CNContactTypeKey,
        CNContactGivenNameKey,
        CNContactFamilyNameKey,
        CNContactBirthdayKey,
        CNContactOrganizationNameKey,
        CNContactJobTitleKey,
        CNContactPhoneNumbersKey,
        CNContactEmailAddressesKey,
        CNContactInstantMessageAddressesKey,
        CNContactSocialProfilesKey,
        CNContactUrlAddressesKey,
        CNContactPostalAddressesKey,
        CNContactRelationsKey,
    ] as [CNKeyDescriptor] + (ContactsService.canWriteNote ? [CNContactNoteKey as CNKeyDescriptor] : [])

/// One value, or several values under the same label.
private let labeledTextSchema: JSONSchema = .anyOf([.string(), .array(items: .string())])

private let postalAddressSchema: JSONSchema = .anyOf([
    .object(
        properties: [
            "street": .string(),
            "city": .string(),
            "state": .string(),
            "postalCode": .string(),
            "country": .string(),
        ],
        additionalProperties: false
    ),
    .null,
])

private let baseContactProperties: OrderedDictionary<String, JSONSchema> = [
    "givenName": .string(),
    "familyName": .string(),
    "organizationName": .string(),
    "jobTitle": .string(),
    "phoneNumbers": .object(
        description:
            "Phone numbers by label: mobile, iPhone, main, home, work, other or a custom label. Only the labels you pass change. A string replaces the first number with that label or adds one, an array replaces all of them, and an empty string removes them.",
        properties: [
            "mobile": labeledTextSchema,
            "work": labeledTextSchema,
            "home": labeledTextSchema,
        ],
        additionalProperties: .schema(labeledTextSchema)
    ),
    "emailAddresses": .object(
        description:
            "Email addresses by label: home, work, iCloud, other or a custom label. Only the labels you pass change. A string replaces the first address with that label or adds one, an array replaces all of them, and an empty string removes them.",
        properties: [
            "work": labeledTextSchema,
            "home": labeledTextSchema,
        ],
        additionalProperties: .schema(labeledTextSchema)
    ),
    "postalAddresses": .object(
        description:
            "Postal addresses by label: home, work, other or a custom label. Only the labels you pass change. The fields you pass change in the first address with that label, and null removes the label. An empty object is refused.",
        properties: [
            "work": postalAddressSchema,
            "home": postalAddressSchema,
        ],
        additionalProperties: .schema(postalAddressSchema)
    ),
    "birthday": .object(
        properties: [
            "day": .integer(minimum: 1, maximum: 31),
            "month": .integer(minimum: 1, maximum: 12),
            "year": .integer(),
        ],
        required: ["day", "month"]
    ),
]

private var contactProperties: OrderedDictionary<String, JSONSchema> {
    var fields = baseContactProperties
    if ContactsService.canWriteNote {
        fields["note"] = .string(description: "Contact note. Pass an empty string to clear.")
    }
    return fields
}

final class ContactsService: Service {
    let contactStore = CNContactStore()
    private let contactStoreQueue = DispatchQueue(label: "iMCP.contacts", qos: .utility)

    static let shared = ContactsService()

    func runContactStore<T>(_ operation: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            contactStoreQueue.async {
                continuation.resume(with: Result { try operation() })
            }
        }
    }

    /// The filters of `contacts_search`, without a name or an email address that is blank.
    static func searchFilters(
        from arguments: [String: Value]
    ) throws -> (name: String?, phone: String?, email: String?) {
        let name = try arguments.string("name")?.trimmingCharacters(in: .whitespaces)
        let phone = try arguments.string("phone")
        let email = try arguments.string("email")?.trimmingCharacters(in: .whitespaces).lowercased()
        return (
            name: name?.isEmpty == true ? nil : name,
            phone: phone,
            email: email?.isEmpty == true ? nil : email
        )
    }

    var isActivated: Bool {
        get async {
            let status = CNContactStore.authorizationStatus(for: .contacts)
            return status == .authorized
        }
    }

    func activate() async throws {
        log.debug("Activating contacts service")
        let status = CNContactStore.authorizationStatus(for: .contacts)
        switch status {
        case .authorized:
            log.debug("Contacts access authorized")
            return
        case .denied:
            log.error("Contacts access denied")
            throw NSError(
                domain: "ContactsService",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Contacts access denied"]
            )
        case .restricted:
            log.error("Contacts access restricted")
            throw NSError(
                domain: "ContactsService",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Contacts access restricted"]
            )
        case .notDetermined:
            log.debug("Requesting contacts access")
            _ = try await contactStore.requestAccess(for: .contacts)
        @unknown default:
            log.error("Unknown contacts authorization status")
            throw NSError(
                domain: "ContactsService",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Unknown contacts authorization status"]
            )
        }
    }

    var tools: [Tool] {
        sourceCards
        deleteCard
        Tool(
            name: "contacts_me",
            description:
                "Get contact information about the user, including name, phone number, email, birthday, relations, address, online presence, and occupation. Always run this tool when the user asks a question that requires personal information about themselves.",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Who Am I?",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { _ in
            let contact = try await self.runContactStore {
                try self.contactStore.unifiedMeContactWithKeys(toFetch: contactKeys)
            }
            return listedPerson(from: contact)
        }

        Tool(
            name: "contacts_search",
            description:
                "Search contacts by name, phone number, and/or email",
            inputSchema: .object(
                properties: [
                    "name": .string(
                        description: "Name to search for"
                    ),
                    "phone": .string(
                        description: "Phone number to search for"
                    ),
                    "email": .string(
                        description: "Email address to search for"
                    ),
                    "limit": .integer(
                        description: "Maximum number of contacts to return. Returns every match by default.",
                        minimum: 1
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Search Contacts",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            let filters = try Self.searchFilters(from: arguments)
            var predicates: [NSPredicate] = []

            if let name = filters.name {
                predicates.append(CNContact.predicateForContacts(matchingName: name))
            }

            if let phone = filters.phone {
                let phoneNumber = CNPhoneNumber(stringValue: phone)
                predicates.append(CNContact.predicateForContacts(matching: phoneNumber))
            }

            if let email = filters.email {
                predicates.append(CNContact.predicateForContacts(matchingEmailAddress: email))
            }

            guard !predicates.isEmpty else {
                throw NSError(
                    domain: "ContactsService",
                    code: 1,
                    userInfo: [
                        NSLocalizedDescriptionKey: "At least one valid search parameter is required"
                    ]
                )
            }

            let finalPredicate =
                predicates.count == 1
                ? predicates[0]
                : NSCompoundPredicate(andPredicateWithSubpredicates: predicates)

            let contacts = try await self.runContactStore {
                try self.contactStore.unifiedContacts(
                    matching: finalPredicate,
                    keysToFetch: contactKeys
                )
            }

            let limit = arguments["limit"]?.intValue.map { max($0, 1) } ?? Int.max
            let people = contacts.compactMap { listedPerson(from: $0) }
            return JSONLDGraph(Array(people.prefix(limit)))
        }

        Tool(
            name: "contacts_list",
            description:
                "List contacts in a stable order. Returns every contact by default; use limit and offset to page through large address books.",
            inputSchema: .object(
                properties: [
                    "limit": .integer(
                        description: "Maximum number of contacts to return",
                        minimum: 1
                    ),
                    "offset": .integer(
                        description: "Number of contacts to skip, in the same stable order",
                        default: .int(0),
                        minimum: 0
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Contacts",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            var limit = Int.max
            if case .int(let value) = arguments["limit"], value > 0 {
                limit = value
            }
            var offset = 0
            if case .int(let value) = arguments["offset"], value > 0 {
                offset = value
            }

            let contacts = try await self.runContactStore {
                var results: [CNContact] = []
                let request = CNContactFetchRequest(keysToFetch: contactKeys)
                request.unifyResults = true
                request.sortOrder = .userDefault
                try self.contactStore.enumerateContacts(with: request) { contact, _ in
                    results.append(contact)
                }
                return results
            }

            // Filter before paging so skipped organizations do not shorten pages.
            let people = contacts.compactMap { listedPerson(from: $0) }
            return JSONLDGraph(Array(people.dropFirst(offset).prefix(limit)))
        }

        Tool(
            name: "contacts_update",
            description:
                "Update an existing contact's information. Only provide values for properties that need to be changed; omit any properties that should remain unchanged. Phone numbers, email addresses and postal addresses change only under the labels you pass.",
            inputSchema: .object(
                properties: ([
                    "identifier": .string(
                        description: "Unique identifier of the contact to update"
                    )
                ] as OrderedDictionary).merging(
                    contactProperties,
                    uniquingKeysWith: { new, _ in new }
                ),
                required: ["identifier"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Update Contact",
                readOnlyHint: false,
                destructiveHint: true,
                openWorldHint: false
            )
        ) { arguments in
            guard case let .string(identifier) = arguments["identifier"], !identifier.isEmpty else {
                throw NSError(
                    domain: "ContactsService",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Valid contact identifier required"]
                )
            }

            // Serialize the fetch, edit, and save together
            // so later updates use the latest contact.
            return try await self.runContactStore {
                // Preserve the stored identity and leave unfetched fields untouched.
                let request = CNContactFetchRequest(keysToFetch: contactKeys)
                request.predicate = CNContact.predicateForContacts(withIdentifiers: [identifier])
                request.mutableObjects = true
                request.unifyResults = true

                var contact: CNMutableContact?
                try self.contactStore.enumerateContacts(with: request) { fetchedContact, stop in
                    contact = fetchedContact as? CNMutableContact
                    stop.pointee = true
                }

                guard let updatedContact = contact else {
                    throw NSError(
                        domain: "ContactsService",
                        code: 2,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Contact not found with identifier: \(identifier)"
                        ]
                    )
                }

                try Self.populate(updatedContact, from: arguments, otherKeys: ["identifier"])

                let saveRequest = CNSaveRequest()
                saveRequest.update(updatedContact)

                try self.contactStore.execute(saveRequest)
                // Search lists people marked as companies, so their update must not come back as null.
                return listedPerson(from: updatedContact)
            }
        }

        Tool(
            name: "contacts_create",
            description:
                "Create a new contact with the specified information.",
            inputSchema: .object(
                properties: contactProperties,
                required: ["givenName"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Create Contact",
                readOnlyHint: false,
                openWorldHint: false
            )
        ) { arguments in
            return try await self.runContactStore {
                let newContact = CNMutableContact()
                try Self.populate(newContact, from: arguments)

                if newContact.givenName.isEmpty {
                    throw NSError(
                        domain: "ContactsService",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Given name is required"]
                    )
                }

                let saveRequest = CNSaveRequest()
                saveRequest.add(newContact, toContainerWithIdentifier: nil)

                try self.contactStore.execute(saveRequest)
                return Person(newContact)
            }
        }
    }
}

/// Includes people marked as companies in Contacts.
/// Excludes organization cards without a given or family name.
private func listedPerson(from contact: CNContact) -> Person? {
    if let person = Person(contact) {
        return person
    }
    guard contact.contactType == .organization,
        !contact.givenName.isEmpty || !contact.familyName.isEmpty,
        let copy = contact.mutableCopy() as? CNMutableContact
    else { return nil }

    copy.contactType = .person
    return Person(copy)
}
