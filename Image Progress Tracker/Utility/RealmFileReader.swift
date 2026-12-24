//
//  RealmFileReader.swift
//
//  Read-only reader for the `default.realm` file that PictureTrack 1.0.1 (January 2022) left in Documents.
//  1.0.1 wrote it with realm-swift 10.x (realm-core 11.x), Realm file format 22.
//
//  - Never opens the file for writing and never creates .lock / .note / .management files.
//  - Every offset is checked before it is used, and total work is limited by the file size, so a damaged
//    file produces an error or a list of problems. It cannot crash, loop or read out of bounds.
//  - Damage in one value costs that value only. The rest is still returned, with `problems` saying what is missing.
//
//  Format reference: realm-core v11.6.1, src/realm: alloc_slab.hpp (Header), node_header.hpp (arrays), group.hpp,
//  table.hpp, spec.cpp, cluster.cpp, cluster_tree.cpp, bplustree.cpp, array_string*.cpp, array_timestamp.cpp.
//

import Foundation

enum RealmFileReader {

    struct Item: Equatable {
        var key: Int64              // Realm's internal row key, ascending in order of creation
        var id: String              // UUID string
        var imageFilename: String   // file name inside Documents, no extension
        var notes: String
        var dateCreated: Date?      // nil only when the stored value is damaged
    }
    struct Group: Equatable {
        var key: Int64
        var id: String
        var name: String
        var icon: String            // SF Symbol name
        var items: [Item]           // in list order, i.e. the order they were added
    }
    struct Contents: Equatable {
        var fileFormat: Int
        var groups: [Group]         // in the order 1.0.1 showed them
        var orphanItems: [Item]     // rows of Item that no group points to
        var problems: [String]      // empty means everything was read
        var usedPreviousVersion: Bool   // the newest commit was damaged, so the one before it was used
        var rowCount: Int { groups.count + orphanItems.count + groups.reduce(0) { $0 + $1.items.count } }
    }
    enum Outcome: Equatable {
        case noFile                 // there is no default.realm
        case noData(String)         // a file Realm made but nothing was ever saved in it
        case contents(Contents)
    }
    enum Failure: Error, Equatable {
        case cannotRead(String)     // I/O or permission error. Try again later, do not give up.
        case tooLarge(Int)
        case notRealm               // no "T-DB" mark: random data or an encrypted Realm
        case unsupportedFormat(Int)
        case damaged(String)
    }

    /// Reads the whole file. `url` is `<Documents>/default.realm`.
    static func read(_ url: URL) throws -> Outcome {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return .noFile }
        guard !isDirectory.boolValue else { throw Failure.cannotRead("is a folder") }
        let bytes: [UInt8]
        do {
            let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int ?? 0
            guard size <= 1 << 30 else { throw Failure.tooLarge(size) }
            bytes = [UInt8](try Data(contentsOf: url))
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.cannotRead(String(describing: error))
        }
        return try read(bytes)
    }

    static func read(_ bytes: [UInt8]) throws -> Outcome {
        guard !bytes.isEmpty else { return .noData("the file is 0 bytes long") }
        guard bytes.count >= 24, bytes[16...19].elementsEqual([0x54, 0x2D, 0x44, 0x42]) else { throw Failure.notRealm }  // "T-DB"

        // Two copies of the root pointer. Bit 0 of the flags says which one is current. The other one is the commit
        // before it, whose data Realm keeps intact until the next commit, so it is a real second chance.
        let slot = Int(bytes[23] & 1)
        var best: Contents?, newestError: Error?, sawRoot = false
        for candidate in [slot, 1 - slot] {
            do {
                guard let (top, format) = try root(bytes, candidate) else { continue }
                sawRoot = true
                guard (20...24).contains(format) else { throw Failure.unsupportedFormat(format) }
                var parser = Parser(bytes: bytes)
                var contents = try parser.contents(top: top)
                contents.fileFormat = format
                contents.usedPreviousVersion = candidate != slot
                if contents.problems.isEmpty, candidate == slot { return .contents(contents) }
                // The older commit wins only if it is less damaged and does not have fewer groups and photos.
                if let newest = best, contents.problems.count >= newest.problems.count || contents.rowCount < newest.rowCount { continue }
                best = contents
            } catch {
                if newestError == nil { newestError = error }
            }
        }
        if var best {
            if best.usedPreviousVersion { best.problems.insert("newest commit damaged, used the one before it", at: 0) }
            return .contents(best)
        }
        if !sawRoot, newestError == nil { return .noData("no commit was ever made") }
        throw newestError ?? Failure.damaged("no readable commit")
    }

    private static func root(_ bytes: [UInt8], _ slot: Int) throws -> (top: UInt64, format: Int)? {
        let top = load(bytes, slot * 8)
        if top == 0 { return nil }
        guard slot == 0, top == .max else { return (top, Int(bytes[20 + slot])) }
        // "Streaming" file made by Realm's writeCopy: the root pointer is in a 16 byte footer. 1.0.1 never makes one.
        guard bytes.count >= 40, load(bytes, bytes.count - 8) == 0x3034_1252_37E5_26C8 else { throw Failure.damaged("footer") }
        return (load(bytes, bytes.count - 16), Int(bytes[20]))
    }

    fileprivate static func load(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 { value |= UInt64(bytes[offset + i]) << UInt64(8 * i) }
        return value
    }
}

