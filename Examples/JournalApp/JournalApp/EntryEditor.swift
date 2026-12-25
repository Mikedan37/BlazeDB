import BlazeDB
import SwiftUI

struct EntryEditor: View {
    @Environment(\.blazeDBClient) private var db
    @Environment(\.dismiss) private var dismiss
    @State var entry: Entry
    @State private var failure: String?

    private var isEmpty: Bool {
        (entry.title + entry.text).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $entry.title)
                        .font(.title3.bold())
                    TextField("What happened?", text: $entry.text, axis: .vertical)
                        .lineLimit(8...)
                }
                Section {
                    Picker("Mood", selection: $entry.mood) {
                        ForEach(Mood.allCases, id: \.self) { mood in
                            Label(mood.name, systemImage: mood.symbol).tag(mood)
                        }
                    }
                    DatePicker("Day", selection: $entry.date, displayedComponents: .date)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save).disabled(isEmpty)
                }
            }
        }
        .failureAlert($failure)
    }

    /// `put` adds the entry, or replaces the one with the same id. When it returns, the entry is on disk.
    private func save() {
        guard let db else { return }
        do {
            try db.put(entry)
            dismiss()
        } catch {
            failure = error.localizedDescription
        }
    }
}
