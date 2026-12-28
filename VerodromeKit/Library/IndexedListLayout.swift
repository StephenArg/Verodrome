import Foundation

/// Fits an A–Z list into a screen that shows only so many rows, as CarPlay does.
///
/// Nothing is cut off. A letter with too many entries ends in a row that opens all of
/// them, and that list is divided the same way by the letters that follow ("Sa", "Sh").
public enum IndexedListLayout {
    public struct Group<Item> {
        /// What its entries start with: "S", "Sh", "#", or a range such as "A–C".
        public var title: String
        /// The single character for the index at the side. Nil leaves the group out of it.
        public var indexTitle: String?
        public var items: [Item]

        public init(title: String, indexTitle: String?, items: [Item]) {
            self.title = title
            self.indexTitle = indexTitle
            self.items = items
        }
    }

    public struct Section<Item> {
        public var group: Group<Item>
        /// How many entries to show, from the top. If that isn't all of them, a row that
        /// opens the whole group comes after them.
        public var shownCount: Int
        public var isComplete: Bool { shownCount == group.items.count }
    }

    /// - Parameters:
    ///   - groups: in display order, with their entries sorted by `key`.
    ///   - limit: how many rows fit, the ones that open a group included.
    ///   - opensMore: false on the last screen the system allows. The list then ends at
    ///     `limit`, since a row that opens more would lead nowhere.
    ///   - key: the title an entry is sorted by, without upper case and accents.
    public static func sections<Item>(
        _ groups: [Group<Item>],
        limit: Int,
        opensMore: Bool = true,
        key: (Item) -> String
    ) -> [Section<Item>] {
        let groups = groups.filter { !$0.items.isEmpty }
        let total = groups.reduce(0) { $0 + $1.items.count }
        guard total > limit else {
            return groups.map { Section(group: $0, shownCount: $0.items.count) }
        }
        if groups.count == 1 {
            let parts = divided(groups[0], key: key)
            // Entries that all have the same title can't be told apart by letters.
            guard parts.count > 1 else { return cut(groups, at: limit) }
            return sections(parts, limit: limit, opensMore: opensMore, key: key)
        }
        guard opensMore else { return cut(groups, at: limit) }
        guard groups.count <= limit else {
            return ranges(of: groups, count: limit).map { Section(group: $0, shownCount: 0) }
        }
        // The same number of rows for every letter, plus what the short ones leave over.
        var share = limit / groups.count
        while groups.reduce(0, { $0 + min($1.items.count, share + 1) }) <= limit { share += 1 }
        return groups.map { group in
            Section(group: group, shownCount: group.items.count <= share ? group.items.count : share - 1)
        }
    }

    private static func cut<Item>(_ groups: [Group<Item>], at limit: Int) -> [Section<Item>] {
        var left = max(0, limit)
        var sections: [Section<Item>] = []
        for var group in groups where left > 0 {
            group.items = Array(group.items.prefix(left))
            left -= group.items.count
            sections.append(Section(group: group, shownCount: group.items.count))
        }
        return sections
    }

    /// Divides a group by the first character its entries don't all share.
    private static func divided<Item>(_ group: Group<Item>, key: (Item) -> String) -> [Group<Item>] {
        let keys = group.items.map(key)
        guard var shared = keys.first else { return [] }
        for key in keys where !key.hasPrefix(shared) {
            shared = shared.commonPrefix(with: key)
        }
        var starts: [String] = []
        var members: [String: [Item]] = [:]
        for (item, key) in zip(group.items, keys) {
            let start = String(key.prefix(shared.count + 1))
            if members[start] == nil { starts.append(start) }
            members[start, default: []].append(item)
        }
        return starts.map { start in
            let last = start.last.map(String.init)?.trimmingCharacters(in: .whitespaces).uppercased() ?? ""
            let title = start.trimmingCharacters(in: .whitespaces).capitalized
            return Group(
                title: title.isEmpty ? group.title : title,
                indexTitle: last.count == 1 ? last : nil,
                items: members[start] ?? []
            )
        }
    }

    /// Joins neighbors until there are no more than `count` groups. Some cars show as few
    /// as 12 rows, which is fewer than there are letters.
    private static func ranges<Item>(of groups: [Group<Item>], count: Int) -> [Group<Item>] {
        let size = Int((Double(groups.count) / Double(max(1, count))).rounded(.up))
        return stride(from: 0, to: groups.count, by: size).map { start in
            let part = groups[start..<min(start + size, groups.count)]
            let first = part[start].title, last = part[part.endIndex - 1].title
            return Group(
                title: first == last ? first : "\(first)–\(last)",
                indexTitle: nil,
                items: part.flatMap(\.items)
            )
        }
    }
}
