# Journal

A small journal app for iPhone, made with SwiftUI and BlazeDB. What you write is encrypted on the device.

<img src="../../Docs/Assets/journal-example.webp" width="560" alt="The list of journal entries, in light and in dark mode">

## Run it

1. Clone the repository:

   ```bash
   git clone https://github.com/Mikedan37/BlazeDB.git
   ```

2. Open `BlazeDB/Examples/JournalApp/JournalApp.xcodeproj` in Xcode 16.3 or later.
3. Choose an iPhone simulator with iOS 17 or later, and press Run.

There is nothing to set up, no account and no key. Tap **Add Examples** to fill the empty journal. For your own iPhone, choose your team under **Signing & Capabilities** first.

## Where to look

| How to… | File |
|---|---|
| Store your own type, without a schema | [Entry.swift](JournalApp/Entry.swift) |
| Create and open an encrypted database | [JournalDatabase.swift](JournalApp/JournalDatabase.swift) |
| Make a random password and keep it in the Keychain | [DatabasePassword.swift](JournalApp/DatabasePassword.swift) |
| Hand the database to your views | [JournalApp.swift](JournalApp/JournalApp.swift) |
| Show a list that updates itself, sort it, filter it, search it, delete from it | [EntryList.swift](JournalApp/EntryList.swift) |
| Add and change an entry, and say so when saving fails | [EntryEditor.swift](JournalApp/EntryEditor.swift) |
| Handle a database that does not open | [OpenFailedView.swift](JournalApp/OpenFailedView.swift) |

The parts that use BlazeDB are short:

```swift
let db = try BlazeDB.open(name: "journal", password: DatabasePassword.loadOrCreate())

try db.put(entry)     // adds it, or replaces the one with the same id
try db.delete(entry)

@BlazeStorableQuery(kind: Entry.self, sortBy: "date", descending: true)
private var entries: [Entry]    // loads again after every change
```

## See that it is encrypted

Run the app in the simulator, add the examples, and look for one of them in the files:

```bash
cd "$(xcrun simctl get_app_container booted dev.blazedb.example.journal data)/Library/Application Support/BlazeDB"
ls
grep -a -c "harbor" journal.*
```

Every file has 0 matches, although "Café by the harbor" is in the list. Your text cannot be read in these files. The ids of the entries can, and so can how many there are.

## Good to know

- **Without the password, the entries cannot be read again.** It exists only in the Keychain of this device. A backup that you restore to a new device brings the files, but not the password. The app then says "Journal Locked". "Start a New Journal" keeps the old files under another name.
- **Every query reads all entries.** That is fine for a journal. For very large collections, measure first.
- **Queries compare text exactly**, so the app searches in Swift. That way "cafe" also finds "Café".
- The app needs iOS 17 for some of its SwiftUI views. BlazeDB itself works from iOS 15.
- It uses the BlazeDB code from your clone. In your own app, [add the package](../../README.md#install) instead.
