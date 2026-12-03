import Foundation
import MCP
import OSLog

private let log = Logger.server

// MARK: - Tailnet node

/// What iMCP needs to start its own node on a tailnet.
struct TailnetNodeConfiguration: Equatable, Sendable {
    /// The name that the node asks for on the tailnet.
    var hostname: String
    /// The directory where the node keeps its keys and state.
    var stateDirectory: URL
    /// A key that logs the node in without a browser.
    /// iMCP uses it for one start and doesn't keep it.
    var authKey: String?
}

/// iMCP's own node on a tailnet.
///
/// The app uses an embedded Tailscale node;
/// tests use a fake, so that they don't need a tailnet.
protocol TailnetNode: Sendable {
    func status() async throws -> TailnetStatus
    /// The device and user at a tailnet IP address.
    func whois(_ address: String) async throws -> TailnetPeer
    /// Listens for TCP connections on one of the node's tailnet addresses.
    func listen(on address: String, port: UInt16) async throws -> any TailnetListener
    func logout() async throws
    /// Stops the node.
    /// The node's listeners and connections close.
    func close() async
}

protocol TailnetListener: Sendable {
    /// The next connection.
    /// Throws when the listener closes.
    func accept() async throws -> any TailnetConnection
}

/// A TCP connection that a peer opened to the node.
protocol TailnetConnection: Sendable {
    /// The peer's tailnet IP address, without a port.
    var remoteAddress: String? { get }
    /// The next bytes from the peer, or empty data when the peer closes the connection.
    /// Throws when no bytes arrive before the timeout.
    func receive(timeout: Duration) async throws -> Data
    /// Sends all the bytes, or throws.
    func send(_ data: Data, timeout: Duration) async throws
    func close() async
}

/// The node itself, once it's on the tailnet.
struct TailnetSelf: Equatable, Sendable {
    var stableID: String
    var userID: Int64
    var ipv4Address: String
    var ipv6Address: String?
    /// The MagicDNS name, without the trailing dot.
    var dnsName: String?
    var isTagged: Bool

    /// The names that clients can use for the node in the `Host` header.
    var hostNames: [String] {
        var names = [ipv4Address]
        if let dnsName {
            names.append(dnsName)
            if let label = dnsName.split(separator: ".").first {
                names.append(String(label))
            }
        }
        return names
    }
}

/// The device and user at a tailnet address.
struct TailnetPeer: Equatable, Sendable {
    var stableID: String
    var deviceName: String
    var userID: Int64
    var isTagged: Bool
}

/// The parts of a node's status that iMCP reads.
struct TailnetStatus: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case starting
        /// The node needs its owner to log in at the URL,
        /// once the control server provides one.
        case needsLogin(URL?)
        /// An admin of the tailnet must approve the node.
        case needsApproval
        case running(TailnetSelf)
        case stopped
    }

    var state: State
    /// The host names of the other nodes, by stable ID.
    var peerNames: [String: String] = [:]

    init(state: State, peerNames: [String: String] = [:]) {
        self.state = state
        self.peerNames = peerNames
    }

    /// Reads the JSON encoding of a node's `ipnstate.Status`.
    init(json data: Data) throws {
        struct Node: Decodable {
            var ID: String?
            var HostName: String?
            var DNSName: String?
            var TailscaleIPs: [String]?
            var UserID: Int64?
            var Tags: [String]?
        }
        struct Status: Decodable {
            var BackendState: String
            var AuthURL: String?
            var TailscaleIPs: [String]?
            var selfNode: Node?
            var Peer: [String: Node]?

            enum CodingKeys: String, CodingKey {
                case BackendState, AuthURL, TailscaleIPs, Peer
                case selfNode = "Self"
            }
        }

        let status = try JSONDecoder().decode(Status.self, from: data)
        for peer in (status.Peer ?? [:]).values {
            if let id = peer.ID, !id.isEmpty, let name = peer.HostName, !name.isEmpty {
                peerNames[id] = name
            }
        }

        switch status.BackendState {
        case "NeedsLogin":
            let url = status.AuthURL.flatMap { $0.isEmpty ? nil : URL(string: $0) }
            state = .needsLogin(url)
        case "NeedsMachineAuth":
            state = .needsApproval
        case "Stopped":
            state = .stopped
        case "Running":
            let addresses = status.selfNode?.TailscaleIPs ?? status.TailscaleIPs ?? []
            guard let node = status.selfNode,
                let stableID = node.ID, !stableID.isEmpty,
                let userID = node.UserID, userID != 0,
                let ipv4 = addresses.first(where: { $0.contains(".") })
            else {
                state = .starting
                return
            }
            let dnsName = node.DNSName.map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }
            state = .running(
                TailnetSelf(
                    stableID: stableID,
                    userID: userID,
                    ipv4Address: ipv4,
                    ipv6Address: addresses.first { $0.contains(":") },
                    dnsName: dnsName?.isEmpty == false ? dnsName : nil,
                    isTagged: !(node.Tags ?? []).isEmpty
                )
            )
        default:
            state = .starting
        }
    }
}

// MARK: - Remote access server

