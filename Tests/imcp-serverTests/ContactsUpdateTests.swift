import Contacts
import XCTest

final class ContactsUpdateTests: XCTestCase {
    private func phones(_ entries: [(String, String)]) -> [CNLabeledValue<CNPhoneNumber>] {
        entries.map { CNLabeledValue(label: $0.0, value: CNPhoneNumber(stringValue: $0.1)) }
    }

    private func summary(_ entries: [CNLabeledValue<CNPhoneNumber>]) -> [String] {
        entries.map { "\($0.label ?? ""):\($0.value.stringValue)" }
    }

    private func address(
        street: String,
        city: String,
        postalCode: String,
        country: String,
        isoCountryCode: String
    ) -> CNPostalAddress {
        let address = CNMutablePostalAddress()
        address.street = street
        address.city = city
        address.postalCode = postalCode
        address.country = country
        address.isoCountryCode = isoCountryCode
        return address
    }

    /// A card with four numbers, one of them under a custom label.
    private func seededContact() -> CNMutableContact {
        let contact = CNMutableContact()
        contact.givenName = "Anna"
        contact.phoneNumbers = phones([
            (CNLabelPhoneNumberMobile, "+46701111111"),
            (CNLabelPhoneNumberiPhone, "+46702222222"),
            (CNLabelPhoneNumberMain, "08-333333"),
            ("Stuga", "0480-44444"),
        ])
        contact.emailAddresses = [CNLabeledValue(label: CNLabelHome, value: "anna@example.org" as NSString)]
        contact.postalAddresses = [
            CNLabeledValue(
                label: CNLabelHome,
                value: address(
                    street: "Storgatan 1",
                    city: "Malmö",
                    postalCode: "211 22",
                    country: "Sweden",
                    isoCountryCode: "se"
                )
            ),
            CNLabeledValue(
                label: CNLabelWork,
                value: address(
                    street: "Kungsgatan 2",
                    city: "Stockholm",
                    postalCode: "111 43",
                    country: "Sweden",
                    isoCountryCode: "se"
                )
            ),
        ]
        return contact
    }

    func testPhoneUpdateKeepsLabelsItDoesNotName() throws {
        let contact = seededContact()
        let before = contact.phoneNumbers
        try contact.populate(from: ["phoneNumbers": ["work": "08-123456"]])

        XCTAssertEqual(contact.phoneNumbers.count, 5)
        XCTAssertEqual(contact.phoneNumbers.prefix(4).map(\.identifier), before.map(\.identifier))
        XCTAssertEqual(summary(Array(contact.phoneNumbers.prefix(4))), summary(before))
        XCTAssertEqual(contact.phoneNumbers[4].label, CNLabelWork)
        XCTAssertEqual(contact.phoneNumbers[4].value.stringValue, "08-123456")
    }

    func testStringReplacesOnlyTheFirstEntryWithItsLabel() throws {
        let contact = CNMutableContact()
        contact.phoneNumbers = phones([
            (CNLabelPhoneNumberMobile, "1"), (CNLabelWork, "2"), (CNLabelPhoneNumberMobile, "3"),
        ])
        let first = contact.phoneNumbers[0].identifier
        try contact.populate(from: ["phoneNumbers": ["Mobile": "9"]])

        XCTAssertEqual(
            summary(contact.phoneNumbers),
            ["\(CNLabelPhoneNumberMobile):9", "\(CNLabelWork):2", "\(CNLabelPhoneNumberMobile):3"]
        )
        XCTAssertEqual(contact.phoneNumbers[0].identifier, first)
    }

    func testEmptyStringOrNullRemovesOnlyThatLabel() throws {
        for removal: Value in ["", "  ", nil] {
            let contact = seededContact()
            try contact.populate(from: ["phoneNumbers": ["mobile": removal]])
            XCTAssertEqual(
                summary(contact.phoneNumbers),
                [
                    "\(CNLabelPhoneNumberiPhone):+46702222222", "\(CNLabelPhoneNumberMain):08-333333",
                    "Stuga:0480-44444",
                ]
            )
        }
    }

