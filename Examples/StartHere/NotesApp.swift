// The app sample in README.md, word for word, but without @main: main.swift is the entry point here.
#if canImport(SwiftUI)
import SwiftUI
import BlazeDB

struct NotesApp: App {
    private let database = Result {
        try BlazeDB.open(name: "notes", password: DatabasePassword.loadOrCreate())
    }

    var body: some Scene {
        WindowGroup {
            switch database {
            case .success(let db):
                NotesView().blazeDBEnvironment(db)
            case .failure(let error):
                Text("Could not open your notes: \(error.localizedDescription)")
            }
        }
    }
}
#endif
