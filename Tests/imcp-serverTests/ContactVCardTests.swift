import Contacts
import XCTest

final class ContactVCardTests: XCTestCase {
    private static let png =
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="

    private func card(_ photo: String) -> Value {
        .string(
            ["BEGIN:VCARD", "VERSION:3.0", "FN:Ada Lovelace", "N:Lovelace;Ada;;;", photo, "END:VCARD"]
                .joined(separator: "\r\n")
        )
    }

    func testLinkedPhotoIsLeftOutAndNeverPassedOn() throws {
        for line in [
            "PHOTO;VALUE=uri:https://example.org/a.jpg",
            "PHOTO:https://example.org/a.jpg",
            "PHOTO;VALUE=URL;TYPE=JPEG:http://example.org/a.jpg",
            "item1.PHOTO:file:///etc/hosts",
        ] {
            let contact = try ContactVCard.parse(card(line))
            XCTAssertEqual(contact.givenName, "Ada", line)
            XCTAssertNil(contact.imageData, line)
            let imported = String(decoding: try ContactVCard.dataForImport(card(line)), as: UTF8.self)
            XCTAssertFalse(imported.contains("PHOTO"), line)
            XCTAssertTrue(imported.contains("FN:Ada Lovelace"), line)
        }
    }

    func testEmbeddedPhotoIsDecoded() throws {
        for line in ["PHOTO;ENCODING=b;TYPE=PNG:\(Self.png)", "PHOTO:data:image/png;base64,\(Self.png)"] {
            XCTAssertNotNil(try ContactVCard.parse(card(line)).imageData, line)
        }
        XCTAssertThrowsError(try ContactVCard.parse(card("PHOTO;ENCODING=b:not base64!")))
    }
}
