// Runs the app's own import (LegacyImport.swift) over databases written by PictureTrack 1.0.1 and
// compares the resulting SwiftData store, value by value, with what Realm itself reads from the same file.
//
//   import-tests <fixtures folder> <temp folder> [fixture name ...]
//
// Each fixture is a folder with manifest.json and the Documents folder 1.0.1 left behind.
import CryptoKit
import Foundation
import SwiftData

let fixtures = URL(fileURLWithPath: CommandLine.arguments[1])
let temp = URL(fileURLWithPath: CommandLine.arguments[2]).appendingPathComponent("import-\(getpid())")
let fm = FileManager.default
var failures = 0, checks = 0
/// Stored by the "edge" database; not an SF Symbol, so the app must fall back to its default.
let unknownIcon = "not.a.real.symbol"

func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
    checks += 1
    if !ok { failures += 1; print("FAIL \(name): \(detail())") }
}
func digest(_ url: URL) -> String { (try? Data(contentsOf: url)).map { SHA256.hash(data: $0).description } ?? "missing" }
func isRegular(_ url: URL) -> Bool { (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true }
func listing(_ url: URL) -> [String: String] {
    var out: [String: String] = [:]
    for name in (try? fm.contentsOfDirectory(atPath: url.path)) ?? [] {
        let file = url.appendingPathComponent(name)
        out[name] = isRegular(file) ? digest(file) : "not a file"
    }
    return out
}

struct Sandbox {
    let documents: URL, support: URL
    init(_ name: String, from source: URL?) throws {
        let root = temp.appendingPathComponent(name)
        documents = root.appendingPathComponent("Documents")
        support = root.appendingPathComponent("Library/Application Support")
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        try fm.createDirectory(at: documents, withIntermediateDirectories: true)
        guard let source else { return }
        for file in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isRegularFileKey]) {
            let copy = documents.appendingPathComponent(file.lastPathComponent)
            if isRegular(file) {
                try fm.copyItem(at: file, to: copy)
            } else if file.lastPathComponent == "default.realm.management" {
                try fm.createDirectory(at: copy, withIntermediateDirectories: true)
                mkfifo(copy.appendingPathComponent("access_control.new_commit.cv").path, 0o600)
            } else {
                // default.realm.note is a named pipe: anything that opens it to read hangs forever.
                mkfifo(copy.path, 0o600)
            }
        }
    }
    var record: URL { support.appendingPathComponent("LegacyImport.json") }
    func container() throws -> ModelContainer {
        try ModelContainer(for: TrackerGroup.self, TrackerItem.self, configurations: ModelConfiguration(url: support.appendingPathComponent("default.store")))
    }
    func run() throws -> LegacyImport.Outcome {
        LegacyImport.runIfNeeded(container: try container(), documents: documents, applicationSupport: support,
                                 defaultIcon: "figure.run", isUsableIcon: { $0 != unknownIcon })
    }
    /// File, note and date of every photo in the store, whatever group it is in.
    func photoLines() throws -> [String] {
        try snapshot().filter { $0.hasPrefix("I|") }.map { $0.split(separator: "|", omittingEmptySubsequences: false).dropFirst(3).joined(separator: "|") }.sorted()
    }
    func photoLines(of source: URL, in name: String) throws -> [String] {
        let other = try Sandbox(name, from: source)
        _ = try other.run()
        return try other.photoLines()
    }
    /// The store as text, read through a fresh container, in a stable order.
    func snapshot() throws -> [String] {
        let context = ModelContext(try container())
        var lines: [String] = []
        for group in try context.fetch(FetchDescriptor<TrackerGroup>()) {
            lines.append("G|\(group.id)|\(group.name)|\(group.icon)|\(group.items.count)")
            for i in group.items { lines.append(line(group.id, i.id, i.imageFilename, i.notes, i.dateCreated)) }
        }
        let loose = try context.fetch(FetchDescriptor<TrackerItem>(predicate: #Predicate { $0.group == nil })).count
        if loose > 0 { lines.append("LOOSE|\(loose)") }
        return lines.sorted()
    }
}
func line(_ g: String, _ id: String, _ file: String, _ notes: String, _ date: Date) -> String {
    "I|\(g)|\(id)|\(file)|\(notes)|\(String(date.timeIntervalSinceReferenceDate.bitPattern, radix: 16))"
}
/// The one deliberate change to text: SQLite would cut it off at a NUL.
func noNulls(_ text: String) -> String { text.replacingOccurrences(of: "\0", with: "") }
func expected(_ readback: [String: Any]) -> [String] {
    var lines: [String] = []
    for g in readback["groupsInRealmOrder"] as? [[String: Any]] ?? [] {
        let id = g["id"] as! String, items = g["items"] as! [[String: Any]], name = TrackerGroup.exportableName(noNulls(g["name"] as! String))
        lines.append("G|\(id)|\(name.allSatisfy(\.isWhitespace) ? "Untitled Group" : name)|\(g["icon"] as! String == unknownIcon ? "figure.run" : g["icon"] as! String)|\(items.count)")
        for i in items {
            let bits = UInt64(i["dateRefBits"] as! String, radix: 16)!
            lines.append(line(id, i["id"] as! String, i["imageFilename"] as! String, noNulls(i["notes"] as! String), Date(timeIntervalSinceReferenceDate: Double(bitPattern: bits))))
        }
    }
    return lines.sorted()
}
func photos(_ documents: URL) -> Set<String> {
    Set(((try? fm.contentsOfDirectory(atPath: documents.path)) ?? []).filter { UUID(uuidString: $0) != nil })
}

try fm.createDirectory(at: temp, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: temp) }
let names = try fm.contentsOfDirectory(atPath: fixtures.path).filter { fm.fileExists(atPath: fixtures.appendingPathComponent("\($0)/manifest.json").path) }
    .filter { CommandLine.arguments.count < 4 || CommandLine.arguments.dropFirst(3).contains($0) }.sorted()

