import SwiftUI

struct JournalView: View {
    @State private var search = ""
    @State private var mood: Mood?
    @State private var openEntry: Entry?

    var body: some View {
        NavigationStack {
            EntryList(mood: mood, search: search) { openEntry = $0 }
                .id(mood) // another filter is another query
                .navigationTitle("Journal")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Menu("Mood", systemImage: mood?.symbol ?? "line.3.horizontal.decrease") {
                            Picker("Mood", selection: $mood) {
                                Label("All", systemImage: "book").tag(Mood?.none)
                                ForEach(Mood.allCases, id: \.self) { mood in
                                    Label(mood.name, systemImage: mood.symbol).tag(Mood?.some(mood))
                                }
                            }
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("New Entry", systemImage: "square.and.pencil") { openEntry = Entry() }
                    }
                }
        }
        .searchable(text: $search)
        .sheet(item: $openEntry) { EntryEditor(entry: $0) }
    }
}
