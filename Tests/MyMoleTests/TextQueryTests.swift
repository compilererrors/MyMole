import MyMoleDesign
import StorageKit
import Testing

@testable import MyMole

@Suite struct TextQueryTests {
    @Test func onlyMatchingRowsWithConditionsBuildFileFacts() {
        var calls = 0
        func facts() -> SearchQuery.Facts {
            calls += 1
            return SearchQuery.facts(path: "/synthetic/data/item.pkg", size: 2_000_000, modified: nil, isFolder: false)
        }
        let fields = ["item.pkg", "/synthetic/data"]
        // Keep the autoclosure outside the assertion macro's argument capture.
        func matches(_ text: String) -> Bool {
            TextQuery(text).matches(texts: fields, facts: facts())
        }
        #expect(matches("data item -old"))
        #expect(!matches("other size:>1MB"))
        #expect(!matches("size:invalid"))
        #expect(calls == 0)
        #expect(matches("item size:>1MB"))
        #expect(!matches("size:>5MB"))
        #expect(calls == 2)
    }

    @Test func wordsCanMatchDifferentFieldsWithoutDependingOnOrderOrCase() {
        let query = TextQuery("  CACHE   canvas  ")
        #expect(query.matches("Canvas", "/synthetic/Library/Caches"))
        #expect(!query.matches("Canvas", "/synthetic/Documents"))
        #expect(TextQuery("  ").matches("Anything"))
        #expect(TextQuery("räv").matches("RÄVEN"))
        #expect(!TextQuery("canvas").matches())
    }
}