/// Serves MCP over HTTP to the owner's other devices on their tailnet.
///
/// iMCP runs its own Tailscale node, so the server's address belongs only to iMCP.
/// The server listens only on that node's tailnet IPv4 address.
/// Each request must come from an untagged device
/// that belongs to the same Tailscale user as the node,
/// and must carry an access token.
/// Sessions follow the 2025-11-25 Streamable HTTP transport.
actor RemoteAccessServer {
    enum State: Equatable, Sendable {
        case off
        case starting
        /// The node needs its owner to log in at the URL,
        /// or is waiting for the control server to provide one.
        case needsLogin(URL?)
        /// An admin of the tailnet must approve the node.
        case needsApproval
        /// The node logged in with tags, so iMCP can't tell which user owns it.
        /// Logging out is the way to log in again with a user's account.
        case tagged
        case running(Endpoint)
        case loggingOut
        case failed(String)

        /// The state's name without its values,
        /// so that logs don't include a login URL or an error message.
        var name: String {
            switch self {
            case .off: "off"
            case .starting: "starting"
            case .needsLogin: "needsLogin"
            case .needsApproval: "needsApproval"
            case .tagged: "tagged"
            case .running: "running"
            case .loggingOut: "loggingOut"
            case .failed: "failed"
            }
        }
    }

    /// Where clients reach the server.
    struct Endpoint: Equatable, Sendable {
        var url: String
        /// The node's MagicDNS name.
        var dnsName: String?
        var ipv4Address: String
        var ipv6Address: String?
    }

    struct Configuration: Equatable, Sendable {
        var isEnabled: Bool
        var port: UInt16
        var hostname: String
    }

    static let defaultPort: UInt16 = 4627
    static let maximumConnections = 32
    /// Connections from one address, so that one device can't take every connection.
    static let maximumConnectionsPerAddress = 8
    static let maximumSessions = 16
    /// Sessions for one token. A token at the limit replaces its own oldest session,
    /// so that one client can't take every session from the others.
    static let maximumSessionsPerToken = 4
    /// How long iMCP keeps a failed whois before it asks again.
    static let failedLookupLifetime: TimeInterval = 5
    /// How long a session with no requests and no open streams lasts.
    static let sessionIdleTimeout: TimeInterval = 60 * 60
    /// How often iMCP reads the node's status while it starts or waits for a login.
    static let startingRefreshInterval: Duration = .seconds(1)

    private struct Session {
        let tokenID: UUID
        /// The stable ID of the device that started the session.
        let deviceID: String
        /// The ID that the session's tool calls run under.
        let connectionID: UUID
        let transport: StatefulHTTPServerTransport
        let server: MCP.Server
        var lastActivity: Date
        var openStreams: Int
        /// The bytes of the events that the session's streams sent.
        var sentBytes = 0
    }

    private let tokenStore: AccessTokenStore
    private let stateDirectory: URL
    private let makeNode: @Sendable (TailnetNodeConfiguration) async throws -> any TailnetNode
    private let makeSessionServer: @Sendable (_ tokenID: UUID, _ connectionID: UUID) async -> MCP.Server?
    /// Releases what tool calls kept for a session's connection, such as files, once the session ends.
    private let sessionClosed: @Sendable (_ connectionID: UUID) -> Void
    /// How long iMCP trusts a whois answer before it asks again.
    private let peerLifetime: TimeInterval
    /// How often iMCP reads the node's status while the node is on the tailnet.
    private let refreshInterval: Duration
    /// The bytes that a session's streams can send before the session ends.
    /// The transport keeps every event that it sends until its session ends, so that a client can resume,
    /// so this limits the memory that one session holds.
    private let maximumSessionBytes: Int

    private var configuration = Configuration(isEnabled: false, port: defaultPort, hostname: "")
    private var stateHandler: (@Sendable (State) -> Void)?
    private var tokenUsageHandler: (@Sendable () -> Void)?
    private var state: State = .off {
        didSet {
            guard state != oldValue else { return }
            log.info("Remote access state: \(self.state.name, privacy: .public)")
            stateHandler?(state)
        }
    }

    /// Counts node starts, so that work for a stopped node can tell that it's stale.
    private var generation = 0
    private var node: (any TailnetNode)?
    private var monitorTask: Task<Void, Never>?
    /// The node's identity, while the server listens on its address.
    private var identity: TailnetSelf?
    /// The address that the listener is bound to, or `nil` when the server isn't listening.
    /// It stays bound while the node is off the tailnet, such as when it needs a login.
    private var listeningAddress: String?
    /// The tasks that serve open connections.
    private var connections: [UUID: Task<Void, Never>] = [:]
    /// The remote address of each open connection.
    private var connectionAddresses: [UUID: String] = [:]
    private var peers: [String: (peer: TailnetPeer?, expires: Date)] = [:]
    private var sessions: [String: Session] = [:]
    /// Counts the times that every session closed,
    /// so that a session that was starting then can tell that it's stale.
    private var sessionEpoch = 0
    /// Sessions that are starting, which count toward the session limit.
    private var pendingSessions = 0
    /// Sessions that are starting for each token, which count toward that token's limit.
    private var pendingSessionsByToken: [UUID: Int] = [:]

    init(
        tokenStore: AccessTokenStore,
        stateDirectory: URL,
        makeNode: @escaping @Sendable (TailnetNodeConfiguration) async throws -> any TailnetNode,
        sessionClosed: @escaping @Sendable (_ connectionID: UUID) -> Void = { _ in },
        makeSessionServer: @escaping @Sendable (_ tokenID: UUID, _ connectionID: UUID) async -> MCP.Server?,
        peerLifetime: TimeInterval = 60,
        refreshInterval: Duration = .seconds(15),
        maximumSessionBytes: Int = 64 << 20
    ) {
        self.tokenStore = tokenStore
        self.stateDirectory = stateDirectory
        self.makeNode = makeNode
        self.makeSessionServer = makeSessionServer
        self.sessionClosed = sessionClosed
        self.peerLifetime = peerLifetime
        self.refreshInterval = refreshInterval
        self.maximumSessionBytes = maximumSessionBytes
    }

    func setHandlers(
        state: @escaping @Sendable (State) -> Void,
        tokenUsage: @escaping @Sendable () -> Void
    ) {
        stateHandler = state
        tokenUsageHandler = tokenUsage
        state(self.state)
    }

    /// Starts the node when remote access is on, and stops it when it's off.
    /// A change to the port or host name restarts the node.
    func configure(_ configuration: Configuration) async {
        guard configuration != self.configuration else { return }
        self.configuration = configuration
        guard configuration.isEnabled else {
            await stopNode()
            state = .off
            return
        }
        await startNode()
    }

    func stop() async {
        await configure(Configuration(isEnabled: false, port: configuration.port, hostname: configuration.hostname))
    }

    // MARK: Node

    /// Starts the node again with an auth key, which logs it in without a browser.
    func logIn(authKey: String) async {
        guard configuration.isEnabled else { return }
        await startNode(authKey: authKey)
    }

    /// Starts the node again, such as to get a new login URL.
    func restartNode() async {
        guard configuration.isEnabled else { return }
        await startNode()
    }

    /// Logs the node out of the tailnet and starts it again, ready for another login.
    func logOut() async {
        guard configuration.isEnabled, let node else { return }
        let current = generation
        state = .loggingOut
        await closeAllSessions()
        do {
            try await node.logout()
        } catch {
            log.error("Couldn't log the remote access node out: \(error)")
            guard current == generation else { return }
            state = .failed("iMCP couldn't log out of Tailscale: \(error.localizedDescription)")
            return
        }
        // A new start asks the control server for a new login URL.
        guard current == generation else { return }
        await startNode()
    }

    private func startNode(authKey: String? = nil) async {
        await stopNode()
        // A refresh can start the node again, and remote access can turn off while the node stops.
        guard configuration.isEnabled else { return }
        guard configuration.port != 0 else {
            state = .failed("Choose a port from 1 to 65535.")
            return
        }
        state = .starting
        let current = generation
        let nodeConfiguration = TailnetNodeConfiguration(
            hostname: configuration.hostname,
            stateDirectory: stateDirectory,
            authKey: authKey
        )
        monitorTask = Task { [weak self] in
            await self?.runNode(nodeConfiguration, generation: current)
        }
    }

    private func stopNode() async {
        generation += 1
        monitorTask?.cancel()
        monitorTask = nil
        let node = self.node
        self.node = nil
        identity = nil
        listeningAddress = nil
        peers.removeAll()
        // A cancelled connection ends its stream and handles no more requests.
        // Each task closes its own connection, because closing it during a read isn't safe.
        for task in connections.values { task.cancel() }
        await closeAllSessions()
        await node?.close()
    }

    private func runNode(_ nodeConfiguration: TailnetNodeConfiguration, generation current: Int) async {
        let node: any TailnetNode
        do {
            node = try await makeNode(nodeConfiguration)
        } catch {
            log.error("Remote access node failed to start: \(error)")
            guard current == generation else { return }
            state = .failed("iMCP couldn't start its Tailscale node: \(error.localizedDescription)")
            return
        }
        guard current == generation, !Task.isCancelled else {
            await node.close()
            return
        }
        self.node = node

        while current == generation, !Task.isCancelled {
            await refresh(node, generation: current)
            await revalidatePeers(node, generation: current)
            await closeIdleSessions()
            try? await Task.sleep(for: identity == nil ? Self.startingRefreshInterval : refreshInterval)
        }
    }

    private func refresh(_ node: any TailnetNode, generation current: Int) async {
        let status: TailnetStatus
        do {
            status = try await node.status()
        } catch {
            log.error("Couldn't read the remote access node's status: \(error)")
            guard current == generation else { return }
            state = .failed("iMCP couldn't read its Tailscale node's status: \(error.localizedDescription)")
            return
        }
        guard current == generation, state != .loggingOut else { return }

        guard case .running(let me) = status.state else {
            if identity != nil {
                // The node left the tailnet, such as when its key expired.
                identity = nil
                peers.removeAll()
                await closeAllSessions()
            }
            switch status.state {
            case .needsLogin(let url): state = .needsLogin(url)
            case .needsApproval: state = .needsApproval
            case .starting, .stopped, .running: state = .starting
            }
            return
        }

        guard !me.isTagged else {
            if identity != nil {
                identity = nil
                peers.removeAll()
                await closeAllSessions()
            }
            state = .tagged
            return
        }
        if let listeningAddress, listeningAddress != me.ipv4Address {
            // The listener can't move to another address, so start over.
            // This also covers a node that logs in again and gets a new address,
            // which clears the identity first.
            await startNode()
            return
        }
        if let identity, identity != me {
            peers.removeAll()
            await closeAllSessions()
        }
        identity = me

        if listeningAddress == nil {
            do {
                let listener = try await node.listen(on: me.ipv4Address, port: configuration.port)
                guard current == generation else { return }
                listeningAddress = me.ipv4Address
                acceptConnections(from: listener, node: node, generation: current)
                log.notice("Remote access listening on \(me.ipv4Address, privacy: .public):\(self.configuration.port)")
            } catch {
                log.error("Remote access listener failed: \(error)")
                guard current == generation else { return }
                state = .failed("iMCP couldn't listen on port \(configuration.port): \(error.localizedDescription)")
                return
            }
        }

        let host = me.dnsName ?? me.ipv4Address
        state = .running(
            Endpoint(
                url: "http://\(host):\(configuration.port)/mcp",
                dnsName: me.dnsName,
                ipv4Address: me.ipv4Address,
                ipv6Address: me.ipv6Address
            )
        )
    }

    private func acceptConnections(
        from listener: any TailnetListener,
        node: any TailnetNode,
        generation current: Int
    ) {
        Task { [weak self] in
            while true {
                let connection: any TailnetConnection
                do {
                    connection = try await listener.accept()
                } catch {
                    break
                }
                guard let self else {
                    await connection.close()
                    return
                }
                await self.accept(connection, node: node, generation: current)
            }
            await self?.listenerEnded(generation: current)
        }
    }

    /// Lets the next refresh listen again if the node is still running.
    private func listenerEnded(generation current: Int) {
        guard current == generation else { return }
        listeningAddress = nil
    }

    // MARK: Connections

    private func accept(_ connection: any TailnetConnection, node: any TailnetNode, generation current: Int) async {
        guard current == generation, identity != nil, connections.count < Self.maximumConnections,
            let address = connection.remoteAddress,
            connectionAddresses.values.filter({ $0 == address }).count < Self.maximumConnectionsPerAddress
        else {
            await connection.close()
            return
        }
        let id = UUID()
        connectionAddresses[id] = address
        let http = HTTPServerConnection(connection)
        connections[id] = Task {
            // Ask who connected before reading anything, so that a device that may not use the server
            // can't hold a connection open or make iMCP read a request body.
            guard await self.authorizedPeer(at: address, node: node, generation: current) != nil else {
                await http.refuse(Self.forbiddenDevice)
                self.connectionClosed(id)
                return
            }
            await http.serve(
                { request in
                    // Check the device for each request,
                    // because its owner or tags can change while the connection is open.
                    guard let peer = await self.authorizedPeer(at: address, node: node, generation: current) else {
                        return (Self.forbiddenDevice, keepAlive: false)
                    }
                    let response = await self.respond(to: request, from: peer)
                    Self.logRequest(request, response: response, from: peer)
                    return (response, keepAlive: true)
                },
                streamEnded: { sessionID, sentBytes in
                    await self.streamEnded(sessionID: sessionID, sentBytes: sentBytes)
                }
            )
            self.connectionClosed(id)
        }
    }

    private func connectionClosed(_ id: UUID) {
        connections.removeValue(forKey: id)
        connectionAddresses.removeValue(forKey: id)
    }

    private static var forbiddenDevice: MCP.HTTPResponse {
        .error(
            statusCode: 403,
            .invalidRequest("Forbidden: Only devices that belong to the owner of this node can connect.")
        )
    }

    /// Whether a peer may use the server:
    /// an untagged device that belongs to the same user as the node.
    static func isAuthorized(_ peer: TailnetPeer, for node: TailnetSelf) -> Bool {
        !node.isTagged && !peer.isTagged && !peer.stableID.isEmpty && peer.userID == node.userID
    }

    /// The device at an address, if it may use the server now.
    /// Returns `nil` if the node is stopped, changed, or not on the tailnet.
    /// When the answer changes, closes the sessions of the device that was there.
    private func authorizedPeer(at address: String, node: any TailnetNode, generation current: Int) async
        -> TailnetPeer?
    {
        guard current == generation, let identity else { return nil }
        let cached = peers[address]
        if let cached, cached.expires > Date() {
            return cached.peer
        }
        var authorized: TailnetPeer?
        var identified = true
        do {
            let peer = try await node.whois(address)
            if Self.isAuthorized(peer, for: identity) {
                authorized = peer
            } else {
                log.notice(
                    "Rejected remote request from \(address, privacy: .public): another user or a tagged device"
                )
            }
        } catch {
            log.error("Couldn't identify the remote device at \(address, privacy: .public): \(error)")
            identified = false
        }
        // Keep the decision only for the node that made it.
        guard current == generation, identity == self.identity else { return nil }
        // Keep a failed lookup only briefly, so that a device whois can't identify
        // doesn't turn every connection into another lookup.
        let lifetime = identified ? peerLifetime : Self.failedLookupLifetime
        peers[address] = (authorized, Date().addingTimeInterval(lifetime))
        if let previous = cached?.peer, previous.stableID != authorized?.stableID {
            await closeSessions { $0.deviceID == previous.stableID }
        }
        return authorized
    }

    /// Asks again about the devices whose answers expired,
    /// so that a device that loses access loses its open streams too.
    private func revalidatePeers(_ node: any TailnetNode, generation current: Int) async {
        let now = Date()
        for (address, entry) in peers where entry.expires <= now {
            if entry.peer == nil {
                peers.removeValue(forKey: address)
            } else {
                _ = await authorizedPeer(at: address, node: node, generation: current)
            }
        }
    }

    // MARK: Requests

    private var originValidator: OriginValidator {
        let port = configuration.port
        let hosts = (identity?.hostNames ?? []).map { $0.lowercased() }
        // Clients leave the default port out of `Host` and `Origin`, so on port 80 a bare name matches too.
        let authorities = hosts.map { "\($0):\(port)" } + (port == 80 ? hosts : [])
        return OriginValidator(
            allowedHosts: authorities,
            allowedOrigins: authorities.map { "http://\($0)" }
        )
    }

    /// A `Host` value with its host name in lowercase and without the root dot,
    /// so that `Mac-iMCP.example.ts.net.:4627` matches `mac-imcp.example.ts.net:4627`.
    static func normalizedAuthority(_ value: String) -> String {
        var host = Substring(value.lowercased())
        var port = Substring()
        if let colon = host.lastIndex(of: ":"), !host[colon...].contains("]"),
            host[host.index(after: colon)...].allSatisfy(\.isNumber)
        {
            port = host[colon...]
            host = host[..<colon]
        }
        if host.hasSuffix("."), host.count > 1 { host = host.dropLast() }
        return String(host + port)
    }

    /// An `Origin` value with its scheme and authority normalized like `Host`.
    static func normalizedOrigin(_ value: String) -> String {
        guard let separator = value.range(of: "://") else { return value }
        let scheme = value[..<separator.lowerBound].lowercased()
        return scheme + "://" + normalizedAuthority(String(value[separator.upperBound...]))
    }

    /// Logs a request without its body or credentials.
    private static func logRequest(
        _ request: HTTPRequestMessage,
        response: MCP.HTTPResponse,
        from peer: TailnetPeer
    ) {
        let method = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?["method"] as? String
        log.info(
            "Remote request from \(peer.deviceName, privacy: .public): \(request.method, privacy: .public) \(request.path, privacy: .public) \(method ?? "-", privacy: .public), session \(request.header(HTTPHeaderName.sessionID) == nil ? "none" : "set", privacy: .public), token \(request.header(HTTPHeaderName.authorization) == nil ? "none" : "set", privacy: .public), accept \(request.header("Accept") ?? "-", privacy: .public) -> \(response.statusCode)"
        )
    }

    func respond(to message: HTTPRequestMessage, from peer: TailnetPeer) async -> MCP.HTTPResponse {
        guard message.path == "/mcp" else {
            return .error(statusCode: 404, .invalidRequest("Not Found: The MCP endpoint is /mcp."))
        }
        // Host names are case-insensitive and may end in a root dot.
        var headers = message.headers
        for (name, value) in message.headers {
            if name.caseInsensitiveCompare("Host") == .orderedSame {
                headers[name] = Self.normalizedAuthority(value)
            } else if name.caseInsensitiveCompare("Origin") == .orderedSame {
                headers[name] = Self.normalizedOrigin(value)
            }
        }
        let request = MCP.HTTPRequest(
            method: message.method,
            headers: headers,
            body: message.body.isEmpty ? nil : message.body,
            path: message.path
        )
        let context = HTTPValidationContext(
            httpMethod: message.method,
            sessionID: nil,
            isInitializationRequest: false,
            supportedProtocolVersions: MCP.Version.supported
        )
        if let rejection = originValidator.validate(request, context: context) {
            return rejection
        }

        guard let token = Self.bearerToken(in: request).flatMap(tokenStore.token(secret:)) else {
            return Self.unauthorizedResponse
        }
        if let bound = token.boundDevice, bound.stableID != peer.stableID {
            return Self.rejectDevice(peer)
        }

        if let sessionID = request.header(HTTPHeaderName.sessionID) {
            // A session belongs to the token that started it.
            guard var session = sessions[sessionID], session.tokenID == token.id else {
                return .error(statusCode: 404, .invalidRequest("Not Found: Session not found."))
            }
            session.lastActivity = Date()
            sessions[sessionID] = session
            let response = await session.transport.handleRequest(request)
            if case .stream = response {
                sessions[sessionID]?.openStreams += 1
            }
            if message.method == "DELETE", response.statusCode == 200 {
                await closeSessions { $0.transport === session.transport }
            }
            return response
        }

        guard message.method == "POST", Self.isInitializeRequest(message.body) else {
            return .error(statusCode: 400, .invalidRequest("Bad Request: Mcp-Session-Id header is required."))
        }
        return await startSession(with: request, token: token, peer: peer)
    }

    private func startSession(
        with request: MCP.HTTPRequest,
        token: AccessToken,
        peer: TailnetPeer
    ) async -> MCP.HTTPResponse {
        // Each wait below can outlast a shutdown or a change of node,
        // so check the epoch after each one.
        let epoch = sessionEpoch
        // Reserve a slot first, so that concurrent starts can't exceed the limit.
        pendingSessions += 1
        pendingSessionsByToken[token.id, default: 0] += 1
        defer {
            pendingSessions -= 1
            pendingSessionsByToken[token.id, default: 1] -= 1
            if pendingSessionsByToken[token.id] == 0 { pendingSessionsByToken.removeValue(forKey: token.id) }
        }
        // Refuse a request that the transport would refuse before ending another session to make room.
        let initialization = HTTPValidationContext(
            httpMethod: "POST",
            sessionID: nil,
            isInitializationRequest: true,
            supportedProtocolVersions: MCP.Version.supported
        )
        if let rejection = StandardValidationPipeline(validators: Self.headerValidators)
            .validate(request, context: initialization)
        {
            return rejection
        }
        let ownSessions = sessions.values.filter { $0.tokenID == token.id }
        if ownSessions.count + (pendingSessionsByToken[token.id] ?? 0) > Self.maximumSessionsPerToken,
            let oldest = ownSessions.min(by: { $0.lastActivity < $1.lastActivity })
        {
            // A client at its limit gives up its own oldest session, even one with an open stream.
            await closeSessions { $0.transport === oldest.transport }
        }
        if sessions.count + pendingSessions > Self.maximumSessions {
            // Make room by ending the session that has waited longest without a request or stream.
            if let oldest = sessions.values.filter({ $0.openStreams == 0 })
                .min(by: { $0.lastActivity < $1.lastActivity })
            {
                await closeSessions { $0.transport === oldest.transport }
            } else {
                return .error(statusCode: 503, .internalError("Service Unavailable: Too many sessions."))
            }
        }
        guard epoch == sessionEpoch else { return Self.unavailableResponse }
        let connectionID = UUID()
        // Release what the connection holds on every path that doesn't keep the session.
        var isKept = false
        defer { if !isKept { sessionClosed(connectionID) } }
        guard let server = await makeSessionServer(token.id, connectionID), epoch == sessionEpoch else {
            return Self.unavailableResponse
        }

        let transport = StatefulHTTPServerTransport(
            validationPipeline: StandardValidationPipeline(
                validators: [originValidator] + Self.headerValidators + [SessionValidator()]
            )
        )
        let tokenID = token.id
        do {
            try await server.start(transport: transport)
        } catch {
            log.error("Couldn't start a remote session: \(error)")
            return .error(statusCode: 500, .internalError("Internal error: The session couldn't start."))
        }
        guard epoch == sessionEpoch else {
            await server.stop()
            return Self.unavailableResponse
        }

        let response = await transport.handleRequest(request)
        guard epoch == sessionEpoch else {
            await transport.disconnect()
            await server.stop()
            return Self.unavailableResponse
        }
        guard let sessionID = response.headers[HTTPHeaderName.sessionID] else {
            await server.stop()
            return response
        }
        do {
            try tokenStore.bind(token, to: .init(stableID: peer.stableID, name: peer.deviceName))
        } catch {
            await server.stop()
            switch error {
            case AccessTokenStore.BindingError.differentDevice:
                return Self.rejectDevice(peer)
            case is AccessTokenStore.StorageError:
                // A binding that isn't saved could let another device claim the token later.
                log.error("Couldn't save a remote access token's device: \(error)")
                return .error(statusCode: 503, .internalError("Service Unavailable: iMCP couldn't save the token."))
            default:
                return Self.unauthorizedResponse
            }
        }
        var openStreams = 0
        if case .stream = response { openStreams = 1 }
        sessions[sessionID] = Session(
            tokenID: tokenID,
            deviceID: peer.stableID,
            connectionID: connectionID,
            transport: transport,
            server: server,
            lastActivity: Date(),
            openStreams: openStreams
        )
        isKept = true
        tokenUsageHandler?()
        log.notice(
            "Remote session started with token \(token.name, privacy: .public) from \(peer.deviceName, privacy: .public)"
        )
        return response
    }

    /// The checks of a request's headers that a session's transport makes,
    /// which a start also makes before it ends another session.
    private static var headerValidators: [any HTTPRequestValidator] {
        [AcceptHeaderValidator(mode: .sseRequired), ContentTypeValidator(), ProtocolVersionValidator()]
    }

    private static var unavailableResponse: MCP.HTTPResponse {
        .error(statusCode: 503, .internalError("Service Unavailable"))
    }

    private static var unauthorizedResponse: MCP.HTTPResponse {
        .error(
            statusCode: 401,
            .invalidRequest("Unauthorized: Send an iMCP access token in the Authorization header."),
            extraHeaders: [HTTPHeaderName.wwwAuthenticate: #"Bearer realm="iMCP""#]
        )
    }

    private static func rejectDevice(_ peer: TailnetPeer) -> MCP.HTTPResponse {
        log.notice(
            "Rejected remote request from \(peer.deviceName, privacy: .public), node \(peer.stableID, privacy: .public): access token is bound to another device"
        )
        return .error(statusCode: 403, .invalidRequest("Forbidden: This access token is bound to another device."))
    }

    private func streamEnded(sessionID: String?, sentBytes: Int) async {
        guard let sessionID, var session = sessions[sessionID] else { return }
        session.openStreams = max(0, session.openStreams - 1)
        session.lastActivity = Date()
        session.sentBytes += sentBytes
        sessions[sessionID] = session
        if session.sentBytes > maximumSessionBytes {
            // Ending the session frees the events that its transport keeps.
            // The client already has this stream's events, and starts a new session after a 404.
            log.notice("Closing a remote session that sent \(session.sentBytes) bytes")
            await closeSessions { $0.transport === session.transport }
        }
    }

    private func closeIdleSessions() async {
        let cutoff = Date().addingTimeInterval(-Self.sessionIdleTimeout)
        await closeSessions { $0.openStreams == 0 && $0.lastActivity < cutoff }
    }

    /// Closes every session, including the ones that are starting.
    private func closeAllSessions() async {
        sessionEpoch += 1
        await closeSessions { _ in true }
    }

    private func closeSessions(where predicate: (Session) -> Bool) async {
        let closing = sessions.filter { predicate($0.value) }
        for (id, session) in closing {
            sessions.removeValue(forKey: id)
            await session.transport.disconnect()
            await session.server.stop()
            sessionClosed(session.connectionID)
        }
        if !closing.isEmpty {
            log.info("Closed \(closing.count) remote sessions")
        }
    }

    /// Ends the sessions that use a token, after the token is deleted or re-rolled.
    func closeSessions(forToken id: UUID) async {
        await closeSessions { $0.tokenID == id }
    }

    /// Tells clients to fetch their tool lists again.
    /// Pass a token to notify only the sessions that use it.
    func notifyToolListChanged(forToken id: UUID? = nil) async {
        for session in sessions.values where id == nil || session.tokenID == id {
            do {
                try await session.server.notify(ToolListChangedNotification.message())
            } catch {
                log.debug("Couldn't notify a remote session of a tool list change: \(error)")
            }
        }
    }

    private static func bearerToken(in request: MCP.HTTPRequest) -> String? {
        guard let field = request.header(HTTPHeaderName.authorization) else { return nil }
        let parts = field.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].caseInsensitiveCompare("Bearer") == .orderedSame else { return nil }
        return parts[1].trimmingCharacters(in: .whitespaces)
    }

    private static func isInitializeRequest(_ body: Data) -> Bool {
        let message = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        return message?["method"] as? String == "initialize"
    }

    // MARK: Host name

    /// A host name for the node, made from the Mac's name,
    /// such as `mattts-macbook-pro-imcp` for "Mattt's MacBook Pro".
    static func defaultHostname(computerName: String?) -> String {
        sanitizedHostname("\(computerName ?? "Mac") iMCP") ?? "imcp"
    }

    /// A DNS label made from a name, or `nil` if the name has no letters or digits.
    static func sanitizedHostname(_ name: String) -> String? {
        var label = ""
        for character in name.lowercased() {
            if character.isASCII, character.isLetter || character.isNumber {
                label.append(character)
            } else if character == "'" || character == "\u{2019}" {
                continue
            } else if !label.isEmpty, label.last != "-" {
                label.append("-")
            }
        }
        while label.last == "-" { label.removeLast() }
        label = String(label.prefix(63))
        while label.last == "-" { label.removeLast() }
        return label.isEmpty ? nil : label
    }
}