    func testArrayReplacesEveryEntryWithItsLabelInOrder() throws {
        let contact = CNMutableContact()
        contact.phoneNumbers = phones([
            (CNLabelPhoneNumberMobile, "1"), (CNLabelWork, "2"), (CNLabelPhoneNumberMobile, "3"),
        ])
        let ids = contact.phoneNumbers.map(\.identifier)
        try contact.populate(from: ["phoneNumbers": ["mobile": ["a", "b", "c"]]])
        let mobile = CNLabelPhoneNumberMobile
        XCTAssertEqual(
            summary(contact.phoneNumbers),
            ["\(mobile):a", "\(CNLabelWork):2", "\(mobile):b", "\(mobile):c"]
        )
        XCTAssertEqual(Array(contact.phoneNumbers.map(\.identifier).prefix(3)), ids)

        try contact.populate(from: ["phoneNumbers": ["mobile": ["z"]]])
        XCTAssertEqual(summary(contact.phoneNumbers), ["\(mobile):z", "\(CNLabelWork):2"])
    }

    func testNewLabelsAreAddedInTheSameOrderEveryTime() throws {
        let contact = CNMutableContact()
        try contact.populate(from: ["phoneNumbers": ["work": "1", "mobile": "2", "home": "3", "Stuga": "4"]])
        XCTAssertEqual(
            contact.phoneNumbers.map(\.label),
            ["Stuga", CNLabelHome, CNLabelPhoneNumberMobile, CNLabelWork]
        )
    }

    func testEmailUpdateKeepsOtherLabels() throws {
        let contact = seededContact()
        try contact.populate(from: ["emailAddresses": ["work": "anna@work.example", "icloud": "anna@icloud.com"]])
        XCTAssertEqual(
            contact.emailAddresses.map { "\($0.label ?? ""):\($0.value)" },
            [
                "\(CNLabelHome):anna@example.org", "\(CNLabelEmailiCloud):anna@icloud.com",
                "\(CNLabelWork):anna@work.example",
            ]
        )
    }

    func testAddressUpdateChangesOnlyTheFieldsPassed() throws {
        let contact = seededContact()
        let before = contact.postalAddresses
        try contact.populate(from: ["postalAddresses": ["home": ["city": "Lund"]]])

        XCTAssertEqual(contact.postalAddresses.count, 2)
        let home = contact.postalAddresses[0]
        XCTAssertEqual(home.identifier, before[0].identifier)
        XCTAssertEqual(home.label, CNLabelHome)
        XCTAssertEqual(home.value.city, "Lund")
        XCTAssertEqual(home.value.street, "Storgatan 1")
        XCTAssertEqual(home.value.postalCode, "211 22")
        XCTAssertEqual(home.value.country, "Sweden")
        XCTAssertEqual(home.value.isoCountryCode, "se")
        XCTAssertEqual(contact.postalAddresses[1].identifier, before[1].identifier)
        XCTAssertEqual(contact.postalAddresses[1].value, before[1].value)
    }

    func testNewCountryClearsTheISOCode() throws {
        let contact = seededContact()
        try contact.populate(from: ["postalAddresses": ["home": ["country": "Sweden"]]])
        XCTAssertEqual(contact.postalAddresses[0].value.isoCountryCode, "se")

        try contact.populate(from: ["postalAddresses": ["home": ["country": "Norway"]]])
        XCTAssertEqual(contact.postalAddresses[0].value.country, "Norway")
        XCTAssertEqual(contact.postalAddresses[0].value.isoCountryCode, "")
    }

    func testNullRemovesAnAddressAndAnEmptyObjectIsRefused() throws {
        let contact = seededContact()
        try contact.populate(from: ["postalAddresses": ["home": nil]])
        XCTAssertEqual(contact.postalAddresses.map(\.label), [CNLabelWork])

        // An empty object names nothing to change, so it can't silently remove the address.
        XCTAssertThrowsError(try contact.populate(from: ["postalAddresses": ["work": [:]]]))
        XCTAssertEqual(contact.postalAddresses.map(\.label), [CNLabelWork])
    }

