// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: MIT

import AppKit
import Darwin
import Foundation
import MCP
import Network
import Testing
import WebKit

@testable import WSurf

@MainActor
@Suite(.serialized, .noAnnouncePause)
struct MCPConnectionsManagementTests {
    private final class RetainedWindows {
        var values: [ObjectIdentifier: NSWindow] = [:]
    }

    private let windows = RetainedWindows()

    private func registerWindow(for browser: BrowserModel) {
        let window = NSWindow(
            contentRect: NSRect(x: 20, y: 20, width: 700, height: 500),
            styleMask: [],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        browser.context.extensions.register(browser: browser, window: window)
        windows.values[ObjectIdentifier(browser)] = window
    }

    private func connectClient(
        to endpoint: String,
        hello: String? = nil,
        name: String = "Connection Test"
    ) async throws -> (client: MCP.Client, transport: LocalMCPTransport) {
        let client = MCP.Client(name: name, version: "1")
        let transport = LocalMCPTransport(
            connection: NWConnection(to: .unix(path: endpoint), using: .tcp),
            onDisconnect: { [weak client] in await client?.disconnect() },
            hello: hello.map { Data($0.utf8) }
        )
        _ = try await client.connect(transport: transport)
        return (client, transport)
    }

    private func helloLine(_ token: String) -> String {
        String(decoding: MCPPairing.helloMessage(token: token) ?? Data(), as: UTF8.self)
    }

    private func textContent(_ content: [MCP.Tool.Content]) -> String {
        content.compactMap { block in
            if case .text(let text, _, _) = block {
                return text
            }
            return nil
        }.joined(separator: "\n")
    }

    private func makeBridgeStack(
        directory: String,
        trust: MCPTrustStore,
        server: BrowserMCPServer
    ) -> (registry: MCPAgentWindowRegistry, bridge: MCPAgentWindowBridge) {
        let app = BrowserApplication()
        let registry = MCPAgentWindowRegistry(
            trustStore: trust,
            opener: { profile, companion, url, engine, floatOnTop, open in
                app.openAgentMicroWindow(
                    profile: profile,
                    companion: companion,
                    url: url,
                    engine: engine,
                    floatOnTop: floatOnTop,
                    open: open
                )
            },
            disconnectMCP: { [weak server] browser in server?.disconnect(browser: browser) },
            cancelMCPCalls: { [weak server] browser, preserved in server?.cancelActiveCall(in: browser, except: preserved) },
            showWindow: { $0.showBrowser(activate: false) }
        )
        let bridge = MCPAgentWindowBridge(
            endpoint: directory + "/host-bridge.sock",
            trustStore: trust,
            registry: registry
        )
        server.agentWindowRegistry = registry
        server.hostBridge = bridge
        return (registry, bridge)
    }

    private func sendBridgeLine(_ connection: NWConnection, object: [String: Any]) async throws {
        let data = MCPAgentBridgeProtocol.encodeLine(object)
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

    private func openBridgeSocket(_ path: String) async throws -> NWConnection {
        let connection = NWConnection(to: .unix(path: path), using: .tcp)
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
            connection.start(queue: DispatchQueue(label: "WSurf.mcp.test.bridge"))
        }
        return connection
    }

    private func readBridgeLine(_ connection: NWConnection) async throws -> [String: Any] {
        var buffer = Data()
        while true {
            let chunk: Data? = try await withCheckedThrowingContinuation { received in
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
            guard let chunk else { throw MCPError.connectionClosed }
            buffer.append(chunk)
            if let newline = buffer.firstIndex(of: 10) {
                let line = Data(buffer[..<newline])
                if let object = try JSONSerialization.jsonObject(with: line) as? [String: Any] {
                    return object
                }
                buffer.removeSubrange(...newline)
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func maxConnectionsPersistsClampsAndEnforcesLimit() async throws {
        let suiteName = AppDatabase.defaultsSuite("wsurf-mcp-limit-\(UUID().uuidString)")
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let directory = "/tmp/kl42surf-mcp-mgmt-\(UUID().uuidString)"
        let endpoint = directory + "/browser.sock"
        let browser = BrowserModel(database: .temporary())
        registerWindow(for: browser)
        let trust = MCPTrustStore(storage: MemoryTrustStorage())
        let server = BrowserMCPServer(
            endpoint: endpoint,
            defaults: defaults,
            trustStore: trust,
            target: { browser },
            available: { _ in true }
        )
        let (_, bridge) = makeBridgeStack(directory: directory, trust: trust, server: server)
        defer {
            server.stop()
            browser.context.extensions.unregister(browser: browser)
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(atPath: directory)
        }

        #expect(server.maxConnections == BrowserMCPServer.defaultMaxConnections)
        #expect(bridge.maxConnections == BrowserMCPServer.defaultMaxConnections)
        server.setMaxConnections(0)
        #expect(server.maxConnections == BrowserMCPServer.minMaxConnections)
        server.setMaxConnections(999)
        #expect(server.maxConnections == BrowserMCPServer.maxMaxConnections)
        server.setMaxConnections(2)
        #expect(defaults.integer(forKey: BrowserMCPServer.maxConnectionsKey) == 2)
        #expect(bridge.maxConnections == 2)

        let relaunched = BrowserMCPServer(
            endpoint: directory + "/unused.sock",
            defaults: defaults,
            trustStore: trust,
            target: { browser },
            available: { _ in true }
        )
        #expect(relaunched.maxConnections == 2)

        server.setEnabled(true)
        try #require(await waitUntil { server.isListening })
        let first = try await connectClient(to: endpoint, name: "Client 1")
        let second = try await connectClient(to: endpoint, name: "Client 2")
        defer {
            Task {
                await first.transport.disconnect()
                await second.transport.disconnect()
            }
        }
        #expect(await waitUntil { server.sessions.count == 2 })

        let rejected = await Result {
            try await connectClient(to: endpoint, name: "Client 3")
        }
        if case .success(let extra) = rejected {
            await extra.transport.disconnect()
            Issue.record("Third connection should be rejected when maxConnections is 2")
        }

        server.setMaxConnections(4)
        let third = try await connectClient(to: endpoint, name: "Client 3")
        defer { Task { await third.transport.disconnect() } }
        #expect(await waitUntil { server.sessions.count == 3 })
    }

    @Test(.timeLimit(.minutes(1))) func pairedDeveloperClientConnectsWhenNoRegularWindowIsFocused() async throws {
        let directory = "/tmp/kl42surf-mcp-dev-offline-\(UUID().uuidString)"
        let endpoint = directory + "/browser.sock"
        let catalogFile = URL(fileURLWithPath: directory).appendingPathExtension("json")
        let catalog = ProfileStore(file: catalogFile)
        let devProfile = catalog.add(name: "Developer Offline")
        Profile.dataStoreForTesting[devProfile.id] = .nonPersistent()
        let devBrowser = BrowserModel(context: .shared(for: devProfile), windowID: UUID(), database: .temporary())
        registerWindow(for: devBrowser)
        let storage = MemoryTrustStorage()
        let setupTrust = MCPTrustStore(storage: storage)
        let devClient = try setupTrust.pair(token: SyntheticToken.first, name: "Dev Client", kind: .claudeCode)
        try setupTrust.setDeveloperProfile(devProfile.id)
        try setupTrust.setStanding(.developer, for: devClient.id)
        let pausedDev = try setupTrust.pair(token: SyntheticToken.stranger, name: "Paused Dev", kind: .claudeCode)
        try setupTrust.setStanding(.developer, for: pausedDev.id)
        try setupTrust.setPaused(true, for: pausedDev.id)
        _ = try setupTrust.pair(token: SyntheticToken.second, name: "Off Client", kind: .cursor)
        // Cold store: intentionally do not call loadIfNeeded() before BrowserMCPServer.accept(_:).
        let trust = MCPTrustStore(storage: storage)

        let server = BrowserMCPServer(
            endpoint: endpoint,
            trustStore: trust,
            target: { nil },
            available: { _ in true },
            developerTarget: { id in id == devProfile.id ? devBrowser : nil }
        )
        defer {
            server.stop()
            devBrowser.context.extensions.unregister(browser: devBrowser)
            BrowserProfileContext.forget(devProfile.id)
            SpaceStore.forget(devProfile.id)
            Profile.dataStoreForTesting[devProfile.id] = nil
            try? FileManager.default.removeItem(at: devProfile.supportDirectory)
            try? FileManager.default.removeItem(at: catalogFile)
            try? FileManager.default.removeItem(atPath: directory)
        }
        server.setEnabled(true)
        try #require(await waitUntil { server.isListening })

        let unpaired = await Result {
            try await connectClient(to: endpoint, hello: nil, name: "Unpaired")
        }
        if case .success(let connection) = unpaired {
            await connection.transport.disconnect()
            Issue.record("Unpaired client must be rejected when no regular window is available")
        }

        let offStanding = await Result {
            try await connectClient(to: endpoint, hello: helloLine(SyntheticToken.second), name: "Off")
        }
        if case .success(let connection) = offStanding {
            await connection.transport.disconnect()
            Issue.record("Paired client without standing access must be rejected when no regular window is available")
        }

        let paused = await Result {
            try await connectClient(to: endpoint, hello: helloLine(SyntheticToken.stranger), name: "Paused")
        }
        if case .success(let connection) = paused {
            await connection.transport.disconnect()
            Issue.record("Paused Developer client must be rejected when no regular window is available")
        }

        let developer = try await connectClient(to: endpoint, hello: helloLine(SyntheticToken.first), name: "Dev")
        defer { Task { await developer.transport.disconnect() } }
        let session = try #require(server.sessions.first)
        #expect(session.isBound(to: devBrowser))
        #expect(session.pairedClient?.id == devClient.id)
        let (_, failed) = try await developer.client.callTool(name: "listTabs")
        #expect(failed == false)
    }

    @Test(.timeLimit(.minutes(1))) func relayDistinguishesMissingSocketFromRejectedConnection() async throws {
        let directory = "/tmp/kl42surf-mcp-relay-msg-\(UUID().uuidString)"
        let endpoint = directory + "/browser.sock"
        defer { try? FileManager.default.removeItem(atPath: directory) }

        let missingPair = await InMemoryTransport.createConnectedPair()
        try await missingPair.server.connect()
        let missingRelay = MCPStdioRelay(socketPath: endpoint)
        let missingTask = Task { try await missingRelay.run(transport: missingPair.server) }
        let missingClient = MCP.Client(name: "Relay Missing", version: "1")
        _ = try await missingClient.connect(transport: missingPair.client)
        let (missingContent, missingFailed) = try await missingClient.callTool(name: "listTabs")
        #expect(missingFailed == true)
        let missingText = textContent(missingContent)
        #expect(missingText.contains("unavailable"))
        #expect(missingText.contains("Settings → MCP & AI"))
        await missingClient.disconnect()
        try await missingTask.value

        let staleEndpoint = directory + "/stale.sock"
        try FileManager.default.createDirectory(
            atPath: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        #expect(FileManager.default.createFile(atPath: staleEndpoint, contents: Data()))
        let stalePair = await InMemoryTransport.createConnectedPair()
        try await stalePair.server.connect()
        let staleRelay = MCPStdioRelay(socketPath: staleEndpoint)
        let staleTask = Task { try await staleRelay.run(transport: stalePair.server) }
        let staleClient = MCP.Client(name: "Relay Stale", version: "1")
        _ = try await staleClient.connect(transport: stalePair.client)
        let (staleContent, staleFailed) = try await staleClient.callTool(name: "listTabs")
        #expect(staleFailed == true)
        let staleText = textContent(staleContent)
        #expect(staleText.contains("not listening"))
        #expect(staleText.contains("Settings → MCP & AI"))
        await staleClient.disconnect()
        try await staleTask.value

        let browser = BrowserModel(database: .temporary())
        let server = BrowserMCPServer(endpoint: endpoint, target: { nil }, available: { _ in false })
        defer {
            server.stop()
            _ = browser
        }
        server.setEnabled(true)
        try #require(await waitUntil { server.isListening })

        let rejectedPair = await InMemoryTransport.createConnectedPair()
        try await rejectedPair.server.connect()
        let rejectedRelay = MCPStdioRelay(socketPath: endpoint)
        let rejectedTask = Task { try await rejectedRelay.run(transport: rejectedPair.server) }
        let rejectedClient = MCP.Client(name: "Relay Rejected", version: "1")
        _ = try await rejectedClient.connect(transport: rejectedPair.client)
        let (rejectedContent, rejectedFailed) = try await rejectedClient.callTool(name: "listTabs")
        #expect(rejectedFailed == true)
        let rejectedText = textContent(rejectedContent)
        #expect(rejectedText.contains("rejected"))
        #expect(rejectedText.contains("connection limit"))
        #expect(rejectedText.contains("Settings → MCP & AI"))
        await rejectedClient.disconnect()
        try await rejectedTask.value
    }

    @Test(.timeLimit(.minutes(1))) func resumeRecoversAfterTransientServerLockContention() async throws {
        let directory = "/tmp/kl42surf-mcp-retry-\(UUID().uuidString)"
        let endpoint = directory + "/browser.sock"
        defer { try? FileManager.default.removeItem(atPath: directory) }

        let lockFD = try LocalMCPEndpoint.lockDirectory(directory)
        var lockReleased = false
        defer {
            if !lockReleased {
                close(lockFD)
            }
        }

        let browser = BrowserModel(database: .temporary())
        let server = BrowserMCPServer(endpoint: endpoint, target: { browser }, available: { _ in true })
        defer { server.stop() }
        server.setEnabled(true)

        try await Task.sleep(for: .milliseconds(200))
        #expect(!server.isListening)
        close(lockFD)
        lockReleased = true

        #expect(await waitUntil { server.isListening })
        #expect(server.status == nil)
    }

    @Test(.timeLimit(.minutes(1))) func bridgeHistoryDisconnectAndCopierEnableServer() async throws {
        let directory = "/tmp/kl42surf-mcp-history-\(UUID().uuidString)"
        let endpoint = directory + "/browser.sock"
        let browser = BrowserModel(database: .temporary())
        registerWindow(for: browser)
        let trust = MCPTrustStore(storage: MemoryTrustStorage())
        _ = try trust.pair(token: SyntheticToken.first, name: "kl42code", kind: nil)
        let server = BrowserMCPServer(
            endpoint: endpoint,
            trustStore: trust,
            target: { browser },
            available: { _ in true }
        )
        let (_, bridge) = makeBridgeStack(directory: directory, trust: trust, server: server)
        defer {
            server.stop()
            browser.context.extensions.unregister(browser: browser)
            try? FileManager.default.removeItem(atPath: directory)
        }

        var copied: (text: String, concealed: Bool)?
        let copier = MCPConfigurationCopier { text, concealed in
            copied = (text, concealed)
        }
        copier.configurationName = "Copied App"
        #expect(!server.isEnabled)
        copier.copyPairedConfiguration(server: server)
        #expect(copied?.concealed == true)
        #expect(copied?.text.isEmpty == false)
        #expect(server.isEnabled)
        try #require(await waitUntil { server.isListening && bridge.isListening })

        let socket = try await openBridgeSocket(bridge.endpoint)
        defer { socket.cancel() }
        try await sendBridgeLine(socket, object: [
            "wsurf": "host-hello",
            "v": 1,
            "token": SyntheticToken.first,
            "host": "kl42code",
        ])
        let welcome = try await readBridgeLine(socket)
        #expect(welcome["ok"] as? Bool == true)
        try #require(await waitUntil { bridge.activeConnections.count == 1 })
        #expect(server.activeConnectionCount == 1)
        #expect(server.allActivityLogs.isEmpty)

        try await sendBridgeLine(socket, object: ["id": "req-1", "op": "listTabs", "params": [:]])
        let reply = try await readBridgeLine(socket)
        #expect(reply["ok"] as? Bool == true)
        try await sendBridgeLine(socket, object: [
            "id": "req-2",
            "op": "invokePreview",
            "params": [
                "threadId": "t1",
                "operation": "navigate",
                "params": [
                    "url": "https://preview.example.test/secret?token=123",
                    "title": "Preview Tab",
                ],
            ],
        ])
        _ = try await readBridgeLine(socket)
        try await sendBridgeLine(socket, object: [
            "id": "req-3",
            "op": "evil\n\u{07}" + String(repeating: "x", count: 500),
            "params": [:],
        ])
        _ = try await readBridgeLine(socket)
        #expect(await waitUntil { bridge.activeConnections.first?.completedCalls == 3 })
        let liveLog = try #require(bridge.activeConnections.first?.activity)
        #expect(liveLog.kind == .hostBridge)
        #expect(liveLog.entries.count == 3)
        let previewEntry = liveLog.entries[1]
        #expect(previewEntry.event == .tool("preview.navigate"))
        #expect(previewEntry.detail == "preview.example.test")
        #expect(previewEntry.target == "Preview Tab")
        #expect(MCPAgentWindowBridge.activityTitle(op: "preview.navigate", toolName: "preview.navigate") == "Navigate preview")
        let unknownEntry = liveLog.entries[2]
        #expect(unknownEntry.event == .tool("unknownOperation"))
        #expect(unknownEntry.target?.contains("evil") != true)
        #expect(unknownEntry.detail?.contains("evil") != true)

        let bridgeID = try #require(bridge.activeConnections.first?.id)
        bridge.disconnectConnection(id: bridgeID)
        #expect(bridge.activeConnections.isEmpty)
        #expect(server.endedLogs.contains { $0.id == liveLog.id })
        #expect(server.allActivityLogs.contains { $0.id == liveLog.id })

        let mcpClient = try await connectClient(to: endpoint, name: "Live MCP")
        #expect(await waitUntil { server.sessions.count == 1 })
        let (_, callFailed) = try await mcpClient.client.callTool(name: "listTabs")
        #expect(callFailed == false)
        #expect(server.allActivityLogs.contains { $0.kind == .mcp && !$0.entries.isEmpty })
        server.clearActivityHistory()
        #expect(server.allActivityLogs.isEmpty)
        let (_, secondCallFailed) = try await mcpClient.client.callTool(name: "listTabs")
        #expect(secondCallFailed == false)
        server.disconnectAllConnections()
        #expect(server.activeConnectionCount == 0)
        #expect(server.endedLogs.count == 1)
        #expect(server.allActivityLogs.contains { $0.kind == .mcp && $0.endedAt != nil })
        await mcpClient.transport.disconnect()

        server.clearActivityHistory()
        #expect(server.allActivityLogs.isEmpty)
    }

    @Test func legacyAdvancedMCPAnchorRevealsConnectionsCategory() {
        let workspace = SettingsWorkspace(coordinator: AppCoordinator())
        workspace.reveal("advanced.mcp")
        #expect(workspace.category == .connections)
    }
}