// MARK: - HTTP connection

/// One client connection to the remote access server.
/// It reads a request, writes the response, and repeats while the client keeps the connection open.
final class HTTPServerConnection: @unchecked Sendable {
    typealias Handler = @Sendable (HTTPRequestMessage) async -> (MCP.HTTPResponse, keepAlive: Bool)
    /// Called when a stream response ends, with its session ID and the bytes of the events that it sent.
    typealias StreamEnded = @Sendable (_ sessionID: String?, _ sentBytes: Int) async -> Void

    /// How long a connection can wait for a request.
    static let idleTimeout: Duration = .seconds(120)
    /// How long a request can take to arrive once its first byte has,
    /// so that a client can't hold a connection by sending a byte at a time.
    static let requestTimeout: Duration = .seconds(60)
    /// How long the peer has to accept each write.
    static let sendTimeout: Duration = .seconds(30)
    /// How often an open event stream gets a comment, so that a closed connection is noticed.
    static let keepAliveInterval: Duration = .seconds(25)

    private let connection: any TailnetConnection
    // Only `serve(_:streamEnded:)` reads and writes the buffer, one request at a time.
    private var buffer = Data()

    init(_ connection: any TailnetConnection) {
        self.connection = connection
    }

    /// Sends `response` without reading a request, then closes the connection.
    func refuse(_ response: MCP.HTTPResponse) async {
        _ = await write(response, keepAlive: false, streamEnded: { _, _ in })
        await connection.close()
    }

