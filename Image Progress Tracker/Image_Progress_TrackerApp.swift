import SwiftUI
import SwiftData
import UIKit

@main
struct Image_Progress_TrackerApp: App {
    @State private var library = Library.open()

    var body: some Scene {
        WindowGroup {
            switch library {
            case .ready(let container, let legacyImport):
                ContentView(legacyImport: legacyImport)
                    .modelContainer(container)
            case .unavailable:
                // Most likely a full disk. Nothing has been changed or lost, so
                // say that instead of crashing or showing an empty library.
                ContentUnavailableView {
                    Label("Can't Open Your Photos", systemImage: "externaldrive.badge.exclamationmark")
                } description: {
                    Text("Your photos are still on this iPhone. Free up some storage, then try again.")
                } actions: {
                    Button("Try Again") { library = Library.open() }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
    }
}

/// The app's data store, opened once at launch, with anything PictureTrack
/// 1.0.1 left behind already brought over before the first screen appears.
enum Library {
    case ready(ModelContainer, LegacyImport.Outcome)
    case unavailable

    static func open() -> Library {
        // Ensure Application Support directory exists before SwiftData tries
        // to create its SQLite store there. Without this, CoreData falls into
        // a slow recovery path on first launch.
        try? FileManager.default.createDirectory(at: applicationSupport, withIntermediateDirectories: true)
        guard let container = try? ModelContainer(for: TrackerGroup.self, TrackerItem.self) else {
            return .unavailable
        }
        return .ready(container, importLegacyData(into: container))
    }

    static func importLegacyData(into container: ModelContainer) -> LegacyImport.Outcome {
        LegacyImport.runIfNeeded(
            container: container,
            documents: ImageStore.documentsDirectory,
            applicationSupport: applicationSupport,
            defaultIcon: Symbols.defaultSymbol,
            isUsableIcon: { UIImage(systemName: $0) != nil }
        )
    }

    private static let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
}
