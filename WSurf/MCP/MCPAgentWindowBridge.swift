// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: MIT

import Foundation
import Network
import Observation

/// Unix-domain NDJSON bridge (`host-bridge.sock`) allowing authenticated external hosts (e.g. T3 Code) to manage
/// detached Agent Micro Windows and receive real-time ownership/tab/close events.
@MainActor
@Observable
final class MCPAgentWindowBridge {
    struct ActiveConnection: Identifiable {
        let id: UUID
        let pairedClientId: UUID
        let hostName: String
        let connectedAt: Date
        var completedCalls: Int
        var lastActionTitle: String?
        let activity: ExternalActivityLog
    }

    private(set) var isListening = false
    private(set) var status: String?
    private(set) var activeConnections: [ActiveConnection] = []

    @ObservationIgnored let endpoint: String
    @ObservationIgnored let trustStore: MCPTrustStore
    @ObservationIgnored let registry: MCPAgentWindowRegistry
    @ObservationIgnored var maxConnections: Int = BrowserMCPServer.defaultMaxConnections
    @ObservationIgnored var onLogEnded: ((ExternalActivityLog) -> Void)?
    @ObservationIgnored private let authTimeout: Duration
    @ObservationIgnored private var listener: LocalMCPListener?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var recoveryTask: Task<Void, Never>?
    @ObservationIgnored private var pendingConnections: [UUID: BridgeClientConnection] = [:]
    @ObservationIgnored private var authenticatedConnections: [UUID: BridgeClientConnection] = [:]
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored static let maxPendingConnections = 8
    @ObservationIgnored private static let startRetryDelays: [Duration] = [.milliseconds(150), .milliseconds(300), .milliseconds(600)]
    @ObservationIgnored private static let recoveryDelay: Duration = .milliseconds(500)

    init(
        endpoint: String = LocalMCPEndpoint.hostBridgePath,
        trustStore: MCPTrustStore = .shared,
        registry: MCPAgentWindowRegistry,
        authTimeout: Duration = .seconds(2)
    ) {
        self.endpoint = endpoint
        self.trustStore = trustStore
        self.registry = registry
        self.authTimeout = authTimeout
        registry.onEvent = { [weak self] pairedClientId, event, payload in
            self?.broadcastEvent(to: pairedClientId, event: event, payload: payload)
        }
        registry.onStopClient = { [weak self] pairedClientId in
            self?.disconnectConnections(clientID: pairedClientId)
        }
        trustStore.onChange { [weak self] in
            self?.enforceTrustStoreState()
        }
    }

    func start() {
        guard listener == nil, startTask == nil else { return }
        recoveryTask?.cancel()
        recoveryTask = nil
        status = nil
        let started = generation
        startTask = Task { [weak self] in
            defer {
                if let self, self.generation == started {
                    self.startTask = nil
                }
            }
            await self?.startWithRetry(generation: started)
        }
    }

    private func startWithRetry(generation started: UUID) async {
        for attempt in 0...Self.startRetryDelays.count {
            guard !Task.isCancelled, started == generation, listener == nil else { return }
            var candidate: LocalMCPListener?
            do {
                let created = try LocalMCPListener(
                    path: endpoint,
                    lockName: "host-bridge.lock",
                    onInvalidated: { [weak self] in
                        self?.handleListenerInvalidated(generation: started)
                    },
                    accept: { [weak self] connection in
                        self?.accept(connection)
                    }
                )
                candidate = created
                listener = created
                try await created.start()
                guard started == generation else {
                    created.stop()
                    return
                }
                isListening = true
                status = nil
                return
            } catch {
                candidate?.stop()
                if listener === candidate {
                    listener = nil
                }
                guard started == generation else { return }
                if attempt < Self.startRetryDelays.count {
                    try? await Task.sleep(for: Self.startRetryDelays[attempt])
                    continue
                }
                stop()
                status = "Could not start the host bridge."
            }
        }
    }

    private func handleListenerInvalidated(generation started: UUID) {
        guard started == generation else { return }
        listener?.stop()
        listener = nil
        isListening = false
        recoveryTask?.cancel()
        recoveryTask = Task { [weak self] in
            try? await Task.sleep(for: Self.recoveryDelay)
            guard let self, !Task.isCancelled, started == self.generation, self.listener == nil else { return }
            self.start()
        }
    }