    /// Serves requests until the client or the handler ends the connection, then closes it.
    func serve(_ handler: Handler, streamEnded: StreamEnded) async {
        await serveRequests(handler, streamEnded: streamEnded)
        // No read is in progress here, so closing can't affect a reused descriptor.
        await connection.close()
    }

    private func serveRequests(_ handler: Handler, streamEnded: StreamEnded) async {
        while let result = await readRequest() {
            // The server cancels the connection when it stops.
            guard !Task.isCancelled else { return }
            switch result {
            case .request(let message, _):
                let (response, keepAlive) = await handler(message)
                let shouldKeepAlive = keepAlive && message.keepAlive
                let sent = await write(response, keepAlive: shouldKeepAlive, streamEnded: streamEnded)
                guard sent, shouldKeepAlive else { return }
            case .failure(let status, let reason):
                _ = await write(
                    .error(statusCode: status, .invalidRequest(reason)),
                    keepAlive: false,
                    streamEnded: streamEnded
                )
                return
            case .incomplete:
                return
            }
        }
    }

    /// The next request, or `nil` when the connection closes or waits too long.
    private func readRequest() async -> HTTPRequestParser.Result? {
        var sentContinue = false
        // A request that's already partly read has started its deadline.
        var deadline: ContinuousClock.Instant? = buffer.isEmpty ? nil : .now + Self.requestTimeout
        while true {
            let result = HTTPRequestParser.parse(buffer)
            switch result {
            case .request(_, let length):
                buffer =
                    buffer.count > length ? buffer.subdata(in: buffer.startIndex + length ..< buffer.endIndex) : Data()
                return result
            case .failure:
                return result
            case .incomplete(let expectsContinue):
                if expectsContinue, !sentContinue {
                    sentContinue = true
                    guard await send(HTTPResponseEncoder.continueResponse) else { return nil }
                }
                var timeout = Self.idleTimeout
                if let deadline {
                    let remaining = ContinuousClock.Instant.now.duration(to: deadline)
                    guard remaining > .zero else { return nil }
                    timeout = min(timeout, remaining)
                }
                guard let data = await receive(timeout: timeout) else { return nil }
                if deadline == nil { deadline = .now + Self.requestTimeout }
                buffer.append(data)
            }
        }
    }

