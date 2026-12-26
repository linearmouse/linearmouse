// MIT License
// Copyright (c) 2021-2026 LinearMouse

@testable import LinearMouse
import XCTest

final class GamingMousePresetTests: XCTestCase {
    private let suite = "LinearMouseGamingMousePresetTests." + UUID().uuidString
    private lazy var defaults = UserDefaults(suiteName: suite)!

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testFavoritesStaySortedAndLimitedToFive() {
        var value = GamingMousePreset(dpi: 1600, rate: 500, favorites: [400, 800, 3200, 6400])
        value.toggleFavorite()
        XCTAssertEqual(value.favorites, [400, 800, 1600, 3200, 6400])
        value.dpi = 1200
        value.toggleFavorite()
        XCTAssertEqual(value.favorites.count, 5)
        value.dpi = 800
        value.toggleFavorite()
        XCTAssertEqual(value.favorites, [400, 1600, 3200, 6400])
    }

    func testRoundTripRenameAndDeleteWithoutChangingOtherDefaults() {
        defaults.set("keep", forKey: "unrelated")
        var store = GamingMousePresets(defaults: defaults)
        var value = GamingMousePreset(name: "Work", dpi: 1750, rate: 500, favorites: [400, 1750])
        XCTAssertTrue(store.save(value))
        XCTAssertEqual(GamingMousePresets(defaults: defaults).items, [value])
        value.name = "Дизайн"
        value.rate = 250
        XCTAssertTrue(store.save(value))
        XCTAssertEqual(GamingMousePresets(defaults: defaults).items, [value])
        XCTAssertTrue(store.remove(id: value.id))
        XCTAssertTrue(GamingMousePresets(defaults: defaults).items.isEmpty)
        XCTAssertEqual(defaults.string(forKey: "unrelated"), "keep")
    }

    func testRejectInvalidAndDuplicateItems() {
        var store = GamingMousePresets(defaults: defaults)
        let value = GamingMousePreset(name: "Work", dpi: 800, rate: 125, favorites: [800])
        XCTAssertTrue(store.save(value))
        XCTAssertFalse(store.save(.init(name: " work ", dpi: 800, rate: 500, favorites: [])))
        XCTAssertFalse(store.save(.init(name: " ", dpi: 800, rate: 500, favorites: [])))
        XCTAssertFalse(store.save(.init(name: "Other", dpi: 801, rate: 500, favorites: [])))
        XCTAssertFalse(store.save(.init(name: "Other", dpi: 800, rate: 5000, favorites: [])))
        XCTAssertFalse(store.save(.init(name: "Other", dpi: 800, rate: 500, favorites: [800, 800])))
        XCTAssertEqual(store.items, [value])
    }

    func testCorruptStorageIsNotOverwritten() {
        let data = Data([0, 1, 2])
        defaults.set(data, forKey: "gamingMousePresets.v1")
        var store = GamingMousePresets(defaults: defaults)
        XCTAssertFalse(store.isReadable)
        XCTAssertFalse(store.save(.init(name: "Work", dpi: 1600, rate: 500, favorites: [])))
        XCTAssertEqual(defaults.data(forKey: "gamingMousePresets.v1"), data)
    }
}
