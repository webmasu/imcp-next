import EventKit
import Foundation
import XCTest

final class RecurrenceTests: XCTestCase {
    func testOrdinalRuleEndsOnLocalDayOfDSTChange() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let rule = try RemindersService.recurrenceRule(
            from: [
                "frequency": "monthly", "daysOfTheWeek": ["first monday"],
                "end": ["date": "2025-11-02"],
            ],
            timeZone: zone
        )
        XCTAssertEqual(rule.frequency, .monthly)
        XCTAssertEqual(rule.daysOfTheWeek?.first?.dayOfTheWeek, .monday)
        XCTAssertEqual(rule.daysOfTheWeek?.first?.weekNumber, 1)
        XCTAssertEqual(rule.recurrenceEnd?.endDate?.formatted(.iso8601), "2025-11-03T04:59:59Z")
    }

    func testCountAndInvalidEnd() throws {
        let rule = try RemindersService.recurrenceRule(from: [
            "frequency": "weekly", "interval": 2, "end": ["count": 5],
        ])
        XCTAssertEqual(rule.interval, 2)
        XCTAssertEqual(rule.recurrenceEnd?.occurrenceCount, 5)
        XCTAssertThrowsError(
            try RemindersService.recurrenceRule(from: [
                "frequency": "daily", "end": ["count": 2, "date": "2025-10-01"],
            ])
        )
    }
    func testListDeletionRequiresKnownEmptyListWithoutConfirmation() throws {
        XCTAssertThrowsError(try RemindersService.checkUnconfirmedDeletion(count: nil, listName: "Fixture"))
        XCTAssertThrowsError(try RemindersService.checkUnconfirmedDeletion(count: 1, listName: "Fixture"))
        XCTAssertNoThrow(try RemindersService.checkUnconfirmedDeletion(count: 0, listName: "Fixture"))
    }

    func testDateOnlyReminderRemainsUntimedAndKeepsExplicitAlert() async throws {
        let item = EKReminder(eventStore: EKEventStore())
        try await RemindersService.shared.apply(["due": "2026-12-02T12:00:00+01:00", "alarms": [15]], to: item)
        try await RemindersService.shared.apply(["due": "2026-12-05"], to: item)
        XCTAssertEqual(item.dueDateComponents?.day, 5)
        XCTAssertNil(item.dueDateComponents?.hour)
        XCTAssertNil(item.dueDateComponents?.minute)
        XCTAssertEqual(item.alarms?.first?.relativeOffset, -900)
    }

    func testStrictCivilDatesAndNamedTimeZone() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        func parse(_ text: String) -> String? {
            ISO8601DateFormatter.lenientDate(fromISO8601String: text, timeZone: zone)?.formatted(.iso8601)
        }
        XCTAssertNil(parse("2025-02-30T10:00:00Z"))
        XCTAssertNil(parse("2025-02-29"))
        XCTAssertNil(parse("2024-02-29trailing"))
        XCTAssertNotNil(parse("2024-02-29"))
        XCTAssertEqual(parse("2026-03-10T09:00:00"), "2026-03-10T13:00:00Z")
        XCTAssertEqual(parse("2026-03-10T09:00:00+01:00"), "2026-03-10T08:00:00Z")
    }

    func testAllDayBoundsKeepTheRequestedDaysOnThisMac() throws {
        func calendar(_ zone: String) throws -> Calendar {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
            return calendar
        }
        let tokyo = try calendar("Asia/Tokyo")
        let newYork = try calendar("America/New_York")
        let stockholm = try calendar("Europe/Stockholm")
        let formatter = ISO8601DateFormatter()
        // 24 December in Tokyo starts at 15:00 UTC on the 23rd.
        let start = try XCTUnwrap(formatter.date(from: "2026-12-23T15:00:00Z"))
        // 9:00 in New York on 25 December is 14:00 UTC.
        let end = try XCTUnwrap(formatter.date(from: "2026-12-25T14:00:00Z"))
        let bounds = Calendar.allDayBounds(start: start, readIn: tokyo, end: end, readIn: newYork, local: stockholm)
        XCTAssertEqual(formatter.string(from: bounds.start), "2026-12-23T23:00:00Z")
        XCTAssertEqual(formatter.string(from: bounds.end), "2026-12-25T22:59:59Z")
    }

    func testLocalTimesInDaylightSavingGapsMoveForward() throws {
        func parse(_ text: String, _ zone: String) throws -> String? {
            let zone = try XCTUnwrap(TimeZone(identifier: zone))
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return ISO8601DateFormatter.lenientDate(fromISO8601String: text, timeZone: zone).map(formatter.string)
        }
        // 02:30 does not exist on the spring change in Stockholm.
        XCTAssertEqual(try parse("2026-03-29T02:30:00", "Europe/Stockholm"), "2026-03-29T01:30:00.000Z")
        XCTAssertEqual(try parse("2026-03-29T02:30:00.250", "Europe/Stockholm"), "2026-03-29T01:30:00.250Z")
        // The repeated autumn hour resolves to its first occurrence.
        XCTAssertEqual(try parse("2026-10-25T02:30:00", "Europe/Stockholm"), "2026-10-25T00:30:00.000Z")
        // Midnight does not exist on the spring change in Santiago, so the day starts at 01:00.
        XCTAssertEqual(try parse("2026-09-06", "America/Santiago"), "2026-09-06T04:00:00.000Z")
        XCTAssertNil(try parse("2026-02-29T02:30:00", "Europe/Stockholm"))
    }

    func testCoordinatesAcceptIntegersAndRejectInvalidLatitudes() throws {
        let data = Data(#"{"latitude":59,"longitude":18}"#.utf8)
        let args = try JSONDecoder().decode([String: Value].self, from: data)
        XCTAssertEqual(try args.location().coordinate.latitude, 59)
        XCTAssertThrowsError(try ["latitude": Value.int(91), "longitude": .int(18)].location())
    }

}
