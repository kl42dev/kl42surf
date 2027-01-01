// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: MIT

import Foundation
import Testing

@testable import WSurf

struct ConnectedAppsSettingsTests {
    @Test func connectedAppsAreFoundInSettingsSearchOnTheConnectionsPage() {
        let entry = SettingsIndex.all.first { $0.id == "assistant.connectedApps" }
        #expect(entry?.category == .connections)
        for query in ["connected apps", "paired", "revoke"] {
            #expect(SettingsIndex.search(query).contains { $0.id == "assistant.connectedApps" })
        }
        #expect(SettingsIndex.link(to: "assistant.connectedApps") != nil)
    }

    @Test func mcpAndAISettingsEntriesAreIndexedUnderConnections() {
        for id in ["connections.mcp", "connections.limit", "connections.active", "connections.history"] {
            let entry = SettingsIndex.all.first { $0.id == id }
            #expect(entry?.category == .connections, "\(id)")
            #expect(SettingsIndex.link(to: id) != nil, "\(id)")
        }
        #expect(SettingsIndex.search("connection limit").contains { $0.id == "connections.limit" })
        #expect(SettingsIndex.search("recent activity").contains { $0.id == "connections.history" })
        #expect(SettingsIndex.search("active connections").contains { $0.id == "connections.active" })
    }

    @Test func followWebsiteAccessIsFoundOnTheConnectedAppsEntry() {
        for query in ["follow", "new websites", "default"] {
            #expect(SettingsIndex.search(query).contains { $0.id == "assistant.connectedApps" }, "\(query)")
        }
    }

    @Test func theExternalConnectionsLinkReachesAnIndexedPage() {
        let caption = SettingsIndex.caption(
            "Review paired apps in Connected apps.", naming: "Connected apps", at: "assistant.connectedApps"
        )
        #expect(caption.runs.contains { $0.link == SettingsIndex.link(to: "assistant.connectedApps") })
    }
}
