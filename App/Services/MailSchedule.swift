import Foundation
import OSLog
import SQLite3

/// Each transition commits before the corresponding Mail event. A terminated sender
/// leaves an indeterminate record that a second process cannot claim again.
///
/// Statuses: `pending` waits for its time, including while its script waits in the
/// AppleScript queue; `unconfirmed` was claimed at the head of that queue, right before
/// the script asks Mail to send, and Mail hasn't confirmed it; `accepted` was confirmed
/// by Mail; `failed` was never handed to Mail and keeps its message; and `cancelled`
/// was withdrawn before delivery.
actor MailSchedule {
    static let shared = MailSchedule()
    private let directory: URL
    private let changes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let log = Logger.service("mail-schedule")

    init(directory: URL? = nil) {
        self.directory =
            directory
            ?? URL.applicationSupportDirectory.appendingPathComponent("iMCP Next/Mail Schedule", isDirectory: true)
    }

    func enqueue(_ mail: OutgoingMail, at date: Date) throws -> String {
        try Self.checkFuture(date)
        let id = UUID().uuidString
        let payload = String(decoding: try JSONEncoder().encode(mail), as: UTF8.self)
        _ = try query(
            """
            INSERT INTO schedule (id, due, status, payload, subject) VALUES (?, ?, 'pending', ?, ?)
            """,
            [id, String(date.timeIntervalSince1970), payload, mail.subject],
            create: true
        )
        changes.continuation.yield(())
        return id
    }

    /// Throws unless `date` is still ahead.
    /// `mail_schedule` checks before it asks the person and again when it queues,
    /// because the person can take a while to answer.
    static func checkFuture(_ date: Date) throws {
        guard date > .now else { throw ToolInputError("Schedule time must be in the future.") }
    }

    static let statuses = ["pending", "cancelled", "accepted", "unconfirmed", "failed"]
    static let finishedStatuses = ["cancelled", "accepted", "unconfirmed", "failed"]

    /// Failed entries include their message so a client can fix the cause and schedule it again.
    func list(status: String? = nil) throws -> [[String: Value]] {
        if let status, !Self.statuses.contains(status) { throw ToolInputError("Unknown schedule status.") }
        let filter = status == nil ? "" : " WHERE status=?"
        return try query(
            "SELECT id, due, status, subject, detail, CASE WHEN status='failed' THEN payload END FROM schedule"
                + filter + " ORDER BY due, id",
            status.map { [$0] } ?? []
        ).map { row in
            var entry: [String: Value] = [
                "id": .string(row[0]),
                "scheduledTime": .string(Date(timeIntervalSince1970: Double(row[1]) ?? 0).formatted(.iso8601)),
                "status": .string(row[2]), "subject": .string(row[3]), "detail": .string(row[4]),
            ]
            if !row[5].isEmpty, let message = try? JSONDecoder().decode(Value.self, from: Data(row[5].utf8)) {
                entry["message"] = message
            }
            return entry
        }
    }

    func cancel(_ id: String) throws {
        _ = try change(["id": .string(id)], delete: false)
    }

    /// A single SQLite statement selects and changes only eligible records, even if delivery races it.
    func change(_ args: [String: Value], delete: Bool) throws -> [String] {
        let filter: String
        let parameters: [String]
        if let status = try args.optionalText("status") {
            guard args["id"] == nil, args["ids"] == nil,
                (delete ? Self.finishedStatuses.contains(status) : status == "pending")
            else { throw ToolInputError("Choose one eligible status or explicit ids.") }
            filter = "status=?"
            parameters = [status]
        } else {
            parameters = try args.selectedIDs()
            filter = "id IN (" + Array(repeating: "?", count: parameters.count).joined(separator: ",") + ")"
        }
        let operation =
            delete
            ? "DELETE FROM schedule WHERE status!='pending' AND (status='failed' OR payload IS NULL)"
            : "UPDATE schedule SET status='cancelled', payload=NULL WHERE status='pending'"
        let rows = try query(operation + " AND " + filter + " RETURNING id", parameters)
        if args["id"] != nil, rows.isEmpty { throw ToolInputError("No eligible scheduled message with this id.") }
        if !rows.isEmpty { changes.continuation.yield(()) }
        return rows.map { $0[0] }
    }

    func run() async {
        let signal = changes.continuation
        let observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: nil
        ) { _ in signal.yield(()) }
        let timer = DispatchSource.makeTimerSource()
        timer.setEventHandler { signal.yield(()) }
        timer.activate()
        defer {
            timer.cancel()
            NotificationCenter.default.removeObserver(observer)
        }
        do { try releaseInterruptedDeliveries() } catch {
            log.error("Interrupted scheduled mail could not be released: \(error.localizedDescription)")
        }
        signal.yield(())
        for await _ in changes.stream {
            timer.schedule(wallDeadline: .distantFuture)
            guard Self.deliveryEnabled() else { continue }
            do {
                while Self.deliveryEnabled(), try await deliverNext() { try Task.checkCancellation() }
                if let due = try query("SELECT MIN(due) FROM schedule WHERE status='pending'").first?.first.flatMap(
                    Double.init
                ),
                    Self.deliveryEnabled()
                {
                    // A wall-clock deadline also fires for overdue mail after system sleep.
                    let deadline = timespec(tv_sec: Int(due.rounded(.up)), tv_nsec: 0)
                    timer.schedule(wallDeadline: DispatchWallTime(timespec: deadline))
                }
            } catch is CancellationError { return } catch {
                log.error("Scheduled mail processing failed: \(error.localizedDescription)")
                timer.schedule(wallDeadline: .now() + .seconds(15))
            }
        }
    }

    /// A delivery still holds its message only while its sender runs.
    /// At launch, any such record belongs to a sender that was terminated,
    /// so its message is dropped and the record becomes finished history.
    /// A sender in another process still records its own outcome by id.
    func releaseInterruptedDeliveries() throws {
        _ = try query(
            """
            UPDATE schedule SET payload=NULL,
                detail='Delivery was interrupted. Check Mail before resending.'
            WHERE status='unconfirmed' AND payload IS NOT NULL
            """
        )
    }

    static func deliveryEnabled() -> Bool {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: "isEnabled") as? Bool != false, defaults.bool(forKey: "mailEnabled"),
            MailService.shared.areWritesEnabled(defaults: defaults)
        else {
            return false
        }
        return ToolSettings.load(offByDefault: [], defaults: defaults).isDisjoint(with: ["mail_send", "mail_schedule"])
    }

    /// The record changed while its script waited in the AppleScript queue:
    /// it was cancelled, or another process claimed it.
    private struct NotClaimed: Error {}

    /// A setting that delivery needs was turned off while the script waited in the AppleScript queue.
    private struct DeliveryPaused: Error {}

    /// Sends the next due message, if any, and returns whether there was one to handle.
    ///
    /// The record is claimed in `send`'s `beforeSending` hook, at the head of the AppleScript queue.
    /// Until then it stays pending: it can still be cancelled, the settings are checked again there,
    /// and a process that ends while the script waits leaves the message due.
    func deliverNext(
        now: Date = .now,
        isEnabled: @escaping @Sendable () -> Bool = { MailSchedule.deliveryEnabled() },
        send: @Sendable (OutgoingMail, @escaping @Sendable () throws -> Void) async throws -> Void = {
            try await $0.send(beforeSending: $1)
        }
    ) async throws -> Bool {
        let rows = try query(
            "SELECT id, payload FROM schedule WHERE status='pending' AND due<=? ORDER BY due, id LIMIT 1",
            [String(now.timeIntervalSince1970)]
        )
        guard let row = rows.first else { return false }
        let id = row[0]
        let mail: OutgoingMail
        do {
            mail = try JSONDecoder().decode(OutgoingMail.self, from: Data(row[1].utf8))
        } catch {
            _ = try query(
                "UPDATE schedule SET status='failed', detail=? WHERE id=? AND status='pending'",
                ["Not sent: \(error)", id]
            )
            return true
        }
        let claimed = OSAllocatedUnfairLock(initialState: false)
        do {
            try await send(mail) { [self] in
                guard isEnabled() else { throw DeliveryPaused() }
                // Claim exactly once, including across app launches and concurrent processes.
                let rows = try query(
                    """
                    UPDATE schedule SET status='unconfirmed', detail='Delivery was started. Check Mail before resending.'
                    WHERE id=? AND status='pending' RETURNING id
                    """,
                    [id]
                )
                guard !rows.isEmpty else { throw NotClaimed() }
                claimed.withLock { $0 = true }
            }
        } catch {
            guard claimed.withLock({ $0 }) else {
                // Nothing reached Mail, and the record isn't this call's to change.
                switch error {
                case is DeliveryPaused: return false
                case is NotClaimed: return true
                default: throw error
                }
            }
            if error is CancellationError {
                // Cancelled after the claim but before the script ran, so nothing reached Mail.
                _ = try query("UPDATE schedule SET status='pending', detail='' WHERE id=?", [id])
                throw CancellationError()
            }
            let reason = String(describing: error)
            if OutgoingMail.wasNotSent(error) {
                _ = try query("UPDATE schedule SET status='failed', detail=? WHERE id=?", ["Not sent: \(reason)", id])
            } else {
                _ = try query("UPDATE schedule SET payload=NULL, detail=? WHERE id=?", [reason, id])
            }
            return true
        }
        _ = try query("UPDATE schedule SET status='accepted', payload=NULL, detail='' WHERE id=?", [id])
        return true
    }

    /// Runs one statement on its own connection.
    /// It reads only `directory`, so `deliverNext` can claim a record from the AppleScript queue.
    private nonisolated func query(
        _ sql: String,
        _ arguments: [String] = [],
        create: Bool = false
    ) throws -> [[String]] {
        let url = directory.appendingPathComponent("queue.sqlite")
        if create {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } else if !FileManager.default.fileExists(atPath: url.path) {
            return []
        }
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | (create ? SQLITE_OPEN_CREATE : 0)
        let status = sqlite3_open_v2(url.path, &db, flags, nil)
        defer { sqlite3_close(db) }
        guard status == SQLITE_OK else { throw ToolInputError("Could not open the mail schedule.") }
        sqlite3_busy_timeout(db, 1500)
        if create {
            _ = try ReadOnlyIndex.query(
                db,
                """
                CREATE TABLE IF NOT EXISTS schedule (id TEXT PRIMARY KEY, due REAL NOT NULL, status TEXT NOT NULL,
                    payload TEXT, subject TEXT NOT NULL, detail TEXT NOT NULL DEFAULT '')
                """
            )
        }
        return try ReadOnlyIndex.query(db, sql, parameters: arguments)
    }
}

