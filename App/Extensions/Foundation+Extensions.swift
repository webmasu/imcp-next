import Foundation
import os

extension FileManager {
    /// The user's home folder, read from the password database.
    ///
    /// In the App Sandbox,
    /// `NSHomeDirectory()` and `homeDirectoryForCurrentUser` return the app's container,
    /// and the home folder is not always `/Users/<name>`:
    /// it can be moved, for example to another volume.
    static let userHomeDirectoryURL = URL(
        fileURLWithPath: getpwuid(getuid())?.pointee.pw_dir.map { String(cString: $0) } ?? "/Users/\(NSUserName())",
        isDirectory: true
    )
}

extension String {
    /// Whether a name comes before another in the order that Finder uses,
    /// which is the order of `localizedStandardCompare(_:)`.
    ///
    /// When the names compare as equal,
    /// the tie-breakers decide the order with `<`,
    /// so give each item a tie-breaker that doesn't change between launches,
    /// such as its identifier.
    static func localizedStandardPrecedes(
        _ lhs: (name: String, tieBreaker: String),
        _ rhs: (name: String, tieBreaker: String)
    ) -> Bool {
        switch lhs.name.localizedStandardCompare(rhs.name) {
        case .orderedAscending: true
        case .orderedDescending: false
        case .orderedSame: lhs.tieBreaker < rhs.tieBreaker
        }
    }
}

extension Sequence {
    /// Returns the elements in the order that Finder uses for their names.
    ///
    /// See ``Swift/String/localizedStandardPrecedes(_:_:)``.
    func sorted(
        byLocalizedName name: (Element) -> String,
        tieBreaker: (Element) -> String
    ) -> [Element] {
        sorted {
            String.localizedStandardPrecedes(
                (name: name($0), tieBreaker: tieBreaker($0)),
                (name: name($1), tieBreaker: tieBreaker($1))
            )
        }
    }
}

extension ISO8601DateFormatter {
    /// Attempts to parse a date string using common ISO 8601 variants,
    /// falling back to local-time parsing when no timezone is present.
    /// - Parameters:
    ///   - dateString: The string representation of the date.
    /// - Returns: A `Date` object if parsing is successful with any format, otherwise `nil`.
    static func lenientDate(fromISO8601String dateString: String, timeZone: TimeZone = .current) -> Date? {
        // Foundation's ISO formatter rolls impossible dates into the following month.
        // Validate the civil day and the complete input before interpreting its offset.
        let pattern =
            #"^[0-9]{4}-(0[1-9]|1[0-2])-([0-2][0-9]|3[01])([Tt ]([01][0-9]|2[0-3]):[0-5][0-9](:[0-5][0-9](\.[0-9]+)?)?( ?([Zz]|[+-]([01][0-9]|2[0-3])(:?[0-5][0-9])?))?)?\z"#
        guard dateString.range(of: pattern, options: .regularExpression) != nil else { return nil }
        let civil = DateFormatter()
        civil.locale = Locale(identifier: "en_US_POSIX")
        civil.calendar = Calendar(identifier: .gregorian)
        civil.timeZone = TimeZone.gmt
        civil.isLenient = false
        civil.dateFormat = "yyyy-MM-dd"
        let day = String(dateString.prefix(10))
        guard let checked = civil.date(from: day), civil.string(from: checked) == day else { return nil }

        if dateString.count == 10 {
            return localDate(wallClock: checked, timeZone: timeZone)
        }
        // One "T" between the day and the time, and no space before the time zone.
        var value = day + "T" + dateString.dropFirst(11).uppercased().replacingOccurrences(of: " ", with: "")
        // A time without seconds is on the minute.
        let minuteEnd = value.index(value.startIndex, offsetBy: 16)
        if minuteEnd == value.endIndex || value[minuteEnd] != ":" {
            value.insert(contentsOf: ":00", at: minuteEnd)
        }
        if let offset = value.dropFirst(10).firstIndex(where: { $0 == "+" || $0 == "-" }),
            value.distance(from: offset, to: value.endIndex) == 3
        {
            value += ":00"
        }
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        let hasOffset = value.dropFirst(10).contains(where: { "+-Z".contains($0) })
        if !hasOffset {
            civil.dateFormat = value.contains(".") ? "yyyy-MM-dd'T'HH:mm:ss.SSS" : "yyyy-MM-dd'T'HH:mm:ss"
            return civil.date(from: value).flatMap { localDate(wallClock: $0, timeZone: timeZone) }
        }
        formatter.formatOptions =
            value.contains(".") ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
        return formatter.date(from: value)
    }

