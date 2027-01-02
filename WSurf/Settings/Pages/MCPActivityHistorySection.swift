// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: MIT

import SwiftUI

struct MCPActivityHistorySection: View {
    let server: BrowserMCPServer
    @State private var expandedLogs: Set<UUID> = []

    private var logs: [ExternalActivityLog] {
        server.allActivityLogs
    }

    var body: some View {
        SettingsSection(
            title: "Recent activity",
            symbol: "clock.arrow.circlepath",
            footnote: "Activity stays in memory for this session and clears when you quit kl42 Surf. Passwords, typed text, and page content are never recorded.",
            accessory: {
                if !logs.isEmpty {
                    SettingsButton(title: "Clear History") {
                        server.clearActivityHistory()
                        expandedLogs.removeAll()
                    }
                }
            }
        ) {
            if logs.isEmpty {
                SettingsEmptyState(
                    symbol: "clock.arrow.circlepath",
                    title: "No recent activity",
                    caption: "Actions from MCP and host bridge connections appear here during this session."
                )
            } else {
                ForEach(logs) { log in
                    if log.id != logs.first?.id {
                        RowSeparator()
                    }
                    MCPActivityLogCard(
                        log: log,
                        isExpanded: expandedLogs.contains(log.id),
                        toggleExpanded: { toggle(log.id) }
                    )
                }
            }
        }
        .settingsAnchor("connections.history")
    }

    private func toggle(_ id: UUID) {
        if expandedLogs.contains(id) {
            expandedLogs.remove(id)
        } else {
            expandedLogs.insert(id)
        }
    }
}

struct MCPActivityLogCard: View {
    let log: ExternalActivityLog
    let isExpanded: Bool
    let toggleExpanded: () -> Void

    static let visibleEntryLimit = 50

    private var title: String {
        log.client.isEmpty ? String(localized: "External Connection") : log.client
    }

    private var caption: String {
        let kindLabel = log.kind == .hostBridge
            ? String(localized: "Host bridge")
            : String(localized: "MCP")
        let countLabel = log.entries.count == 1
            ? String(localized: "1 action")
            : String(localized: "\(log.entries.count) actions")
        let timeLabel: String
        if let endedAt = log.endedAt {
            timeLabel = String(localized: "Ended \(endedAt.formatted(.relative(presentation: .named)))")
        } else {
            timeLabel = String(localized: "Active · Started \(log.startedAt.formatted(.relative(presentation: .named)))")
        }
        return [kindLabel, timeLabel, countLabel].joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DetailRow(verbatimTitle: title, verbatimCaption: caption, controlWidth: nil) {
                SettingsButton(title: isExpanded ? "Hide activity" : "Show activity", action: toggleExpanded)
            }

            if isExpanded {
                MCPActivityEntryList(entries: log.entries, limit: Self.visibleEntryLimit)
                    .padding(.horizontal, SettingsMetrics.rowContentInset)
                    .padding(.bottom, 10)
            }
        }
    }
}

struct MCPActivityEntryList: View {
    let entries: [ExternalActivityLog.Entry]
    var limit = 50

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if entries.isEmpty {
                Text("No actions recorded yet.")
                    .font(Theme.Font.caption)
                    .foregroundStyle(.tertiary)
            } else {
                if entries.count > limit {
                    Text("Showing the latest \(limit) of \(entries.count)")
                        .font(Theme.Font.caption)
                        .foregroundStyle(.tertiary)
                }
                ForEach(entries.suffix(limit).reversed()) { entry in
                    MCPActivityHistoryRow(entry: entry)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MCPActivityHistoryRow: View {
    let entry: ExternalActivityLog.Entry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: entry.date.formatted(date: .omitted, time: .standard))
                .font(.system(size: 10, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.tertiary)

            Text(verbatim: Self.summary(of: entry))
                .font(Theme.Font.body)
                .foregroundStyle(.secondary)
                .lineLimit(2)

            Spacer(minLength: 0)

            if entry.milliseconds > 0 {
                Text(verbatim: "\(entry.milliseconds) ms")
                    .font(.system(size: 10, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }

            switch entry.outcome {
            case .succeeded:
                EmptyView()
            case .failed:
                Text("Failed")
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.warning)
            case .stopped where entry.event != .stopped:
                Text("Stopped")
                    .font(Theme.Font.caption)
                    .foregroundStyle(.secondary)
            case .stopped:
                EmptyView()
            }
        }
        .accessibilityElement(children: .combine)
    }

    static func summary(of entry: ExternalActivityLog.Entry) -> String {
        var parts: [String] = []
        switch entry.event {
        case .tool(let name):
            parts.append(MCPAgentWindowBridge.activityTitle(op: name, toolName: name))
        case .stopped:
            parts.append(String(localized: "You stopped this connection"))
        }
        if let tabTitle = entry.tabTitle, !tabTitle.isEmpty {
            parts.append(tabTitle)
        }
        if let target = entry.target, !target.isEmpty {
            parts.append(target)
        }
        if let detail = entry.detail, !detail.isEmpty {
            parts.append(detail)
        }
        return parts.joined(separator: " · ")
    }
}
