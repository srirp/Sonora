import Foundation
import Observation

/// Liked songs. IDs are Track.id values: for Drive songs that ID is derived from the Drive file ID,
/// so one set covers songs on the device and in Drive.
@Observable
final class FavoritesStore {
    static let shared = FavoritesStore()

    private static let key = "sonora_favorite_ids"

    private(set) var ids: Set<UUID> = []

    private init() {
        let stored = UserDefaults.standard.stringArray(forKey: Self.key) ?? []
        ids = Set(stored.compactMap(UUID.init))
    }

    func contains(_ id: UUID) -> Bool {
        ids.contains(id)
    }

    func toggle(_ id: UUID) {
        if ids.contains(id) {
            ids.remove(id)
        } else {
            ids.insert(id)
        }
        UserDefaults.standard.set(ids.map(\.uuidString), forKey: Self.key)
    }
}
