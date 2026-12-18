import Foundation
import Observation

/// A terminal receipt from the owner, not a transport or forwarding error.
public struct PlacementRefused: Error {}

/// One local gesture, not an event from another phone or an agent. The token
/// identifies the owner's saved state; each direction has its own receipt.
public struct PlacementMove: Identifiable, Sendable {
    public enum State: Sendable { case moving, moved, unconfirmed, undoFailed }

    public let id = UUID().uuidString.lowercased()
    public let key: ThreadKey
    public let title: String
    public let from: Placement
    public let to: Placement
    let at: Date
    /// Five minutes to ask. An uncertain reply may only retry the same
    /// accepted command, for as long as the owner accepts its receipt.
    fileprivate var expires: Date {
        if state == .undoFailed, let undo { return undo.at + SendCommand.lifetime }
        return at + 300
    }
    public fileprivate(set) var state = State.moving
    /// Undo and receipt lookup failures must not obscure whether the move committed.
    fileprivate var confirmed = false
    fileprivate var visible = true
    fileprivate var undo: SendCommand?
}

@MainActor
@Observable
public final class PlacementHistory {
    /// Newest gesture first, even if hosts answer in the opposite order.
    public private(set) var moves: [PlacementMove] = []
    public var visible: [PlacementMove] { moves.filter(\.visible) }
    /// A failed undo needs an explicit retry. It blocks older moves of that
    /// thread, but the next shortcut can still undo a different thread.
    public var latest: PlacementMove? {
        var seen = Set<ThreadKey>()
        return moves.first { !queued($0) && seen.insert($0.key).inserted && $0.state != .undoFailed }
    }
    fileprivate var queue: [String] = []
    @ObservationIgnored fileprivate var drainingHosts = Set<String>()
    @ObservationIgnored fileprivate var backingOff = Set<String>()
    @ObservationIgnored var onQueueRemoval: (() -> Void)?
    var queuedKeys: Set<ThreadKey> { Set(moves.filter { queued($0) }.map(\.key)) }

    public func queued(_ move: PlacementMove) -> Bool { queue.contains(move.id) }

    /// A second move of the same thread has to unwind before its predecessor.
    public func canUndo(_ move: PlacementMove) -> Bool {
        moves.first { $0.key == move.key && !queued($0) }?.id == move.id
    }

    // One wakeup at the next deadline. The countdown view interpolates locally;
    // it never redraws the thread list on an animation tick.
    public static let duration: TimeInterval = 8
    public private(set) var dismissAt: Date?
    private var remaining = duration
    private var paused = false

    public var nextDeadline: Date? {
        let next = moves.compactMap { queued($0) ? nil : $0.expires }.min()
        return [dismissAt, next].compactMap { $0 }.min()
    }

    public func fraction(at date: Date) -> Double {
        let seconds = dismissAt?.timeIntervalSince(date) ?? remaining
        return min(1, max(0, seconds / Self.duration))
    }

    public func pause(_ pause: Bool, at date: Date = Date()) {
        guard paused != pause else { return }
        remaining = fraction(at: date) * Self.duration
        paused = pause
        dismissAt = pause || visible.isEmpty ? nil : date.addingTimeInterval(remaining)
    }

    public func dismiss() {
        for index in moves.indices { moves[index].visible = false }
        dismissAt = nil
        paused = false
    }

    public func review() {
        for index in moves.indices { moves[index].visible = true }
        reset(at: Date())
    }

    public func expire(at date: Date = Date()) {
        if let dismissAt, dismissAt <= date { dismiss() }
        // Once reserved, recovery belongs to the queue. A replay can itself
        // commit the move, so only the owner may decide whether Undo is late.
        remove { !queued($0) && $0.expires <= date }
    }

    private func reset(at date: Date) {
        remaining = Self.duration
        dismissAt = paused ? nil : date.addingTimeInterval(remaining)
    }

    func begin(_ edit: PlacementEdit, at date: Date) -> PlacementMove {
        expire(at: date)
        let move = PlacementMove(key: edit.key, title: edit.title.isEmpty ? "Untitled" : edit.title,
                                 from: edit.from, to: edit.to, at: date)
        moves.insert(move, at: 0)
        reset(at: date)
        return move
    }

    func remove(where matches: (PlacementMove) -> Bool) {
        guard moves.contains(where: matches) else { return }
        moves.removeAll(where: matches)
        let kept = Set(moves.map(\.id))
        let previousCount = queue.count
        queue.removeAll { !kept.contains($0) }
        if visible.isEmpty { dismiss() }
        if previousCount != queue.count && !queue.isEmpty { onQueueRemoval?() }
    }

    fileprivate func finish(_ move: PlacementMove, state: PlacementMove.State, at date: Date) {
        guard let index = moves.firstIndex(where: { $0.id == move.id }) else { return }
        moves[index].state = state
        if state == .moved { moves[index].confirmed = true }
        if state == .undoFailed { moves[index].visible = true }
        if state != .moved && moves[index].visible { reset(at: date) }
    }

