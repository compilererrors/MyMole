import MyMoleDesign
import AppKit
import SwiftUI
import Testing

@testable import MyMole

@MainActor @Suite(.serialized) struct HorizontalDragHandleTests {
    @Test func accessibilityEditsStopImmediatelyWhenDisabled() {
        let handle = HorizontalDragHandleView()
        var presses = 0, adjustments: [Int] = []
        handle.onPress = { presses += 1 }
        handle.onAdjust = { adjustments.append($0) }
        #expect(handle.accessibilityPerformPress())
        #expect(handle.accessibilityPerformIncrement())
        #expect(handle.accessibilityPerformDecrement())
        #expect(presses == 1 && adjustments == [1, -1])
        handle.isEnabled = false
        #expect(!handle.acceptsFirstResponder)
        #expect(!handle.accessibilityPerformPress())
        #expect(!handle.accessibilityPerformIncrement())
        #expect(!handle.accessibilityPerformDecrement())
        #expect(presses == 1 && adjustments == [1, -1])
    }

    @Test func keyboardAlternativesUseTheSameWidthEdits() throws {
        let handle = HorizontalDragHandleView()
        var presses = 0, adjustments: [Int] = []
        handle.onPress = { presses += 1 }
        handle.onAdjust = { adjustments.append($0) }
        for (code, characters) in [(UInt16(123), "\u{F702}"), (124, "\u{F703}"), (49, " "), (36, "\r")] {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                     timestamp: 1, windowNumber: 0, context: nil,
                                                     characters: characters, charactersIgnoringModifiers: characters,
                                                     isARepeat: false, keyCode: code))
            handle.keyDown(with: event)
        }
        #expect(adjustments == [-1, 1] && presses == 2)
        handle.separator = true
        #expect(!handle.accessibilityPerformPress(), "A splitter offers width adjustments rather than a no-op press")
        #expect(handle.accessibilityPerformIncrement())
        #expect(adjustments == [-1, 1, 1] && presses == 2)
    }

    /// Disk Map's list lies after its divider: the right arrow moves the
    /// divider right, so the list gets narrower, as when it's dragged.
    @Test func theArrowsMoveTheDividerTheWayTheyPoint() throws {
        let split = ListSplitController(chart: AnyView(Color.clear), list: AnyView(Color.clear))
        split.view.frame = NSRect(x: 0, y: 0, width: 1_400, height: 500)
        split.saved = 500
        split.view.layoutSubtreeIfNeeded()
        for (code, narrower) in [(UInt16(124), true), (123, false)] {
            let before = split.handle.frame.minX
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1,
                                                     windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                                     isARepeat: false, keyCode: code))
            split.handle.keyDown(with: event)
            #expect(narrower ? split.handle.frame.minX > before : split.handle.frame.minX < before)
        }
    }
}
