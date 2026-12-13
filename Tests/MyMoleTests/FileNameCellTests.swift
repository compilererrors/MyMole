import MyMoleDesign
import AppKit
import Testing

@testable import MyMole

@MainActor @Suite struct FileNameCellTests {
    @Test func cachedTextAdaptsToWidthsSubtitlesAndReusedNames() throws {
        let cell = FileNameCell(identifier: .init("synthetic-layout"))
        var row = FileRow(id: "/synthetic/item", name: "aVeryLongUnbrokenSyntheticComponent followed by readable parts.data", size: 1_024)
        cell.configure(row, marked: nil) {}
        let label = try #require(cell.subviews.compactMap { $0 as? NSTextField }.first)
        for width: CGFloat in [130, 600, 130, 600] {
            cell.setFrameSize(NSSize(width: width, height: 40))
            cell.layoutSubtreeIfNeeded()
            #expect(label.maximumNumberOfLines == (width < 200 ? 1 : 2))
            #expect(cell.bounds.contains(label.frame))
        }
        row.subtitle = "Synthetic subtitle"
        cell.configure(row, marked: nil) {}
        cell.layoutSubtreeIfNeeded()
        #expect(label.maximumNumberOfLines == 1 && label.stringValue == row.name)
        row.name = "Different synthetic name"
        row.subtitle = nil
        cell.configure(row, marked: nil) {}
        cell.layoutSubtreeIfNeeded()
        #expect(label.stringValue == Breakable.text(row.name))
        #expect(label.maximumNumberOfLines == 2)
    }

    @Test func sizeMovesIntoTheSubtitleOnlyWhenNeededAndTracksReuse() throws {
        let cell = FileNameCell(identifier: .init("synthetic-size"))
        var fields: [NSTextField] { cell.subviews.compactMap { $0 as? NSTextField } }
        var images: [NSImageView] { cell.subviews.compactMap { $0 as? NSImageView } }
        #expect(fields.count == 1 && images.count == 1)
        var row = FileRow(id: "one", name: "One", size: 2_000_000, badge: "Saved")
        cell.configure(row, marked: nil) {}
        #expect(fields.count == 2 && images.count == 1)
        let badge = try #require(fields.first { $0.stringValue == "Saved" })
        let size = FileCellResources.byteCount.string(fromByteCount: 2_000_000)
        #expect(!fields.contains { $0.stringValue == size })
        cell.sizeInSubtitle = true
        #expect(fields.count == 3)
        let subtitle = try #require(fields.first { $0.stringValue == size })
        row.size = 4_000_000
        row.locked = true
        row.badge = nil
        cell.configure(row, marked: nil) {}
        #expect(images.count == 2 && images.last?.isHidden == false)
        #expect(badge.isHidden && subtitle.stringValue == FileCellResources.byteCount.string(fromByteCount: 4_000_000))
        cell.sizeInSubtitle = false
        #expect(subtitle.isHidden && subtitle.stringValue.isEmpty)
        row.locked = false
        row.badge = "Saved"
        cell.configure(row, marked: nil) {}
        #expect(fields.count == 3 && images.count == 2 && images.last?.isHidden == true)
        #expect(!badge.isHidden && badge.stringValue == "Saved")
    }

    @Test func finishingAReadOnlyPreviewRevealsTheCurrentChoice() throws {
        let cell = FileNameCell(identifier: .init("synthetic-preview"))
        cell.frame = NSRect(x: 0, y: 0, width: 400, height: 44)
        var row = FileRow(id: "/synthetic/example.dat", name: "Example.dat", size: 1_024)
        row.canChoose = false
        cell.configure(row, marked: nil) {}
        #expect(!cell.subviews.contains { $0 is NSButton })
        cell.setMarked(false)
        let check = try #require(cell.subviews.compactMap { $0 as? NSButton }.first)
        #expect(!check.isEnabled)
        cell.setMarked(nil)
        #expect(check.isHidden && !check.isEnabled)
        row.canChoose = true
        cell.configure(row, marked: nil) {}
        cell.setMarked(true)
        cell.layoutSubtreeIfNeeded()
        #expect(!check.isHidden && check.isEnabled && check.state == .on)
        #expect(check.frame.width == 18 && cell.bounds.contains(check.frame))
        cell.setMarked(false)
        #expect(!check.isHidden && check.state == .off)
    }

    @Test func firstChoiceRespectsAnAlreadyDisabledTableAndReusesOneControl() throws {
        let cell = FileNameCell(identifier: .init("synthetic-choice"))
        var toggles = 0
        cell.configure(FileRow(id: "example", name: "Example", size: 12), marked: nil) { toggles += 1 }
        cell.setChoosingEnabled(false)
        cell.setMarked(true)
        let button = try #require(cell.subviews.compactMap { $0 as? NSButton }.first)
        #expect(button.state == .on && !button.isEnabled)
        button.performClick(nil)
        #expect(toggles == 0)
        cell.setChoosingEnabled(true)
        cell.setMarked(nil)
        #expect(button.isHidden && !button.isEnabled && button.hoverHelp == nil)
        cell.setMarked(false)
        #expect(cell.subviews.compactMap { $0 as? NSButton }.count == 1)
        #expect(button.isEnabled && !button.isHidden && button.state == .off)
        #expect(button.accessibilityLabel()?.contains("Example") == true)
    }

    @Test func returningToReadOnlyHidesTheChoiceAndRemovesItsLayoutSpace() throws {
        let cell = FileNameCell(identifier: .init("synthetic-read-only"))
        cell.frame = NSRect(x: 0, y: 0, width: 400, height: 44)
        cell.configure(FileRow(id: "/synthetic/example.dat", name: "Example.dat", size: 1_024), marked: true) {}
        cell.layoutSubtreeIfNeeded()
        let check = try #require(cell.subviews.compactMap { $0 as? NSButton }.first)
        let icon = try #require(cell.subviews.compactMap { $0 as? NSImageView }.first)
        let chosenInset = icon.frame.minX
        cell.setMarked(nil)
        cell.layoutSubtreeIfNeeded()
        #expect(check.isHidden && check.state == .off)
        #expect(icon.frame.minX < chosenInset)
    }
}