private struct Parser {
    typealias Failure = RealmFileReader.Failure
    typealias Contents = RealmFileReader.Contents

    let bytes: [UInt8]
    // A Realm snapshot is a tree, so honest files can never need more than this. Loops and shared nodes run out.
    var elementBudget: Int
    var stringBudget: Int
    var problems: [String] = []

    init(bytes: [UInt8]) {
        self.bytes = bytes
        elementBudget = 10_000 + bytes.count * 9     // the densest honest array holds 8 elements per byte
        stringBudget = 1_024 + bytes.count * 2
    }

    mutating func note(_ text: @autoclosure () -> String) { if problems.count < 200 { problems.append(text()) } }   // lazy: a wreck can fail 100,000 times
    mutating func spend(_ n: Int) throws {
        elementBudget -= n
        if elementBudget < 0 { throw Failure.damaged("structure is larger than the file") }
    }

    // MARK: Arrays. 8 byte header: 4 bytes unused here, 1 byte flags, 3 bytes element count (big endian). Then the payload.

    struct Node {
        var start: Int              // offset of the payload
        var count: Int
        var width: Int              // bits per element, or bytes per element when widthType is 1
        var widthType: Int          // 0 bits, 1 bytes, 2 raw bytes
        var isInner: Bool, hasRefs: Bool, contextFlag: Bool
    }

    mutating func node(_ ref: UInt64) throws -> Node {
        guard ref % 8 == 0, ref >= 24, ref <= UInt64(bytes.count), bytes.count - Int(ref) >= 8 else { throw Failure.damaged("bad pointer \(ref)") }
        try spend(1)
        let h = Int(ref), flags = bytes[h + 4]
        let count = Int(bytes[h + 5]) << 16 | Int(bytes[h + 6]) << 8 | Int(bytes[h + 7])
        let width = (1 << Int(flags & 7)) >> 1, widthType = Int(flags >> 3 & 3)
        let payload: Int
        switch widthType {
        case 0: payload = (count * width + 7) / 8
        case 1: payload = count * width
        case 2: payload = count
        default: throw Failure.damaged("bad array type")
        }
        guard payload <= bytes.count - h - 8 else { throw Failure.damaged("array runs past the end of the file") }
        return Node(start: h + 8, count: count, width: width, widthType: widthType, isInner: flags & 0x80 != 0, hasRefs: flags & 0x40 != 0, contextFlag: flags & 0x20 != 0)
    }

    func int(_ n: Node, _ i: Int) throws -> Int64 {
        guard n.widthType == 0, i >= 0, i < n.count else { throw Failure.damaged("index \(i) of \(n.count)") }
        switch n.width {
        case 0: return 0
        case 1: return Int64(bytes[n.start + i >> 3] >> UInt8(i & 7) & 1)
        case 2: return Int64(bytes[n.start + i >> 2] >> UInt8((i & 3) * 2) & 3)
        case 4: return Int64(bytes[n.start + i >> 1] >> UInt8((i & 1) * 4) & 15)
        case 8: return Int64(Int8(bitPattern: bytes[n.start + i]))
        default:
            let size = n.width / 8, at = n.start + i * size
            var v: UInt64 = 0
            for b in 0..<size { v |= UInt64(bytes[at + b]) << UInt64(8 * b) }
            return size == 2 ? Int64(Int16(truncatingIfNeeded: v)) : size == 4 ? Int64(Int32(truncatingIfNeeded: v)) : Int64(bitPattern: v)
        }
    }
    /// Row keys and key offsets are stored in unsigned arrays (ArrayUnsigned): same layout, but never negative.
    func unsigned(_ n: Node, _ i: Int) throws -> Int64 {
        let v = try int(n, i)
        return n.width >= 64 || v >= 0 ? v : v + (1 << Int64(n.width))
    }
    /// An element that is a pointer. Even values are pointers, odd values are numbers shifted left by one.
    func ref(_ n: Node, _ i: Int) throws -> UInt64 {
        let v = try int(n, i)
        guard v & 1 == 0, v >= 0 else { throw Failure.damaged("expected a pointer") }
        return UInt64(v)
    }

