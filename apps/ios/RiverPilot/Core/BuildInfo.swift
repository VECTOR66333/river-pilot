import Foundation
import RiverPilotKit

struct BuildInfo: Equatable {
    let version: String
    let build: String

    init(version: String, build: String) {
        self.version = version
        self.build = build
    }

    init(bundle: Bundle) {
        self.init(
            version: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            build: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        )
    }

    var label: String { "\(version) (\(build))" }

    /// A page of whoever publishes this build, from the Info.plist key the
    /// build sets (`RIVER_PILOT_PRIVACY_URL`, `RIVER_PILOT_SUPPORT_URL`);
    /// `nil` in a build that names none, which then shows no link.
    static func link(key: String, in bundle: Bundle = .main) -> URL? {
        link(bundle.object(forInfoDictionaryKey: key) as? String)
    }

    /// The Mixpanel project usage analytics report to, from the Info.plist
    /// key the build sets (`RIVER_PILOT_MIXPANEL_TOKEN`); `nil` in a build
    /// that names none, and in a test run, which never reports.
    static func mixpanelToken(
        in bundle: Bundle = .main, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        guard environment["XCTestConfigurationFilePath"] == nil else { return nil }
        return UsageAnalytics.projectToken(bundle.object(forInfoDictionaryKey: "RiverPilotMixpanelToken") as? String)
    }

    static func link(_ value: String?) -> URL? {
        guard let value, let url = URL(string: value), url.scheme == "https", url.host() != nil else { return nil }
        return url
    }
}
