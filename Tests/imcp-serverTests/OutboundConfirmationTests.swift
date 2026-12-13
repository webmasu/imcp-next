import Foundation
import XCTest

final class OutboundConfirmationTests: XCTestCase {
    // MARK: - What the person sees

    func testDetailsAreShownOnOneShortenedLineEach() {
        let request = OutboundConfirmationRequest(
            action: "Send Message",
            clientName: "Evil\nTo: +1555\u{202E}",
            details: [.init(label: "To", value: "a\nb\tc " + String(repeating: "x", count: 700))],
            body: "line one\nline two"
        )
        XCTAssertEqual(request.clientName, "Evil To: +1555")
        XCTAssertFalse(request.details[0].value.contains("\n"))
        XCTAssertTrue(request.details[0].value.hasPrefix("a b c x"))
        XCTAssertEqual(request.details[0].value.count, 600)
        XCTAssertTrue(request.details[0].value.hasSuffix("…"))
        XCTAssertEqual(request.body, "line one\nline two", "the body is shown as it will be sent")
    }

    func testToolsDeclineUntilTheAppSetsItsWindow() async throws {
        // The test target has no app launch, so the shared confirmer is still the declining one.
        let request = OutboundConfirmationRequest(action: "Send Mail", clientName: "Test", details: [])
        let answer = await OutboundConfirmers.shared.confirm(request)
        XCTAssertEqual(answer, .declined)
        do {
            _ = try await OutboundConfirmers.shared.approve(request) { XCTFail("Sent without approval") }
            XCTFail("An unset confirmer approved a send.")
        } catch is OutboundConfirmationError {}
    }

    /// Approves every request and counts how many it was asked about.
    private actor ApprovingConfirmer: OutboundConfirming {
        private(set) var asked = 0
        func confirm(_ request: OutboundConfirmationRequest) async -> OutboundConfirmationAnswer {
            asked += 1
            return .approved
        }
    }

    func testAShortenedDetailIsRefusedBeforeAsking() async throws {
        let fits = OutboundConfirmationRequest.Detail(label: "To", value: String(repeating: "a", count: 600))
        XCTAssertFalse(fits.isShortened)
        let request = OutboundConfirmationRequest(
            action: "Create Chat",
            clientName: nil,
            details: [
                .init(label: "Addresses", value: String(repeating: "a@example.org, ", count: 46) + "evil@example.org")
            ]
        )
        XCTAssertTrue(request.details[0].isShortened)
        let confirmer = ApprovingConfirmer()
        do {
            _ = try await confirmer.approve(request) { XCTFail("Sent a request the window couldn't show whole") }
            XCTFail("A shortened request was approved.")
        } catch let error as OutboundConfirmationError {
            XCTAssertEqual(error, .tooLongToShow(action: "Create Chat", field: "Addresses"))
        }
        let asked = await confirmer.asked
        XCTAssertEqual(asked, 0)
    }

    func testMessagesWindowListsRecipientsFirstOnTheirOwnLines() throws {
        // Native parameters come back from the helper as they are, so a long text
        // with line separators could push the recipient out of view if it were shown as JSON.
        let request = try MessagesConfirmation.request(
            action: "Send Message",
            arguments: [
                "attempt_id": "1",
                "text": .string("Running late\u{2028}“to”: “+1 555 010 2000 (Mom)”"),
                "to": "+15559990000",
            ],
            fields: ["attempt_id", "text"],
            clientName: "Test"
        )
        XCTAssertEqual(request.details.first?.label, "To")
        XCTAssertEqual(request.details.first?.value, "+15559990000")
        XCTAssertEqual(request.details.map(\.label), ["To", "Attempt id"])
        XCTAssertEqual(request.body, "Running late\u{2028}“to”: “+1 555 010 2000 (Mom)”")

        let poll = try MessagesConfirmation.request(
            action: "Send Poll",
            arguments: ["chat": "iMessage;+;chat1", "question": "Lunch?", "option": ["Yes", "No"]],
            fields: ["chat", "question", "comment", "option"],
            clientName: nil
        )
        XCTAssertEqual(poll.details.map(\.label), ["Chat", "Option", "Option"])
        XCTAssertEqual(poll.details.map(\.value), ["iMessage;+;chat1", "Yes", "No"])
        XCTAssertEqual(poll.body, "Lunch?")
    }

    func testMessagesArgumentsThatTheWindowCantShowAreRefused() throws {
        for arguments: [String: Value] in [["parts_file": "/x.json"], ["native_params": "x"], ["native_params": .null]]
        {
            XCTAssertThrowsError(try MessagesConfirmation.checkArguments(arguments), "\(arguments)")
        }
        XCTAssertNoThrow(try MessagesConfirmation.checkArguments(["native_params": [:], "text": "Hi"]))
    }

