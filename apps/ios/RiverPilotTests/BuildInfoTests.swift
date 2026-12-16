import Foundation
import Testing

@testable import RiverPilot

@MainActor
struct BuildInfoTests {
    @Test func labelShowsVersionAndBuild() {
        #expect(BuildInfo(version: "0.1.0", build: "42").label == "0.1.0 (42)")
    }

    @Test func hostAppBundleCarriesVersionAndBuild() {
        let info = BuildInfo(bundle: .main)
        #expect(info.version != "unknown")
        #expect(info.build != "unknown")
    }

    @Test func onlyAnHttpsPageIsALink() {
        #expect(BuildInfo.link("https://example.com/privacy")?.absoluteString == "https://example.com/privacy")
        for value in [nil, "", "http://example.com", "https://", "$(RIVER_PILOT_PRIVACY_URL)"] {
            #expect(BuildInfo.link(value) == nil)
        }
    }
}