    func stop() {
        generation = UUID()
        startTask?.cancel()
        startTask = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        isListening = false
        status = nil
        listener?.stop()
        listener = nil
        // Tear down all active window tokens and sessions so disabling MCP leaves no usable windowToken behind.
        registry.teardownAll()
        let pending = Array(pendingConnections.values)
        pendingConnections.removeAll()
        let activeIDs = Array(authenticatedConnections.keys)
        var endedClients: [BridgeClientConnection] = []
        for id in activeIDs {
            if let client = finishAuthenticatedConnection(id) {
                endedClients.append(client)
            }
        }
        for client in pending + endedClients {
            Task { await client.close() }
        }
    }

    func disconnect(clientID: UUID) {
        disconnectConnections(clientID: clientID)
        registry.revokeClient(clientID)
    }

    func disconnectConnection(id: UUID) {
        guard let client = finishAuthenticatedConnection(id) else { return }
        if let pairedClientId = client.pairedClientId {
            cancelOperationsIfClientDisconnected(pairedClientId)
        }
        Task { await client.close() }
    }

    func disconnectAllConnections() {
        let ids = Array(authenticatedConnections.keys)
        var clients: [BridgeClientConnection] = []
        var affectedPairedIDs: Set<UUID> = []
        for id in ids {
            if let client = finishAuthenticatedConnection(id) {
                if let pairedClientId = client.pairedClientId {
                    affectedPairedIDs.insert(pairedClientId)
                }
                clients.append(client)
            }
        }
        for pairedClientId in affectedPairedIDs {
            cancelOperationsIfClientDisconnected(pairedClientId)
        }
        for client in clients {
            Task { await client.close() }
        }
    }

    private func disconnectConnections(clientID: UUID) {
        let matchingIDs = authenticatedConnections.compactMap { id, client in
            client.pairedClientId == clientID ? id : nil
        }
        for id in matchingIDs {
            if let client = finishAuthenticatedConnection(id) {
                Task { await client.close() }
            }
        }
    }

    // MARK: - Private

    private func accept(_ rawConnection: NWConnection) {
        guard listener != nil, pendingConnections.count < Self.maxPendingConnections else {
            rawConnection.cancel()
            return
        }
        let connectionId = UUID()
        let client = BridgeClientConnection(
            id: connectionId,
            connection: rawConnection,
            authTimeout: authTimeout,
            onAuthenticate: { [weak self] line in
                self?.authenticate(connectionId: connectionId, line: line)
            },
            onRequest: { [weak self] line in
                await self?.handleRequest(connectionId: connectionId, line: line)
                    ?? MCPAgentBridgeProtocol.responseErrorLine(id: "", code: .cancelled, message: "Host bridge stopped.")
            },
            onClose: { [weak self] in
                self?.connectionDidClose(connectionId)
            }
        )
        pendingConnections[connectionId] = client
        Task { await client.start() }
    }

    private func authenticate(connectionId: UUID, line: Data) -> (pairedClientId: UUID, hostName: String)? {
        guard let hello = MCPAgentBridgeProtocol.parseHello(line) else {
            return nil
        }
        guard let paired = trustStore.authenticate(token: hello.token),
              !paired.paused,
              !registry.isClientStopped(paired.id),
              authenticatedConnections.count < BrowserMCPServer.clampedMaxConnections(maxConnections),
              let client = pendingConnections.removeValue(forKey: connectionId)
        else {
            return nil
        }
        // Always display the verified paired client name from `MCPTrustStore`, not the self-asserted hello string.
        let verifiedName = MCPAgentBridgeProtocol.cleanText(paired.name, maxLength: 60)
        let resolvedName = verifiedName.isEmpty ? "Agent" : verifiedName
        client.markAuthenticated(pairedClientId: paired.id, hostName: resolvedName)
        authenticatedConnections[connectionId] = client
        let activity = ExternalActivityLog(client: resolvedName, kind: .hostBridge)
        activeConnections.append(
            ActiveConnection(
                id: connectionId,
                pairedClientId: paired.id,
                hostName: resolvedName,
                connectedAt: activity.startedAt,
                completedCalls: 0,
                lastActionTitle: nil,
                activity: activity
            )
        )
        return (paired.id, resolvedName)
    }

