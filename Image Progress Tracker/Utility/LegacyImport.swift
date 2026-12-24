import Foundation
import SwiftData

/// Brings over what PictureTrack 1.0.1 (January 2022) saved, the first time the
/// rewritten app opens over it.
///
/// 1.0.1 kept its groups in a Realm database, `Documents/default.realm`, and its
/// photos beside it under the same UUID names this app uses, so only the groups,
/// dates and notes need copying; the photos stay where they are. The old
/// database is only ever read. It is left in place afterwards as a backup.
///
/// Everything is saved in one step and recorded as done only after that, so a
/// launch that dies part-way simply imports again, without duplicates.
enum LegacyImport {
    enum Outcome: Equatable {
        /// A new install, or an import that already happened.
        case nothingToImport
        /// `recoveredPhotos` counts photos the old database could not account for.
        case imported(groups: Int, photos: Int, recoveredPhotos: Int)
        /// Nothing was changed; the next attempt starts over.
        case failed
    }

    static let recoveredGroupName = "Recovered Photos"

    static func runIfNeeded(
        container: ModelContainer,
        documents: URL,
        applicationSupport: URL,
        defaultIcon: String,
        isUsableIcon: (String) -> Bool
    ) -> Outcome {
        let database = documents.appendingPathComponent("default.realm")
        let record = applicationSupport.appendingPathComponent("LegacyImport.json")
        guard FileManager.default.fileExists(atPath: database.path),
              !FileManager.default.fileExists(atPath: record.path) else {
            return .nothingToImport
        }

        var old: RealmFileReader.Contents?
        // Photos are matched up by hand only when the database cannot be trusted
        // to list them all: 1.0.1 left the files of deleted photos behind, and a
        // healthy database is what tells those apart.
        var isComplete = false
        do {
            if case .contents(let contents) = try RealmFileReader.read(database) {
                old = contents
                isComplete = contents.problems.isEmpty
            }
        } catch RealmFileReader.Failure.cannotRead {
            // Locked or busy, not broken: leave it for the next attempt.
            return .failed
        } catch {
            // Too damaged to read at all; the photos can still be saved.
        }

        do {
            let context = ModelContext(container)
            context.autosaveEnabled = false

            var knownFilenames = Set(try context.fetch(FetchDescriptor<TrackerItem>()).map(\.imageFilename))
            var groupsByID: [String: TrackerGroup] = [:]
            for group in try context.fetch(FetchDescriptor<TrackerGroup>()) {
                groupsByID[group.id] = group
            }
            var groupCount = 0
            var photoCount = 0

            for oldGroup in old?.groups ?? [] {
                let group: TrackerGroup
                if let existing = groupsByID[oldGroup.id] {
                    group = existing
                } else {
                    let name = TrackerGroup.exportableName(storable(oldGroup.name))
                    group = TrackerGroup(
                        // 1.0.1 accepted a name of only spaces; this app does not.
                        name: CollectionArchiveFormat.isNonBlankName(name) ? name : "Untitled Group",
                        icon: isUsableIcon(oldGroup.icon) ? oldGroup.icon : defaultIcon,
                        id: oldGroup.id.isEmpty ? UUID().uuidString : oldGroup.id
                    )
                    context.insert(group)
                    groupsByID[group.id] = group
                    groupCount += 1
                }

                for oldItem in oldGroup.items where knownFilenames.insert(oldItem.imageFilename).inserted {
                    let photo = documents.appendingPathComponent(oldItem.imageFilename)
                    let item = TrackerItem(
                        imageFilename: oldItem.imageFilename,
                        notes: storable(oldItem.notes),
                        dateCreated: oldItem.dateCreated ?? dateSaved(photo),
                        id: oldItem.id.isEmpty ? UUID().uuidString : oldItem.id
                    )
                    context.insert(item)
                    item.group = group
                    photoCount += 1
                }
            }

            var recoveredCount = 0
            if !isComplete {
                let strays = strayPhotos(in: documents, excluding: knownFilenames)
                if !strays.isEmpty {
                    let group = TrackerGroup(name: recoveredGroupName, icon: defaultIcon)
                    context.insert(group)
                    // When only the groups were damaged, the photos' own notes and dates are still there.
                    let details = Dictionary((old?.orphanItems ?? []).map { ($0.imageFilename, $0) }, uniquingKeysWith: { first, _ in first })
                    for photo in strays {
                        let known = details[photo.lastPathComponent]
                        let item = TrackerItem(
                            imageFilename: photo.lastPathComponent,
                            notes: storable(known?.notes ?? ""),
                            dateCreated: known?.dateCreated ?? dateSaved(photo)
                        )
                        context.insert(item)
                        item.group = group
                    }
                    recoveredCount = strays.count
                }
            }

            // Written under another name first and renamed once the save is in: on
            // a full disk this fails here, before anything is imported, instead of
            // leaving an import that would run again and bring back deleted groups.
            let draft = record.appendingPathExtension("draft")
            try writeRecord(to: draft, groups: groupCount, photos: photoCount, recovered: recoveredCount, problems: old?.problems ?? ["unreadable"])
            if context.hasChanges {
                try context.save()
            }
            try FileManager.default.moveItem(at: draft, to: record)

            guard groupCount + photoCount + recoveredCount > 0 else { return .nothingToImport }
            return .imported(groups: groupCount, photos: photoCount, recoveredPhotos: recoveredCount)
        } catch {
            return .failed
        }
    }

    /// SQLite ends text at a NUL character, which would cut off the rest of a note.
    private static func storable(_ text: String) -> String {
        text.contains("\0") ? text.replacingOccurrences(of: "\0", with: "") : text
    }

    /// Photos 1.0.1 wrote (JPEG data under a bare UUID name) that nothing refers to.
    private static func strayPhotos(in documents: URL, excluding known: Set<String>) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: documents, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
        return files.filter { url in
            let name = url.lastPathComponent
            guard UUID(uuidString: name) != nil, !known.contains(name),
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  let file = try? FileHandle(forReadingFrom: url) else { return false }
            defer { try? file.close() }
            return (try? file.read(upToCount: 3)) == Data([0xFF, 0xD8, 0xFF])
        }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// 1.0.1 dated a photo the moment it wrote the file, so the file's own date stands in for a lost one.
    private static func dateSaved(_ photo: URL) -> Date {
        let attributes = try? FileManager.default.attributesOfItem(atPath: photo.path)
        return attributes?[.creationDate] as? Date ?? .now
    }

    private struct Record: Encodable {
        let importedAt: Date
        let groups: Int
        let photos: Int
        let recoveredPhotos: Int
        let problems: [String]
    }

    private static func writeRecord(to url: URL, groups: Int, photos: Int, recovered: Int, problems: [String]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let record = Record(importedAt: .now, groups: groups, photos: photos, recoveredPhotos: recovered, problems: problems)
        try encoder.encode(record).write(to: url, options: .atomic)
    }
}
