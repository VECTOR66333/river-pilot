import Foundation
import RiverPilotKit
import StoreKit
import UIKit

/// Asks for an App Store rating with the system's own prompt, a moment after
/// something the user did went through: a pull request merged, or a request
/// allowed. Never after a failure or a refusal, never on the sample computer,
/// not in the first three days and not before the third such moment, and at
/// most once a version. iOS itself shows the prompt at most three times a year.
///
/// It asks everyone alike: App Store Review Guideline 5.6.1 allows only the
/// system's prompt, with no question first that decides who sees it.
@MainActor
enum RatingPrompt {
    static var defaults = UserDefaults.standard
    private static let firstSeenKey = "rating.firstSeen"
    private static let successesKey = "rating.successes"
    private static let askedKey = "rating.askedVersion"

    static let days: TimeInterval = 3 * 24 * 60 * 60
    static let successes = 3

    /// Notes a success on `host`, and asks when the time has come.
    static func succeeded(host: String, now: Date = .now) {
        guard host != SampleComputer.hostId else { return }
        guard let firstSeen = defaults.object(forKey: firstSeenKey) as? Date else {
            defaults.set(now, forKey: firstSeenKey)
            defaults.set(1, forKey: successesKey)
            return
        }
        let count = defaults.integer(forKey: successesKey) + 1
        defaults.set(count, forKey: successesKey)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        guard shouldAsk(firstSeen: firstSeen, successes: count, asked: defaults.string(forKey: askedKey), version: version, now: now)
        else { return }
        Task {
            // After the card has shown what went through. The version counts as asked only once
            // the prompt is asked for, so a phone put away meanwhile keeps its turn.
            try? await Task.sleep(for: .seconds(1.5))
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }),
                defaults.string(forKey: askedKey) != version
            else { return }
            defaults.set(version, forKey: askedKey)
            AppStore.requestReview(in: scene)
        }
    }

    static func shouldAsk(firstSeen: Date, successes count: Int, asked: String?, version: String, now: Date) -> Bool {
        now.timeIntervalSince(firstSeen) >= days && count >= successes && asked != version
    }
}
