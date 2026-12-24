import SwiftUI

struct CompareView: View {
    private enum Mode: Hashable { case sideBySide, slider }

    @Environment(\.dismiss) private var dismiss
    /// Newest first.
    private let sortedItems: [TrackerItem]
    @State private var selected: [TrackerItem]
    @State private var selectingImages = false
    @State private var mode = Mode.sideBySide
    // The slider's state, kept here so a look at the other view does not reset it.
    /// 0 shows only the earlier photo, 1 only the later one.
    @State private var amount = 0.5
    @State private var linesUp = true
    @State private var match: PhotoMatch?

    init(items newestFirst: [TrackerItem]) {
        self.sortedItems = newestFirst
        if newestFirst.count >= 2 {
            _selected = State(initialValue: [newestFirst[1], newestFirst[0]])
        } else {
            _selected = State(initialValue: [])
        }
    }

    var body: some View {
        GeometryReader { proxy in
            if selected.count == 2 {
                // There only while an iPhone Duo is partly folded.
                let fold = proxy.reservedRegions(kind: .division).first(where: \.isActive)?.frame
                switch mode {
                case .sideBySide:
                    SideBySideCompare(before: selected[0], after: selected[1], size: proxy.size, fold: fold) { modePicker }
                case .slider:
                    SliderCompare(before: selected[0], after: selected[1], size: proxy.size, fold: fold,
                                  amount: $amount, linesUp: $linesUp, match: $match) { modePicker }
                }
            }
        }
        // At the largest text sizes the captions would leave no room for the photos.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .navigationTitle("Compare")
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

    private var modePicker: some View {
        Picker("View", selection: $mode) {
            Text("Side by Side").tag(Mode.sideBySide)
            Text("Slider").tag(Mode.slider)
        }
        .pickerStyle(.segmented)
        .frame(maxWidth: 320)
        .padding(.horizontal)
        .padding(.bottom, 8)
    }
}

private func daysApart(_ before: TrackerItem, _ after: TrackerItem) -> String {
    let days = before.dateCreated.daysBetween(after.dateCreated)
    return days == 1 ? "1 day apart" : "\(days) days apart"
}

private extension CGRect {
    /// A fold running from top to bottom, with a half on each side.
    var isUpright: Bool { height > width }
}

/// Where the later photo of a pair goes to match the earlier one: nil when nothing fits better.
private struct PhotoMatch {
    let filenames: [String]
    let placement: PhotoPlacement?
}

/// The two photos next to each other, half the width each.
private struct SideBySideCompare<Footer: View>: View {
    let before: TrackerItem
    let after: TrackerItem
    let size: CGSize
    let fold: CGRect?
    @ViewBuilder let footer: Footer

    var body: some View {
        // Partly folded, each photo keeps to its own side of the fold, or both to the half above it.
        let sides = fold.flatMap { $0.isUpright ? $0 : nil } ?? CGRect(x: size.width / 2, y: 0, width: 0, height: 0)
        let left = sides.minX, right = size.width - sides.maxX
        // Partly folded, the halves differ. Both photos take the narrower one's
        // width, or the same subject would look bigger on one side.
        let width = min(left, right)
        let above = fold.flatMap { $0.isUpright ? nil : $0 }
        VStack(spacing: 0) {
            VStack {
                // Touching, unless the fold is between them.
                HStack(spacing: 0) {
                    pane("Before", before)
                        .frame(width: width, alignment: sides.width > 0 ? .center : .trailing)
                        .frame(width: left)
                    Color.clear.frame(width: sides.width, height: 0)
                    pane("After", after)
                        .frame(width: width, alignment: sides.width > 0 ? .center : .leading)
                        .frame(width: right)
                }
                Text(daysApart(before, after))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
                    .frame(width: left)
                    .frame(maxWidth: .infinity, alignment: sides.width > 0 ? .leading : .center)
            }
            .frame(maxHeight: above == nil ? .infinity : above?.minY)
            if let above {
                Color.clear.frame(height: above.height)
                Spacer()
            }
            footer
                .frame(width: sides.width > 0 ? right : nil)
                .frame(maxWidth: .infinity, alignment: sides.width > 0 ? .trailing : .center)
        }
    }

    private func pane(_ title: String, _ item: TrackerItem) -> some View {
        VStack {
            Text(title)
                .font(.headline)
            // Square corners, so the two photos meet along one clean edge.
            AsyncThumbnail(filename: item.imageFilename, contentMode: .fit, cornerRadius: 0)
                .accessibilityElement()
                .accessibilityLabel("\(title), \(item.dateCreated.toMediumString())")
                .accessibilityAddTraits(.isImage)
            Text(item.dateCreated.toMediumString())
                .font(.caption)
        }
    }
}

/// One photo on top of the other, with a slider that fades between them.
private struct SliderCompare<Footer: View>: View {
    let before: TrackerItem
    let after: TrackerItem
    let size: CGSize
    let fold: CGRect?
    @Binding var amount: Double
    @Binding var linesUp: Bool
    @Binding var match: PhotoMatch?
    @ViewBuilder let footer: Footer

    private var filenames: [String] { [before.imageFilename, after.imageFilename] }
    /// Nil also while the search for this pair is still running.
    private var linedUp: PhotoPlacement? { match?.filenames == filenames ? match?.placement : nil }

