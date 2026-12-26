import Foundation

/// Which photo shows when. Saved per widget configuration so that a reload carries on
/// from the photo on screen instead of starting again.
struct Rotation: Codable, Equatable {
    struct Slot: Codable, Equatable {
        var date: Date
        var photo: PhotoItem
    }

    var slots: [Slot] = []
    var skipRequested = false

    func current(at now: Date) -> Slot? {
        slots.last { $0.date <= now } ?? slots.first
    }

    /// Plans `count` slots starting now. `next` returns the photos following a given one.
    func planned(from now: Date, every interval: TimeInterval, count: Int,
                 next: (PhotoItem?, Int) -> [PhotoItem]) -> Rotation {
        let current = current(at: now)
        var slots: [Slot] = []
        var start = now
        if let current, !skipRequested, current.date <= now, now < current.date.addingTimeInterval(interval) {
            slots.append(current)
            start = current.date.addingTimeInterval(interval)
        }
        for (offset, photo) in next(current?.photo, count - slots.count).enumerated() {
            slots.append(Slot(date: start.addingTimeInterval(interval * Double(offset)), photo: photo))
        }
        return Rotation(slots: slots)
    }

    // MARK: Persistence

    private static var defaults: UserDefaults? { UserDefaults(suiteName: PhotoStore.appGroup) }

    static func load(_ key: String) -> Rotation {
        defaults?.data(forKey: "rotation." + key).flatMap { try? JSONDecoder().decode(Rotation.self, from: $0) } ?? Rotation()
    }

    func save(_ key: String) {
        Self.defaults?.set(try? JSONEncoder().encode(self), forKey: "rotation." + key)
    }
}
