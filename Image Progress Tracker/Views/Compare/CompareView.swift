import SwiftUI

struct CompareView: View {
    @Environment(\.dismiss) private var dismiss
    /// Newest first.
    private let sortedItems: [TrackerItem]
    @State private var selected: [TrackerItem]
    @State private var selectingImages = false
    /// The room each pane has for its photo. Partly folded, an iPhone Duo gives
    /// the two sides different sizes; both photos use the smaller one, or the
    /// same subject would look bigger on one side.
    @State private var beforeSpace: CGSize?
    @State private var afterSpace: CGSize?

    init(items newestFirst: [TrackerItem]) {
        self.sortedItems = newestFirst
        if newestFirst.count >= 2 {
            _selected = State(initialValue: [newestFirst[1], newestFirst[0]])
        } else {
            _selected = State(initialValue: [])
        }
    }

    var body: some View {
        VStack {
            if selected.count == 2 {
                // Side by side when the space is wider than tall, stacked
                // otherwise; on the iPhone Duo the split follows the fold.
                ArrangementView {
                    ComparePane(title: "Before", item: selected[0], photoSpace: photoSpace) { beforeSpace = $0 }
                } secondary: {
                    ComparePane(title: "After", item: selected[1], photoSpace: photoSpace) { afterSpace = $0 }
                }
                .arrangementViewStyle(.split)
            }
        }
        .navigationTitle("Compare")
        // In the bar rather than under the photos, where a centered caption
        // would sit on the Duo's fold.
        .navigationSubtitle(daysApartText)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Done") { dismiss() }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Choose Photos", systemImage: "square.stack") { selectingImages = true }
            }
        }
        .sheet(isPresented: $selectingImages) {
            CompareSelect(items: sortedItems, selected: $selected)
        }
    }

    private var photoSpace: CGSize? {
        guard let beforeSpace, let afterSpace else { return nil }
        return CGSize(width: min(beforeSpace.width, afterSpace.width), height: min(beforeSpace.height, afterSpace.height))
    }

    private var daysApartText: String {
        guard selected.count == 2 else { return "" }
        let days = selected[0].dateCreated.daysBetween(selected[1].dateCreated)
        return days == 1 ? "1 day apart" : "\(days) days apart"
    }
}

private struct ComparePane: View {
    let title: String
    let item: TrackerItem
    let photoSpace: CGSize?
    let onSpaceChange: (CGSize) -> Void

    var body: some View {
        VStack(spacing: 8) {
            Text(title)
                .font(.headline)
            AsyncThumbnail(filename: item.imageFilename, contentMode: .fit)
                .frame(maxWidth: photoSpace?.width ?? .infinity, maxHeight: photoSpace?.height ?? .infinity)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { onSpaceChange($0) }
                .accessibilityElement()
                .accessibilityLabel("\(title), \(item.dateCreated.toMediumString())")
                .accessibilityAddTraits(.isImage)
            Text(item.dateCreated.toMediumString())
                .font(.caption)
        }
        // At the largest text sizes the captions would leave no room for the photos.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .padding(8)
    }
}
