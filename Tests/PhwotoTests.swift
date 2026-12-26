import XCTest

final class PhwotoTests: XCTestCase {
    private var url: URL!
    private var store: PhotoStore!

    override func setUp() {
        url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = PhotoStore(url: url, create: true)
    }

    private func record(_ id: String, _ keywords: String = "", day: Double = 1, screenshot: Bool = false, cell: String? = nil) -> PhotoRecord {
        PhotoRecord(id: id, created: Date(timeIntervalSince1970: day * 86400), keywords: keywords, isScreenshot: screenshot, cell: cell)
    }

    private func ids(_ search: String) -> Set<String> {
        Set(store.matches(PhotoFilter(search: search), limit: 100).map(\.id))
    }

    func testSearchesLabelsAlbumsDatesAndPlaces() {
        store.replaceLibrary(with: [record("a", "Holiday 2023 June", cell: "1,1"), record("b", "2024 May")])
        store.setLabels([("a", ["dog", "beach"]), ("b", ["cat"])])
        store.setPlace("Paris France", cell: "1,1")
        XCTAssertEqual(ids("dogs"), ["a"])
        XCTAssertEqual(ids("photos of my dog at the beach"), ["a"])
        XCTAssertEqual(ids("dog cat"), [])
        XCTAssertEqual(ids("paris 2023"), ["a"])
        XCTAssertEqual(ids("holiday"), ["a"])
        XCTAssertEqual(ids("  "), ["a", "b"])
        XCTAssertEqual(ids("\"cat* OR ("), [], "syntax characters must be harmless")
        XCTAssertEqual(ids("\"cat*"), ["b"])
    }

    private func suggest(_ typed: String) -> [String] {
        store.suggestions(for: typed, from: store.searchTerms()).map(\.search)
    }

    func testSuggestionsCompleteWhatIsTyped() {
        store.replaceLibrary(with: [record("a", "Summer Holiday 1970 January", cell: "1,1"), record("b", "Hobbies 1970 January")],
                             albums: ["Summer Holiday", "Hobbies", "Empty"])
        store.setLabels([("a", ["dog", "hot dog"]), ("b", ["cat"])])
        store.setPlace("Montréal, Canada", cell: "1,1")
        XCTAssertEqual(suggest("ho"), ["Hobbies", "hot dog", "Summer Holiday"], "matches at the start come first")
        XCTAssertEqual(suggest("dog ho"), ["dog hot dog", "dog Summer Holiday"], "only combinations that find something")
        XCTAssertEqual(suggest("summer h"), ["Summer Holiday", "summer hot dog"])
        XCTAssertEqual(suggest("MONTRE"), ["Montréal"])
        XCTAssertEqual(suggest("197"), ["1970"])
        XCTAssertEqual(suggest("emp"), [])
        XCTAssertEqual(suggest(" "), [])
        XCTAssertEqual(store.suggestions(for: "dog", from: store.searchTerms()).first?.count, 1)

        store.replaceLibrary(with: [record("a")], albums: [])
        XCTAssertEqual(store.albumNames(), [])
    }

    func testLibraryUpdateKeepsLabelsAndRemovesDeletedPhotos() {
        store.replaceLibrary(with: [record("a"), record("b")])
        store.setLabels([("a", ["dog"]), ("b", ["dog"])])
        store.replaceLibrary(with: [record("a", "Pets"), record("c")])
        XCTAssertEqual(ids("dog"), ["a"])
        XCTAssertEqual(ids("pets"), ["a"])
        XCTAssertEqual(ids(""), ["a", "c"])
        XCTAssertEqual(store.unlabelled(limit: 9), ["c"])
    }

    func testCycleShowsEveryPhotoOnceBeforeRepeating() {
        // Every photo shares a date, which must not cause any to be skipped.
        store.replaceLibrary(with: (0..<50).map { record("p\($0)") })
        for order in [PhotoOrder.shuffle, .newest, .oldest] {
            var seen: [String] = [], cursor: PhotoItem?
            for _ in 0..<10 {
                let page = store.next(after: cursor, filter: PhotoFilter(order: order), limit: 7)
                seen += page.map(\.id)
                cursor = page.last
            }
            XCTAssertEqual(Set(seen.prefix(50)).count, 50)
            XCTAssertEqual(Array(seen[50..<70]), Array(seen[0..<20]))
        }
    }

    func testOrderAndScreenshots() {
        store.replaceLibrary(with: [record("old", day: 1), record("new", day: 3), record("shot", day: 2, screenshot: true)])
        XCTAssertEqual(store.matches(PhotoFilter(order: .newest), limit: 9).map(\.id), ["new", "shot", "old"])
        XCTAssertEqual(store.matches(PhotoFilter(order: .oldest, includeScreenshots: false), limit: 9).map(\.id), ["old", "new"])
    }

    func testRotationResumesAndSkips() {
        store.replaceLibrary(with: (0..<20).map { record("p\($0)", day: Double($0 + 1)) })
        let next = { (cursor: PhotoItem?, limit: Int) in self.store.next(after: cursor, filter: PhotoFilter(order: .oldest), limit: limit) }
        let start = Date(timeIntervalSince1970: 1_000_000)
        func plan(_ rotation: Rotation, _ offset: Double) -> Rotation {
            rotation.planned(from: start + offset, every: 60, count: 4, next: next)
        }
        func ids(_ rotation: Rotation) -> [String] { rotation.slots.map(\.photo.id) }

        let first = plan(Rotation(), 0)
        XCTAssertEqual(ids(first), ["p0", "p1", "p2", "p3"])
        // Reloading part way through keeps the photo on screen and its schedule.
        let reloaded = plan(first, 90)
        XCTAssertEqual(ids(reloaded), ["p1", "p2", "p3", "p4"])
        XCTAssertEqual(reloaded.slots.map(\.date), [60, 120, 180, 240].map { start + $0 })
        // After the timeline runs out, carry on with the next one.
        XCTAssertEqual(ids(plan(first, 240)), ["p4", "p5", "p6", "p7"])
        // Next Photo changes it immediately.
        var skipping = first
        skipping.skipRequested = true
        let skipped = plan(skipping, 90)
        XCTAssertEqual(ids(skipped), ["p2", "p3", "p4", "p5"])
        XCTAssertEqual(skipped.slots[0].date, start + 90)
        XCTAssertFalse(skipped.skipRequested)
    }

    func testReopeningKeepsLabels() {
        store.replaceLibrary(with: [record("a")])
        store.setLabels([("a", ["dog"])])
        store = PhotoStore(url: url, create: true)
        XCTAssertEqual(ids("dog"), ["a"])
    }

    func testPhotoLinkRoundTrip() {
        let id = "ABC-1/L0/001"
        XCTAssertEqual(PhotoLink.url(id).flatMap(PhotoLink.id), id)
    }
}
