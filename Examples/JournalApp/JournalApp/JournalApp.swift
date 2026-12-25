import BlazeDB
import SwiftUI

@main
struct JournalApp: App {
    @State private var database = Result { try JournalDatabase.open() }

    var body: some Scene {
        WindowGroup {
            switch database {
            case .success(let db):
                JournalView()
                    .blazeDBEnvironment(db)
            case .failure:
                OpenFailedView { startNew in
                    database = Result {
                        if startNew { try JournalDatabase.setAside() }
                        return try JournalDatabase.open()
                    }
                }
            }
        }
    }
}