extension MailService {
    var scheduleMail: Tool {
        var fields = OutgoingMail.fields
        fields["scheduledTime"] = .string(
            description: "ISO 8601 timestamp with explicit UTC offset or Z.",
            format: .dateTime
        )
        return Tool(
            name: "mail_schedule",
            description:
                "Queue mail for delivery while iMCP, Mail tools and sending are enabled. The user confirms it in iMCP when it is queued, not again at delivery. Overdue messages run on wake or next launch.",
            inputSchema: .object(
                properties: fields,
                required: ["to", "subject", "body", "scheduledTime"],
                additionalProperties: false
            ),
            annotations: .init(title: "Schedule Mail", destructiveHint: true, openWorldHint: true)
        ) { args in
            // Delivery needs mail_send too (see deliveryEnabled),
            // so don't queue mail that would wait until sending is turned back on.
            try ToolSettings.checkWrite("mail_send", of: self)
            let time = try args.requiredText("scheduledTime")
            guard time.count > 10, time.dropFirst(10).contains(where: { "Zz+-".contains($0) }),
                let date = ISO8601DateFormatter.lenientDate(fromISO8601String: time)
            else {
                throw ToolInputError("Use an ISO 8601 timestamp with an explicit offset.")
            }
            try MailSchedule.checkFuture(date)
            let mail = try OutgoingMail(args)
            // Reject an unknown sender now instead of at delivery.
            try await mail.verifySender()
            // The person approves now; delivery at the scheduled time doesn't ask again.
            let request = mail.confirmationRequest(
                action: "Schedule Mail",
                clientName: ToolCallContext.clientName,
                scheduledTime: date
            )
            let id = try await self.outboundConfirmer.approve(request) {
                // The window can stay up for 50 seconds; the person may have turned sending off meanwhile.
                try ToolSettings.checkWrite("mail_send", of: self)
                try ToolSettings.checkWrite("mail_schedule", of: self)
                return try await MailSchedule.shared.enqueue(mail, at: date)
            }
            return ["id": id, "status": "pending"]
        }
    }