    /// Reads a wall-clock time stored as GMT in `timeZone`.
    /// A time skipped by a daylight saving change moves forward by the length of the gap,
    /// so 02:30 on the spring change in Stockholm becomes 03:30.
    /// A repeated time resolves to its first occurrence.
    private static func localDate(wallClock: Date, timeZone: TimeZone) -> Date? {
        var gmt = Calendar(identifier: .gregorian)
        gmt.timeZone = .gmt
        var local = gmt
        local.timeZone = timeZone
        let seconds = wallClock.timeIntervalSince1970
        let parts = gmt.dateComponents([.year, .month, .day, .hour, .minute, .second], from: wallClock)
        return local.date(from: parts)?.addingTimeInterval(seconds - seconds.rounded(.down))
    }

    /// Attempts to parse a date string using common ISO 8601 variants,
    /// falling back to local-time parsing when no timezone is present.
    /// - Parameters:
    ///   - dateString: The string representation of the date.
    /// - Returns: A tuple containing the `Date` object and a boolean indicating if the date is date-only.
    static func parsedLenientISO8601Date(
        fromISO8601String dateString: String,
        timeZone: TimeZone = .current
    ) -> (date: Date, isDateOnly: Bool)? {
        let isDateOnly = isDateOnlyISO8601String(dateString)
        guard let date = lenientDate(fromISO8601String: dateString, timeZone: timeZone) else {
            return nil
        }
        return (date, isDateOnly)
    }

    /// Checks if a date string is a date-only ISO 8601 string.
    /// - Parameters:
    ///   - dateString: The string representation of the date.
    /// - Returns: A boolean indicating if the date is date-only.
    static func isDateOnlyISO8601String(_ dateString: String) -> Bool {
        dateString.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil
    }
}

extension Calendar {
    /// The bounds of an all-day event from the civil day of `start` read in `startCalendar`
    /// to the civil day of `end` read in `endCalendar`: midnight and 23:59:59 in `local`.
    ///
    /// All-day events float, as the ones the Calendar app makes do,
    /// so EventKit reads their bounds in the Mac's time zone, not in the zone a request named.
    static func allDayBounds(
        start: Date,
        readIn startCalendar: Calendar,
        end: Date,
        readIn endCalendar: Calendar,
        local: Calendar = .current
    ) -> (start: Date, end: Date) {
        func moment(_ date: Date, in calendar: Calendar, hour: Int, minute: Int, second: Int) -> Date {
            var parts = calendar.dateComponents([.year, .month, .day], from: date)
            parts.hour = hour
            parts.minute = minute
            parts.second = second
            return local.date(from: parts) ?? date
        }
        return (
            moment(start, in: startCalendar, hour: 0, minute: 0, second: 0),
            moment(end, in: endCalendar, hour: 23, minute: 59, second: 59)
        )
    }

    /// Normalizes a start date to ensure it is a date-only date.
    /// - Parameters:
    ///   - date: The date to normalize.
    ///   - isDateOnly: A boolean indicating if the date is date-only.
    /// - Returns: The normalized date.
    func normalizedStartDate(from date: Date, isDateOnly: Bool) -> Date {
        isDateOnly ? startOfDay(for: date) : date
    }

    /// Normalizes an end date to ensure it is a date-only date.
    /// - Parameters:
    ///   - date: The date to normalize.
    ///   - isDateOnly: A boolean indicating if the date is date-only.
    /// - Returns: The normalized date.
    func normalizedEndDate(from date: Date, isDateOnly: Bool) -> Date {
        guard isDateOnly else { return date }
        let startOfDay = startOfDay(for: date)
        return self.date(byAdding: .day, value: 1, to: startOfDay) ?? startOfDay
    }
}

extension NSAppleScript {
    /// An AppleScript compilation or execution error.
    struct ExecutionError: Error, Equatable, Sendable {
        /// The AppleScript error number, such as -1743 when the user has not allowed
        /// iMCP to send Apple events to the target app.
        let number: Int?
        let message: String

        init(number: Int?, message: String) {
            self.number = number
            self.message = message
        }

        init(errorInfo: NSDictionary?) {
            number = (errorInfo?[NSAppleScript.errorNumber] as? NSNumber)?.intValue
            message =
                errorInfo?[NSAppleScript.errorMessage] as? String
                ?? errorInfo.map { String(describing: $0) }
                ?? "unknown error"
        }
    }

    /// Creates and runs each script in one block, off the main thread.
    /// Script objects are not shared between queue blocks.
    /// Tests hold this queue to keep a script waiting.
    static let executionQueue = DispatchQueue(label: "me.mattt.iMCP.AppleScript")

    /// A call to a handler that a script defines, with its arguments.
    ///
    /// Values passed this way reach the script as Apple event descriptors,
    /// never as source text,
    /// so no value can change what the script does,
    /// whatever characters it contains.
    /// Prefer this to building a script from a template that interpolates a value.
    struct Subroutine: Equatable, Sendable {
        /// An argument of a handler.
        enum Parameter: Equatable, Sendable {
            case string(String)
            case boolean(Bool)
            /// A list of strings, as an AppleScript list.
            case strings([String])
            /// An enumerator of a scripting dictionary, by its four-character code.
            case enumCode(FourCharCode)
        }

