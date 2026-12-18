import UIKit

/// The thread list's light ticks. The system plays none where the user
/// turned System Haptics off, or on hardware without them.
enum Haptics {
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let soft = UIImpactFeedbackGenerator(style: .soft)
    private static let rigid = UIImpactFeedbackGenerator(style: .rigid)

    /// A thread's row, or the Chief of Staff's bar, as it opens.
    static func rowTap() { light.impactOccurred(intensity: 0.6) }

    /// A warp, the backlog or the archive putting its threads away or back.
    static func fold(collapsing: Bool) {
        if collapsing { soft.impactOccurred(intensity: 0.7) } else { rigid.impactOccurred(intensity: 0.5) }
    }

    /// A small control in the list's header or a warp's.
    static func control() { rigid.impactOccurred(intensity: 0.4) }

    /// The divider between the list and the open thread, as it snaps to a detent.
    static func detent() { light.impactOccurred(intensity: 0.7) }
}
