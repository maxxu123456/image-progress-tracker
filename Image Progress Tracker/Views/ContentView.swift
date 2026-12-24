import SwiftUI
import SwiftData

struct ContentView: View {
    /// What happened to PictureTrack 1.0.1's data at launch.
    let legacyImport: LegacyImport.Outcome
    /// By name the way Finder and Files do it: "Week 2" before "Week 10", capitals ignored.
    @Query(sort: [SortDescriptor(\TrackerGroup.name, comparator: .localizedStandard)]) private var groups: [TrackerGroup]
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    /// The open group's id. Scene storage, so the open collection survives the
    /// scene being rebuilt (fold/unfold, multitasking resizes, relaunch).
    @SceneStorage("selectedGroupID") private var selectedGroupID: String?
    @State private var addingGroup = false
    @State private var showingInfo = false
    @State private var showingImporter = false
    @State private var isImportingCollection = false
    /// Files waiting to import; several can arrive at once (AirDrop, or opening
    /// another while one is still importing), and each is imported in turn.
    @State private var pendingImports: [URL] = []
    @State private var showingTransferError = false
    @State private var transferErrorMessage = ""
    @State private var legacyImportMessage: String?
    @State private var groupToDelete: TrackerGroup?
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    /// Taller than wide with room for two columns: the open iPhone Duo held upright.
    @State private var isUpright = false

    private var selectedGroup: TrackerGroup? {
        guard let selectedGroupID else { return nil }
        return groups.first { $0.id == selectedGroupID }
    }

