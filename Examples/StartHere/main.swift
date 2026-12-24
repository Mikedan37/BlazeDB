// The first sample in README.md, word for word. Scripts/check-readme-sample-coverage.sh compares them.
import Foundation
import BlazeDB

struct Note: BlazeStorable {
    var id = UUID()
    var title: String
    var body: String
}

// Creates the encrypted file on first use. A password needs 12 or more characters
// with upper and lower case letters and a number.
let db = try BlazeDB.open(name: "demo", password: "Example-Passw0rd")

var note = Note(title: "Groceries", body: "Milk")
try db.put(note)                                  // save

note.body = "Milk and eggs"
try db.put(note)                                  // update: same id, new content

let groceries: [Note] = try db.query("note")      // find: the type name in lower case
    .where("title", equals: "Groceries")
    .all()
print(groceries.map(\.body))

let same: Note? = try db.get("note:\(note.id)")   // load one by id
print(same?.body ?? "not found")

try db.delete(note)                               // remove
try db.close()