    private func receive(timeout: Duration) async -> Data? {
        guard let data = try? await connection.receive(timeout: timeout), !data.isEmpty else {
            return nil
        }
        return data
    }

    private func send(_ data: Data) async -> Bool {
        do {
            try await connection.send(data, timeout: Self.sendTimeout)
            return true
        } catch {
            return false
        }
    }

    private func write(
        _ response: MCP.HTTPResponse,
        keepAlive: Bool,
        streamEnded: StreamEnded
    ) async -> Bool {
        guard case .stream(let stream, var headers) = response else {
            let body = response.bodyData ?? Data()
            var data = HTTPResponseEncoder.head(
                status: response.statusCode,
                headers: response.headers,
                contentLength: body.count,
                keepAlive: keepAlive
            )
            data.append(body)
            return await send(data)
        }

        let sessionID = headers[HTTPHeaderName.sessionID]
        headers["X-Accel-Buffering"] = "no"
        let head = HTTPResponseEncoder.head(status: 200, headers: headers, contentLength: nil, keepAlive: keepAlive)
        var sent = await send(head)
        var sentBytes = 0
        if sent {
            (sent, sentBytes) = await pipe(stream)
        }
        if sent {
            sent = await send(HTTPResponseEncoder.lastChunk)
        }
        await streamEnded(sessionID, sentBytes)
        return sent
    }