    // MARK: Strings. Three layouts, chosen per leaf by its longest string: up to 15 bytes, up to 63 bytes, longer.

    mutating func string(_ leaf: Node, _ i: Int) throws -> String {
        guard i >= 0, i < leaf.count || leaf.hasRefs else { throw Failure.damaged("string index") }
        if !leaf.hasRefs {                                    // short: fixed slots, last byte = slot size - 1 - length
            guard leaf.widthType == 1 else { throw Failure.damaged("unexpected string layout") }
            if leaf.width == 0 { return "" }
            let slot = leaf.start + i * leaf.width, pad = Int(bytes[slot + leaf.width - 1])
            if pad == leaf.width { return "" }                // null
            guard pad < leaf.width else { throw Failure.damaged("short string length") }
            return try text(slot, leaf.width - 1 - pad)
        }
        if !leaf.contextFlag {                                // medium: end offsets, one shared blob, null flags
            let ends = try node(try ref(leaf, 0)), blob = try node(try ref(leaf, 1))
            guard blob.widthType == 2 else { throw Failure.damaged("string blob") }
            if leaf.count > 2, try int(try node(try ref(leaf, 2)), i) != 0 { return "" }
            let begin = i == 0 ? 0 : Int(try int(ends, i - 1)), end = Int(try int(ends, i))
            guard begin >= 0, end > begin, end <= blob.count else { throw Failure.damaged("string offsets") }
            return try text(blob.start + begin, end - begin - 1)   // stored with a trailing zero
        }
        guard i < leaf.count else { throw Failure.damaged("string index") }
        let pointer = try ref(leaf, i)                        // long: one blob per string
        if pointer == 0 { return "" }
        let blob = try node(pointer)
        guard blob.widthType == 2, !blob.contextFlag, !blob.hasRefs, blob.count >= 1 else { throw Failure.damaged("long string blob") }
        return try text(blob.start, blob.count - 1)
    }
    mutating func text(_ start: Int, _ length: Int) throws -> String {
        guard length >= 0, start >= 0, length <= bytes.count - start else { throw Failure.damaged("string bounds") }
        stringBudget -= length
        guard stringBudget >= 0 else { throw Failure.damaged("more text than the file can hold") }
        let slice = bytes[start..<(start + length)]
        let string = String(decoding: slice, as: UTF8.self)
        if !string.utf8.elementsEqual(slice) { note("text at \(start) is not valid UTF-8, repaired") }
        return string
    }

    // MARK: Tables

    struct Table { var clusters: UInt64; var columns: [String: (slot: Int, type: Int, isList: Bool)] }
    enum ColumnType { static let string = 2, timestamp = 8, link = 12, linkList = 13 }

    mutating func table(_ name: String, in top: Node) throws -> Table {
        let names = try node(try ref(top, 0)), refs = try node(try ref(top, 1))
        var index: Int?
        for i in 0..<names.count where try string(names, i) == name { index = i; break }
        // Realm 10 creates both tables in the very first commit, so a commit without them is damage, not an empty store.
        guard let index else { throw Failure.damaged("table \(name) not found") }
        let head = try node(try ref(refs, index)), spec = try node(try ref(head, 0))
        let types = try node(try ref(spec, 0)), columnNames = try node(try ref(spec, 1)), keys = try node(try ref(spec, 5))
        var columns: [String: (slot: Int, type: Int, isList: Bool)] = [:]
        for i in 0..<columnNames.count {                      // hidden backlink columns come last and have no name
            let key = try int(keys, i)
            columns[try string(columnNames, i)] = (slot: Int(key & 0xFFFF) + 1, type: Int(try int(types, i)), isList: key >> 22 & 32 != 0)
        }
        return Table(clusters: try ref(head, 2), columns: columns)
    }
    func slot(_ table: Table, _ name: String, _ types: [Int], list: Bool = false) throws -> Int {
        guard let c = table.columns[name], types.contains(c.type), c.isList == list else { throw Failure.damaged("column \(name)") }
        return c.slot
    }