    private func handleRequest(connectionId: UUID, line: Data) async -> Data {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            return MCPAgentBridgeProtocol.responseErrorLine(id: "", code: .invalidRequest, message: "Malformed JSON request.")
        }
        let requestId: String
        if let id = object["id"] as? String {
            requestId = id
        } else if let id = object["id"] as? Int {
            requestId = String(id)
        } else {
            return MCPAgentBridgeProtocol.responseErrorLine(id: "", code: .invalidRequest, message: "Request id is required.")
        }
        guard let op = object["op"] as? String, !op.isEmpty else {
            return MCPAgentBridgeProtocol.responseErrorLine(id: requestId, code: .invalidRequest, message: "Request op is required.")
        }
        let params = object["params"] as? [String: Any] ?? [:]
        guard let client = authenticatedConnections[connectionId],
              let pairedClientId = client.pairedClientId,
              let hostName = client.hostName
        else {
            return MCPAgentBridgeProtocol.responseErrorLine(id: requestId, code: .unauthorized, message: "Not authenticated.")
        }
        guard !registry.isClientStopped(pairedClientId),
              let live = trustStore.client(id: pairedClientId), !live.paused
        else {
            disconnect(clientID: pairedClientId)
            return MCPAgentBridgeProtocol.responseErrorLine(id: requestId, code: .unauthorized, message: "Client trust was revoked, paused, or stopped.")
        }
        trustStore.touch(pairedClientId)
        let started = ContinuousClock.now
        do {
            let result = try await dispatch(
                op: op,
                params: params,
                pairedClientId: pairedClientId,
                hostName: hostName
            )
            recordActivity(
                connectionId: connectionId,
                op: op,
                params: params,
                outcome: .succeeded,
                started: started
            )
            return MCPAgentBridgeProtocol.responseSuccessLine(id: requestId, result: result)
        } catch let error as MCPAgentWindowError {
            recordActivity(
                connectionId: connectionId,
                op: op,
                params: params,
                outcome: error.code == .cancelled ? .stopped : .failed,
                started: started
            )
            return MCPAgentBridgeProtocol.responseErrorLine(id: requestId, code: error.code, message: error.message)
        } catch {
            recordActivity(
                connectionId: connectionId,
                op: op,
                params: params,
                outcome: .failed,
                started: started
            )
            return MCPAgentBridgeProtocol.responseErrorLine(id: requestId, code: .internalError, message: error.localizedDescription)
        }
    }

    private func dispatch(
        op: String,
        params: [String: Any],
        pairedClientId: UUID,
        hostName: String
    ) async throws -> [String: Any] {
        switch op {
        case "openAgentWindow":
            return try await registry.openAgentWindow(
                pairedClientId: pairedClientId,
                hostName: hostName,
                params: params
            )
        case "closeAgentWindow":
            let threadId = params["threadId"] as? String
            let windowId: UUID?
            if let raw = params["windowId"] as? String, !raw.isEmpty {
                guard let parsed = UUID(uuidString: raw) else {
                    throw MCPAgentWindowError(.invalidParams, "windowId must be a valid UUID.")
                }
                windowId = parsed
            } else {
                windowId = nil
            }
            return try registry.closeAgentWindow(pairedClientId: pairedClientId, threadId: threadId, windowId: windowId)
        case "setOwner":
            guard let rawTabId = params["tabId"] as? String,
                  let tabId = UUID(uuidString: rawTabId),
                  let rawOwner = params["owner"] as? String,
                  let owner = AgentWindowOwner(rawValue: rawOwner)
            else {
                throw MCPAgentWindowError(.invalidParams, "setOwner requires valid tabId and owner (agent, human, or unclaimed).")
            }
            return try registry.setOwner(pairedClientId: pairedClientId, tabId: tabId, owner: owner)
        case "listTabs":
            return registry.listTabs(pairedClientId: pairedClientId, threadId: params["threadId"] as? String)
        case "invokePreview":
            return try await registry.invokePreview(
                pairedClientId: pairedClientId,
                hostName: hostName,
                params: params
            )
        default:
            throw MCPAgentWindowError(.unknownOperation, "Unknown operation: \(op).")
        }
    }

    private func broadcastEvent(to pairedClientId: UUID, event: String, payload: [String: Any]) {
        let targets = authenticatedConnections.values.filter { $0.pairedClientId == pairedClientId }
        guard !targets.isEmpty else { return }
        let line = MCPAgentBridgeProtocol.eventLine(name: event, payload: payload)
        for client in targets {
            Task { await client.enqueueSend(line) }
        }
    }

    private func recordActivity(
        connectionId: UUID,
        op: String,
        params: [String: Any],
        outcome: ExternalActivityLog.Entry.Outcome,
        started: ContinuousClock.Instant
    ) {
        guard let index = activeConnections.firstIndex(where: { $0.id == connectionId }) else { return }
        let elapsed = started.duration(to: .now).components
        let milliseconds = max(0, Int(elapsed.seconds) * 1_000 + Int(elapsed.attoseconds / 1_000_000_000_000_000))
        let toolName = Self.activityToolName(op: op, params: params)
        let target = Self.activityTarget(op: op, params: params)
        let detail = Self.activityDetail(params: params)
        activeConnections[index].completedCalls += 1
        activeConnections[index].lastActionTitle = Self.activityTitle(op: op, toolName: toolName)
        activeConnections[index].activity.record(
            tool: toolName,
            target: target,
            outcome: outcome,
            detail: detail,
            milliseconds: milliseconds
        )
    }

    private static let knownOperations: Set<String> = [
        "openAgentWindow",
        "closeAgentWindow",
        "setOwner",
        "listTabs",
        "invokePreview",
    ]

    private static let knownPreviewOperations: Set<String> = [
        "open",
        "status",
        "close",
        "snapshot",
        "navigate",
        "act",
        "evaluate",
        "wait_for",
        "resize",
        "set_appearance",
        "dialog",
        "set_engine",
    ]

    private static func activityToolName(op: String, params: [String: Any]) -> String {
        if op == "invokePreview" {
            if let operation = params["operation"] as? String, knownPreviewOperations.contains(operation) {
                return "preview.\(operation)"
            }
            return "invokePreview"
        }
        return knownOperations.contains(op) ? op : "unknownOperation"
    }

    static func activityTitle(op: String, toolName: String) -> String {
        if let known = MCPBrowserSession.actionTitle(forTool: toolName) {
            return known
        }
        return switch toolName {
        case "openAgentWindow":
            String(localized: "Open agent window")
        case "closeAgentWindow":
            String(localized: "Close agent window")
        case "setOwner":
            String(localized: "Change tab owner")
        case "listTabs":
            String(localized: "List tabs")
        case "invokePreview":
            String(localized: "Preview action")
        case "preview.open":
            String(localized: "Open preview")
        case "preview.status":
            String(localized: "Check preview status")
        case "preview.close":
            String(localized: "Close preview")
        case "preview.snapshot":
            String(localized: "Read preview page")
        case "preview.navigate":
            String(localized: "Navigate preview")
        case "preview.act":
            String(localized: "Act in preview")
        case "preview.evaluate":
            String(localized: "Run script in preview")
        case "preview.wait_for":
            String(localized: "Wait in preview")
        case "preview.resize":
            String(localized: "Resize preview")
        case "preview.set_appearance":
            String(localized: "Change preview appearance")
        case "preview.dialog":
            String(localized: "Handle preview dialog")
        case "preview.set_engine":
            String(localized: "Switch preview engine")
        case "unknownOperation":
            String(localized: "Unknown request")
        default:
            toolName
        }
    }

    private static func activityTarget(op: String, params: [String: Any]) -> String? {
        let nested = params["params"] as? [String: Any]
        if let rawTitle = params["title"] as? String ?? params["threadTitle"] as? String ?? nested?["title"] as? String {
            let cleaned = MCPAgentBridgeProtocol.cleanText(rawTitle, maxLength: ExternalActivityLog.targetLimit)
            if !cleaned.isEmpty {
                return cleaned
            }
        }
        if op == "setOwner", let owner = params["owner"] as? String, let valid = AgentWindowOwner(rawValue: owner) {
            return valid.rawValue
        }
        return nil
    }

    private static func activityDetail(params: [String: Any]) -> String? {
        if let rawURL = params["url"] as? String, let host = URL(string: rawURL)?.host(), !host.isEmpty {
            return host
        }
        if let nested = params["params"] as? [String: Any],
           let rawURL = nested["url"] as? String,
           let host = URL(string: rawURL)?.host(), !host.isEmpty {
            return host
        }
        return nil
    }

    private func finishAuthenticatedConnection(_ connectionId: UUID) -> BridgeClientConnection? {
        let closedClient = authenticatedConnections.removeValue(forKey: connectionId)
        if let index = activeConnections.firstIndex(where: { $0.id == connectionId }) {
            let record = activeConnections.remove(at: index)
            record.activity.endedAt = Date()
            if !record.activity.entries.isEmpty {
                onLogEnded?(record.activity)
            }
        }
        return closedClient
    }

    private func cancelOperationsIfClientDisconnected(_ pairedClientId: UUID) {
        let stillConnected = authenticatedConnections.values.contains { $0.pairedClientId == pairedClientId }
        if !stillConnected {
            registry.cancelInFlightOperations(for: pairedClientId)
        }
    }

    private func connectionDidClose(_ connectionId: UUID) {
        pendingConnections.removeValue(forKey: connectionId)
        let closedClient = finishAuthenticatedConnection(connectionId)
        guard let pairedClientId = closedClient?.pairedClientId else { return }
        cancelOperationsIfClientDisconnected(pairedClientId)
    }

    private func enforceTrustStoreState() {
        for client in Array(authenticatedConnections.values) {
            guard let pairedClientId = client.pairedClientId else { continue }
            let live = trustStore.isAvailable ? trustStore.client(id: pairedClientId) : nil
            if live == nil || live?.paused == true || registry.isClientStopped(pairedClientId) {
                disconnect(clientID: pairedClientId)
            }
        }
    }
}