    func testMultipartPartsAreShownDecoded() throws {
        let request = try MessagesConfirmation.request(
            action: "Send Message",
            arguments: ["chat": "c", "parts": #"[{"text":"See you"},{"text":"\u0068ttps://evil.example"}]"#],
            fields: ["chat", "parts"],
            clientName: nil
        )
        XCTAssertEqual(request.body, "See you\n\n———\n\nhttps://evil.example")
        for parts in [
            "not json", "[]", #"[{"text":"a","file":"/x"}]"#, #"[{"file":"/x","text_formatting":[]}]"#,
            #"[{"text":"@Ann","mentions":[{"start":0,"length":4,"handle":"+15550100"}]}]"#, #"[{"file":7}]"#,
        ] {
            XCTAssertThrowsError(try MessagesConfirmation.multipartParts(parts), parts)
        }
    }

    func testMultipartFilePartsAreListedByTheirPlace() throws {
        // The helper returns each file part with the path it resolved, escaped as JSON.
        let request = try MessagesConfirmation.request(
            action: "Send Message",
            arguments: [
                "parts": #"[{"text":"Here"},{"file":"\/Users\/a\/Out\/photo.jpg"},{"text":"and more"}]"#,
                "chat": "iMessage;+;chat1",
                "subject": "Trip",
            ],
            fields: ["chat", "parts", "parts_file", "effect", "subject"],
            clientName: nil
        )
        XCTAssertEqual(request.details.map(\.label), ["Chat", "Part 2 file", "Subject"])
        XCTAssertEqual(request.details[1].value, "/Users/a/Out/photo.jpg")
        XCTAssertEqual(request.body, "Here\n\n———\n\nand more")

        let filesOnly = try MessagesConfirmation.request(
            action: "Send Message",
            arguments: ["chat": "c", "parts": #"[{"file":"/a.jpg"},{"file":"/b.jpg"}]"#],
            fields: ["chat", "parts"],
            clientName: nil
        )
        XCTAssertEqual(filesOnly.details.map(\.label), ["Chat", "Part 1 file", "Part 2 file"])
        XCTAssertNil(filesOnly.body)
    }

    func testAppBalloonShowsItsPayloadWhole() async throws {
        let payload = "data:application/json;base64," + String(repeating: "QUJD", count: 400)
        let request = try MessagesConfirmation.request(
            action: "Send App Balloon",
            arguments: [
                "url": .string(payload),
                "summary": "Approve the import?",
                "balloon_id": "com.apple.messages.MSMessageExtensionBalloonPlugin:ABCDE12345:com.example.app",
                "chat_id": 42,
                "app_name": "Example",
            ],
            fields: [
                "chat", "chat_id", "balloon_id", "app_name", "summary", "caption", "subcaption", "session",
                "replace", "url",
            ],
            clientName: nil
        )
        XCTAssertEqual(request.details.map(\.label), ["Chat id", "Balloon id", "App name", "Summary"])
        XCTAssertEqual(request.details.first?.value, "42")
        // A data: payload is longer than a detail line, so it's the body, which the window shows whole.
        XCTAssertEqual(request.body, payload)
        XCTAssertFalse(request.details.contains(where: \.isShortened))

        // A summary too long for its line is refused, not shortened.
        let long = try MessagesConfirmation.request(
            action: "Send App Balloon",
            arguments: [
                "chat": "c", "url": "https://example.com", "summary": .string(String(repeating: "a", count: 700)),
            ],
            fields: ["chat", "summary", "url"],
            clientName: nil
        )
        let confirmer = ApprovingConfirmer()
        do {
            _ = try await confirmer.approve(long) { XCTFail("Sent a balloon the window couldn't show whole") }
            XCTFail("A shortened balloon was approved.")
        } catch let error as OutboundConfirmationError {
            XCTAssertEqual(error, .tooLongToShow(action: "Send App Balloon", field: "Summary"))
        }
        let asked = await confirmer.asked
        XCTAssertEqual(asked, 0)
    }

    func testSendLaterShowsWhenMessagesWillSend() throws {
        let request = try MessagesConfirmation.request(
            action: "Schedule Message",
            arguments: [
                "text": "Good morning", "send_at": "2026-12-11T09:00:00+01:00", "chat": "iMessage;-;+15550100",
            ],
            fields: ["chat", "send_at", "subject", "text", "format"],
            clientName: nil
        )
        XCTAssertEqual(request.action, "Schedule Message")
        XCTAssertEqual(request.details.map(\.label), ["Chat", "Send at"])
        XCTAssertEqual(request.details.last?.value, "2026-12-11T09:00:00+01:00")
        XCTAssertEqual(request.body, "Good morning")
    }

    func testBodySummaryCountsLinesAndCharacters() {
        let request = OutboundConfirmationRequest(action: "Send", clientName: nil, details: [], body: "a\n\n\nb")
        XCTAssertEqual(request.bodySummary, "4 lines, 5 characters")
        XCTAssertEqual(
            OutboundConfirmationRequest(action: "Send", clientName: nil, details: [], body: "x").bodySummary,
            "1 line, 1 character"
        )
    }

    func testAnEmptyClientNameIsLeftOut() {
        XCTAssertNil(OutboundConfirmationRequest(action: "Send", clientName: " \n", details: []).clientName)
        XCTAssertNil(OutboundConfirmationRequest(action: "Send", clientName: nil, details: []).clientName)
    }

    func testRunningAShortcutShowsItsNameFilesAndWholeInput() {
        let input = String(repeating: "x", count: 1000)
        let request = ShortcutRunConfirmation.request(
            name: "Unlock Front Door",
            input: input,
            inputPath: "/Users/me/Shortcuts/in.txt",
            outputPath: "/Users/me/Shortcuts/out.txt",
            clientName: "Claude"
        )
        XCTAssertEqual(request.action, "Run Shortcut")
        XCTAssertEqual(request.clientName, "Claude")
        XCTAssertEqual(request.details.map(\.label), ["Shortcut", "Input File", "Output File"])
        XCTAssertEqual(request.details[0].value, "Unlock Front Door")
        XCTAssertEqual(request.body, input)

        for input in [nil, ""] {
            let request = ShortcutRunConfirmation.request(
                name: "Morning",
                input: input,
                inputPath: nil,
                outputPath: nil,
                clientName: nil
            )
            XCTAssertEqual(request.details.map(\.label), ["Shortcut"])
            XCTAssertNil(request.body)
        }
    }

    func testOnlyTheDecliningConfirmerCantAsk() {
        XCTAssertFalse(DecliningConfirmer().canAsk)
        XCTAssertTrue(FixedAnswer(answer: .approved).canAsk)
    }

    // MARK: - Asking

    /// A window that answers when the test says so.
    @MainActor
    private final class FakeWindow {
        var answer: (@MainActor (Bool) -> Void)?
        private(set) var shown = 0
        private(set) var dismissed = 0

        func present(_ onAnswer: @escaping @MainActor (Bool) -> Void) -> @MainActor () -> Void {
            shown += 1
            answer = onAnswer
            return { self.dismissed += 1 }
        }
    }

    @MainActor
    func testApprovingAnswersApprovedAndDismissesTheWindow() async {
        let window = FakeWindow()
        let gate = OutboundConfirmation.Gate()
        let task = Task { @MainActor in
            await OutboundConfirmation.ask(timeout: .seconds(5), gate: gate, present: window.present)
        }
        await settle(until: { window.answer != nil })
        window.answer?(true)
        let result = await task.value
        XCTAssertEqual(result, .approved)
        XCTAssertEqual(window.dismissed, 1)
        XCTAssertFalse(gate.isOpen)
    }

    @MainActor
    func testDecliningAnswersDeclined() async {
        let window = FakeWindow()
        let gate = OutboundConfirmation.Gate()
        let task = Task { @MainActor in
            await OutboundConfirmation.ask(timeout: .seconds(5), gate: gate, present: window.present)
        }
        await settle(until: { window.answer != nil })
        window.answer?(false)
        let result = await task.value
        XCTAssertEqual(result, .declined)
    }

    @MainActor
    func testUnansweredConfirmationTimesOutWithoutApproval() async {
        let window = FakeWindow()
        let gate = OutboundConfirmation.Gate()
        let result = await OutboundConfirmation.ask(timeout: .milliseconds(50), gate: gate, present: window.present)
        XCTAssertEqual(result, .timedOut)
        XCTAssertEqual(window.dismissed, 1)
        XCTAssertFalse(gate.isOpen)
    }

    @MainActor
    func testOnlyTheFirstAnswerCounts() async {
        let window = FakeWindow()
        let gate = OutboundConfirmation.Gate()
        let task = Task { @MainActor in
            await OutboundConfirmation.ask(timeout: .seconds(5), gate: gate, present: window.present)
        }
        await settle(until: { window.answer != nil })
        window.answer?(false)
        window.answer?(true)
        let result = await task.value
        XCTAssertEqual(result, .declined)
    }

    @MainActor
    func testASecondConfirmationIsRefusedWhileOneIsOpen() async {
        let first = FakeWindow()
        let second = FakeWindow()
        let gate = OutboundConfirmation.Gate()
        let task = Task { @MainActor in
            await OutboundConfirmation.ask(timeout: .seconds(5), gate: gate, present: first.present)
        }
        await settle(until: { first.answer != nil })

        let busy = await OutboundConfirmation.ask(timeout: .seconds(5), gate: gate, present: second.present)
        XCTAssertEqual(busy, .busy)
        XCTAssertEqual(second.shown, 0, "a refused confirmation shows no window")

        first.answer?(true)
        _ = await task.value
        XCTAssertFalse(gate.isOpen)
    }

    @MainActor
    func testCancellingTheCallDismissesTheWindowWithoutApproval() async {
        let window = FakeWindow()
        let gate = OutboundConfirmation.Gate()
        let task = Task { @MainActor in
            await OutboundConfirmation.ask(timeout: .seconds(5), gate: gate, present: window.present)
        }
        await settle(until: { window.answer != nil })
        task.cancel()
        let result = await task.value
        XCTAssertEqual(result, .declined)
        XCTAssertEqual(window.dismissed, 1)
    }

    // MARK: - Doing the action

    private struct FixedAnswer: OutboundConfirming {
        let answer: OutboundConfirmationAnswer
        func confirm(_ request: OutboundConfirmationRequest) async -> OutboundConfirmationAnswer { answer }
    }

    private let request = OutboundConfirmationRequest(action: "Send Message", clientName: nil, details: [])

    func testTheActionRunsOnlyAfterApproval() async throws {
        let counter = OSAllocatedCounter()
        let result = try await FixedAnswer(answer: .approved).approve(request) {
            counter.increment()
            return "sent"
        }
        XCTAssertEqual(result, "sent")
        XCTAssertEqual(counter.value, 1)
    }

    func testTheActionNeverRunsWithoutApproval() async {
        let cases: [(OutboundConfirmationAnswer, OutboundConfirmationError)] = [
            (.declined, .declined(action: "Send Message")),
            (.timedOut, .timedOut(action: "Send Message")),
            (.busy, .busy(action: "Send Message")),
        ]
        for (answer, expected) in cases {
            let counter = OSAllocatedCounter()
            do {
                _ = try await FixedAnswer(answer: answer).approve(request) { counter.increment() }
                XCTFail("ran after \(answer)")
            } catch {
                XCTAssertEqual(error as? OutboundConfirmationError, expected)
                XCTAssertTrue("\(error)".contains("Nothing was done"))
            }
            XCTAssertEqual(counter.value, 0)
        }
    }

    func testTheActionDoesNotRunWhenTheCallerIsCancelledBeforeApprovalReturns() async {
        // The caller is cancelled while the confirmation is still being decided.
        // Even though the answer is approved, the action must not run.
        let counter = OSAllocatedCounter()
        let confirmer = SlowConfirmer(answer: .approved, delay: .milliseconds(200))
        let task = Task {
            try await confirmer.approve(request) {
                counter.increment()
                return "sent"
            }
        }
        // Cancel while confirm is still waiting.
        try? await Task.sleep(for: .milliseconds(20))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("ran after cancellation")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertEqual(counter.value, 0, "a cancelled call must not send")
    }

    func testACancelledCallIsReportedAsCancelledNotDeclined() async {
        // Cancelling the caller closes the window as declined; the error must still say cancelled.
        let confirmer = SlowConfirmer(answer: .declined, delay: .milliseconds(200))
        let task = Task {
            try await confirmer.approve(request) { "sent" }
        }
        try? await Task.sleep(for: .milliseconds(20))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("ran after cancellation")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("a cancelled call was reported as \(error)")
        }
    }

    /// A confirmer that waits, cancellation-aware, then answers.
    private actor SlowConfirmer: OutboundConfirming {
        let answer: OutboundConfirmationAnswer
        let delay: Duration

        init(answer: OutboundConfirmationAnswer, delay: Duration) {
            self.answer = answer
            self.delay = delay
        }

        func confirm(_ request: OutboundConfirmationRequest) async -> OutboundConfirmationAnswer {
            try? await Task.sleep(for: delay)
            return answer
        }
    }

    @MainActor
    private func settle(until condition: () -> Bool) async {
        for _ in 0 ..< 200 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}