    /// Rows live in clusters of up to 256, in a tree. Calls `body` with each cluster, the keys of its rows, in key order.
    @discardableResult
    mutating func eachCluster(_ ref: UInt64, _ label: String, offset: Int64 = 0, depth: Int = 0, body: (inout Parser, Node, [Int64]) throws -> Void) throws -> Int {
        guard depth < 8 else { throw Failure.damaged("cluster tree too deep") }
        let n = try node(ref)
        if n.isInner {
            let keysRef = try self.ref(n, 0), keys = keysRef == 0 ? nil : try node(keysRef)
            let level = try int(n, 1) >> 1                  // checked before the multiplication, which could overflow
            guard (0...7).contains(level) else { throw Failure.damaged("cluster tree depth") }
            let shift = level * 8
            try spend(n.count)
            var total = 0
            for i in 0..<max(0, n.count - 3) {
                do {
                    let step = try keys.map { try unsigned($0, i) } ?? Int64(i) << shift
                    total += try eachCluster(try self.ref(n, i + 3), label, offset: offset &+ step, depth: depth + 1, body: body)
                } catch {
                    note("\(label): a block of rows is unreadable (\(error))")
                }
            }
            let stated = try int(n, 2) >> 1
            if Int64(total) != stated { note("\(label): read \(total) rows, the file says \(stated)") }
            return total
        }
        let first = try int(n, 0)
        var rows: [Int64] = []
        if first & 1 == 1 {
            let count = Int(first >> 1)
            guard (0...4096).contains(count) else { throw Failure.damaged("row count") }
            try spend(count)
            rows = (0..<Int64(count)).map { $0 &+ offset }
        } else {
            let keys = try node(try self.ref(n, 0))
            guard keys.count <= 4096 else { throw Failure.damaged("row count") }
            try spend(keys.count)
            for i in 0..<keys.count { rows.append(try unsigned(keys, i) &+ offset) }
        }
        try body(&self, n, rows)
        return rows.count
    }
    /// The leaf holding one column of one cluster, or nil (with a note) if it cannot be read.
    mutating func leaf(_ cluster: Node, _ slot: Int, _ label: @autoclosure () -> String) -> Node? {
        do { return try node(try ref(cluster, slot)) } catch { note("\(label()): column unreadable (\(error))"); return nil }
    }
    mutating func text(_ leaf: Node?, _ row: Int, _ label: @autoclosure () -> String) -> String? {
        guard let leaf else { return nil }
        do { return try string(leaf, row) } catch { note("\(label()): \(error)"); return nil }
    }

    mutating func date(_ leaf: Node?, _ row: Int, _ label: @autoclosure () -> String) -> Date? {
        guard let leaf else { return nil }
        do {
            let seconds = try node(try ref(leaf, 0)), nanos = try node(try ref(leaf, 1))
            let s = try int(seconds, row + 1)                 // element 0 is the value that means null
            let ns = try int(nanos, row)
            guard s != (try int(seconds, 0)), (-62_135_596_800..<253_402_300_800).contains(s), (-999_999_999...999_999_999).contains(ns) else { throw Failure.damaged("date out of range") }
            // Same arithmetic as RLMTimestampToNSDate, so the Double is bit for bit what 1.0.1 saw.
            return Date(timeIntervalSinceReferenceDate: Double(s) - 978_307_200 + Double(ns) / 1_000_000_000)
        } catch { note("\(label()): \(error)"); return nil }
    }

    /// A list of links: a B+tree of row keys. Pointer 0 is an empty list.
    mutating func list(_ ref: UInt64, into out: inout [Int64], depth: Int = 0) throws {
        if ref == 0 { return }
        guard depth < 8 else { throw Failure.damaged("list too deep") }
        let n = try node(ref)
        try spend(n.count)
        if n.isInner {                                        // [offsets, child, child, ..., total]
            guard n.count >= 2 else { throw Failure.damaged("list node") }
            let before = out.count
            for i in 1..<(n.count - 1) { try list(try self.ref(n, i), into: &out, depth: depth + 1) }
            let stated = try int(n, n.count - 1) >> 1, found = out.count - before
            if Int64(found) != stated { note("a list has \(found) entries, the file says \(stated)") }
        } else {
            guard !n.hasRefs else { throw Failure.damaged("list leaf") }
            for i in 0..<n.count { out.append(try int(n, i)) }
        }
    }