    var listScheduledMail: Tool {
        Tool(
            name: "mail_scheduled_list",
            description:
                "List pending, cancelled, accepted, unconfirmed and failed scheduled messages. Failed entries were never handed to Mail and include their message.",
            inputSchema: .object(
                properties: ["status": .string(enum: MailSchedule.statuses.map { .string($0) })],
                additionalProperties: false
            ),
            annotations: .init(title: "List Scheduled Mail", readOnlyHint: true, openWorldHint: false)
        ) { args in
            try await MailSchedule.shared.list(status: args.optionalText("status"))
        }
    }

    var cancelScheduledMail: Tool {
        scheduledChange(delete: false)
    }

    var deleteScheduledMail: Tool {
        scheduledChange(delete: true)
    }

    private func scheduledChange(delete: Bool) -> Tool {
        let statuses = delete ? MailSchedule.finishedStatuses : ["pending"]
        return Tool(
            name: delete ? "mail_scheduled_delete" : "mail_scheduled_cancel",
            description: delete
                ? "Delete finished schedule history by id, ids or status. Pending and in-flight records are protected."
                : "Cancel pending mail by id, ids or explicit pending status. A batch returns affected ids.",
            inputSchema: .object(
                properties: [
                    "id": .string(), "ids": .array(items: .string()),
                    "status": .string(enum: statuses.map { .string($0) }),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: delete ? "Delete Mail Schedule History" : "Cancel Scheduled Mail",
                destructiveHint: true,
                openWorldHint: false
            )
        ) { args in
            let ids = try await MailSchedule.shared.change(args, delete: delete)
            return !delete && args["id"] != nil ? Value.bool(true) : .array(ids.map(Value.string))
        }
    }
}