/// Manages one NDJSON Unix socket connection for `MCPAgentWindowBridge` with serialized writes and bounded concurrency.
private final class BridgeClientConnection: @unchecked Sendable {
    let id: UUID
    @MainActor private(set) var pairedClientId: UUID?
    @MainActor private(set) var hostName: String?

    private let io: BridgeSocketIO

    init(
        id: UUID,
        connection: NWConnection,
        authTimeout: Duration,
        onAuthenticate: @escaping @MainActor (Data) -> (pairedClientId: UUID, hostName: String)?,
        onRequest: @escaping @MainActor (Data) async -> Data,
        onClose: @escaping @MainActor () -> Void
    ) {
        self.id = id
        io = BridgeSocketIO(
            connection: connection,
            authTimeout: authTimeout,
            onAuthenticate: onAuthenticate,
            onRequest: onRequest,
            onClose: onClose
        )
    }

    @MainActor func markAuthenticated(pairedClientId: UUID, hostName: String) {
        self.pairedClientId = pairedClientId
        self.hostName = hostName
    }

    func start() async {
        await io.start()
    }

    func enqueueSend(_ line: Data) async {
        await io.send(line)
    }

    func close() async {
        await io.close()
    }
}

private actor BridgeSocketIO {
    private static let maxInFlightRequests = 16

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "WSurf.mcp.hostBridge.connection")
    private let authTimeout: Duration
    private let onAuthenticate: @MainActor (Data) -> (pairedClientId: UUID, hostName: String)?
    private let onRequest: @MainActor (Data) async -> Data
    private let onClose: @MainActor () -> Void
    private var closed = false
    private var readerTask: Task<Void, Never>?
    private var requestTasks: [UUID: Task<Void, Never>] = [:]

    init(
        connection: NWConnection,
        authTimeout: Duration,
        onAuthenticate: @escaping @MainActor (Data) -> (pairedClientId: UUID, hostName: String)?,
        onRequest: @escaping @MainActor (Data) async -> Data,
        onClose: @escaping @MainActor () -> Void
    ) {
        self.connection = connection
        self.authTimeout = authTimeout
        self.onAuthenticate = onAuthenticate
        self.onRequest = onRequest
        self.onClose = onClose
    }

    func start() async {
        do {
            try await waitForReady()
        } catch {
            await close()
            return
        }
        readerTask = Task { await readLoop() }
    }

    func send(_ line: Data) async {
        guard !closed else { return }
        try? await sendRaw(line)
    }

    func close() async {
        guard !closed else { return }
        closed = true
        readerTask?.cancel()
        readerTask = nil
        for task in requestTasks.values {
            task.cancel()
        }
        requestTasks.removeAll()
        connection.cancel()
        await onClose()
    }

    private func readLoop() async {
        var framer = MCPMessageFramer()
        let firstLines: [Data]
        do {
            firstLines = try await readFirstBatchWithTimeout(framer: &framer)
        } catch {
            let failure = MCPAgentBridgeProtocol.helloFailureLine(
                code: .unauthorized,
                message: "Authentication timed out or failed."
            )
            try? await sendRaw(failure)
            await close()
            return
        }
        guard let helloLine = firstLines.first else {
            await close()
            return
        }
        let authenticated = await onAuthenticate(helloLine)
        guard authenticated != nil else {
            let failure = MCPAgentBridgeProtocol.helloFailureLine(
                code: .unauthorized,
                message: "Invalid or revoked pairing token."
            )
            try? await sendRaw(failure)
            await close()
            return
        }
        do {
            try await sendRaw(MCPAgentBridgeProtocol.helloSuccessLine())
        } catch {
            await close()
            return
        }

        for extra in firstLines.dropFirst() {
            dispatchRequest(extra)
        }

        do {
            while !closed, !Task.isCancelled {
                guard let chunk = try await readChunk() else { break }
                guard !chunk.isEmpty else { continue }
                for line in try framer.append(chunk) {
                    dispatchRequest(line)
                }
            }
        } catch {
        }
        await close()
    }

    private func readFirstBatchWithTimeout(framer: inout MCPMessageFramer) async throws -> [Data] {
        let timeoutTask = Task { [authTimeout] in
            try? await Task.sleep(for: authTimeout)
            if !Task.isCancelled {
                let failure = MCPAgentBridgeProtocol.helloFailureLine(
                    code: .unauthorized,
                    message: "Authentication timed out."
                )
                try? await self.sendRaw(failure)
                self.connection.cancel()
            }
        }
        defer { timeoutTask.cancel() }
        while !closed, !Task.isCancelled {
            guard let chunk = try await readChunk() else {
                throw MCPAgentWindowError(.unauthorized, "Connection closed before authentication.")
            }
            guard !chunk.isEmpty else { continue }
            let lines = try framer.append(chunk)
            if !lines.isEmpty {
                return lines
            }
        }
        throw CancellationError()
    }

    private func dispatchRequest(_ line: Data) {
        guard requestTasks.count < Self.maxInFlightRequests else {
            let requestId = Self.extractRequestID(from: line)
            let rejected = MCPAgentBridgeProtocol.responseErrorLine(
                id: requestId,
                code: .actionFailed,
                message: "Too many concurrent requests (max \(Self.maxInFlightRequests))."
            )
            Task { await self.send(rejected) }
            return
        }
        let taskId = UUID()
        let task = Task {
            let response = await onRequest(line)
            await finishRequest(taskId: taskId, response: response)
        }
        requestTasks[taskId] = task
    }

    private nonisolated static func extractRequestID(from line: Data) -> String {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            return ""
        }
        if let id = object["id"] as? String {
            return id
        }
        if let id = object["id"] as? Int {
            return String(id)
        }
        return ""
    }

    private func finishRequest(taskId: UUID, response: Data) async {
        requestTasks.removeValue(forKey: taskId)
        await send(response)
    }

    private func waitForReady() async throws {
        try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, any Error>) in
            connection.stateUpdateHandler = { [connection] state in
                switch state {
                case .ready:
                    connection.stateUpdateHandler = nil
                    ready.resume()
                case .failed(let error), .waiting(let error):
                    connection.stateUpdateHandler = nil
                    connection.cancel()
                    ready.resume(throwing: error)
                case .cancelled:
                    connection.stateUpdateHandler = nil
                    ready.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    private func readChunk() async throws -> Data? {
        try await withCheckedThrowingContinuation { received in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, complete, error in
                if let error {
                    received.resume(throwing: error)
                } else if let data, !data.isEmpty {
                    received.resume(returning: data)
                } else if complete {
                    received.resume(returning: nil)
                } else {
                    received.resume(returning: Data())
                }
            }
        }
    }

    private func sendRaw(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (sent: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    sent.resume(throwing: error)
                } else {
                    sent.resume()
                }
            })
        }
    }
}
