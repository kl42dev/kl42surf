// SPDX-FileCopyrightText: 2026 Nosco d.o.o.
// SPDX-License-Identifier: MIT

import AppKit
import Testing

@testable import WSurf

extension AutofillSecretsTests {
    /// A second menu can already be anchored just below Google's identifier in WebKit. Only a
    /// deliberate request should expose the browser's account list over that area.
    @Test(arguments: [(true, true, true), (true, false, true), (false, false, true), (true, false, false)])
    func webKitIdentifierAvoidsCompetingAccountMenus(identifier: Bool, keyboard: Bool, google: Bool) async throws {
        try await withVault { rig, _, _, _ in
            let url = try #require(URL(string: google ? "https://accounts.google.com/v3/signin/identifier" : "https://accounts.google.com.example.test/login"))
            let request = AutofillSuggestions.Request(
                page: rig.page, context: rig.page.context, frame: rig.main, token: UUID().uuidString,
                kind: .password, frameURL: url, topURL: url, world: PasswordAutofill.world,
                bridge: "__wsurfPasswords", documentID: UUID().uuidString, formID: "1", fieldID: "2",
                field: .password, enteredUsername: nil, typeToSearch: identifier, isWebAuthnField: false
            )
            rig.window.setContentSize(NSSize(width: 650, height: 650))
            rig.window.center()
            rig.window.layoutIfNeeded()
            let y = rig.page.isFlipped ? 140 : rig.page.bounds.height - 196
            request.rect = NSRect(x: 60, y: y, width: 440, height: 56)
            let suggestions = AutofillSuggestions.shared
            suggestions.requests[ObjectIdentifier(rig.page)] = request
            rig.window.orderBack(nil)
            defer { suggestions.dismiss(in: rig.page) }
            let rows = (1...3).map {
                AutofillSuggestion(id: UUID(), title: "user\($0)@example.test", detail: "Login", origin: "https://accounts.google.com")
            }
            try #require(suggestions.show(rows, request: request, in: rig.page))
            let panel = try #require(rig.window.childWindows?.compactMap { $0 as? AutofillSuggestionPanel }.first)
            let field = rig.window.convertToScreen(rig.page.convert(request.rect, to: nil))
            let competing = NSRect(x: field.minX + 80, y: field.minY - 124, width: 216, height: 124)
            if identifier && google {
                #expect(!panel.frame.intersects(competing))
                #expect(!panel.frame.intersects(field))
                let button = try #require(panel.contentView as? NSButton)
                @MainActor func press(_ flags: NSEvent.ModifierFlags, repeating: Bool = false, type: NSEvent.EventType = .keyDown) throws -> Bool {
                    let event = try #require(NSEvent.keyEvent(
                        with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                        windowNumber: rig.window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                        isARepeat: repeating, keyCode: 125
                    ))
                    return suggestions.consumesKey(event, pageHasFocus: true)
                }
                #expect(try !press([]), "the first chooser keeps its arrow keys")
                if keyboard {
                    #expect(try press(.option))
                    #expect(try press(.option, repeating: true))
                    #expect(try press([], type: .keyUp))
                } else {
                    try #require(button.sendAction(button.action, to: button.target))
                }
                #expect(!panel.frame.intersects(competing))
                #expect(!panel.frame.intersects(field))
            }
            #expect(!(panel.contentView is NSButton))
            #expect(panel.frame.width >= 300)
            #expect(panel.isVisible)
        }
    }
}
