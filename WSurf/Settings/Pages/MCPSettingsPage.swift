// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0 AND MIT
// Modified for WSurf by wsagency in 2026; based on Linen by Kavoye.
// Linen portions: Apache-2.0; WSurf modifications: MIT. See NOTICE.

import AppKit
import SwiftUI

struct MCPSettingsPage: View {
    let server: BrowserMCPServer
    var profiles: ProfileStore = .shared
    let permissions: SitePermissions
    var isPrivateProfile = false

    @State private var copier = MCPConfigurationCopier()
    @State private var expandedConnections: Set<UUID> = []

    private var trustStore: MCPTrustStore {
        server.trustStore
    }

    private var bridgeConnections: [MCPAgentWindowBridge.ActiveConnection] {
        server.hostBridge?.activeConnections ?? []
    }

    private var serverCaption: LocalizedStringResource {
        if server.isListening {
            return "Listening for local MCP and host bridge connections. Private tabs are never shared."
        }
        if server.status != nil {
            return "MCP server failed to start. Private tabs are never shared."
        }
        if server.isEnabled {
            return "Starting local MCP server. Private tabs are never shared."
        }
        return "Connect external assistants to tabs you choose. Private tabs are never shared."
    }

    private var limitOptions: [SettingsMenu<Int>.Option] {
        var values = BrowserMCPServer.connectionLimitOptions
        if !values.contains(server.maxConnections) {
            values.append(server.maxConnections)
            values.sort()
        }
        return values.map { value in
            .init(value: value, label: "\(value)")
        }
    }

    var body: some View {
        SettingsPageHeader(
            title: "MCP & AI",
            caption: "Connect external AI assistants, control limits and permissions, and review recent connection activity."
        )

        SettingsCard {
            DetailRow(
                title: "MCP server",
                caption: serverCaption
            ) {
                SettingsToggle(Binding(get: { server.isEnabled }, set: { server.setEnabled($0) }))
                    .disabled(server.isPaused)
            }

            if !server.isEnabled && !trustStore.clients.isEmpty {
                RowSeparator()
                StatusRow(
                    tint: Theme.warning,
                    symbol: "exclamationmark.triangle",
                    title: "MCP server is turned off",
                    caption: "Paired clients can’t connect until the MCP server is turned on."
                ) {
                    SettingsButton(title: "Turn On", isProminent: true) {
                        server.setEnabled(true)
                    }
                    .disabled(server.isPaused)
                }
            }

            if let status = server.status {
                RowSeparator()
                StatusRow(
                    tint: Theme.danger,
                    symbol: "exclamationmark.circle",
                    title: "Couldn’t start MCP server",
                    verbatimCaption: status
                ) {
                    SettingsButton(title: "Retry") {
                        server.resume()
                    }
                }
            }

            RowSeparator()

            DetailRow(
                title: "Connection limit",
                caption: "Up to \(server.maxConnections) simultaneous connections per transport (\(server.activeConnectionCount) active)."
            ) {
                SettingsMenu(
                    options: limitOptions,
                    selection: Binding(get: { server.maxConnections }, set: { server.setMaxConnections($0) })
                )
                .frame(width: 110)
            }
            .settingsAnchor("connections.limit")
        }
        .settingsAnchor("connections.mcp")

        SettingsSection(
            title: "Active connections",
            symbol: "cable.connector",
            accessory: {
                if server.activeConnectionCount > 0 {
                    SettingsButton(title: "Disconnect All", isDestructive: true) {
                        server.disconnectAllConnections()
                    }
                }
            }
        ) {
            if server.sessions.isEmpty && bridgeConnections.isEmpty {
                SettingsEmptyState(
                    symbol: "cable.connector",
                    title: "No active connections",
                    caption: "Live MCP clients and host bridge sessions appear here while connected."
                )
            } else {
                ForEach(Array(server.sessions.enumerated()), id: \.element.id) { index, session in
                    if index > 0 {
                        RowSeparator()
                    }
                    MCPConnectionRow(
                        session: session,
                        isExpanded: expandedConnections.contains(session.id),
                        toggleExpanded: { toggleExpanded(session.id) },
                        disconnect: { server.disconnect(session.id) }
                    )
                }

                ForEach(Array(bridgeConnections.enumerated()), id: \.element.id) { index, connection in
                    if index > 0 || !server.sessions.isEmpty {
                        RowSeparator()
                    }
                    MCPBridgeConnectionRow(
                        connection: connection,
                        isExpanded: expandedConnections.contains(connection.id),
                        toggleExpanded: { toggleExpanded(connection.id) },
                        disconnect: { server.hostBridge?.disconnectConnection(id: connection.id) }
                    )
                }
            }
        }
        .settingsAnchor("connections.active")

        MCPActivityHistorySection(server: server)

        SettingsSection(title: "Clients", symbol: "app.connected.to.app.below.fill", accessory: {
            SettingsButton(title: copier.buttonTitle(for: trustStore)) {
                copier.requestCopy(server: server)
            }
        }) {
            MCPClientSetupRows(server: server)

            RowSeparator()

            DetailRow(
                title: "Paired apps",
                caption: trustStore.isAvailable
                    ? "Pairing lets kl42 Surf recognize an app. Manage its access and engine below."
                    : "Pairing isn’t available because kl42 Surf can’t reach its secure storage. Apps ask for approval each time they connect."
            ) {
                EmptyView()
            }

            MCPConfigurationStatusRows(copier: copier)
        }
        .task { trustStore.loadIfNeeded() }
        .mcpPairingAlert(server: server, copier: copier)

        ConnectedAppsContent(
            server: server,
            profiles: profiles,
            permissions: permissions,
            isPrivateProfile: isPrivateProfile
        )
    }

