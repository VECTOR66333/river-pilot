import Foundation
import RiverPilotKit
import Testing

@testable import RiverPilot

@MainActor
struct RatingPromptTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func waitsForThreeDaysAndThreeSuccesses() {
        let later = start.addingTimeInterval(RatingPrompt.days)
        #expect(!RatingPrompt.shouldAsk(firstSeen: start, successes: 3, asked: nil, version: "1.0.4", now: later.addingTimeInterval(-1)))
        #expect(!RatingPrompt.shouldAsk(firstSeen: start, successes: 2, asked: nil, version: "1.0.4", now: later))
        #expect(RatingPrompt.shouldAsk(firstSeen: start, successes: 3, asked: nil, version: "1.0.4", now: later))
    }

    @Test func asksOnceAVersion() {
        let later = start.addingTimeInterval(RatingPrompt.days * 2)
        #expect(!RatingPrompt.shouldAsk(firstSeen: start, successes: 9, asked: "1.0.4", version: "1.0.4", now: later))
        #expect(RatingPrompt.shouldAsk(firstSeen: start, successes: 9, asked: "1.0.4", version: "1.0.5", now: later))
    }

    @Test func theSampleNeverCounts() throws {
        let defaults = try #require(UserDefaults(suiteName: "rating-prompt-tests"))
        defaults.removePersistentDomain(forName: "rating-prompt-tests")
        let saved = RatingPrompt.defaults
        RatingPrompt.defaults = defaults
        defer { RatingPrompt.defaults = saved }
        RatingPrompt.succeeded(host: SampleComputer.hostId, now: start)
        #expect(defaults.object(forKey: "rating.firstSeen") == nil)
        RatingPrompt.succeeded(host: "a-computer", now: start)
        #expect(defaults.integer(forKey: "rating.successes") == 1)
    }
}
