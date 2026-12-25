import SwiftUI

/// Opening can fail, for example when a backup was restored to a new device: the file comes along,
/// its password in the Keychain does not.
struct OpenFailedView: View {
    let open: (_ startNew: Bool) -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Journal Locked", systemImage: "lock.fill")
        } description: {
            Text("If it came from another device, its key stayed there.")
        } actions: {
            Button("Try Again") { open(false) }
            Button("Start a New Journal") { open(true) }
        }
    }
}
