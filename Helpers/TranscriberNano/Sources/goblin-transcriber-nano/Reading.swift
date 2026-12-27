import CohereMetal

/// What the model says about some sound: its text, its words with their times in seconds from the start of that sound, and
/// whether it ran on without coming to an end, as it does when it has lost the sound.
struct Reading {
    var text: String
    var timed: [Spoken]
    var ranOn: Bool

    /// A piece shorter than this is not divided, by the engine either.
    static let divisible = 8 * Sound.rate

    /// The engine stops a text at two tokens for every 80 ms and 16 more, or where its room of 512 ends, the prompt's
    /// included. A longer piece it then hears in halves by itself, as it does when words go round in a loop. It counts the
    /// tokens of every try, but gives back what the last ones wrote without a word about whether those came to an end. So a
    /// longer piece counts as run on with more tokens than anyone says in the time, or with a loop left in the text. If it
    /// was speech after all, hearing its halves loses nothing.
    static func ranOn(_ text: String, tokens: Int, samples: Int) -> Bool {
        let limit = min(2 * ((samples / 160 + 7) / 8) + 16, 496)
        if samples < divisible { return tokens >= limit }
        return tokens >= min(limit, samples * 12 / Sound.rate) || loop(in: Array(text)) != nil || Engine.hasLoop(text)
    }

    /// `text` up to where it begins to go round in a loop.
    static func beforeLoop(_ text: String) -> String {
        let characters = Array(text)
        return loop(in: characters).map { String(characters[..<$0]) } ?? text
    }

    /// Where the same up to 50 characters begin to come at least five times on end. The engine looks for words between
    /// spaces only, which Chinese and Japanese don't have.
    private static func loop(in text: [Character]) -> Int? {
        var first: Int?
        for period in 1...50 where text.count >= 5 * period {
            var run = 0
            for i in period..<text.count {
                run = text[i] == text[i - period] ? run + 1 : 0
                guard run + period >= max(5 * period, 30) else { continue }
                first = min(first ?? .max, i - run - period + 1)
                break
            }
        }
        return first
    }
}
