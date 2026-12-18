import Foundation
import Observation
import RiverPilotKit

/// Which briefs are unread or archived. The phone keeps this for itself, in
/// the model's own settings, so the sample's marks never touch the user's.
@MainActor
@Observable
final class BriefMarks {
    private(set) var state: BriefMarkState
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private weak var model: AppModel?

    init(defaults: UserDefaults, model: AppModel? = nil) {
        self.defaults = defaults
        self.model = model
        state = BriefMarkState(defaults: defaults)
    }

    @ObservationIgnored private static let known = NSMapTable<AppModel, BriefMarks>.weakToStrongObjects()

    /// The model's marks: one for as long as the model lives.
    static func of(_ model: AppModel) -> BriefMarks {
        if let marks = known.object(forKey: model) { return marks }
        let marks = BriefMarks(defaults: model.defaults, model: model)
        known.setObject(marks, forKey: model)
        return marks
    }

    /// The briefs not yet read on any paired computer, as last listed: the Docs tab's badge.
    var unreadCount: Int {
        guard let model else { return 0 }
        return model.documents.briefs(hosts: model.store.hosts.map(\.id)).count { shows(.unread, $0) }
    }

    func isUnread(_ brief: Listed<BriefSummary>) -> Bool {
        state.isUnread(host: brief.owner, id: brief.documentId, revision: brief.doc.revision)
    }

    func isArchived(_ brief: Listed<BriefSummary>) -> Bool { state.isArchived(host: brief.owner, id: brief.documentId) }

    func shows(_ filter: BriefMarkState.Filter, _ brief: Listed<BriefSummary>) -> Bool {
        state.shows(filter, host: brief.owner, id: brief.documentId, revision: brief.doc.revision)
    }

    func setRead(_ read: Bool, _ brief: Listed<BriefSummary>) {
        guard isUnread(brief) == read else { return }
        change { $0.setRead(read, host: brief.owner, id: brief.documentId, revision: brief.doc.revision) }
    }

    func setArchived(_ archived: Bool, _ brief: Listed<BriefSummary>) {
        change { $0.setArchived(archived, host: brief.owner, id: brief.documentId) }
    }

    /// Forgets the marks of briefs a computer no longer lists among its own.
    func prune(owner: String, keeping ids: Set<String>) {
        change { $0.prune(host: owner, keeping: ids) }
    }

    private func change(_ edit: (inout BriefMarkState) -> Void) {
        var next = state
        edit(&next)
        guard next != state else { return }
        state = next
        next.save(to: defaults)
    }
}

extension AppModel {
    /// Which briefs are unread or archived; `unreadCount` badges the Docs tab.
    var briefMarks: BriefMarks { BriefMarks.of(self) }
}
