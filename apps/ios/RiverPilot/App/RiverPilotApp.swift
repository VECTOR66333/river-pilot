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
                .onAppear {
                    delegate.model.start()
                    delegate.notifier.start()
                }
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
                    // The sample is invented, and nothing done in it is reported.
                    if phase == .active, delegate.sample.model == nil { delegate.model.usage.appBecameActive() }
                    // iOS starts the app again later, when it chooses to, to fetch what the computers hold.
                    if phase == .background { delegate.refresh.schedule() }
                }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    let model = AppModel()
    let sample = SampleMode()
    /// Tells of the user's own computers only: the sample's threads are invented.
    private(set) lazy var notifier = Notifier(model: model)
    /// Fetches from the user's own computers while the app is closed; never from the sample.
    private(set) lazy var refresh = BackgroundRefresh(
        wanted: { [unowned self] in sample.model == nil && !model.isSample && model.connects },
        sync: { [unowned self] budget in
            await model.backgroundSync(budget: budget) { [notifier] in await notifier.flush() }
        })

    func application(
        _ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // The system may have started the app for a background run, or for a notification's
        // button, with no page to start the model.
        BackgroundRefresh.register { [weak self] kind, run in
            guard let self else { return run.complete(success: false) }
            model.start()
            notifier.start()
            refresh.run(kind, run)
        }
        // Set before launch ends, so that a button pressed while the app was closed reaches it.
        notifier.start()
        return true
    }
}
