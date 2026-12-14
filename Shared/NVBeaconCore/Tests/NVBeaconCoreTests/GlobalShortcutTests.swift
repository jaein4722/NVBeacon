import Foundation
import Testing
@testable import NVBeaconCore

@Test func shortcutsNeedTwoModifiersIncludingCommandOrControl() {
    #expect(GlobalShortcut.problem(with: [.command], windows: false) == .needsTwoModifiers)
    #expect(GlobalShortcut.problem(with: [.option, .shift], windows: false) == .needsCommandOrControl)
    #expect(GlobalShortcut.problem(with: [.control, .option], windows: false) == nil)
    #expect(GlobalShortcut.problem(with: [.command, .shift], windows: false) == nil)

    #expect(GlobalShortcut.problem(with: [.control, .shift], windows: true) == nil)
    #expect(GlobalShortcut.problem(with: [.control, .option], windows: true) == .altGraph)
    #expect(GlobalShortcut.problem(with: [.control, .option, .shift], windows: true) == nil)
    #expect(GlobalShortcut.problem(with: [.command, .shift], windows: true) == .windowsKeyReserved)
}

@Test func shortcutsReadInEachPlatformsStyleAndRoundTrip() throws {
    let shortcut = GlobalShortcut(keyCode: 5, modifiers: [.command, .control, .shift], key: "G")
    #expect(shortcut.displayString(macOS: true) == "⌃⇧⌘G")
    #expect(GlobalShortcut(keyCode: 0x47, modifiers: [.control, .shift], key: "G").displayString(macOS: false) == "Ctrl+Shift+G")
    let decoded = try JSONDecoder().decode(GlobalShortcut.self, from: JSONEncoder().encode(shortcut))
    #expect(decoded == shortcut)
}
