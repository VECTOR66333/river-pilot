import RiverPilotKit
import SwiftUI
import Testing

@testable import RiverPilot

/// The sample computer, through the app's own model.
@MainActor
struct SampleModeTests {
    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test func onlyTheDemoLinkOpensIt() {
        for text in [SampleMode.link, " river-pilot://pair?demo\n", "River-Pilot://pair?demo"] {
            #expect(SampleMode.isLink(text), "\(text)")
        }
        for text in ["", "demo", "river-pilot://pair", "river-pilot://pair?demo=1", "river-pilot://pair?v=1&demo", "https://pair?demo"] {
            #expect(!SampleMode.isLink(text), "\(text)")
        }
    }

    @Test func entersConnectedAndLeavesNothingBehind() async throws {
        let sample = SampleMode()
        #expect(sample.model == nil)
        sample.enter()
        let model = try #require(sample.model)
        #expect(model.isSample && model.connects)
        #expect(await eventually { model.store.host(SampleComputer.hostId)?.snapshot?.threads.filter { $0.placement != .retired }.count == 7 })
        #expect(model.store.connection == .open)
        #expect(NeedsYou.count(model: model) == 2)
        sample.leave()
        #expect(sample.model == nil)
        sample.enter()
        #expect(sample.model != nil && sample.model !== model, "entering again starts over")
        sample.leave()
    }

    @Test func keepsItsPreferencesAndFilesToItself() async throws {
        let key = "threadFocus"
        let before = UserDefaults.standard.string(forKey: key)
        let sample = SampleMode()
        sample.enter()
        let model = try #require(sample.model)
        #expect(model.defaults !== UserDefaults.standard)
        model.defaults.set("a choice made in the sample", forKey: key)
        #expect(UserDefaults.standard.string(forKey: key) == before)
        #expect(await eventually { model.store.connection == .open })
        sample.leave()
        #expect(!FileManager.default.fileExists(atPath: SampleMode.folder.path))
        sample.enter()
        #expect(sample.model?.defaults.string(forKey: key) == nil, "entering again starts over")
        sample.leave()
    }

    /// What the sample does never reaches the user's own pairings.
    @Test func theSampleIsNotSavedAsAPairing() async throws {
        let before = (try? KeychainDirectPairingStore().loadAll().map(\.hostId)) ?? []
        let sample = SampleMode()
        sample.enter()
        let model = try #require(sample.model)
        #expect(await eventually { model.store.connection == .open })
        let after = (try? KeychainDirectPairingStore().loadAll().map(\.hostId)) ?? []
        #expect(after == before && !after.contains(SampleComputer.hostId))
        sample.leave()
    }
}
