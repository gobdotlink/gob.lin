import Foundation

/// One live line of a recording's transcript.
struct MeetingLine: Identifiable, Hashable, Sendable {
    let id: UUID
    /// On a call with names live, a line of the call's track gets its voice's name once the speaker model places it.
    var speaker: String
    let start: Double
    let text: String
    /// A call-track line the live speaker model hasn't placed yet: it says Them until it is.
    var placing = false
}