    var body: some View {
        // Beside the photo when there is width to spare, so the photo gets the full height.
        let isBeside = fold?.isUpright ?? (size.width > size.height)
        let layout = isBeside ? AnyLayout(HStackLayout(spacing: fold?.width ?? 0)) : AnyLayout(VStackLayout(spacing: fold?.height ?? 12))
        layout {
            BlendedPhotos(before: before.imageFilename, after: after.imageFilename, amount: amount, placement: linesUp ? linedUp : nil)
                .accessibilityElement()
                .accessibilityLabel("The photos from \(before.dateCreated.toMediumString()) and \(after.dateCreated.toMediumString()), one on top of the other")
                .accessibilityAddTraits(.isImage)
                .padding(.horizontal, 8)
                .frame(maxWidth: isBeside ? fold?.minX ?? .infinity : .infinity, maxHeight: isBeside ? .infinity : fold?.minY ?? .infinity)
                // Exactly up to the fold, or the controls would start on it.
                .frame(width: isBeside ? fold?.minX : nil)
            VStack(spacing: 16) {
                controls
                if fold != nil, !isBeside { Spacer(minLength: 0) }
                footer
            }
            .frame(maxWidth: isBeside && fold == nil ? 320 : .infinity)
        }
        .task(id: filenames) {
            guard match?.filenames != filenames else { return }
            let found = await Self.lineUp(before: before.imageFilename, after: after.imageFilename)
            guard !Task.isCancelled else { return }
            withAnimation { match = PhotoMatch(filenames: filenames, placement: found) }
        }
    }

    private var controls: some View {
        VStack(spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                caption("Before", before, alignment: .leading)
                Spacer()
                Text(daysApart(before, after))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                caption("After", after, alignment: .trailing)
            }
            Slider(value: $amount)
                .accessibilityLabel("Fade from Before to After")
                .accessibilityValue("\(Int((amount * 100).rounded())) percent After")
            Toggle("Line Up Photos", systemImage: "viewfinder", isOn: $linesUp.animation())
                .toggleStyle(.button)
                // Its place is kept, or the photo would change size once the search is done.
                .opacity(linedUp == nil ? 0 : 1)
                .disabled(linedUp == nil)
                .accessibilityHidden(linedUp == nil)
        }
        .frame(maxWidth: 420)
        .padding(.horizontal, 20)
    }

    private func caption(_ title: String, _ item: TrackerItem, alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 2) {
            Text(title)
                .font(.headline)
            Text(item.dateCreated.toMediumString())
                .font(.caption)
                .multilineTextAlignment(alignment == .trailing ? .trailing : .leading)
        }
    }

    private static func lineUp(before: String, after: String) async -> PhotoPlacement? {
        let box = CGSize(width: 1008, height: 1008)
        async let first = ImageStore.loadThumbnail(filename: before, box: box, contentMode: .fit)
        async let second = ImageStore.loadThumbnail(filename: after, box: box, contentMode: .fit)
        guard let first = await first.cgImage, let second = await second.cgImage, !Task.isCancelled else { return nil }
        return await Task.detached(priority: .userInitiated) { await PhotoAligner.placement(of: second, over: first) }.value
    }
}

/// Draws the later photo over the earlier one, in the earlier one's frame.
private struct BlendedPhotos: View {
    let before: String
    let after: String
    let amount: Double
    let placement: PhotoPlacement?

    @Environment(\.displayScale) private var displayScale
    @State private var images: (names: [String], before: UIImage, after: UIImage)?
    /// In pixels, rounded so folding or turning the phone does not reload every frame.
    @State private var box = CGSize.zero

    var body: some View {
        Color.clear
            .overlay {
                if let images, images.names == [before, after] {
                    blend(images.before, images.after)
                } else {
                    ProgressView()
                }
            }
            .onGeometryChange(for: CGSize.self) { proxy in
                CGSize(width: (proxy.size.width / 64).rounded(.up) * 64, height: (proxy.size.height / 64).rounded(.up) * 64)
            } action: { box = CGSize(width: $0.width * displayScale, height: $0.height * displayScale) }
            .task(id: Request(names: [before, after], box: box)) {
                guard box.width > 0, box.height > 0 else { return }
                async let first = ImageStore.loadThumbnail(filename: before, box: box, contentMode: .fit)
                async let second = ImageStore.loadThumbnail(filename: after, box: box, contentMode: .fit)
                let loaded = await (first, second)
                guard !Task.isCancelled else { return }
                images = ([before, after], loaded.0, loaded.1)
            }
    }

    private func blend(_ before: UIImage, _ after: UIImage) -> some View {
        GeometryReader { proxy in
            let rect = (placement ?? .fitted(after.size, over: before.size)).rect(of: after.size, over: proxy.size)
            ZStack(alignment: .topLeading) {
                // Where the later photo does not reach, the earlier one fades away with the slider.
                Image(uiImage: before)
                    .resizable()
                    .opacity(1 - amount)
                ZStack(alignment: .topLeading) {
                    Image(uiImage: before)
                        .resizable()
                    Image(uiImage: after)
                        .resizable()
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                        .opacity(amount)
                }
                .mask(alignment: .topLeading) {
                    Rectangle()
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                }
            }
        }
        .aspectRatio(before.size.width / max(before.size.height, 1), contentMode: .fit)
        .clipped()
    }

    private struct Request: Equatable {
        let names: [String]
        let box: CGSize
    }
}