    /// Sends a stream's events as chunks, with a comment while the stream is quiet.
    /// Returns whether the stream ended without a failed send, and the bytes of the events that it took.
    private func pipe(_ stream: AsyncThrowingStream<Data, Swift.Error>) async -> (sent: Bool, bytes: Int) {
        await withTaskGroup(of: (sent: Bool, bytes: Int)?.self) { group in
            group.addTask {
                var bytes = 0
                do {
                    for try await event in stream {
                        bytes += event.count
                        guard await self.send(HTTPResponseEncoder.chunk(event)) else { return (false, bytes) }
                    }
                } catch {
                    log.debug("Remote event stream ended with an error: \(error)")
                }
                return (true, bytes)
            }
            group.addTask {
                while true {
                    try? await Task.sleep(for: Self.keepAliveInterval)
                    if Task.isCancelled { return nil }
                    guard await self.send(HTTPResponseEncoder.chunk(Data(": keep-alive\n\n".utf8))) else {
                        return (false, 0)
                    }
                }
            }
            // The first task to end decides whether the stream was sent.
            let first = await group.next() ?? nil
            group.cancelAll()
            // The events task still reports its bytes when a failed keep-alive ends the stream first.
            var bytes = first?.bytes ?? 0
            for await result in group {
                bytes += result?.bytes ?? 0
            }
            return (first?.sent ?? false, bytes)
        }
    }
}