    var body: some View {
        // Collapses to a single stack on compact widths (the outer display,
        // other iPhones); shows groups beside the open group on the inner display.
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
        } detail: {
            if let group = selectedGroup {
                NavigationStack {
                    ItemsView(group: group)
                }
                .id(group.id)
            } else {
                Group {
                    if groups.isEmpty {
                        // Not blank: held upright, the open iPhone Duo can hide the sidebar.
                        ContentUnavailableView {
                            Label("Track Your Progress", systemImage: "photo.stack")
                        } description: {
                            Text("Add a group, then add photos to it over time and compare them.")
                        } actions: {
                            Button("Add Group") { addingGroup = true }
                        }
                    } else {
                        ContentUnavailableView(
                            "No Group Selected",
                            systemImage: "folder",
                            description: Text("Choose a Group to see its photos.")
                        )
                    }
                }
                // On one column this page is what starts to slide in when a group is
                // opened, before the group takes its place. Without a title the bar
                // would be measured as empty, and only grow, pushing the photos
                // down, once the slide ends. The title itself is not shown.
                .navigationTitle("PictureTrack")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
                    }
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onGeometryChange(for: Bool.self) { proxy in
            // With the safe area, or the keyboard would make an upright screen
            // look sideways and slide the groups over the note being typed.
            let edges = proxy.safeAreaInsets
            return proxy.size.height + edges.top + edges.bottom > proxy.size.width + edges.leading + edges.trailing
        } action: { isUpright = $0 }
        // Upright, the groups slide over the photos: show them to choose one, then
        // get them out of the way. Sideways there is room for both.
        // Runs on every turn and every choice, because the system hides the list
        // itself when the phone is turned upright, even with nothing chosen yet.
        .onChange(of: isUpright, initial: true) { updateColumns() }
        .onChange(of: selectedGroup?.id) { updateColumns() }
        .onChange(of: groups.isEmpty) { updateColumns() }
        .onChange(of: scenePhase) { updateColumns() }
        // A remembered group that no longer exists would open a dead end.
        .onChange(of: selectedGroup == nil, initial: true) { _, isMissing in
            if isMissing { selectedGroupID = nil }
        }
        .sheet(isPresented: $addingGroup) {
            AddingGroupForm()
        }
        .sheet(isPresented: $showingInfo) {
            Info()
        }
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: [.pictureTrackCollection]
        ) { result in
            switch result {
            case .success(let url):
                importCollection(from: url)
            case .failure(let error):
                guard !FileTransferErrorHelper.isUserCancelled(error) else { return }
                transferErrorMessage = error.localizedDescription
                showingTransferError = true
            }
        }
        // Files, AirDrop, Mail: the system hands over a .ptcollection the app owns.
        .onOpenURL { url in
            importCollection(from: url)
        }
        .alert("Collection Transfer", isPresented: $showingTransferError) {
            Button("OK") {}
        } message: {
            Text(transferErrorMessage)
        }
        .overlay {
            if isImportingCollection {
                progressOverlay(title: "Importing Collection…")
            }
        }
        .alert("Your Earlier Photos", isPresented: Binding { legacyImportMessage != nil } set: { if !$0 { legacyImportMessage = nil } }) {
            Button("OK") {}
        } message: {
            Text(legacyImportMessage ?? "")
        }
        .task {
            reportLegacyImport()
            if await CollectionArchiveService.recoverInterruptedImports(container: modelContext.container) {
                transferErrorMessage = "The last import didn't finish, so nothing was added. Please import the file again."
                showingTransferError = true
            }
        }
    }

    private func updateColumns() {
        // In the background the system lays the app out in every orientation for the
        // app switcher; following those would leave the groups shown or hidden at random.
        guard scenePhase == .active else { return }
        let hasNothingToChoose = selectedGroup != nil || groups.isEmpty
        withAnimation { columnVisibility = isUpright && hasNothingToChoose ? .detailOnly : .all }
    }

    private var sidebar: some View {
        Group {
            if groups.isEmpty {
                ContentUnavailableView(
                    "No Groups",
                    systemImage: "folder.badge.plus",
                    description: Text("Add a Group using the button below.")
                )
            } else {
                List(selection: $selectedGroupID) {
                    ForEach(groups, id: \.id) { group in
                        NavigationLink(value: group.id) {
                            GroupRow(group: group)
                        }
                        // Never on a full swipe, and only after asking: the photos
                        // may exist nowhere else.
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button("Delete", systemImage: "trash") { groupToDelete = group }
                                .tint(.red)
                        }
                        // On the row, so the question points at the group it is about.
                        .confirmationDialog(
                            "Delete Group?",
                            isPresented: Binding { groupToDelete?.id == group.id } set: { if !$0 { groupToDelete = nil } },
                            titleVisibility: .visible
                        ) {
                            Button("Delete", role: .destructive) { delete(group) }
                        } message: {
                            Text(deletionWarning(for: group))
                        }
                    }
                }
            }

        }
        .safeAreaInset(edge: .bottom) {
            Button {
                addingGroup = true
            } label: {
                Label("Add Group", systemImage: "folder.badge.plus")
                    .bold()
            }
            .buttonStyle(.glass)
            .padding()
        }
        // The only keyboard is the note editor's, in the other column.
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .navigationTitle("Groups")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("Information", systemImage: "info.circle") { showingInfo = true }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Import Collection", systemImage: "square.and.arrow.down") {
                    showingImporter = true
                }
                .disabled(isImportingCollection)
            }
        }
    }

    /// A second window must not repeat what the first one said.
    private static var hasReportedRecovery = false

    /// Silent when everything came across, which is the normal case.
    private func reportLegacyImport() {
        var outcome = legacyImport
        if outcome == .failed {
            // The old file may only have been locked while the phone was; it is not now.
            outcome = Library.importLegacyData(into: modelContext.container)
        }
        switch outcome {
        case .failed:
            legacyImportMessage = "PictureTrack couldn't bring over the photos from your previous version yet. They're still on this iPhone. Free up some storage, then close and reopen the app."
        case .imported(_, _, let recovered) where recovered > 0 && !Self.hasReportedRecovery:
            Self.hasReportedRecovery = true
            legacyImportMessage = "Some photos from your previous version had lost their group. They're in a new group called \(LegacyImport.recoveredGroupName)."
        case .imported, .nothingToImport:
            break
        }
    }

    private func deletionWarning(for group: TrackerGroup) -> String {
        let count = group.items.count
        guard count > 0 else { return "“\(group.name)” has no photos." }
        return "“\(group.name)” and its \(count == 1 ? "photo" : "\(count) photos") will be deleted from PictureTrack. This can't be undone."
    }

    private func delete(_ group: TrackerGroup) {
        guard group.modelContext != nil else { return }
        let filenames = group.items.map(\.imageFilename)
        if group.id == selectedGroupID {
            selectedGroupID = nil
        }
        modelContext.delete(group)
        do {
            try modelContext.save()
            // Deliberately synchronous: the rows are already gone, so if the
            // process died before a deferred cleanup ran, these files would be
            // orphaned in Documents forever (nothing sweeps for them).
            for filename in filenames {
                ImageStore.deleteImage(filename: filename)
            }
        } catch {
            // Model delete failed; image files preserved. Undo the pending
            // delete too, or a later save would commit it and orphan them.
            modelContext.rollback()
        }
    }

    private func importCollection(from url: URL) {
        pendingImports.append(url)
        guard !isImportingCollection else { return }
        isImportingCollection = true

        Task { @MainActor in
            // Lets a long import finish if the user switches apps.
            let backgroundActivity = BackgroundActivity(name: "Import Collection")
            defer { backgroundActivity.end() }

            var failures: [String] = []
            while !pendingImports.isEmpty {
                let next = pendingImports.removeFirst()
                do {
                    try await CollectionArchiveService.importCollection(from: next, container: modelContext.container)
                } catch {
                    failures.append(error.localizedDescription)
                }
                // The app does not expose Documents, so an Inbox copy is useless
                // to the user once the import has been attempted either way.
                CollectionArchiveService.removeInboxCopy(at: next)
            }
            isImportingCollection = false
            if !failures.isEmpty {
                transferErrorMessage = failures.joined(separator: "\n\n")
                showingTransferError = true
            }
        }
    }

    @ViewBuilder
    private func progressOverlay(title: String) -> some View {
        ZStack {
            Color.black.opacity(0.15)
                .ignoresSafeArea()

            // This overlay spans both columns, so on a partly folded iPhone Duo
            // its center is the hinge; keep the card on the leading side, or above
            // the hinge when the phone is turned.
            GeometryReader { proxy in
                let fold = proxy.reservedRegions(kind: .division).first(where: \.isActive)?.frame
                let foldIsVertical = fold.map { $0.height > $0.width } ?? false
                VStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.large)
                    Text(title)
                        .font(.headline)
                }
                .padding(24)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
                .frame(
                    width: foldIsVertical ? max(fold?.minX ?? 0, 0) : proxy.size.width,
                    height: fold == nil || foldIsVertical ? proxy.size.height : max(fold?.minY ?? 0, 0)
                )
            }
        }
    }
}

/// A UIKit background task for the lifetime of some work, ended exactly once
/// (by the caller, or by the system's expiration handler).
@MainActor
private final class BackgroundActivity {
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    init(name: String) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            self?.end()
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}

/// One sidebar row. Reads only its own group's items, so editing a photo's
/// notes in one group does not re-render the whole list.
private struct GroupRow: View {
    let group: TrackerGroup

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        // Side by side, the largest text sizes break both in the middle of a word.
        let labels = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
        HStack {
            Image(systemName: group.icon)
            labels {
                Text(group.name)
                Text(group.items.count == 1 ? "1 item" : "\(group.items.count) items")
                    .fontWeight(.light)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
