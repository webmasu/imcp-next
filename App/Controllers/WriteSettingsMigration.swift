import Foundation

/// Moves the switches that iMCP Next had before it used one "Allow tools that make changes" setting per service.
///
/// Earlier builds had their own switches: "Allow Changes in BusyCal",
/// "Send Text and Attachments" and "Allow Advanced Sends and Changes in Messages",
/// "Create Contacts" and "Update Contacts" in BusyContacts, and one for deleting contact cards.
/// Each choice the person made carries over, so no tool turns on or off by the update.
enum WriteSettingsMigration {
    static let versionKey = "writeSettingsVersion"
    static let currentVersion = 1

    /// The keys of the earlier switches.
    enum Legacy {
        static let busyCalChanges = "busyCalAllowChanges"
        static let messagesSend = "imsgSendEnabled"
        static let messagesChanges = "imsgAllowAdvancedChanges"
        static let busyContactsCreate = "busyContactsCreateEnabled"
        static let busyContactsUpdate = "busyContactsUpdateEnabled"
        static let contactsDelete = "contactsDeleteEnabled"
    }

    /// The tools that the earlier switches turned off on their own,
    /// which earlier builds also wrote to the stored list of tools that are off.
    static let formerlyForcedOff: Set<String> = [
        "messages_send", "busycontacts_create", "busycontacts_update", "contacts_delete",
    ]

    /// - Parameters:
    ///   - messagesChangeTools: The Messages tools that the advanced switch controlled.
    ///   - offByDefault: The tools that start off in this build.
    static func run(
        messagesChangeTools: Set<String>,
        offByDefault: Set<String>,
        defaults: UserDefaults = .standard
    ) {
        guard defaults.integer(forKey: versionKey) < currentVersion else { return }
        defer { defaults.set(currentVersion, forKey: versionKey) }

        // The stored list held the formerly forced tools whether or not the person chose that.
        var disabled = ToolSettings.load(offByDefault: [], defaults: defaults).subtracting(formerlyForcedOff)
        var turnedOn = Set<String>()

        func allowChanges(_ serviceID: String) {
            let key = ServiceWrites.settingKey(forService: serviceID)
            if defaults.object(forKey: key) == nil {
                ServiceWrites.setEnabled(true, serviceID: serviceID, defaults: defaults)
            }
        }
        // With the earlier switches off, none of the service's write tools could run,
        // whatever its "Allow tools that make changes" key said, so that key now says off.
        func keepChangesOff(_ serviceID: String) {
            ServiceWrites.setEnabled(false, serviceID: serviceID, defaults: defaults)
        }

        if defaults.bool(forKey: Legacy.busyCalChanges) {
            allowChanges("BusyCalService")
        } else {
            keepChangesOff("BusyCalService")
        }

        let send = defaults.bool(forKey: Legacy.messagesSend)
        let changes = defaults.bool(forKey: Legacy.messagesChanges)
        if send || changes {
            allowChanges("MessageService")
            if !send { disabled.insert("messages_send") }
            if changes {
                // The advanced switch covered deleting too.
                turnedOn.formUnion(messagesChangeTools.intersection(offByDefault))
            } else {
                disabled.formUnion(messagesChangeTools.subtracting(offByDefault))
            }
        } else {
            keepChangesOff("MessageService")
        }

        let create = defaults.bool(forKey: Legacy.busyContactsCreate)
        let update = defaults.bool(forKey: Legacy.busyContactsUpdate)
        if create || update {
            allowChanges("BusyContactsService")
            if !create { disabled.insert("busycontacts_create") }
            if !update { disabled.insert("busycontacts_update") }
        } else {
            keepChangesOff("BusyContactsService")
        }

        if defaults.bool(forKey: Legacy.contactsDelete) { turnedOn.insert("contacts_delete") }

        // Tools that start off are off unless the person turned them on.
        ToolSettings.save(
            disabled.union(offByDefault.subtracting(turnedOn)),
            offByDefault: offByDefault,
            defaults: defaults
        )
        for key in [
            Legacy.busyCalChanges, Legacy.messagesSend, Legacy.messagesChanges,
            Legacy.busyContactsCreate, Legacy.busyContactsUpdate, Legacy.contactsDelete,
        ] {
            defaults.removeObject(forKey: key)
        }
    }
}
