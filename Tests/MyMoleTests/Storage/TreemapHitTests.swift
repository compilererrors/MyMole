import Foundation
import Testing

@testable import MyMole
import StorageKit
@testable import StorageCore

@MainActor @Suite struct TreemapHitTests {
    @Test func resizedBlocksKeepTheirTargetsIncludingNestedBlocks() {
        let map = Map()
        let size = CGSize(width: 300, height: 50)
        let key = SunburstChart.LayoutKey(map.model)
        #expect(map.drawing.segment(at: CGPoint(x: 30, y: 20), in: size, for: key) == .folder(map.nested))
        #expect(map.drawing.segment(at: CGPoint(x: 120, y: 20), in: size, for: key) == .folder(map.branch))
        #expect(map.drawing.segment(at: CGPoint(x: 210, y: 20), in: size, for: key) == .folder(map.sibling))
        #expect(map.drawing.segment(at: CGPoint(x: 285, y: 20), in: size, for: key) == nil)
        #expect(map.drawing.segment(at: CGPoint(x: 310, y: 20), in: size, for: key) == nil)
        #expect(map.drawing.segment(at: .zero, in: CGSize(width: 300, height: 0), for: key) == nil)
    }

    @Test func previousDrawingCannotOpenAFolderAfterNavigation() {
        let map = Map()
        let point = CGPoint(x: 20, y: 40)
        let size = map.drawing.size
        #expect(map.drawing.segment(at: point, in: size, for: SunburstChart.LayoutKey(map.model)) == .folder(map.nested))

        map.model.open(map.branch)
        #expect(map.drawing.segment(at: point, in: size, for: SunburstChart.LayoutKey(map.model)) == nil)

        map.model.back()
        #expect(map.model.current === map.root)
        #expect(map.drawing.segment(at: point, in: size, for: SunburstChart.LayoutKey(map.model)) == nil)
    }

    private struct Map {
        let model: StorageModel
        let root: Folder
        let branch: Folder
        let nested: Folder
        let sibling: Folder
        let drawing: TreemapChart.Drawing

        @MainActor init() {
            root = Folder(name: "Map", parent: nil, rootPath: "/synthetic/map")
            branch = Folder(name: "Branch", parent: root)
            nested = Folder(name: "Nested", parent: branch)
            sibling = Folder(name: "Sibling", parent: root)
            branch.subfolders = [nested]
            root.subfolders = [branch, sibling]
            root.finish()
            model = StorageModel()
            model.present(root, rootPath: root.path, index: ScanIndex(root), large: [], opened: ("fixture", .distantPast))
            drawing = TreemapChart.Drawing(key: SunburstChart.LayoutKey(model), size: CGSize(width: 200, height: 100), cells: [
                .init(rect: CGRect(x: 0, y: 0, width: 100, height: 100), segment: .folder(branch), level: 1, branch: 0),
                .init(rect: CGRect(x: 10, y: 30, width: 40, height: 50), segment: .folder(nested), level: 2, branch: 0),
                .init(rect: CGRect(x: 100, y: 0, width: 70, height: 100), segment: .folder(sibling), level: 1, branch: 1),
                .init(rect: CGRect(x: 170, y: 0, width: 30, height: 100), segment: .folder(root), level: 1, branch: 2, rest: 3),
            ])
        }
    }
}
