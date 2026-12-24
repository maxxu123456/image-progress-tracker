import SwiftUI
import SwiftData

struct ItemView: View {
    let item: TrackerItem
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// This photo alone, to notice when it is deleted from another window.
    @Query private var stored: [TrackerItem]
    @State private var isEditingNote = false
    /// Notes are edited here and written to the model once, so typing does
    /// not re-run every live @Query in the navigation stack per keystroke.
    @State private var noteDraft = ""
    @State private var showingSavedPopup = false
    @State private var showingSaveToPhotosError = false
    @State private var showingNoteError = false
    @State private var isZoomed = false
    @FocusState private var noteFieldFocused: Bool

    init(item: TrackerItem) {
        self.item = item
        let id = item.id
        _stored = Query(filter: #Predicate<TrackerItem> { $0.id == id })
    }

    var body: some View {
        ZoomablePhoto(
            filename: item.imageFilename,
            accessibilityLabel: "Photo from \(item.dateCreated.toMediumString())",
            isZoomed: $isZoomed
        )
        .safeAreaInset(edge: .bottom, spacing: 8) {
            // Faded rather than removed while zoomed: removing it would resize
            // the photo in the middle of a pinch.
            note
                .opacity(isZoomed && !isEditingNote ? 0 : 1)
                .allowsHitTesting(!isZoomed || isEditingNote)
                .animation(.easeOut(duration: 0.15), value: isZoomed)
        }
        .onDisappear { commitNote() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { commitNote() }
        }
        .onChange(of: horizontalSizeClass) {
            // Folding the iPhone Duo can drop the keyboard in the middle of a note.
            if isEditingNote { noteFieldFocused = true }
        }
        .onChange(of: stored.isEmpty) { _, isDeleted in
            if isDeleted { dismiss() }
        }
        .saveToPhotosErrorAlert(isPresented: $showingSaveToPhotosError)
        .alert("Couldn't Save the Note", isPresented: $showingNoteError) {
            Button("OK") {}
        } message: {
            Text("Free up some storage on this iPhone, then save the note again.")
        }
        .overlay {
            if showingSavedPopup {
                savedPopup
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }
        }
        .navigationTitle(item.dateCreated.toMediumString())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(isEditingNote ? "Done Editing Note" : "Edit Note", systemImage: isEditingNote ? "checkmark.circle.fill" : "pencil") {
                    if isEditingNote {
                        // Finishing edit — save, and stay in the editor if that failed.
                        guard commitNote() else {
                            showingNoteError = true
                            return
                        }
                    } else {
                        noteDraft = item.notes
                    }
                    withAnimation {
                        isEditingNote.toggle()
                    }
                    if isEditingNote {
                        noteFieldFocused = true
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Save to Photos", systemImage: "arrow.down.circle") {
                    ImageSaver().saveToPhotoLibrary(filename: item.imageFilename, creationDate: item.dateCreated) { success in
                        guard success else {
                            showingSaveToPhotosError = true
                            return
                        }
                        withAnimation { showingSavedPopup = true }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            withAnimation { showingSavedPopup = false }
                        }
                    }
                }
            }
        }
    }

    /// The note, always on screen under the photo; a long one scrolls in place.
    @ViewBuilder
    private var note: some View {
        if isEditingNote {
            TextField("Add a note", text: $noteDraft, axis: .vertical)
                .focused($noteFieldFocused)
                .lineLimit(1...5)
                .padding(12)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.accentColor, lineWidth: 2)
                )
                .padding([.horizontal, .bottom])
        } else if !item.notes.isEmpty {
            ViewThatFits(in: .vertical) {
                noteText
                ScrollView { noteText }
            }
            .frame(maxHeight: 140)
            .fixedSize(horizontal: false, vertical: true)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .padding([.horizontal, .bottom])
        }
    }

    private var noteText: some View {
        Text(item.notes)
            .font(.body)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
    }

    /// Writes the draft back while editing (checkmark, leaving the screen, or
    /// the app moving to the background).
    @discardableResult
    private func commitNote() -> Bool {
        guard item.modelContext != nil, isEditingNote, noteDraft != item.notes || modelContext.hasChanges else { return true }
        item.notes = noteDraft
        do {
            try modelContext.save()
            return true
        } catch {
            return false
        }
    }

    private var savedPopup: some View {
        VStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 36))
                .foregroundStyle(.green)
            Text("Saved to Library")
                .font(.subheadline.weight(.medium))
        }
        .padding(20)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
}
