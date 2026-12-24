import Foundation
import SwiftUI

struct SavedRecord: Codable, Identifiable, Hashable {
    var id: String { fullPath }
    let fullPath: String
    let name: String
    let isDir: Bool
    var isLink: Bool = false
    let size: Int64
    let date: String
    let stamp: String
    var openedAt: Date

    var folder: String {
        let parent = (fullPath as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    init(fullPath: String, name: String, isDir: Bool, isLink: Bool = false, size: Int64, date: String, stamp: String, openedAt: Date) {
        self.fullPath = fullPath
        self.name = name
        self.isDir = isDir
        self.isLink = isLink
        self.size = size
        self.date = date
        self.stamp = stamp
        self.openedAt = openedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fullPath = try c.decode(String.self, forKey: .fullPath)
        name = try c.decode(String.self, forKey: .name)
        isDir = try c.decode(Bool.self, forKey: .isDir)
        isLink = (try? c.decode(Bool.self, forKey: .isLink)) ?? false
        size = try c.decode(Int64.self, forKey: .size)
        date = try c.decode(String.self, forKey: .date)
        stamp = try c.decode(String.self, forKey: .stamp)
        openedAt = try c.decode(Date.self, forKey: .openedAt)
    }

    func toItem() -> Item {
        Item(name: name, isDir: isDir, isLink: isLink, size: size, date: date, stamp: stamp)
    }
}

/// Persistent local-only store for pins, stars, recents, and last-read pages.
final class Store: ObservableObject {
    @Published var pins: [SavedRecord] = []
    @Published var stars: [SavedRecord] = []
    @Published var recents: [SavedRecord] = []
    private var lastPages: [String: Int] = [:]

    private let pinsKey = "rf_pins_v1"
    private let starsKey = "rf_stars_v1"
    private let recentsKey = "rf_recents_v1"
    private let pagesKey = "rf_lastpages_v1"
    private let maxRecents = 20

    init() {
        pins = load([SavedRecord].self, key: pinsKey) ?? []
        stars = load([SavedRecord].self, key: starsKey) ?? []
        recents = load([SavedRecord].self, key: recentsKey) ?? []
        lastPages = load([String: Int].self, key: pagesKey) ?? [:]
    }

    private func load<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func save<T: Encodable>(_ value: T, key: String) {
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    // MARK: - Pins

    func isPinned(_ fullPath: String) -> Bool {
        pins.contains { $0.fullPath == fullPath }
    }

    func togglePin(_ item: Item, in folder: String) {
        let full = join(folder, item.name)
        Theme.haptic(.light)
        if let idx = pins.firstIndex(where: { $0.fullPath == full }) {
            pins.remove(at: idx)
        } else {
            let rec = SavedRecord(fullPath: full, name: item.name, isDir: item.isDir, size: item.size, date: item.date, stamp: item.stamp, openedAt: Date())
            pins.append(rec)
        }
        save(pins, key: pinsKey)
    }

    func removePin(_ fullPath: String) {
        pins.removeAll { $0.fullPath == fullPath }
        save(pins, key: pinsKey)
    }

    // MARK: - Stars

    func isStarred(_ fullPath: String) -> Bool {
        stars.contains { $0.fullPath == fullPath }
    }

    func toggleStar(_ item: Item, in folder: String) {
        let full = join(folder, item.name)
        Theme.haptic(.light)
        if let idx = stars.firstIndex(where: { $0.fullPath == full }) {
            stars.remove(at: idx)
        } else {
            let rec = SavedRecord(fullPath: full, name: item.name, isDir: item.isDir, size: item.size, date: item.date, stamp: item.stamp, openedAt: Date())
            stars.insert(rec, at: 0)
        }
        save(stars, key: starsKey)
    }

    func removeStar(_ fullPath: String) {
        stars.removeAll { $0.fullPath == fullPath }
        save(stars, key: starsKey)
    }

    // MARK: - Recents

    func recordRecent(_ item: Item, in folder: String) {
        let full = join(folder, item.name)
        recents.removeAll { $0.fullPath == full }
        let rec = SavedRecord(fullPath: full, name: item.name, isDir: item.isDir, size: item.size, date: item.date, stamp: item.stamp, openedAt: Date())
        recents.insert(rec, at: 0)
        if recents.count > maxRecents {
            recents = Array(recents.prefix(maxRecents))
        }
        save(recents, key: recentsKey)
    }

    func removeRecent(_ fullPath: String) {
        recents.removeAll { $0.fullPath == fullPath }
        save(recents, key: recentsKey)
    }

    // MARK: - Last-Read Pages

    func lastPage(for key: String) -> Int {
        lastPages[key] ?? 1
    }

    func setLastPage(_ page: Int, for key: String) {
        guard page >= 1 else { return }
        if lastPages[key] != page {
            lastPages[key] = page
            save(lastPages, key: pagesKey)
        }
    }
}