    func testInvalidArgumentsThrowAndChangeNothing() {
        let cases: [[String: Value]] = [
            ["givenName": "Berit", "phoneNumbers": ["mobile": 123]],
            ["givenName": "Berit", "phoneNumbers": ["main": [46_812_345]]],
            ["givenName": "Berit", "phoneNumbers": ["+46701111111"]],
            ["givenName": "Berit", "phoneNumbers": ["mobile": "1", "Mobile": "2"]],
            ["givenName": "Berit", "emailAddresses": ["home": ["value": "a@b.se"]]],
            ["givenName": "Berit", "postalAddresses": ["home": "Storgatan 1, Malmö"]],
            ["givenName": "Berit", "postalAddresses": ["home": ["postalCode": 21122]]],
            ["givenName": "Berit", "postalAddresses": ["home": ["streetAddress": "Storgatan 1"]]],
            ["givenName": "Berit", "birthday": ["day": "3", "month": 5]],
            ["givenName": "Berit", "birthday": ["day": 32, "month": 5]],
            ["givenName": "Berit", "telephone": ["+46701111111"]],
            ["givenName": "Berit", "birthDate": "1990-05-03"],
            ["givenName": 5],
        ]
        for arguments in cases {
            let contact = seededContact()
            let phones = summary(contact.phoneNumbers)
            let addresses = contact.postalAddresses.map(\.value)
            XCTAssertThrowsError(try contact.populate(from: arguments), "\(arguments)")
            XCTAssertEqual(contact.givenName, "Anna", "\(arguments)")
            XCTAssertEqual(summary(contact.phoneNumbers), phones, "\(arguments)")
            XCTAssertEqual(contact.postalAddresses.map(\.value), addresses, "\(arguments)")
        }
    }

    func testKeysTheToolReadsItselfAreAccepted() throws {
        let contact = seededContact()
        try contact.populate(from: ["identifier": "abc", "jobTitle": "CTO"], otherKeys: ["identifier"])
        XCTAssertEqual(contact.jobTitle, "CTO")
        XCTAssertThrowsError(try contact.populate(from: ["identifier": "abc"]))
    }

    func testOmittedFieldsStayAsTheyAre() throws {
        let contact = seededContact()
        let phones = summary(contact.phoneNumbers)
        try contact.populate(from: ["jobTitle": "CTO", "phoneNumbers": [:], "familyName": nil])
        XCTAssertEqual(contact.givenName, "Anna")
        XCTAssertEqual(summary(contact.phoneNumbers), phones)
        XCTAssertEqual(contact.emailAddresses.count, 1)
        XCTAssertEqual(contact.postalAddresses.count, 2)
    }

    func testBirthday() throws {
        let contact = CNMutableContact()
        try contact.populate(from: ["birthday": ["day": 3, "month": 5]])
        XCTAssertEqual(contact.birthday?.day, 3)
        XCTAssertEqual(contact.birthday?.month, 5)
        XCTAssertNil(contact.birthday?.year)

        try contact.populate(from: ["birthday": ["day": 3, "month": 5, "year": 1990]])
        XCTAssertEqual(contact.birthday?.year, 1990)
    }

    func testLabelNamesMapToSystemLabels() {
        let expected: [(String, String)] = [
            ("mobile", CNLabelPhoneNumberMobile), ("Mobile", CNLabelPhoneNumberMobile),
            ("iphone", CNLabelPhoneNumberiPhone), ("iPhone", CNLabelPhoneNumberiPhone),
            ("AppleWatch", CNLabelPhoneNumberAppleWatch), ("Main", CNLabelPhoneNumberMain),
            ("home", CNLabelHome), ("WORK", CNLabelWork), ("school", CNLabelSchool),
            ("OTHER", CNLabelOther), ("HomeFax", CNLabelPhoneNumberHomeFax),
            ("workfax", CNLabelPhoneNumberWorkFax), ("otherFax", CNLabelPhoneNumberOtherFax),
            ("pager", CNLabelPhoneNumberPager), ("iCloud", CNLabelEmailiCloud),
            ("icloud", CNLabelEmailiCloud), ("Stuga", "Stuga"), ("_$!<Main>!$_", "_$!<Main>!$_"),
        ]
        for (name, label) in expected {
            XCTAssertEqual(CNContactLabel.from(string: name), label, name)
        }
    }
}
