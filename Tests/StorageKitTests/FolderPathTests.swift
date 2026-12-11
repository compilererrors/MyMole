import Testing

@testable import StorageCore

/// A folder's path is put together from its ancestors' names.
@Suite struct FolderPathTests {
    @Test func underARootWithItsPath() {
        let root = Folder(name: "home", parent: nil, rootPath: "/synthetic/home")
        let a = Folder(name: "a", parent: root)
        let b = Folder(name: "b c", parent: a)
        #expect(root.path == "/synthetic/home" && a.path == "/synthetic/home/a" && b.path == "/synthetic/home/a/b c")
    }

    @Test func underARootWithoutAPath() {
        let root = Folder(name: "loose", parent: nil)
        let a = Folder(name: "a", parent: root)
        let b = Folder(name: "b", parent: a)
        #expect(root.path == "loose" && a.path == "loose/a" && b.path == "loose/a/b")
    }

    @Test func underTheTopOfTheDisk() {
        let root = Folder(name: "", parent: nil, rootPath: "/")
        let users = Folder(name: "Users", parent: root)
        let home = Folder(name: "synthetic", parent: users)
        #expect(root.path == "/" && users.path == "/Users" && home.path == "/Users/synthetic")
        let named = Folder(name: "/", parent: nil)
        let x = Folder(name: "x", parent: named)
        #expect(x.path == "/x")
    }

    /// A copy's root keeps the path of the map it was made of, and the
    /// folders under it take theirs from it.
    @Test func underARootMadeFromAnotherMap() throws {
        let root = Folder(name: "home", parent: nil, rootPath: "/synthetic/home")
        let a = Folder(name: "a", parent: root)
        root.subfolders = [a]
        a.subfolders = [Folder(name: "b", parent: a)]
        root.finish()
        let copy = try #require(root.replacingSubtrees([]))
        #expect(copy.find(path: "/synthetic/home/a/b")?.path == "/synthetic/home/a/b")
    }
}
