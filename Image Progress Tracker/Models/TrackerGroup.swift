import Foundation
import SwiftData

@Model
final class TrackerGroup {
    var name: String
    var icon: String

    @Relationship(deleteRule: .cascade, inverse: \TrackerItem.group)
    var items: [TrackerItem]

    var id: String

    init(name: String, icon: String, id: String = UUID().uuidString) {
        self.name = name
        self.icon = icon
        self.items = []
        self.id = id
    }

    /// Cut to the longest name a collection file can carry, so that every group can be exported.
    static func exportableName(_ name: String) -> String {
        var name = name
        while name.utf8.count > CollectionArchiveFormat.Limits.maxNameBytes {
            name.removeLast()
        }
        return name
    }
}
