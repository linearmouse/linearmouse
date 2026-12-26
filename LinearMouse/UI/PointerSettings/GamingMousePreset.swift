// MIT License
// Copyright (c) 2021-2026 LinearMouse

import Foundation
import HIDPP

/// A preset is a local draft. Loading one must not apply settings to a mouse.
struct GamingMousePreset: Codable, Equatable, Identifiable {
    let id: UUID
    var name: String
    var dpi: Int
    var rate: Int
    var favorites: [Int]

    init(name: String = "", dpi: Int, rate: Int, favorites: [Int], id: UUID = UUID()) {
        self.id = id
        self.name = name
        self.dpi = dpi
        self.rate = rate
        self.favorites = favorites
    }

    init(snapshot: GamingMouse.State, favorites: [Int]? = nil) {
        self.init(
            dpi: snapshot.dpi,
            rate: snapshot.rate,
            favorites: favorites ?? Self.quickLevels(snapshot.profile?.levels ?? [snapshot.dpi])
        )
    }

    static func quickLevels(_ stages: [Int]) -> [Int] {
        var seen = Set<Int>()
        return stages.filter { seen.insert($0).inserted }
    }

    enum Incompatibility {
        case rate, dpi

        var reason: String {
            switch self {
            case .rate:
                return gamingText("Unsupported polling rate")
            case .dpi:
                return gamingText("Unsupported DPI")
            }
        }
    }

    func incompatibility(supportedDPI: [Int], supportedRates: [Int]) -> Incompatibility? {
        guard supportedRates.contains(rate) else {
            return .rate
        }
        guard supportedDPI.contains(dpi), favorites.allSatisfy(supportedDPI.contains) else {
            return .dpi
        }
        return nil
    }

    func incompatibility(with snapshot: GamingMouse.State) -> Incompatibility? {
        incompatibility(supportedDPI: snapshot.supportedDPI, supportedRates: snapshot.supportedRates)
    }

    func isCompatible(with snapshot: GamingMouse.State) -> Bool {
        incompatibility(with: snapshot) == nil
    }

    mutating func toggleFavorite() {
        if let index = favorites.firstIndex(of: dpi) {
            favorites.remove(at: index)
        } else if favorites.count < 5 {
            favorites.append(dpi)
            favorites.sort()
        }
    }
}

struct GamingMousePresets {
    private static let key = "gamingMousePresets.v1"
    private let defaults: UserDefaults
    private(set) var items: [GamingMousePreset]
    private(set) var isReadable: Bool

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        items = []
        isReadable = true
        guard let raw = defaults.object(forKey: Self.key) else {
            return
        }
        guard let data = raw as? Data,
              let values = try? JSONDecoder().decode([GamingMousePreset].self, from: data),
              Set(values.map(\.id)).count == values.count,
              values.allSatisfy(Self.valid) else {
            isReadable = false
            return
        }
        items = values
    }

    private static func valid(_ draft: GamingMousePreset) -> Bool {
        !draft.name.isEmpty && draft.name.count <= 40 &&
            [125, 250, 500, 1000].contains(draft.rate) &&
            draft.favorites.count <= 5 && Set(draft.favorites).count == draft.favorites.count &&
            (draft.favorites + [draft.dpi]).allSatisfy { (200 ... 12_000).contains($0) && $0.isMultiple(of: 50) }
    }

    func canSave(_ draft: GamingMousePreset) -> Bool {
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return isReadable && !name.isEmpty && Self.valid(draft) && !items.contains {
            $0.id != draft.id && $0.name.caseInsensitiveCompare(name) == .orderedSame
        }
    }

    @discardableResult
    mutating func save(_ draft: GamingMousePreset) -> Bool {
        guard canSave(draft) else {
            return false
        }
        var item = draft
        item.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        var copy = items
        if let index = copy.firstIndex(where: { $0.id == draft.id }) {
            copy[index] = item
        } else {
            copy.append(item)
        }
        return persist(copy)
    }

    @discardableResult
    mutating func remove(id: UUID) -> Bool {
        guard isReadable, items.contains(where: { $0.id == id }) else {
            return false
        }
        return persist(items.filter { $0.id != id })
    }

    /// Never silently attach a stale draft to a preset changed by another writer.
    /// Keep unrelated edits associated with the original ID.
    mutating func reload(keeping draft: GamingMousePreset) -> GamingMousePreset {
        let current = Self(defaults: defaults)
        guard current.isReadable else {
            isReadable = false
            return draft
        }
        let previous = items.first { $0.id == draft.id }
        let latest = current.items.first { $0.id == draft.id }
        self = current
        guard previous != latest else {
            return draft
        }
        return GamingMousePreset(name: draft.name, dpi: draft.dpi, rate: draft.rate, favorites: draft.favorites)
    }

    private mutating func persist(_ values: [GamingMousePreset]) -> Bool {
        // Another window or process may have changed the store since this sheet opened.
        let current = Self(defaults: defaults)
        guard current.isReadable, current.items == items else {
            isReadable = false
            return false
        }
        guard let data = try? JSONEncoder().encode(values) else {
            return false
        }
        defaults.set(data, forKey: Self.key)
        items = values
        return true
    }
}
