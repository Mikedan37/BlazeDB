import BlazeDB
import SwiftUI

/// One journal entry. `BlazeStorable` is `Codable` plus an `id`. There is no schema to write.
struct Entry: BlazeStorable {
    var id = UUID()
    var date = Date()
    var title = ""
    var text = ""
    var mood = Mood.sunny
}

enum Mood: String, Codable, CaseIterable {
    case sunny, cloudy, stormy

    var name: String { rawValue.capitalized }

    var symbol: String {
        switch self {
        case .sunny: "sun.max.fill"
        case .cloudy: "cloud.sun.fill"
        case .stormy: "cloud.bolt.rain.fill"
        }
    }

    var color: Color {
        switch self {
        case .sunny: .orange
        case .cloudy: .teal
        case .stormy: .indigo
        }
    }
}
