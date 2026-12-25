import BlazeDB
import SwiftUI

struct EntryList: View {
    @Environment(\.blazeDBClient) private var db
    @State private var failure: String?

    /// Loads the entries, and again after every write, wherever in the app it happens.
    @BlazeStorableQuery private var entries: [Entry]

    private let mood: Mood?
    private let search: String
    private let open: (Entry) -> Void

    init(mood: Mood?, search: String, open: @escaping (Entry) -> Void) {
        self.mood = mood
        self.search = search
        self.open = open
        _entries = if let mood {
            BlazeStorableQuery(
                kind: Entry.self, where: "mood", equals: .string(mood.rawValue), sortBy: "date", descending: true
            )
        } else {
            BlazeStorableQuery(kind: Entry.self, sortBy: "date", descending: true)
        }
    }

    /// Queries compare text exactly. Searching here also finds "Café" for "cafe".
    private var found: [Entry] {
        search.isEmpty ? entries : entries.filter {
            $0.title.localizedStandardContains(search) || $0.text.localizedStandardContains(search)
        }
    }

    var body: some View {
        List(found) { entry in
            Button { open(entry) } label: { EntryRow(entry: entry) }
                .buttonStyle(.plain)
                .listRowBackground(Rectangle().fill(.thinMaterial))
                .swipeActions {
                    Button("Delete", systemImage: "trash", role: .destructive) {
                        write { try $0.delete(entry) }
                    }
                }
        }
        .scrollContentBackground(.hidden)
        .background {
            LinearGradient(colors: [.orange.opacity(0.35), .indigo.opacity(0.35)], startPoint: .topLeading, endPoint: .bottomTrailing)
                .ignoresSafeArea()
        }
        .overlay {
            if let error = $entries.error {
                ContentUnavailableView(
                    "Could Not Load", systemImage: "exclamationmark.triangle", description: Text(error.localizedDescription)
                )
            } else if !search.isEmpty, found.isEmpty {
                ContentUnavailableView.search(text: search)
            } else if entries.isEmpty {
                ContentUnavailableView {
                    Label("No Entries", systemImage: mood?.symbol ?? "book.closed")
                } actions: {
                    if mood == nil {
                        Button("Add Examples") { write { try $0.put(Entry.examples) } }
                    }
                }
            }
        }
        .failureAlert($failure)
    }

    private func write(_ action: (BlazeDBClient) throws -> Void) {
        guard let db else { return }
        do { try action(db) } catch { failure = error.localizedDescription }
    }
}

private struct EntryRow: View {
    let entry: Entry

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: entry.mood.symbol)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(entry.mood.color)
                .font(.title2)
                .frame(width: 34)
                .accessibilityLabel(entry.mood.name)
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.title.isEmpty ? "Untitled" : entry.title)
                    .font(.headline)
                Text(entry.text)
                    .lineLimit(2)
                    .foregroundStyle(.secondary)
                Text(entry.date, format: .dateTime.weekday(.wide).day().month())
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect) // the whole row can be tapped, not only its text
    }
}

extension View {
    /// Shows why a write failed, for example because the disk is full.
    func failureAlert(_ message: Binding<String?>) -> some View {
        alert(
            "Not Saved",
            isPresented: Binding(get: { message.wrappedValue != nil }, set: { if !$0 { message.wrappedValue = nil } })
        ) {} message: {
            Text(message.wrappedValue ?? "")
        }
    }
}