    // MARK: The two classes of 1.0.1

    /// If one table is unreadable the other is still returned: photos without groups are worth much more than an error.
    mutating func contents(top ref: UInt64) throws -> Contents {
        let top = try node(ref)
        guard top.hasRefs, (3...12).contains(top.count) else { throw Failure.damaged("root") }
        var order: [Int64] = [], items: [Int64: RealmFileReader.Item] = [:], groups: [RealmFileReader.Group] = [], linked = Set<Int64>()
        var itemError: Error?
        do { try readItems(top, &order, &items) } catch { itemError = error; note("Item table unreadable (\(error))") }
        do { try readGroups(top, items, &groups, &linked) } catch {
            if let itemError { throw itemError }
            note("Group table unreadable (\(error))")
        }
        return Contents(fileFormat: 0, groups: groups, orphanItems: order.filter { !linked.contains($0) }.compactMap { items[$0] },
                        problems: problems, usedPreviousVersion: false)
    }

    mutating func readItems(_ top: Node, _ order: inout [Int64], _ items: inout [Int64: RealmFileReader.Item]) throws {
        let table = try table("class_Item", in: top)
        let id = try slot(table, "id", [ColumnType.string]), file = try slot(table, "imageFilename", [ColumnType.string])
        let notes = try slot(table, "notes", [ColumnType.string]), date = try slot(table, "dateCreated", [ColumnType.timestamp])
        try eachCluster(table.clusters, "Item") { p, cluster, rows in
            let ids = p.leaf(cluster, id, "Item.id"), files = p.leaf(cluster, file, "Item.imageFilename")
            let texts = p.leaf(cluster, notes, "Item.notes"), dates = p.leaf(cluster, date, "Item.dateCreated")
            for (row, key) in rows.enumerated() {
                guard let name = p.text(files, row, "Item \(key) imageFilename") else { continue }   // nothing to show without it
                // 1.0.1 always stored a UUID, so anything else (a zeroed page reads as NUL characters) is damage; the
                // photo itself is still on disk, and LegacyImport picks it up from there.
                if UUID(uuidString: name) == nil { p.note("Item \(key) imageFilename: not a UUID"); continue }
                let item = RealmFileReader.Item(key: key, id: p.text(ids, row, "Item \(key) id") ?? "", imageFilename: name,
                                                notes: p.text(texts, row, "Item \(key) notes") ?? "", dateCreated: p.date(dates, row, "Item \(key) dateCreated"))
                if items.updateValue(item, forKey: key) != nil { p.note("Item \(key): key used twice") } else { order.append(key) }
            }
        }
    }

    mutating func readGroups(_ top: Node, _ items: [Int64: RealmFileReader.Item], _ groups: inout [RealmFileReader.Group], _ linked: inout Set<Int64>) throws {
        let table = try table("class_Group", in: top)
        let id = try slot(table, "id", [ColumnType.string]), name = try slot(table, "name", [ColumnType.string])
        let icon = try slot(table, "icon", [ColumnType.string]), members = try slot(table, "items", [ColumnType.link, ColumnType.linkList], list: true)
        try eachCluster(table.clusters, "Group") { p, cluster, rows in
            let ids = p.leaf(cluster, id, "Group.id"), names = p.leaf(cluster, name, "Group.name")
            let icons = p.leaf(cluster, icon, "Group.icon"), lists = p.leaf(cluster, members, "Group.items")
            for (row, key) in rows.enumerated() {
                var keys: [Int64] = [], found: [RealmFileReader.Item] = []
                if let lists {
                    do { try p.list(try p.ref(lists, row), into: &keys) } catch { p.note("Group \(key) items: \(error)") }
                }
                for k in keys {
                    if let item = items[k] { found.append(item); linked.insert(k) } else { p.note("Group \(key): item \(k) is missing") }
                }
                groups.append(.init(key: key, id: p.text(ids, row, "Group \(key) id") ?? "", name: p.text(names, row, "Group \(key) name") ?? "",
                                    icon: p.text(icons, row, "Group \(key) icon") ?? "", items: found))
            }
        }
    }
}