    fileprivate func failUndo(_ move: PlacementMove, refused: Bool, at date: Date) {
        guard let index = moves.firstIndex(where: { $0.id == move.id }) else { return }
        if refused {
            guard move.confirmed else {
                // The forward replay was refused. There's nothing to undo, so
                // let older queued moves of this thread run.
                remove { $0.id == move.id }
                return
            }
            // The owner cached this failed inverse. Only an explicit retry
            // can take out a fresh receipt, still using the same move token.
            moves[index].undo = nil
        }
        // Never cross a failed restore to undo an older move of the same thread.
        let blocked = Set(moves.filter { $0.key == move.key }.map(\.id))
        queue.removeAll { blocked.contains($0) }
        finish(move, state: .undoFailed, at: date)
    }

    fileprivate func enqueue(_ ids: Set<String>, at date: Date) {
        expire(at: date)
        for index in moves.indices where ids.contains(moves[index].id) && canUndo(moves[index]) {
            if moves[index].undo == nil {
                moves[index].undo = SendCommand(id: UUID().uuidString.lowercased(), at: date)
            }
            queue.append(moves[index].id)
        }
    }
}

extension ThreadStore {
    func placeWithUndo(_ edit: PlacementEdit) async throws {
        let move = placementUndo.begin(edit, at: now())
        do {
            try await sendMove(move)
        } catch {
            // A forwarding error or source snapshot can precede the owner's commit.
            switch error {
            case is PlacementRefused, RelayError.notConnected: placementUndo.remove { $0.id == move.id }
            default: placementUndo.finish(move, state: .unconfirmed, at: now())
            }
            throw error
        }
    }

    private func sendMove(_ move: PlacementMove) async throws {
        let action = Action.placeWithUndo(threadId: move.key.thread, from: move.from, placement: move.to, token: move.id)
        try await sendPlacement(action, move: move, command: SendCommand(id: move.id, at: move.at), expected: move.to)
        placementUndo.finish(move, state: .moved, at: now())
        if let event = action.usageEvent { onUsage?(event) }
    }

    private func sendPlacement(_ action: Action, move: PlacementMove, command: SendCommand, expected: Placement) async throws {
        let args: JSONValue = [
            "action": action.json,
            "command": ["id": .string(command.id), "at": .number((command.at.timeIntervalSince1970 * 1000).rounded())],
        ]
        guard let result = try await withRouteTimeout(.seconds(15), {
            try await self.call(host: move.key.host, "command", args: args)
        }) else { throw StoreError.timedOut }
        if result == ["placementRefused": true] { throw PlacementRefused() }
        guard result["placementRefused"] == nil else { throw PlacementChanged() }
        if result["repeated"] == true {
            if let id = result["id"], id != .string(move.key.thread) { throw PlacementChanged() }
            return
        }
        let row = try result.decode(RiverPilotThread.self)
        guard row.id == move.key.thread, row.placement == expected else { throw PlacementChanged() }
    }

    public func undoLatestPlacement() {
        if let latest = placementUndo.latest { undoPlacements([latest]) }
    }

    /// Reserve the exact displayed moves synchronously. A double tap can't
    /// submit twice, and rapid ⌘Z presses reserve successive moves.
    public func undoPlacements(_ moves: [PlacementMove]) {
        placementUndo.enqueue(Set(moves.map(\.id)), at: now())
        drainPlacementUndos()
    }

    /// Serialize commands per owner, skipping pending moves and refreshes.
    /// A stalled computer must not consume another computer's undo window.
    func drainPlacementUndos() {
        let history = placementUndo
        guard !history.queue.isEmpty else { return }
        let byID = Dictionary(uniqueKeysWithValues: history.moves.map { ($0.id, $0) })
        for id in history.queue {
            guard let move = byID[id], let command = move.undo else { continue }
            let key = move.key
            guard !history.drainingHosts.contains(key.host), !history.backingOff.contains(id),
                  !moving.contains(key), move.state != .moving, !isSyncing(host: key.host),
                  history.moves.first(where: { $0.key == key })?.id == id else { continue }
            history.drainingHosts.insert(key.host)
            Task { [self] in
                defer {
                    history.drainingHosts.remove(key.host)
                    drainPlacementUndos()
                }
                guard history.queued(move), !isSyncing(host: key.host) else { return }
                do {
                    guard hasCurrentSnapshot(key.host), host(key.host)?.snapshot?.capabilities?.placementUndo == true else {
                        throw PlacementChanged()
                    }
                    if !move.confirmed {
                        // The owner caches even failed Undo receipts. Reconcile the
                        // original command first, then recheck the route.
                        try await sendMove(move)
                        return
                    }
                    try await sendPlacement(.undoPlacement(threadId: key.thread, token: id), move: move, command: command, expected: move.from)
                    history.remove { $0.id == id }
                    if hasCurrentSnapshot(key.host), host(key.host)?.thread(key.thread)?.placement != move.from {
                        resync(host: key.host)
                    }
                } catch RelayError.hostError(_, _, let message) where message.hasPrefix(SendCommand.stillInProgress)
                    && now().timeIntervalSince(command.at) < SendCommand.lifetime {
                    history.backingOff.insert(id)
                    Task { [weak self, commandRetry] in
                        try? await Task.sleep(for: commandRetry)
                        history.backingOff.remove(id)
                        self?.drainPlacementUndos()
                    }
                } catch {
                    history.failUndo(move, refused: error is PlacementRefused, at: now())
                }
            }
        }
    }
}