    private func toggleExpanded(_ id: UUID) {
        if expandedConnections.contains(id) {
            expandedConnections.remove(id)
        } else {
            expandedConnections.insert(id)
        }
    }
}

private struct MCPConnectionRow: View {
    let session: MCPBrowserSession
    let isExpanded: Bool
    let toggleExpanded: () -> Void
    let disconnect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DetailRow(
                verbatimTitle: session.displayName,
                verbatimCaption: caption,
                controlWidth: nil
            ) {
                HStack(spacing: 8) {
                    SettingsButton(title: isExpanded ? "Hide activity" : "Show activity", action: toggleExpanded)
                    if !session.browser.agentTabs(openedBy: session.id).isEmpty {
                        SettingsButton(title: "Close agent tabs", isDestructive: true) {
                            session.browser.closeAgentTabs(openedBy: session.id)
                        }
                    }
                    SettingsButton(title: "Disconnect", isDestructive: true, action: disconnect)
                }
            }

            if isExpanded {
                MCPActivityEntryList(entries: session.activity.entries)
                    .padding(.horizontal, SettingsMetrics.rowContentInset)
                    .padding(.bottom, 10)
            }
        }
    }

    private var caption: String {
        var parts: [String] = [
            session.pairedClient != nil ? String(localized: "Paired") : String(localized: "Unpaired"),
        ]
        if session.agentWindowScope != nil {
            parts.append(String(localized: "Agent window"))
        } else if MCPDeveloperAccess.isDeveloperProfile(session.browser.context, trust: session.trust) {
            parts.append(String(localized: "Developer"))
        }
        parts.append(String(localized: "Connected \(session.activity.startedAt.formatted(.relative(presentation: .named)))"))
        parts.append(String(localized: "Shared tabs: \(session.sharedTabs.count)"))
        parts.append(String(localized: "Tool calls: \(session.completedCalls)"))
        let summary = parts.joined(separator: " · ")
        guard let action = session.lastActionTitle else { return summary }
        return summary + "\n" + String(localized: "Latest action: \(action)")
    }
}

private struct MCPBridgeConnectionRow: View {
    let connection: MCPAgentWindowBridge.ActiveConnection
    let isExpanded: Bool
    let toggleExpanded: () -> Void
    let disconnect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DetailRow(
                verbatimTitle: connection.hostName,
                verbatimCaption: caption,
                controlWidth: nil
            ) {
                HStack(spacing: 8) {
                    SettingsButton(title: isExpanded ? "Hide activity" : "Show activity", action: toggleExpanded)
                    SettingsButton(title: "Disconnect", isDestructive: true, action: disconnect)
                }
            }

            if isExpanded {
                MCPActivityEntryList(entries: connection.activity.entries)
                    .padding(.horizontal, SettingsMetrics.rowContentInset)
                    .padding(.bottom, 10)
            }
        }
    }

    private var caption: String {
        let parts = [
            String(localized: "Paired"),
            String(localized: "Host bridge"),
            String(localized: "Connected \(connection.connectedAt.formatted(.relative(presentation: .named)))"),
            String(localized: "Requests: \(connection.completedCalls)"),
        ]
        let summary = parts.joined(separator: " · ")
        guard let action = connection.lastActionTitle else { return summary }
        return summary + "\n" + String(localized: "Latest action: \(action)")
    }
}

/// Cross-link shown on the Assistant overview page pointing to the dedicated MCP & AI category.
struct MCPAndAISettingsSection: View {
    let coordinator: AppCoordinator

    var body: some View {
        SettingsSection(title: "External AI", symbol: "cable.connector") {
            DrillInRow(
                title: "MCP & AI",
                caption: "Manage external AI connections, limits, paired apps, and activity.",
                detail: coordinator.mcpServer.activeConnectionCount > 0
                    ? "\(coordinator.mcpServer.activeConnectionCount) active"
                    : (coordinator.mcpServer.isEnabled ? "On" : "Off")
            ) {
                coordinator.openSettings(.connections)
            }
        }
    }
}
