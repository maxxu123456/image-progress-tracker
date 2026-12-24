import SwiftUI
import SwiftData

struct AddingGroupForm: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @State private var groupName = ""
    @State private var icon = Symbols.defaultSymbol
    @State private var showingError = false

    var body: some View {
        NavigationStack {
            Form {
                HStack {
                    Spacer()
                    Image(systemName: icon)
                        .font(.largeTitle)
                    Spacer()
                }

                Section("Group Name") {
                    TextField("Enter name", text: $groupName)
                }
                Section("Icon") {
                    SymbolsPicker(icon: $icon)
                }
            }
            .navigationTitle("Add Group")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        modelContext.insert(TrackerGroup(name: TrackerGroup.exportableName(groupName), icon: icon))
                        do {
                            try modelContext.save()
                            dismiss()
                        } catch {
                            modelContext.rollback()
                            showingError = true
                        }
                    }
                    // Same rule the collection file format enforces on export/import.
                    .disabled(!CollectionArchiveFormat.isNonBlankName(groupName))
                }
            }
            .alert("Couldn't Save the Group", isPresented: $showingError) {
                Button("OK") {}
            } message: {
                Text("Free up some storage on this iPhone, then try again.")
            }
        }
    }
}