for name in names {
    let folder = fixtures.appendingPathComponent(name)
    let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("manifest.json"))) as! [String: Any]
    let documentFolders = try fm.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("Documents") }.sorted()
    let box = try Sandbox(name, from: folder.appendingPathComponent(documentFolders[0]))
    let before = listing(box.documents)
    let started = Date()
    let outcome = try box.run()
    let ms = Int(Date().timeIntervalSince(started) * 1000)
    let after = try box.snapshot()

    check("\(name): Documents untouched, old database included", listing(box.documents) == before)
    check("\(name): recorded as done", fm.fileExists(atPath: box.record.path))
    if let readback = manifest["realmReadback"] as? [String: Any], manifest["outcome"] as? String == "contents" {
        let want = expected(readback)
        let missing = Set(want).subtracting(after), extra = Set(after).subtracting(want)
        check("\(name): every group, photo, note and date matches Realm", want == after,
              "missing \(missing.count) \(missing.prefix(2)) extra \(extra.count) \(extra.prefix(2))")
    } else {
        // Nothing trustworthy to compare with: no photo on disk may be left out of the app.
        let shown = Set(after.filter { $0.hasPrefix("I|") }.map { String($0.split(separator: "|", omittingEmptySubsequences: false)[3]) })
        check("\(name): every photo on disk is in the app", photos(box.documents).isSubset(of: shown), "\(photos(box.documents).subtracting(shown).count) lost")
    }
    check("\(name): second launch does nothing", try box.run() == .nothingToImport)
    // Killed after saving but before the record was written.
    try fm.removeItem(at: box.record)
    _ = try box.run()
    check("\(name): repeating the import adds nothing", try box.snapshot() == after)
    print("\(name): \(outcome) in \(ms) ms")
}

// New install: no old database.
let fresh = try Sandbox("fresh", from: nil)
check("new install: nothing to import", try fresh.run() == .nothingToImport)
check("new install: no record, no rows", try !fm.fileExists(atPath: fresh.record.path) && fresh.snapshot().isEmpty)

if names.contains("typical") {
    let source = fixtures.appendingPathComponent("typical/Documents")
    // Unreadable for now (locked phone): fail without changing anything, then succeed.
    let locked = try Sandbox("locked", from: source)
    let database = locked.documents.appendingPathComponent("default.realm")
    try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: database.path)
    check("locked file: reported as failed", try locked.run() == .failed)
    check("locked file: nothing written", try !fm.fileExists(atPath: locked.record.path) && locked.snapshot().isEmpty)
    try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: database.path)
    if case .imported(let groups, let photos, 0) = try locked.run() { check("locked file: next attempt imports", groups == 3 && photos == 8) } else { check("locked file: next attempt imports", false) }

    // The user already added things in the new app before the import could run.
    let mixed = try Sandbox("mixed", from: source)
    let container = try mixed.container(), context = ModelContext(container)
    let own = TrackerGroup(name: "Mine", icon: "star"); context.insert(own)
    let ownItem = TrackerItem(imageFilename: UUID().uuidString, notes: "new", dateCreated: .now); context.insert(ownItem); ownItem.group = own
    try context.save()
    _ = try mixed.run()
    let lines = try mixed.snapshot()
    check("existing data: kept beside the imported groups", lines.filter { $0.hasPrefix("G|") }.count == 4 && lines.contains { $0.contains("|Mine|") })

    // Only the list of groups is damaged: the photos keep their own notes and dates.
    let groupless = try Sandbox("groupless", from: source)
    let file = groupless.documents.appendingPathComponent("default.realm")
    var bytes = try Data(contentsOf: file)
    let whole = try groupless.photoLines(of: source, in: "groupless-reference")
    while let range = bytes.range(of: Data("class_Group".utf8)) { bytes.replaceSubrange(range, with: Data("class_Gxoup".utf8)) }
    try bytes.write(to: file)
    if case .imported(0, 0, 8) = try groupless.run() { check("damaged group table: all photos recovered", true) } else { check("damaged group table: all photos recovered", false) }
    check("damaged group table: notes and dates kept", try groupless.photoLines() == whole)

    // Deleting an imported photo must stick on later launches.
    let deleting = try Sandbox("deleting", from: source)
    _ = try deleting.run()
    let c = ModelContext(try deleting.container())
    c.delete(try c.fetch(FetchDescriptor<TrackerItem>()).first!); try c.save()
    let count = try deleting.snapshot().count
    _ = try deleting.run()
    check("deleted photo stays deleted", try deleting.snapshot().count == count)
}

print("LEGACY IMPORT: \(checks - failures) of \(checks) checks passed over \(names.count) databases")
exit(failures == 0 ? 0 : 1)
