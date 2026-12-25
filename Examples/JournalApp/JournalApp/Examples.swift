import Foundation

extension Entry {
    /// For the button in an empty journal, so there is something to search and filter.
    static var examples: [Entry] {
        [
            example(0, .sunny, "Café by the harbor", "Wrote for an hour before anyone else was up. The best coffee of the trip."),
            example(1, .cloudy, "Long train home", "Finished the book somewhere after Lisbon and watched the coast for the rest of it."),
            example(3, .stormy, "Missed the deadline", "We said Friday and it will be Tuesday. I should have asked for help on Monday."),
            example(4, .sunny, "Mara said yes", "She starts in March. Do not tell anyone at work until the contract is signed."),
            example(7, .cloudy, "Doctor", "Blood pressure is better than in spring. Next check in six months."),
            example(9, .sunny, "First snow", "The whole street was outside at midnight."),
        ]
    }

    private static func example(_ daysAgo: Int, _ mood: Mood, _ title: String, _ text: String) -> Entry {
        let date = Calendar.current.date(byAdding: .day, value: -daysAgo, to: Date()) ?? Date()
        return Entry(date: date, title: title, text: text, mood: mood)
    }
}
