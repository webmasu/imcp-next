import Foundation
import XCTest

final class ToolSettingsTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName = ""

    override func setUp() {
        suiteName = "ToolSettingsTests.\(UUID())"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
    }

    /// A service whose write tool for removing starts off.
    private struct Removing: Service {
        var writesEnabledByDefault: Bool { false }
        var toolsOffByDefault: Set<String> { ["thing_delete"] }
        var tools: [Tool] {
            Tool(
                name: "thing_delete",
                description: "Deletes",
                inputSchema: .object(properties: [:], additionalProperties: false),
                annotations: .init(readOnlyHint: false, destructiveHint: true, openWorldHint: false)
            ) { _ in "deleted" }
        }
    }

    func testToolsThatStartOffStayOffUntilTurnedOn() {
        let offByDefault: Set<String> = ["a_delete", "b_delete"]
        XCTAssertEqual(ToolSettings.load(offByDefault: offByDefault, defaults: defaults), offByDefault)

        ToolSettings.save(["b_delete", "c_send"], offByDefault: offByDefault, defaults: defaults)
        XCTAssertEqual(ToolSettings.load(offByDefault: offByDefault, defaults: defaults), ["b_delete", "c_send"])
        // A tool turned on stays on when another service's tools are saved.
        ToolSettings.save([], offByDefault: ["z_remove"], defaults: defaults)
        XCTAssertEqual(ToolSettings.load(offByDefault: offByDefault, defaults: defaults), ["b_delete"])
    }

    func testWriteCheckNamesTheSwitchThatIsOff() throws {
        let service = Removing()
        XCTAssertThrowsError(try ToolSettings.checkWrite("thing_delete", of: service, defaults: defaults)) {
            XCTAssertEqual($0 as? WritesDisabledError, WritesDisabledError(tool: "thing_delete"))
        }
        ServiceWrites.setEnabled(true, serviceID: service.serviceID, defaults: defaults)
        XCTAssertThrowsError(try ToolSettings.checkWrite("thing_delete", of: service, defaults: defaults)) {
            XCTAssertEqual($0 as? ToolOffError, ToolOffError(tool: "thing_delete"))
        }
        ToolSettings.save([], offByDefault: service.toolsOffByDefault, defaults: defaults)
        XCTAssertNoThrow(try ToolSettings.checkWrite("thing_delete", of: service, defaults: defaults))
    }

    // MARK: - Migration

    private let messagesChanges: Set<String> = ["messages_typing", "messages_chat_delete"]
    private let offByDefault: Set<String> = ["messages_chat_delete", "contacts_delete"]

    private func migrate() {
        WriteSettingsMigration.run(messagesChangeTools: messagesChanges, offByDefault: offByDefault, defaults: defaults)
    }

    private func writes(_ serviceID: String) -> Bool? {
        defaults.object(forKey: ServiceWrites.settingKey(forService: serviceID)) as? Bool
    }

    func testFreshInstallKeepsChangesOff() {
        migrate()
        XCTAssertEqual(writes("MessageService"), false)
        XCTAssertEqual(writes("BusyCalService"), false)
        XCTAssertEqual(writes("BusyContactsService"), false)
        XCTAssertEqual(ToolSettings.load(offByDefault: offByDefault, defaults: defaults), offByDefault)
        XCTAssertEqual(defaults.integer(forKey: WriteSettingsMigration.versionKey), 1)
    }

    func testEarlierSwitchesCarryOver() throws {
        typealias Legacy = WriteSettingsMigration.Legacy
        defaults.set(true, forKey: Legacy.busyCalChanges)
        defaults.set(true, forKey: Legacy.messagesSend)
        defaults.set(true, forKey: Legacy.busyContactsUpdate)
        defaults.set(true, forKey: Legacy.contactsDelete)
        // Earlier builds stored the forced tools along with the person's own choices.
        let stored: Set<String> = ["messages_send", "busycontacts_create", "contacts_delete", "mail_send"]
        defaults.set(try JSONEncoder().encode(stored), forKey: ToolSettings.disabledKey)
        migrate()

        XCTAssertEqual(writes("BusyCalService"), true)
        XCTAssertEqual(writes("MessageService"), true)
        XCTAssertEqual(writes("BusyContactsService"), true)
        let disabled = ToolSettings.load(offByDefault: offByDefault, defaults: defaults)
        // Sending stays on and the advanced tools stay off, as they were.
        XCTAssertFalse(disabled.contains("messages_send"))
        XCTAssertTrue(disabled.isSuperset(of: ["messages_typing", "messages_chat_delete"]))
        XCTAssertTrue(disabled.contains("busycontacts_create"))
        XCTAssertFalse(disabled.contains("busycontacts_update"))
        XCTAssertFalse(disabled.contains("contacts_delete"))
        XCTAssertTrue(disabled.contains("mail_send"))
        XCTAssertNil(defaults.object(forKey: Legacy.messagesSend))

        // It runs once.
        ServiceWrites.setEnabled(false, serviceID: "MessageService", defaults: defaults)
        migrate()
        XCTAssertEqual(writes("MessageService"), false)
    }

    func testAStoredSwitchCannotTurnOnToolsThatEarlierSwitchesKeptOff() {
        // Earlier builds showed the shared switch, but their own switches still kept every write tool off.
        for service in ["MessageService", "BusyCalService", "BusyContactsService"] {
            ServiceWrites.setEnabled(true, serviceID: service, defaults: defaults)
        }
        migrate()
        XCTAssertEqual(writes("MessageService"), false)
        XCTAssertEqual(writes("BusyCalService"), false)
        XCTAssertEqual(writes("BusyContactsService"), false)
    }

    func testAdvancedMessagesSwitchKeepsItsToolsOn() {
        defaults.set(true, forKey: WriteSettingsMigration.Legacy.messagesChanges)
        migrate()
        XCTAssertEqual(writes("MessageService"), true)
        let disabled = ToolSettings.load(offByDefault: offByDefault, defaults: defaults)
        XCTAssertTrue(disabled.contains("messages_send"))
        XCTAssertFalse(disabled.contains("messages_typing"))
        XCTAssertFalse(disabled.contains("messages_chat_delete"))
        XCTAssertTrue(disabled.contains("contacts_delete"))
    }
}
