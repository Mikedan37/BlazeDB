// The SwiftUI sample in README.md, word for word.
#if canImport(SwiftUI)
import SwiftUI
import BlazeDB

struct NotesView: View {
    @Environment(\.blazeDBClient) private var db
    @BlazeStorableQuery(kind: Note.self) private var notes: [Note]

    var body: some View {
        List {
            Button("Add a note") {
                _ = try? db?.put(Note(title: "New note", body: ""))
            }
            ForEach(notes) { note in
                Text(note.title)
            }
        }
    }
}
#endif
