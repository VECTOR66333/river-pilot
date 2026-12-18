import RiverPilotKit
import SwiftUI

extension View {
    /// Tells usage analytics this page was shown, which they drop in a build
    /// that names no project. A page is named by what it is, never by what it shows.
    func reportsScreen(_ screen: UsageEvent.Screen, to model: AppModel) -> some View {
        onAppear { model.usage.track(.viewOpened(screen)) }
    }
}
