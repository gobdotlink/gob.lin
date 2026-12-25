import Foundation
import Testing
@testable import GoblinMeetings

private func recording(_ format: RecordingFormat? = nil, _ topics: [String] = [], addedAt: Date = Date()) -> Recording {
    var recording = Recording(title: "Sample", addedAt: addedAt, source: RecordingSource(name: "sample.m4a"))
    if format != nil || !topics.isEmpty { recording.categories = .init(format: format, topics: topics) }
    return recording
}

@Test func hidingATopicLeavesEverythingElse() {
    let game = recording(.podcast, ["Gaming", "Technology"]), car = recording(.review, ["Cars"]), new = recording()
    var filter = RecordingCategoryFilter()
    func shown() -> [Bool] { [game, car, new].map(filter.matches) }
    #expect(shown() == [true, true, true] && filter.isEmpty)

    filter.hide(.topic("Gaming"), true)
    #expect(shown() == [false, true, true])
    // Any of the topics picked, and the format too; hiding still counts.
    filter.pick(.topic("Technology"), true)
    filter.pick(.topic("Cars"), true)
    #expect(shown() == [false, true, false])
    filter.pick(.format(.podcast), true)
    #expect(shown() == [false, false, false])
    // Asked for again, it's no longer hidden.
    filter.pick(.topic("Gaming"), true)
    #expect(filter.hidden.isEmpty && shown() == [true, false, false])

    filter = .init()
    filter.hide(.topic("Gaming"), true)
    filter.pick(.topic("Cars"), true)
    filter.show(new)
    #expect(filter.only.isEmpty && filter.hidden == [.topic("Gaming")])
    filter.show(game)
    #expect(filter.isEmpty)
}

@Test func aLongTopicIsStillItselfTheSecondTime() throws {
    // The 40th character is a space.
    let topic = try #require(RecordingCategories.topic(String(repeating: "a", count: 39) + " and more", known: []))
    #expect(RecordingCategories.topic(topic, known: []) == topic)
}

@Test func recordingsFromOtherVersionsStillOpen() throws {
    let saved = recording(.voiceMemo, ["Cars"])
    var fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
    func read() throws -> Recording { try JSONDecoder().decode(Recording.self, from: JSONSerialization.data(withJSONObject: fields)) }
    #expect(try read() == saved)
    // A format a later version added.
    var categories = try #require(fields["categories"] as? [String: Any])
    categories["format"] = "hologram"
    fields["categories"] = categories
    #expect(try read().categories == .init(format: .other, topics: ["Cars"]))
    // Made before there were any.
    fields["categories"] = nil
    #expect(try read().categories == nil && read().id == saved.id)
}

@Test func aYesCoversWhatWasOnItsWayAndWhatComesLaterOnly() {
    let yes = Date()
    func ready(_ added: Date) -> Recording {
        var recording = recording(addedAt: added)
        (recording.transcript, recording.pictures) = (.init(.done), .init(.skipped))
        return recording
    }
    let before = ready(yes.addingTimeInterval(-60)), onItsWay = ready(yes.addingTimeInterval(-30)), after = ready(yes.addingTimeInterval(30))
    let consent = RecordingSummaryConsent(since: yes, model: "claudeCode/opus", working: [onItsWay.id])
    #expect([before, onItsWay, after].map(consent.wants) == [false, true, true])
    var ended = consent
    ended.until = yes.addingTimeInterval(60)
    #expect([before, onItsWay, after, ready(yes.addingTimeInterval(90))].map(ended.wants) == [false, true, true, false])

    // One try: what was written, failed, stopped or is being written now is left alone.
    for status in [RecordingWork.Status.waiting, .running, .done, .failed, .cancelled] {
        var tried = after
        tried.summary = .init(status)
        #expect(!consent.wants(tried))
    }
    var unfinished = after, stopped = after, silent = after
    unfinished.pictures = .init(.running)
    stopped.pictures = .init(.failed)
    silent.transcript = .init(.skipped)
    #expect([unfinished, stopped, silent].map(consent.wants) == [false, false, false])
}
