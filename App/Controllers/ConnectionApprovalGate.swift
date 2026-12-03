import MCP

/// The approval state of one MCP connection, and the requests in progress on it.
///
/// The SDK runs each request in its own task
/// and returns from `Server.start(transport:initializeHook:)`
/// before the client sends `initialize`.
/// A client can send other requests before `initialize`,
/// or while its `initialize` waits for the user to decide.
/// The gate records the decision so that handlers can refuse those requests.
///
/// The SDK cancels a request's task only when the client sends `notifications/cancelled`,
/// not when the client disconnects or the server stops.
/// The gate runs each approved request in a task that ``close()`` and ``cancelRequests()`` cancel,
/// so that a tool call still waiting to run, such as on the AppleScript queue,
/// doesn't run for a client that left or while iMCP is turned off.
actor ConnectionApprovalGate {
    private enum State {
        case pending
        case deciding
        case approved
        case denied
    }

    private var state = State.pending
    /// Cancels each request in progress, by request number.
    private var requests: [Int: @Sendable () -> Void] = [:]
    private var nextRequest = 0
    private var isClosed = false

    /// Asks for a decision on the first `initialize` of the connection.
    ///
    /// Only the first call runs `decide`.
    /// Later calls throw without asking,
    /// whether the first decision is pending, approved, or denied.
    ///
    /// - Returns: What `decide` returned for an approved connection.
    /// - Throws: `MCPError.connectionClosed` if `decide` denies the connection by returning `nil`,
    ///   or `MCPError.invalidRequest` if a decision was already requested.
    @discardableResult
    func approve<Admission: Sendable>(using decide: @Sendable () async -> Admission?) async throws -> Admission {
        guard state == .pending else {
            throw MCPError.invalidRequest("Connection approval was already requested")
        }

        state = .deciding
        let admission = await decide()
        state = admission != nil ? .approved : .denied

        guard let admission else {
            throw MCPError.connectionClosed
        }
        return admission
    }

    /// Asks for a yes-or-no decision on the first `initialize` of the connection.
    /// See ``approve(using:)-(()->Admission?)``.
    func approve(using decide: @Sendable () async -> Bool) async throws {
        try await approve { await decide() ? () : nil }
    }

    /// Whether the user approved the connection.
    var isApproved: Bool {
        state == .approved
    }

    /// Throws unless the user approved the connection.
    func requireApproval() throws {
        guard isApproved else {
            throw MCPError.invalidRequest("Connection is not approved")
        }
    }

    /// Runs `operation` as one of the connection's requests,
    /// in a task that ``close()`` and ``cancelRequests()`` cancel.
    /// Cancelling the calling task, as the SDK does for `notifications/cancelled`, cancels it too.
    ///
    /// - Throws: `MCPError.connectionClosed` after ``close()``, or what `operation` throws.
    func run<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        guard !isClosed else { throw MCPError.connectionClosed }
        let id = nextRequest
        nextRequest += 1
        let task = Task { try await operation() }
        requests[id] = { task.cancel() }
        defer { requests[id] = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Cancels the requests in progress and refuses later ones. Call it when the connection closes.
    func close() {
        isClosed = true
        cancelRequests()
    }

    /// Cancels the requests in progress, such as when iMCP is turned off.
    /// A tool call stops where it checks for cancellation,
    /// as `NSAppleScript.execute` does right before its script starts.
    func cancelRequests() {
        for cancel in requests.values {
            cancel()
        }
    }
}

extension MCP.Client.Info {
    /// The name that the client gives for itself in `initialize`: its title, or else its name.
    /// Any process can choose it.
    var reportedName: String { title ?? name }
}

extension MCP.Server {
    /// Starts the server and registers handlers
    /// only after the user approves the connection.
    ///
    /// - Parameters:
    ///   - transport: The transport for the connection.
    ///   - gate: The approval state of the connection.
    ///   - approve: Asks the user to approve the client. Runs at most once.
    ///   - registerHandlers: Registers the handlers. Runs only after approval.
    func start(
        transport: any Transport,
        gate: ConnectionApprovalGate,
        approve: @escaping @Sendable (Client.Info) async -> Bool,
        registerHandlers: @escaping @Sendable () async -> Void
    ) async throws {
        try await start(
            transport: transport,
            gate: gate,
            admit: { await approve($0) ? () : nil },
            registerHandlers: { _ in await registerHandlers() }
        )
    }

    /// Starts the server and registers handlers
    /// only after the user approves the connection,
    /// and gives the handlers what the approval returned.
    ///
    /// The handlers get the admission from the approval itself,
    /// so they can't see anything that the client said before it.
    ///
    /// - Parameters:
    ///   - transport: The transport for the connection.
    ///   - gate: The approval state of the connection.
    ///   - admit: Asks the user to approve the client,
    ///     and returns how iMCP admitted it, or `nil` to deny it. Runs at most once.
    ///   - registerHandlers: Registers the handlers for the admission. Runs only after approval.
    func start<Admission: Sendable>(
        transport: any Transport,
        gate: ConnectionApprovalGate,
        admit: @escaping @Sendable (Client.Info) async -> Admission?,
        registerHandlers: @escaping @Sendable (Admission) async -> Void
    ) async throws {
        try await start(transport: transport) { clientInfo, _ in
            let admission = try await gate.approve { await admit(clientInfo) }
            await registerHandlers(admission)
        }
    }

    /// Sends `notification` only if the user approved the connection.
    ///
    /// A connection that waits for approval has no handlers,
    /// so it must not learn that iMCP's tools changed.
    ///
    /// - Returns: Whether the server sent the notification.
    @discardableResult
    func notify<N: MCP.Notification>(
        _ notification: Message<N>,
        ifApprovedBy gate: ConnectionApprovalGate
    ) async throws -> Bool {
        guard await gate.isApproved else { return false }
        try await notify(notification)
        return true
    }

    /// Registers a handler that refuses requests
    /// until the user approves the connection,
    /// and that the gate cancels when the connection closes.
    @discardableResult
    func withApprovedMethodHandler<M: Method>(
        _ type: M.Type,
        gate: ConnectionApprovalGate,
        handler: @escaping @Sendable (M.Parameters) async throws -> M.Result
    ) -> Self {
        withMethodHandler(type) { parameters in
            try await gate.requireApproval()
            return try await gate.run { try await handler(parameters) }
        }
    }
}
