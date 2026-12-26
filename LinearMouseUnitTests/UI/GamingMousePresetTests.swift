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

    func testQuickLevelsKeepFirstOccurrenceWithoutChangingHardwareStages() {
        let stages = [800, 400, 800, 1600, 400]
        let favorites = GamingMousePreset.quickLevels(stages)
        XCTAssertEqual(favorites, [800, 400, 1600])
        var store = GamingMousePresets(defaults: defaults)
        XCTAssertTrue(store.save(.init(name: "Work", dpi: 800, rate: 500, favorites: favorites)))
    }

    func testRejectsUnsupportedRatesDPIAndFavoritesBeforeSelection() {
        let preset = GamingMousePreset(name: "Work", dpi: 1600, rate: 500, favorites: [800])
        XCTAssertEqual(preset.incompatibility(supportedDPI: [800, 1600], supportedRates: [125]), .rate)
        XCTAssertEqual(preset.incompatibility(supportedDPI: [800], supportedRates: [500]), .dpi)
        XCTAssertEqual(preset.incompatibility(supportedDPI: [1600], supportedRates: [500]), .dpi)
        XCTAssertNil(preset.incompatibility(supportedDPI: [800, 1600], supportedRates: [500]))
    }

    func testCorruptStorageIsNotOverwritten() {
        let data = Data([0, 1, 2])
        defaults.set(data, forKey: "gamingMousePresets.v1")
        var store = GamingMousePresets(defaults: defaults)
        XCTAssertFalse(store.isReadable)
        XCTAssertFalse(store.save(.init(name: "Work", dpi: 1600, rate: 500, favorites: [])))
        XCTAssertEqual(defaults.data(forKey: "gamingMousePresets.v1"), data)
    }

    func testWrongTypeIsNotOverwritten() {
        let key = "gamingMousePresets.v1"
        defaults.set("unknown format", forKey: key)
        var store = GamingMousePresets(defaults: defaults)
        XCTAssertFalse(store.isReadable)
        XCTAssertFalse(store.save(.init(name: "Work", dpi: 1600, rate: 500, favorites: [])))
        XCTAssertEqual(defaults.string(forKey: key), "unknown format")
    }

    func testReloadPreservesDraftAndProtectsAConflictingEdit() {
        var writer = GamingMousePresets(defaults: defaults)
        var preset = GamingMousePreset(name: "Work", dpi: 800, rate: 500, favorites: [800])
        XCTAssertTrue(writer.save(preset))
        var editor = GamingMousePresets(defaults: defaults)
        var draft = preset
        draft.dpi = 1600
        preset.rate = 250
        XCTAssertTrue(writer.save(preset))
        XCTAssertFalse(editor.save(draft))
        var copy = editor.reload(keeping: draft)
        XCTAssertTrue(editor.isReadable)
        XCTAssertNotEqual(copy.id, draft.id)
        XCTAssertEqual(copy.dpi, draft.dpi)
        XCTAssertEqual(copy.favorites, draft.favorites)
        XCTAssertFalse(editor.canSave(copy))
        copy.name = "Work copy"
        XCTAssertTrue(editor.save(copy))
        XCTAssertEqual(GamingMousePresets(defaults: defaults).items, [preset, copy])
    }

    func testReloadAfterUnrelatedChangeOrCorruptionKeepsDraftID() {
        var editor = GamingMousePresets(defaults: defaults)
        let draft = GamingMousePreset(name: "Work", dpi: 800, rate: 500, favorites: [])
        var writer = GamingMousePresets(defaults: defaults)
        XCTAssertTrue(writer.save(.init(name: "Other", dpi: 1200, rate: 125, favorites: [])))
        XCTAssertFalse(editor.save(draft))
        XCTAssertEqual(editor.reload(keeping: draft), draft)
        XCTAssertTrue(editor.save(draft))
        defaults.set("corrupt", forKey: "gamingMousePresets.v1")
        XCTAssertEqual(editor.reload(keeping: draft), draft)
        XCTAssertFalse(editor.isReadable)
        XCTAssertFalse(editor.remove(id: draft.id))
    }

    func testPresetChangedAfterOpeningIsNotOverwritten() {
        var first = GamingMousePresets(defaults: defaults)
        var second = GamingMousePresets(defaults: defaults)
        let preset = GamingMousePreset(name: "Work", dpi: 800, rate: 500, favorites: [])
        XCTAssertTrue(first.save(preset))
        XCTAssertFalse(second.save(.init(name: "Other", dpi: 1600, rate: 125, favorites: [])))
        XCTAssertFalse(second.isReadable)
        XCTAssertEqual(GamingMousePresets(defaults: defaults).items, [preset])

        let key = "gamingMousePresets.v1"
        defaults.set("changed", forKey: key)
        XCTAssertFalse(first.remove(id: preset.id))
        XCTAssertFalse(first.isReadable)
        XCTAssertEqual(defaults.string(forKey: key), "changed")
    }
}
