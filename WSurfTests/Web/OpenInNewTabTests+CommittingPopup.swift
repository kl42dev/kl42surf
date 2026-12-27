// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: MIT

import Foundation
import Testing

@testable import WSurf

/// A Chromium pop-up whose first page is still committing while WSurf sets it up.
extension OpenInNewTabTests {
    /// Holds the frame's synchronous request to `/release` until the test opens it: the frame's renderer is busy exactly that long.
    static let heldGate = ResponseGate()

    /// The opener on 127.0.0.1 loads a frame on localhost. The server sees its synchronous request before
    /// the test clicks the link that opens another localhost page in the blocked renderer.
    static let held = """
        <!doctype html><title>Held</title><style>body { margin: 0 }</style>
        <a id="held" href="#" style="position: absolute; left: 20px; top: 10px; width: 240px; height: 30px; display: block">held</a>
        <script>
          window.__messages = [];
          if (window === top) {
            const frame = document.createElement('iframe');
            frame.src = 'http://localhost:' + location.port + '/held';
            frame.style = 'position: absolute; left: 300px; top: 10px; width: 300px; height: 200px; border: 0';
            document.body.append(frame);
            addEventListener('message', event => window.__messages.push(JSON.stringify(event.data)));
            document.getElementById('held').onclick = () => {
              window.__popup = window.open('http://localhost:' + location.port + '/popup', 'held', 'width=400,height=300');
              return false;
            };
          } else {
            parent.postMessage('frame-ready', '*');
            addEventListener('message', event => {
              if (event.data !== 'hold') return;
              const request = new XMLHttpRequest();
              request.open('GET', '/release', false);
              request.send();
            });
          }
        </script>
        """

    /// Chromium can attach DevTools to the initial blank page or to the new, still inactive page.
    /// Only the blank page can answer immediately. In both cases the committed page must have
    /// WSurf's scripts, even when setup finished before the renderer was released.
    @Test func aChromiumPopupWhoseFirstPageCommitsLateGetsWSurfsScripts() async throws {
        Self.heldGate.close()
        try await withRig(.chromium, path: "/held") { rig in
            // A failure before the gate is opened must not leave the frame's renderer blocked for the rig's teardown.
            defer { Self.heldGate.open() }
            try #require(await waitUntil { try await rig.messages().contains("\"frame-ready\"") }, "the frame is in")
            rig.showOpenedTabs()
            let requestsBefore = Self.heldGate.requestCount
            _ = try await rig.evaluate("document.querySelector('iframe').contentWindow.postMessage('hold', '*'); true")
            try #require(await waitUntil { Self.heldGate.requestCount > requestsBefore }, "the frame's renderer is busy")
            try await rig.click("held")
            let landed = try #require(await waitForAnyTab(in: rig), "a tab opened for the pop-up")
            let popup = try #require(landed.page.chromium)
            try #require(await waitUntil { rig.server.lastRequestHead(for: "/popup") != nil && popup.withBrowser { _ in true } == true },
                         "the pop-up asked for its first page")
            let wasCommitting = try await isCommitting(popup)
            let probe = LatePopupCommitProbe()
            let answer = Task { @MainActor in
                _ = try await popup.devTools.command("Security.enable", params: [:], dispatchCheck: { probe.attempts += 1 })
                probe.answered = true
                return probe.opened
            }
            defer { answer.cancel() }
            try #require(await waitUntil(timeout: .seconds(5)) { probe.attempts >= 2 || probe.answered })
            let answeredOnBlank = probe.answered
            if answeredOnBlank {
                #expect(!wasCommitting && probe.attempts == 1)
                #expect(landed.page.url == nil && landed.page.isLoading)
            } else {
                #expect(probe.attempts >= 2, "Chromium refused the command while the new page was inactive")
            }
            probe.opened = true
            Self.heldGate.open()
            #expect(try await answer.value == !answeredOnBlank, "a refused command completes only after release")
            try #require(await waitUntil { landed.page.url?.path == "/popup" && !landed.page.isLoading }, "the pop-up's first page loaded")
            let page = "location.origin + ' ' + typeof globalThis.__wsurfPasswords?.pickFill"
            #expect(try await landed.page.evaluateJavaScript(page, in: nil, contentWorld: PasswordAutofill.world) as? String
                == "http://localhost:\(rig.url.port ?? 0) function", "password autofill is in the page that committed")
            let passkey = "String(PublicKeyCredential.isConditionalMediationAvailable).includes('[native code]')"
            #expect(try await landed.page.evaluateJavaScript(passkey) as? Bool == false, "and so is the passkey script")
        }
    }

    /// Abort a read-only probe at its first retry. Chromium refused the original read because the
    /// new document is not active yet. The Security.enable call under test then runs unmodified.
    private func isCommitting(_ popup: ChromiumPage) async throws -> Bool {
        struct Retrying: Error {}
        var sent = false
        do {
            let history = try await popup.devTools.command("Page.getNavigationHistory", params: [:], dispatchCheck: {
                if sent {
                    throw Retrying()
                }
                sent = true
            })
            let entries = try #require(history["entries"] as? [[String: Any]])
            // Chromium includes the initial document as one entry with an empty URL.
            #expect(history["currentIndex"] as? Int == 0)
            #expect(entries.count == 1 && entries.first?["url"] as? String == "",
                    "only the initial blank document can be active while the renderer is held")
            return false
        } catch is Retrying {
            return true
        }
    }
}

@MainActor
private final class LatePopupCommitProbe {
    var attempts = 0
    var opened = false
    var answered = false
}