        /// The handler's name, as the script declares it.
        let name: String
        let parameters: [Parameter]

        init(_ name: String, _ parameters: [Parameter]) {
            self.name = name
            self.parameters = parameters
        }

        /// The Apple event that makes a script run the handler,
        /// as `osascript` sends one for a script's `on <name>` handler.
        func event() -> NSAppleEventDescriptor {
            // The four-character codes of the AppleScript suite:
            // `kASAppleScriptSuite`, `kASSubroutineEvent`, `keyASSubroutineName`.
            let event = NSAppleEventDescriptor(
                eventClass: 0x6173_6372,  // 'ascr'
                eventID: 0x7073_6272,  // 'psbr'
                targetDescriptor: .currentProcess(),
                returnID: AEReturnID(kAutoGenerateReturnID),
                transactionID: AETransactionID(kAnyTransactionID)
            )
            // AppleScript looks up handlers by their lowercased names.
            event.setParam(
                NSAppleEventDescriptor(string: name.lowercased()),
                forKeyword: 0x736E_616D  // 'snam'
            )
            let arguments = NSAppleEventDescriptor.list()
            for (index, parameter) in parameters.enumerated() {
                arguments.insert(parameter.descriptor, at: index + 1)
            }
            event.setParam(arguments, forKeyword: AEKeyword(keyDirectObject))
            return event
        }
    }

    /// Compiles `source` and runs it on a serial queue, off the main thread.
    ///
    /// A task cancelled before its script starts runs nothing:
    /// cancellation is checked before the script is queued
    /// and again on the queue, after compiling and before any Apple event is sent.
    /// A script that has started runs to the end.
    ///
    /// `beforeSending` runs on the queue after that last check,
    /// immediately before the script runs;
    /// when it throws, the script doesn't run and its error is rethrown.
    ///
    /// - Parameters:
    ///   - source: The script's source. Pass a fixed script, not one built from untrusted text.
    ///   - subroutine: A handler of the script to run in place of the script's own `run` handler.
    ///   - beforeSending: A check that runs right before the script, on the queue.
    /// - Returns: The result of the script.
    /// - Throws: ``ExecutionError`` when the script does not compile or fails,
    ///   `CancellationError` when the task is cancelled before the script starts,
    ///   or the error from `beforeSending`.
    static func execute(
        _ source: String,
        calling subroutine: Subroutine? = nil,
        beforeSending: @escaping @Sendable () throws -> Void = {}
    ) async throws -> NSAppleEventDescriptor {
        try Task.checkCancellation()
        let isCancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                executionQueue.async {
                    guard let script = NSAppleScript(source: source) else {
                        continuation.resume(
                            throwing: ExecutionError(number: nil, message: "the script could not be loaded")
                        )
                        return
                    }
                    var errorInfo: NSDictionary?
                    guard script.compileAndReturnError(&errorInfo) else {
                        continuation.resume(throwing: ExecutionError(errorInfo: errorInfo))
                        return
                    }
                    errorInfo = nil
                    // The last point before an Apple event can be sent.
                    if isCancelled.withLock({ $0 }) {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        try beforeSending()
                    } catch {
                        continuation.resume(throwing: error)
                        return
                    }
                    // The hook may have run for a while: a task cancelled
                    // during it must not start the script.
                    if isCancelled.withLock({ $0 }) {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    let result =
                        if let subroutine {
                            script.executeAppleEvent(subroutine.event(), error: &errorInfo)
                        } else {
                            script.executeAndReturnError(&errorInfo)
                        }
                    if errorInfo != nil {
                        continuation.resume(throwing: ExecutionError(errorInfo: errorInfo))
                    } else {
                        continuation.resume(returning: result)
                    }
                }
            }
        } onCancel: {
            isCancelled.withLock { $0 = true }
        }
    }

    /// Runs the script's `performtask` handler with each string as one parameter,
    /// so untrusted text stays data.
    static func execute(_ source: String, arguments: [String]) async throws -> NSAppleEventDescriptor {
        try await execute(source, calling: Subroutine("performtask", arguments.map { .string($0) }))
    }
}

extension NSAppleScript.Subroutine.Parameter {
    fileprivate var descriptor: NSAppleEventDescriptor {
        switch self {
        case .string(let value):
            return NSAppleEventDescriptor(string: value)
        case .boolean(let value):
            return NSAppleEventDescriptor(boolean: value)
        case .strings(let values):
            let list = NSAppleEventDescriptor.list()
            for (index, value) in values.enumerated() {
                list.insert(NSAppleEventDescriptor(string: value), at: index + 1)
            }
            return list
        case .enumCode(let code):
            return NSAppleEventDescriptor(enumCode: code)
        }
    }
}
