import RiverPilotKit
import SwiftUI

@main
struct RiverPilotApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase

    init() {
        #if DEBUG
            HangWatchdog.startIfRequested()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            let model = delegate.sample.model ?? delegate.model
            RootView(model: model)
                // What the views keep with @AppStorage, so that the sample's choices stay in it.
                .defaultAppStorage(model.defaults)
                // Each model has its own pages, sheets and followed store.
                .id(delegate.sample.model == nil)
                .environment(delegate.sample)
                .onAppear { delegate.model.start() }
                .onOpenURL {
                    if SampleMode.isLink($0.absoluteString) { return delegate.sample.enter() }
                    // A pairing link is for the user's own computers.
                    delegate.sample.leave()
                    delegate.model.handle(url: $0)
                }
                .onChange(of: scenePhase) { _, phase in
                    for model in [delegate.model, delegate.sample.model].compactMap({ $0 }) {
                        if phase == .active { model.foregrounded() }
                        if phase == .background { model.backgrounded() }
                    }
                }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    let model = AppModel()
    let sample = SampleMode()
}
