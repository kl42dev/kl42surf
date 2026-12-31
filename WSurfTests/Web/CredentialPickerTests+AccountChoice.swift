// SPDX-FileCopyrightText: 2026 WSurf Agency
// SPDX-License-Identifier: MIT

import AppKit
import Foundation
import Testing
import WebKit

@testable import WSurf
@testable import WSurfVault

extension CredentialPickerTests {
    private enum AccountForm: CaseIterable { case google, hiddenFirst, hiddenLast }

    @Test(.boundedWebViews, arguments: AccountForm.allCases)
    private func pickingAnOldPasswordKeepsTheVisibleAccountAndOffersANewLogin(form: AccountForm) async throws {
        let site = form == .google ? "https://accounts.google.com" : Self.site
        try await withFlow { flow, vaults in
            let old = account("old@example.test", password: "fixture-password", origins: [site])
            try await VaultManagerFixture.save([old], in: vaults[0])
            let chip = #"<button type="button" onclick="document.body.dataset.switched='yes'"><span id="profileIdentifier">new@example.test</span></button>"#
            let stale = #"<input type="hidden" autocomplete="username" value="old@example.test">"#
            let shown = #"<input autocomplete="username" value="new@example.test">"#
            let fields = switch form {
            case .google:
                ""
            case .hiddenFirst:
                stale + shown
            case .hiddenLast:
                shown + stale
            }
            flow.window.orderFrontRegardless()
            try await flow.load(#"""
            \#(form == .google ? chip : "")
            <form>\#(fields)<input id="pass" type="password" autocomplete="current-password"></form>
            """#, at: site + "/v3/signin/challenge/pwd")
            let target = try await flow.rightClick("pass")
            let result = await flow.pick(target) { rows in rows.first { $0.accountID == old.id }.map { .row($0.id) } }
            #expect(result == .filled(1))
            #expect(flow.offered.first?.first?.detail.contains(String(localized: "Different username")) == true)
            #expect(try await flow.page.evaluateJavaScript("!document.body.dataset.switched") as? Bool == true)
            #expect(try await flow.value("pass") == "fixture-password")
            #expect(flow.session.username?.accountID == nil)
            #expect(flow.session.offers.isEmpty && flow.session.websiteOffer == nil)
            #expect(flow.session.username?.value == "new@example.test")

            // Exercise the real submission tracker with a synthetic Enter and a completed password step.
            _ = try await flow.page.callAsyncJavaScript(#"""
                const save = globalThis.__wsurfAutofillSave, field = document.getElementById('pass');
                save.setPolicy({password:true,card:false,contact:false});
                save.__test.enter(field);
                save.__test.submit(field.form);
                field.form.remove();
                save.check();
                save.__test.age(1000);
                save.check();
                """#, arguments: [:], in: nil, contentWorld: AutofillPage.world)
            try #require(await waitUntil { flow.session.current != nil })
            let offer = try #require(flow.session.current)
            #expect(offer.plan == .create && offer.candidate.summary == "new@example.test")
            #expect(try await vaults[0].manager.snapshot().accounts.map(\.username) == [old.username])
            await flow.session.save(offer)
            let accounts = try await vaults[0].manager.snapshot().accounts
            #expect(accounts.count == 2 && accounts.contains { $0.id == old.id && $0.username == old.username && $0.password == old.password })
            #expect(accounts.contains { $0.id != old.id && $0.username == "new@example.test" && $0.password == old.password })
        }
    }

    @Test(.boundedWebViews) func conflictingVisibleNamesDoNotSelectTheBorrowedAccount() async throws {
        try await withFlow { flow, vaults in
            let old = account("old@example.test", origins: ["https://elsewhere.test"])
            try await VaultManagerFixture.save([old], in: vaults[0])
            try await flow.load(#"""
            <form><input autocomplete="username" value="one@example.test"><input autocomplete="username" value="two@example.test">
            <input id="pass" type="password" autocomplete="current-password"></form>
            """#)
            flow.session.stageUsername("previous@example.test", origin: Self.site, documentID: "previous", attemptID: UUID(), in: flow.page)
            let result = await flow.pick(try await flow.rightClick("pass")) { rows in rows.first.map { .row($0.id) } }
            #expect(result == .filled(1))
            #expect(try await flow.value("pass") == old.password)
            #expect(flow.session.username == nil && flow.session.manualPick == nil && flow.session.websiteOffer == nil)
        }
    }

    @Test(.boundedWebViews) func aPasswordOnlyStepKeepsTheUsernameEnteredOnThePreviousPage() async throws {
        try await withFlow { flow, vaults in
            let old = account("old@example.test")
            try await VaultManagerFixture.save([old], in: vaults[0])
            try await flow.load(#"<form><input id="pass" type="password" autocomplete="current-password"></form>"#)
            flow.session.stageUsername("new@example.test", origin: Self.site, documentID: "previous", attemptID: UUID(), in: flow.page)
            let result = await flow.pick(try await flow.rightClick("pass")) { rows in rows.first.map { .row($0.id) } }
            #expect(result == .filled(1))
            #expect(try await flow.value("pass") == old.password)
            #expect(flow.session.username?.value == "new@example.test" && flow.session.username?.accountID == nil)
        }
    }

    @Test(.boundedWebViews, arguments: [false, true])
    func theManualPickerPrioritizesTheGoogleAccountAndOffersOnlyLoginsOnItsPasswordStep(fromEdit: Bool) async throws {
        let site = "https://accounts.google.com"
        try await withFlow(vaults: [.unlocked, .unlocked]) { flow, vaults in
            let earlier = account("earlier@example.test", origins: [site], totp: Self.generator)
            let chosen = account("later@EXAMPLE.TEST", origins: [site])
            try await VaultManagerFixture.save([earlier, chosen], in: vaults[0])
            try await VaultManagerFixture.save([chosen], in: vaults[1])
            try await flow.load(#"""
            <span id="profileIdentifier">later@example.test</span>
            <form><input id="pass" type="password" autocomplete="current-password"></form>
            """#, at: site + "/v3/signin/challenge/pwd")
            let useKey = try await vaults[0].manager.importMemoryKey()
            flow.page.context.autofillLastUsed.record(useKey, account: earlier.id, origin: site)
            let target: CredentialPicker.Target
            if fromEdit {
                flow.session.selectAccount(chosen.id, username: chosen.username, in: flow.page, origin: site, epoch: vaults[1].manager.authorizationEpoch)
                try await flow.focus("pass")
                try #require(await CredentialPicker.shared.noteFocusedField(in: flow.page))
                target = try #require(CredentialPicker.shared.target(for: flow.page, menu: .init(opened: .now)))
            } else {
                target = try await flow.rightClick("pass")
            }
            _ = await flow.pick(target) { rows in
                #expect(rows.map(\.accountID) == [chosen.id, chosen.id, earlier.id])
                if fromEdit {
                    #expect(rows.first?.vaultID == vaults[1].vaultID)
                }
                #expect(rows.allSatisfy { $0.fill == .login })
                return nil
            }
        }
    }

    @Test(.boundedWebViews) func aLockedVaultCanBeUnlockedBesideTheOtherAccountOnThePage() async throws {
        try await withFlow(vaults: [.unlocked, .unlocked]) { flow, vaults in
            let open = account("open@example.test"), locked = account("locked@example.test")
            try await VaultManagerFixture.save([open], in: vaults[0])
            try await VaultManagerFixture.save([locked], in: vaults[1])
            try await flow.load(#"""
            <form><input type="hidden" autocomplete="username" value="locked@example.test">
            <input id="pass" type="password" autocomplete="current-password" style="position:fixed;inset:0;width:100%;height:100%;box-sizing:border-box"></form>
            """#)
            flow.session.selectAccount(locked.id, username: locked.username, in: flow.page, origin: Self.site, epoch: vaults[1].manager.authorizationEpoch)
            vaults[1].manager.lock(reason: .manual)
            var selected: BrowserScriptMessage?
            flow.page.addScriptMessageHandler(name: "wsurfPasswords", in: PasswordAutofill.world) { message in
                if let report = message.body as? [String: Any], report["action"] as? String == "select" { selected = message }
                PasswordAutofill.shared.receive(message)
            }
            try await flow.focus("pass")
            try #require(await waitUntil { selected != nil })
            let message = try #require(selected), body = try #require(message.body as? [String: Any]), url = try #require(flow.page.url)
            let request = AutofillSuggestions.Request(
                page: flow.page, context: flow.page.context, frame: message.frameInfo, token: try #require(body["token"] as? String),
                kind: .password, frameURL: url, topURL: url, world: PasswordAutofill.world, bridge: "__wsurfPasswords",
                documentID: try #require(body["documentID"] as? String), formID: try #require(body["formID"] as? String),
                fieldID: try #require(body["fieldID"] as? String), field: .password, enteredUsername: locked.username,
                typeToSearch: false, isWebAuthnField: false
            )
            let suggestions = AutofillSuggestions.shared, key = ObjectIdentifier(flow.page)
            request.rect = flow.page.bounds
            suggestions.requests[key] = request
            defer { suggestions.requests[key] = nil }
            _ = await suggestions.lookUp(request, origin: Self.site, presentation: suggestions.presentationID, in: flow.page)
            #expect(request.rows.values.map(\.accountID) == [open.id])
            #expect(request.actions.values.contains(.unlock))
            let id = try #require(request.rows.keys.first)
            #expect(request.allLogins.first { $0.accountID == open.id }?.row.detail.contains(String(localized: "Different username")) == true)
            suggestions.fill(id, request: request, in: flow.page)
            try #require(await waitUntil { (try? await flow.value("pass")) == open.password && !suggestions.isFilling(in: flow.page) })
            #expect(flow.session.username?.value == locked.username && flow.session.username?.accountID == nil)
            #expect(!vaults[1].manager.isUnlocked)
        }
    }
}
