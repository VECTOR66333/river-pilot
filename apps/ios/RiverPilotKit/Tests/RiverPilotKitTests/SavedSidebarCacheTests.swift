import Foundation
import RiverPilotFixtureHost
import Testing

@testable import RiverPilotKit

private final class RecordingFileManager: FileManager, @unchecked Sendable {
    var createdProtections: [String: FileProtectionType] = [:]
    var setProtections: [String: FileProtectionType] = [:]
    var excludedAtMoveTime: [String: Bool] = [:]
    var movedNames: [String] = []
    var copiedNames: [String] = []
    var failMovingNames: Set<String> = []

    override func createDirectory(
        at url: URL, withIntermediateDirectories createIntermediates: Bool,
        attributes: [FileAttributeKey: Any]? = nil
    ) throws {
        if let protection = attributes?[.protectionKey] as? FileProtectionType {
            createdProtections[url.path] = protection
        }
        try super.createDirectory(at: url, withIntermediateDirectories: createIntermediates, attributes: attributes)
    }

    override func setAttributes(_ attributes: [FileAttributeKey: Any], ofItemAtPath path: String) throws {
        if let protection = attributes[.protectionKey] as? FileProtectionType {
            setProtections[path] = protection
        }
        try super.setAttributes(attributes, ofItemAtPath: path)
    }

    override func moveItem(at srcURL: URL, to dstURL: URL) throws {
        var check = srcURL
        check.removeAllCachedResourceValues()
        excludedAtMoveTime[srcURL.path] =
            (try? check.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) ?? false
        if failMovingNames.contains(srcURL.lastPathComponent) {
            throw CocoaError(.fileWriteNoPermission)
        }
        movedNames.append(srcURL.lastPathComponent)
        try super.moveItem(at: srcURL, to: dstURL)
    }

    override func copyItem(at srcURL: URL, to dstURL: URL) throws {
        copiedNames.append(srcURL.lastPathComponent)
        try super.copyItem(at: srcURL, to: dstURL)
    }
}

@Suite(.timeLimit(.minutes(1)))
@MainActor
struct SavedSidebarCacheTests {
    private let macId = "83ab6e39-a99e-4611-b8a1-aa01cabb3f9e"
    private let vmId = "b38929d5-fe84-478d-b119-971680a759c5"

    private func tempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func inode(of url: URL) throws -> UInt64 {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return try #require((attrs[.systemFileNumber] as? NSNumber)?.uint64Value)
    }

    private func hostState(
        id: String,
        name: String,
        threads: [RiverPilotThread] = [],
        sidebarThreads: [SidebarThread]? = nil,
        warps: [Warp] = [],
        capabilities: Capabilities? = nil
    ) -> HostState {
        HostState(
            id: id,
            name: name,
            online: true,
            lastSeen: Date(timeIntervalSince1970: 1_000),
            snapshot: Snapshot(
                threads: threads,
                warps: warps,
                capabilities: capabilities,
                sidebarThreads: sidebarThreads),
            warps: warps,
            questionBatches: false,
            error: nil,
            syncGeneration: 1)
    }

    @Test func prepareDirectoryExcludesFromBackupAndSetsFirstUnlockProtection() throws {
        let base = try tempDir("prepare")
        defer { try? FileManager.default.removeItem(at: base) }
        var target = base.appendingPathComponent("ApplicationSupport/river-pilot-sync", isDirectory: true)
        let recorder = RecordingFileManager()

        try SavedSidebar.prepareDirectory(target, fileManager: recorder)

        #expect(FileManager.default.fileExists(atPath: target.path))
        target.removeAllCachedResourceValues()
        let values = try target.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
        #expect(recorder.createdProtections[target.path] == .completeUntilFirstUserAuthentication)
        #expect(recorder.setProtections[target.path] == .completeUntilFirstUserAuthentication)
    }

    @Test func migrateRenamesLegacyFolderAtomicallyOnceWhenDestinationAbsent() async throws {
        let root = try tempDir("atomic-rename")
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("Caches/river-pilot-sync", isDirectory: true)
        var dest = root.appendingPathComponent("ApplicationSupport/river-pilot-sync", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)

        let macRow = SidebarThread(
            thread: RiverPilotThread(id: "t-mac", title: "Migrated Mac thread", position: 0),
            host: macId)
        SavedSidebar.save(hostState(id: macId, name: "Studio Mac", sidebarThreads: [macRow]), in: legacy, at: Date(timeIntervalSince1970: 100))
        await SavedSidebar.drain()

        let legacySidebar = legacy.appendingPathComponent("\(macId).sidebar.json")
        let legacyDb = legacy.appendingPathComponent("\(macId).sqlite")
        let legacyWal = legacy.appendingPathComponent("\(macId).sqlite-wal")
        let legacyShm = legacy.appendingPathComponent("\(macId).sqlite-shm")
        try Data("sqlite-bytes".utf8).write(to: legacyDb)
        try Data("wal-bytes".utf8).write(to: legacyWal)
        try Data("shm-bytes".utf8).write(to: legacyShm)
        let sidebarInode = try inode(of: legacySidebar)
        let dbInode = try inode(of: legacyDb)
        let walInode = try inode(of: legacyWal)
        let shmInode = try inode(of: legacyShm)

        // Corrupt JSON stays harmless because SavedSidebar.hosts skips it cleanly.
        let corruptId = UUID().uuidString.lowercased()
        try Data("{corrupt json".utf8).write(to: legacy.appendingPathComponent("\(corruptId).sidebar.json"))

        let recorder = RecordingFileManager()
        SavedSidebar.migrate(from: legacy, to: dest, fileManager: recorder)
        try SavedSidebar.prepareDirectory(dest, fileManager: recorder)

        // Exactly one directory rename, backup exclusion already applied BEFORE moveItem,
        // zero copyItem calls, and preserved inodes.
        #expect(recorder.copiedNames.isEmpty, "migration must rename once, never copy")
        #expect(recorder.movedNames == ["river-pilot-sync"])
        #expect(recorder.excludedAtMoveTime[legacy.path] == true, "legacyFolder must be excluded from backups before moveItem")
        #expect(recorder.setProtections[legacy.path] == .completeUntilFirstUserAuthentication)
        #expect(!FileManager.default.fileExists(atPath: legacy.path))

        dest.removeAllCachedResourceValues()
        #expect(try dest.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #expect(recorder.setProtections[dest.path] == .completeUntilFirstUserAuthentication)

        let restored = Dictionary(uniqueKeysWithValues: SavedSidebar.hosts(in: dest).map { ($0.id, $0) })
        #expect(restored[macId]?.thread("t-mac")?.title == "Migrated Mac thread")
        #expect(restored[corruptId] == nil, "hosts(in:) skips corrupt JSON without crashing")
        #expect(try inode(of: dest.appendingPathComponent("\(macId).sidebar.json")) == sidebarInode)
        #expect(try inode(of: dest.appendingPathComponent("\(macId).sqlite")) == dbInode)
        #expect(try inode(of: dest.appendingPathComponent("\(macId).sqlite-wal")) == walInode)
        #expect(try inode(of: dest.appendingPathComponent("\(macId).sqlite-shm")) == shmInode)
    }

    @Test func migrateFailureDeletesLegacyFolderAndStartsEmpty() async throws {
        let root = try tempDir("rename-fails")
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("Caches/river-pilot-sync", isDirectory: true)
        let dest = root.appendingPathComponent("ApplicationSupport/river-pilot-sync", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)

        let macRow = SidebarThread(
            thread: RiverPilotThread(id: "t-1", title: "Dropped on failed rename", position: 0),
            host: macId)
        SavedSidebar.save(hostState(id: macId, name: "Studio Mac", sidebarThreads: [macRow]), in: legacy, at: Date(timeIntervalSince1970: 100))
        await SavedSidebar.drain()
        try Data("sqlite-bytes".utf8).write(to: legacy.appendingPathComponent("\(macId).sqlite"))

        let recorder = RecordingFileManager()
        recorder.failMovingNames = ["river-pilot-sync"]
        SavedSidebar.migrate(from: legacy, to: dest, fileManager: recorder)
        try SavedSidebar.prepareDirectory(dest, fileManager: recorder)

        #expect(recorder.copiedNames.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
        #expect(SavedSidebar.hosts(in: dest).isEmpty, "failed rename starts with an empty cache")
        #expect(!FileManager.default.fileExists(atPath: dest.appendingPathComponent("\(macId).sqlite").path))
    }

    @Test func migrateExclusionFailureAbortsRenameAndDeletesLegacyFolder() async throws {
        let root = try tempDir("exclude-fails")
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("Caches/river-pilot-sync", isDirectory: true)
        let dest = root.appendingPathComponent("ApplicationSupport/river-pilot-sync", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)

        let macRow = SidebarThread(
            thread: RiverPilotThread(id: "t-unexcluded", title: "Never move unexcluded", position: 0),
            host: macId)
        SavedSidebar.save(hostState(id: macId, name: "Studio Mac", sidebarThreads: [macRow]), in: legacy, at: Date(timeIntervalSince1970: 100))
        await SavedSidebar.drain()
        try Data("sqlite-bytes".utf8).write(to: legacy.appendingPathComponent("\(macId).sqlite"))

        let recorder = RecordingFileManager()
        SavedSidebar.migrate(from: legacy, to: dest, fileManager: recorder) { _ in
            throw CocoaError(.fileWriteNoPermission)
        }

        #expect(recorder.movedNames.isEmpty, "must never rename into Application Support when backup exclusion fails")
        #expect(!FileManager.default.fileExists(atPath: legacy.path), "legacy cache is removed best-effort on exclusion failure")
        #expect(!FileManager.default.fileExists(atPath: dest.path), "destination must not hold unexcluded migrated data")
    }

    @Test func rollbackThenReupgradeDeletesBothFoldersWithNoMixedHistory() async throws {
        let root = try tempDir("rollback-reupgrade")
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("Caches/river-pilot-sync", isDirectory: true)
        let dest = root.appendingPathComponent("ApplicationSupport/river-pilot-sync", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try SavedSidebar.prepareDirectory(dest)

        // State in Application Support from before rollback: macId + forgotten vmId + old WAL.
        let preMac = SidebarThread(
            thread: RiverPilotThread(id: "t-old", title: "Before rollback", position: 0),
            host: macId)
        let preVm = SidebarThread(
            thread: RiverPilotThread(id: "t-vm", title: "Forgotten during rollback", position: 0),
            host: vmId)
        SavedSidebar.save(hostState(id: macId, name: "Studio Mac", sidebarThreads: [preMac]), in: dest, at: Date(timeIntervalSince1970: 100))
        SavedSidebar.save(hostState(id: vmId, name: "Build VM", sidebarThreads: [preVm]), in: dest, at: Date(timeIntervalSince1970: 100))
        await SavedSidebar.drain()
        try Data("old-mac-db".utf8).write(to: dest.appendingPathComponent("\(macId).sqlite"))
        try Data("old-mac-wal".utf8).write(to: dest.appendingPathComponent("\(macId).sqlite-wal"))

        // Older build ran during rollback: recreated Caches with a different SQLite history.
        let rollbackMac = SidebarThread(
            thread: RiverPilotThread(id: "t-new", title: "Updated during rollback", position: 0),
            host: macId)
        SavedSidebar.save(hostState(id: macId, name: "Studio Mac", sidebarThreads: [rollbackMac]), in: legacy, at: Date(timeIntervalSince1970: 200))
        await SavedSidebar.drain()
        try Data("newer-mac-db".utf8).write(to: legacy.appendingPathComponent("\(macId).sqlite"))

        // Re-upgrade sees both folders exist: never combines histories, drops both best-effort.
        let recorder = RecordingFileManager()
        SavedSidebar.migrate(from: legacy, to: dest, fileManager: recorder)
        try SavedSidebar.prepareDirectory(dest, fileManager: recorder)

        #expect(recorder.movedNames.isEmpty, "must not move files when destination already exists")
        #expect(recorder.copiedNames.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
        #expect(SavedSidebar.hosts(in: dest).isEmpty, "rollback then re-upgrade starts cleanly empty")
        #expect(!FileManager.default.fileExists(atPath: dest.appendingPathComponent("\(macId).sqlite").path))
        #expect(!FileManager.default.fileExists(atPath: dest.appendingPathComponent("\(macId).sqlite-wal").path))
        #expect(!FileManager.default.fileExists(atPath: dest.appendingPathComponent("\(vmId).sidebar.json").path))

        // Next launch finds no legacy folder and preserves newly saved cache in dest.
        SavedSidebar.save(hostState(id: macId, name: "Studio Mac", sidebarThreads: [rollbackMac]), in: dest, at: Date(timeIntervalSince1970: 300))
        await SavedSidebar.drain()
        SavedSidebar.migrate(from: legacy, to: dest)
        #expect(SavedSidebar.hosts(in: dest).map(\.id) == [macId])
    }

    @Test func migrateSkipsMissingNonDirectoryAndSamePathCleanly() throws {
        let dest = try tempDir("dest-fallback")
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("rp-missing-\(UUID().uuidString)")
        let plainFile = FileManager.default.temporaryDirectory.appendingPathComponent("rp-file-\(UUID().uuidString)")
        try Data("plain file".utf8).write(to: plainFile)
        defer {
            try? FileManager.default.removeItem(at: dest)
            try? FileManager.default.removeItem(at: plainFile)
        }

        SavedSidebar.migrate(from: missing, to: dest)
        SavedSidebar.migrate(from: plainFile, to: dest)
        SavedSidebar.migrate(from: dest, to: dest)
        #expect(FileManager.default.fileExists(atPath: dest.path))
        #expect(FileManager.default.fileExists(atPath: plainFile.path))
        #expect(SavedSidebar.hosts(in: dest).isEmpty)
    }

    @Test func clearCacheAndForgetHostsCleanLeftoverLegacyCachesDirectory() async throws {
        let dest = try tempDir("active-cache")
        let legacy = try tempDir("legacy-leftover")
        defer {
            try? FileManager.default.removeItem(at: dest)
            try? FileManager.default.removeItem(at: legacy)
        }

        for id in [macId, vmId] {
            for name in ["\(id).sidebar.json", "\(id).sqlite", "\(id).sqlite-wal", "\(id).sqlite-shm"] {
                try Data("legacy".utf8).write(to: legacy.appendingPathComponent(name))
            }
        }
        let store = ThreadStore(
            relay: RelayClient(connector: ScriptedOpener(), timing: storeTiming),
            cacheDirectory: dest,
            legacyCacheDirectory: legacy)

        // Traversal host ID must never delete anything.
        store.forgetHosts(["../\(legacy.lastPathComponent)/\(vmId)"])
        await SavedSidebar.drain()
        #expect(FileManager.default.fileExists(atPath: legacy.appendingPathComponent("\(vmId).sqlite").path))

        // Forgetting macId cleans only macId's legacy files and keeps vmId's until cleared.
        store.forgetHosts([macId])
        await SavedSidebar.drain()
        for name in ["\(macId).sidebar.json", "\(macId).sqlite", "\(macId).sqlite-wal", "\(macId).sqlite-shm"] {
            #expect(!FileManager.default.fileExists(atPath: legacy.appendingPathComponent(name).path))
        }
        #expect(FileManager.default.fileExists(atPath: legacy.appendingPathComponent("\(vmId).sqlite").path))

        // clearCache removes the entire leftover legacy directory.
        try await store.clearCache()
        #expect(!FileManager.default.fileExists(atPath: legacy.path))

        // Forgetting the last remaining host in a legacy folder removes the now-empty folder too.
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data("last".utf8).write(to: legacy.appendingPathComponent("\(vmId).sqlite"))
        store.forgetHosts([vmId])
        await SavedSidebar.drain()
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
    }

    @Test func legacyOwnerRowsDoNotOverrideFreshPositions() throws {
        let dir = try tempDir("legacy-order")
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = ["a", "b"].enumerated().map { i, id in
            SidebarThread(thread: RiverPilotThread(id: id, title: id, position: i), host: macId)
        }
        let legacy = SavedSidebar(name: "Desktop", seen: Date(), snapshot: Snapshot(sidebarThreads: old))
        try JSONCoding.encoder.encode(legacy).write(to: dir.appendingPathComponent(macId + ".sidebar.json"))
        var host = try #require(SavedSidebar.hosts(in: dir).first)
        #expect(!host.hasSidebarOrder)
        host.replaceSnapshot(Snapshot(threads: [
            RiverPilotThread(id: "a", title: "A", position: 1), RiverPilotThread(id: "b", title: "B", position: 0),
        ]))
        let rows = ThreadGrouping.byWarp(hosts: [host], orderingHost: macId).flatMap(\.rows)
        #expect(rows.map(\.thread.id) == ["b", "a"])
    }

    @Test func aLiveProxyAppliesReordersAndCountsArrivalsInPlacementSlots() {
        func row(_ id: String, _ position: Int, _ placement: Placement = .active) -> RiverPilotThread {
            RiverPilotThread(id: id, title: id, placement: placement, position: position)
        }
        let desktop = Snapshot(sidebarThreads: [SidebarThread(thread: row("a", 0), host: macId)])
        var host = HostState(id: macId, name: "Desktop", online: true, lastSeen: Date(), snapshot: desktop, syncGeneration: 1)
        func order() -> [String] {
            ThreadGrouping.byWarp(hosts: [host], orderingHost: macId, placement: .active).flatMap(\.rows).map(\.thread.id)
        }
        let initial = Snapshot(threads: [row("a", 0), row("c", 2), row("b", 1)])
        host.replaceSnapshot(initial)
        host.replaceSnapshot(Snapshot(threads: [row("a", 0), row("b", 1), row("c", 0, .backlog)]))
        host.replaceSnapshot(initial)
        #expect(order() == ["a", "b", "c"])
        host.replaceSnapshot(Snapshot(threads: [row("a", 1), row("c", 0), row("b", 2)]))
        #expect(order() == ["c", "a", "b"])
        // An omitted thread occupies slot 1 on the desktop. Undo must put a before b.
        host.replaceSnapshot(Snapshot(threads: [row("c", 0), row("a", 0, .backlog), row("b", 3)]))
        host.replaceSnapshot(Snapshot(threads: [row("c", 0), row("a", 2), row("b", 3)]))
        #expect(order() == ["c", "a", "b"])
    }

    @Test func undoAcrossAGapKeepsThePeerAfterTheRestoredRow() {
        let layout = ["a", "hidden", "b", "remote"].enumerated().map { index, id in
            SidebarThread(thread: RiverPilotThread(id: id, title: id, position: index), host: id == "remote" ? vmId : macId)
        }
        var host = HostState(id: macId, name: "Desktop", online: true, lastSeen: Date(),
                             snapshot: Snapshot(sidebarThreads: layout), syncGeneration: 1)
        let vm = HostState(id: vmId, name: "VM", online: true, lastSeen: Date(),
                           snapshot: Snapshot(threads: [layout[3].thread]), syncGeneration: 1)
        var moved = layout[2].thread
        moved.placement = .backlog
        moved.position = 0
        let visible = Snapshot(threads: [layout[0].thread, layout[2].thread])
        let backlog = Snapshot(threads: [layout[0].thread, moved])
        for next in [visible, backlog, visible] {
            host.replaceSnapshot(next)
        }
        func order() -> [String] {
            ThreadGrouping.byWarp(hosts: [host, vm], placement: .active, preferredOrderingHost: macId)
                .flatMap(\.rows).map(\.thread.id)
        }
        #expect(order() == ["a", "b", "remote"])
        host.replaceSnapshot(Snapshot(threads: layout.prefix(3).map(\.thread)))
        #expect(order() == ["a", "hidden", "b", "remote"])
    }

    @Test(arguments: [true, false], [true, false])
    func undoAfterDeletingEarlierRowsKeepsThePeerAheadOfTheRestoredRow(receivedDeletions: Bool, hasSuccessor: Bool) async throws {
        let expected = hasSuccessor ? ["remote", "b", "c"] : ["remote", "b"]
        let layout = (["x", "y"] + expected).enumerated().map { index, id in
            SidebarThread(thread: RiverPilotThread(id: id, title: id, position: index), host: id == "remote" ? vmId : macId)
        }
        let vm = HostState(id: vmId, name: "VM", online: true, lastSeen: Date(),
                           snapshot: Snapshot(threads: [layout[2].thread]), syncGeneration: 1)
        let opener = ScriptedOpener(), socket = ScriptedSocket()
        opener.enqueue(socket)
        let store = ThreadStore(relay: RelayClient(connector: opener, timing: storeTiming))
        defer { store.stop() }
        func serve(_ snapshot: Snapshot) throws {
            let state = try JSONValue(encoding: snapshot)
            socket.responder = { frame in
                guard let id = frame["id"], let host = frame["host"] else { return nil }
                return ["type": "result", "host": host, "id": id, "result": frame["call"] == "snapshot" ? state : [:]]
            }
        }
        func refresh(_ rows: [RiverPilotThread]) async throws {
            let generation = try #require(store.host(macId)?.syncGeneration)
            try serve(Snapshot(threads: rows))
            store.resync(host: macId)
            try #require(await eventually { store.host(macId)?.syncGeneration == generation + 1 })
        }
        func order() -> [String] {
            ThreadGrouping.byWarp(hosts: store.hosts + [vm], placement: .active, preferredOrderingHost: macId)
                .flatMap(\.rows).map(\.thread.id)
        }
        let owned = layout.filter { $0.host == macId }.map(\.thread)
        try serve(Snapshot(threads: owned, sidebarThreads: layout))
        store.start()
        try #require(await eventually { store.connection == .open })
        socket.deliver(["type": "hosts", "hosts": [["id": .string(macId), "name": "Desktop", "protocol": 1, "version": "1"]]])
        try #require(await eventually { store.host(macId)?.syncGeneration == 1 })
        try await refresh(owned)
        if receivedDeletions {
            for id in ["x", "y"] {
                let deletion = RuntimeEvent(kind: "threadDeleted", threadId: id, deleted: true)
                store.apply(.event(host: macId, event: "river-pilot-event", payload: try JSONValue(encoding: deletion)))
            }
        }
        var remaining = Array(owned.dropFirst(2))
        try await refresh(remaining)
        let slots = store.host(macId)?.savedOrder?.map(\.key.thread)
        #expect(slots == (receivedDeletions ? expected : ["x", "y"] + expected))
        #expect(order() == expected)
        remaining[0].placement = .backlog
        remaining[0].position = 0
        try await refresh(remaining)
        #expect(order() == expected.filter { $0 != "b" })
        // Undo renumbers the list. The peer that was at 2 now occupies slot 0.
        remaining[0].placement = .active
        for i in remaining.indices { remaining[i].position = i + 1 }
        try await refresh(remaining)
        #expect(order() == expected)
        try await refresh(remaining)
        #expect(order() == expected)
    }

    @Test func aMissingPeerKeepsOnlyItsSlotUntilTheDesktopReplacesTheSidebar() {
        let layout = ["a", "remote", "b"].enumerated().map { index, id in
            SidebarThread(thread: RiverPilotThread(id: id, title: id, position: index), host: id == "remote" ? vmId : macId)
        }
        var host = HostState(id: macId, name: "Desktop", online: true, lastSeen: Date(),
                             snapshot: Snapshot(sidebarThreads: layout), syncGeneration: 1)
        let owned = layout.filter { $0.host == macId }
        let proxy = Snapshot(threads: owned.map(\.thread))
        host.replaceSnapshot(proxy)
        #expect(host.savedOrder?.map(\.key.thread) == ["a", "remote", "b"])
        let rows = ThreadGrouping.byWarp(hosts: [host], preferredOrderingHost: macId).flatMap(\.rows)
        #expect(rows.map(\.thread.id) == ["a", "b"])
        host.replaceSnapshot(Snapshot(sidebarThreads: owned))
        host.replaceSnapshot(proxy)
        #expect(host.savedOrder?.map(\.key.thread) == ["a", "b"])
    }

    @Test func anUnconfirmedUndoStillGetsItsOwnerSlotAfterRelaunch() async throws {
        let dir = try tempDir("pending-undo")
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = RiverPilotThread(id: "a", title: "A", placement: .backlog, position: 0)
        let b = RiverPilotThread(id: "b", title: "B", position: 1)
        let desktop = Snapshot(sidebarThreads: [a, b].map { SidebarThread(thread: $0, host: macId) })
        var host = HostState(id: macId, name: "Desktop", online: true, lastSeen: Date(), snapshot: desktop)
        var restored = a
        restored.placement = .active
        restored.position = nil // The forwarded event arrived, but the owner refresh failed.
        host.replaceSnapshot(Snapshot(threads: [restored, b]))
        SavedSidebar.save(host, in: dir, at: Date())
        await SavedSidebar.drain()
        var relaunched = try #require(SavedSidebar.hosts(in: dir).first)
        relaunched.online = true
        restored.position = 0
        relaunched.replaceSnapshot(Snapshot(threads: [restored, b]))
        let sections = ThreadGrouping.byWarp(hosts: [relaunched], orderingHost: macId, placement: .active)
        #expect(sections.flatMap(\.rows).map(\.thread.id) == ["a", "b"])
    }

    @Test func onlyComparableOwnerPositionsCanReorderTheDesktopsOwnSlots() {
        let sidebar = [("A", macId), ("VM", vmId), ("B", macId)].enumerated().map { i, item in
            SidebarThread(thread: RiverPilotThread(id: item.0, title: item.0, position: i), host: item.1)
        }
        let vm = HostState(id: vmId, name: "VM", online: true, lastSeen: Date(),
                           snapshot: Snapshot(threads: [sidebar[1].thread]), syncGeneration: 1)
        for (online, positioned, expected) in [
            (true, true, ["B", "VM", "A"]),
            (true, false, ["A", "VM", "B"]),
            (false, true, ["A", "VM", "B"]),
        ] {
            var host = HostState(id: macId, name: "Desktop", online: online, lastSeen: Date(),
                                 snapshot: Snapshot(sidebarThreads: sidebar), syncGeneration: 1)
            let rows = ["B", "A"].enumerated().map { i, id in
                RiverPilotThread(id: id, title: id, position: positioned ? i : nil)
            }
            host.replaceSnapshot(Snapshot(threads: rows))
            let sections = ThreadGrouping.byWarp(hosts: [host, vm], preferredOrderingHost: macId)
            #expect(sections.flatMap(\.rows).map(\.thread.id) == expected)
        }
    }

    @Test func aMoveToBacklogDoesNotInheritTheSleepingDesktopsActivePosition() async throws {
        let dir = try tempDir("changed-list")
        defer { try? FileManager.default.removeItem(at: dir) }
        var a = RiverPilotThread(id: "a", title: "A", position: 0)
        let b = RiverPilotThread(id: "b", title: "B", placement: .backlog, position: 0)
        let snapshot = Snapshot(sidebarThreads: [a, b].map { SidebarThread(thread: $0, host: vmId) })
        let desktop = HostState(id: macId, name: "Desktop", online: false, lastSeen: Date(), snapshot: snapshot)
        SavedSidebar.save(desktop, in: dir, at: Date())
        await SavedSidebar.drain()
        a.placement = .backlog
        a.position = 1
        let vm = HostState(id: vmId, name: "VM", online: true, lastSeen: Date(),
                           snapshot: Snapshot(threads: [a, b]), syncGeneration: 1)
        let hosts = SavedSidebar.hosts(in: dir) + [vm]
        let sections = ThreadGrouping.byWarp(hosts: hosts, placement: .backlog, preferredOrderingHost: macId)
        #expect(sections.flatMap(\.rows).map(\.thread.id) == ["b", "a"])
        let selected = ThreadGrouping.byWarp(hosts: hosts, orderingHost: macId, placement: .active)
        #expect(selected.flatMap(\.rows).map(\.thread.id) == ["a"])
    }

    @Test func aRemoteArrivalDoesNotShiftTheOwnersSavedSlotsWhenTheDesktopRenumbers() {
        let sidebar = [macId, vmId, macId, vmId].enumerated().map { i, host in
            SidebarThread(thread: RiverPilotThread(id: String(i), title: String(i), position: i), host: host)
        }
        let remote = [RiverPilotThread(id: "new", title: "New", position: 0), sidebar[1].thread, sidebar[3].thread]
        let vm = HostState(id: vmId, name: "VM", online: true, lastSeen: Date(), snapshot: Snapshot(threads: remote), syncGeneration: 1)
        var host = HostState(id: macId, name: "Desktop", online: true, lastSeen: Date(),
                             snapshot: Snapshot(sidebarThreads: sidebar), syncGeneration: 1)
        var rows = [sidebar[0].thread, sidebar[2].thread]
        host.replaceSnapshot(Snapshot(threads: rows))
        rows[0].position = 1
        rows[1].position = 3
        host.replaceSnapshot(Snapshot(threads: rows))
        let sections = ThreadGrouping.byWarp(hosts: [host, vm], preferredOrderingHost: macId)
        #expect(sections.flatMap(\.rows).map(\.thread.id) == ["0", "1", "2", "3", "new"])
    }

    @Test func renumberingAfterARemoteRetirementDoesNotMoveTheRemainingRemoteThread() {
        let sidebar = [vmId, macId, vmId, macId].enumerated().map { i, host in
            SidebarThread(thread: RiverPilotThread(id: String(i), title: String(i), position: i), host: host)
        }
        let rows = [sidebar[1].thread, sidebar[3].thread]
        var snapshot = Snapshot(threads: [sidebar[2].thread])
        snapshot.retiredTitles = ["0": "0"]
        let vm = HostState(id: vmId, name: "VM", online: true, lastSeen: Date(), snapshot: snapshot, syncGeneration: 1)
        var host = HostState(id: macId, name: "Desktop", online: true, lastSeen: Date(),
                             snapshot: Snapshot(sidebarThreads: sidebar), syncGeneration: 1)
        host.replaceSnapshot(Snapshot(threads: rows))
        var next = rows
        for i in next.indices {
            next[i].position = i * 2
            host.replaceSnapshot(Snapshot(threads: next))
        }
        let sections = ThreadGrouping.byWarp(hosts: [host, vm], preferredOrderingHost: macId)
        #expect(sections.flatMap(\.rows).map(\.thread.id) == ["1", "2", "3"])
    }

    @Test func ownerOnlyCopiesKeepTheDesktopOrderThroughRestartUntilTheNextSidebar() async throws {
        let dir = try tempDir("desktop-order")
        defer { try? FileManager.default.removeItem(at: dir) }
        let sidebar = [("second", macId), ("remote", vmId), ("first", macId), ("gone", macId)].enumerated().map { i, row in
            SidebarThread(thread: RiverPilotThread(id: row.0, title: row.0, position: i), host: row.1)
        }
        let desktop = Snapshot(threads: sidebar.filter { $0.host == macId }.map(\.thread), sidebarThreads: sidebar.reversed())
        let proxy = Snapshot(threads: [
            RiverPilotThread(id: "first", title: "First", position: 0, warp: "w"),
            RiverPilotThread(id: "second", title: "Renamed", position: 1),
        ], warps: [Warp(id: "w", name: "Work", color: 1)], capabilities: Capabilities(warpEdits: true, rootWarpMoves: true))
        let vm = try JSONValue(encoding: Snapshot(threads: [
            RiverPilotThread(id: "new", title: "New", position: 0),
            RiverPilotThread(id: "remote", title: "Remote", position: 1),
        ]))
        let opener = ScriptedOpener()
        let socket = ScriptedSocket()
        opener.enqueue(socket)
        let store = ThreadStore(relay: RelayClient(connector: opener, timing: storeTiming), cacheDirectory: dir)
        defer { store.stop() }
        func serve(_ snapshot: Snapshot, refuse: Bool = false) throws {
            let result = try JSONValue(encoding: snapshot)
            socket.responder = { frame in
                guard let id = frame["id"], let host = frame["host"] else { return nil }
                if frame["call"] == "act" {
                    if refuse { return ["type": "error", "host": host, "id": id, "error": "Refused"] }
                    return ["type": "result", "host": host, "id": id, "result": [:]]
                }
                guard frame["call"] == "snapshot" else { return nil }
                return ["type": "result", "host": host, "id": id, "result": host.stringValue == self.vmId ? vm : result]
            }
        }
        func hosts(online: Bool) -> JSONValue {
            ["type": "hosts", "hosts": [
                ["id": .string(macId), "name": "Desktop", "protocol": 1, "version": "1", "online": .bool(online)],
                ["id": .string(vmId), "name": "VM", "protocol": 1, "version": "1"],
            ]]
        }
        func order(_ hosts: [HostState], selected: String? = nil) -> [String] {
            ThreadGrouping.byWarp(hosts: hosts, orderingHost: selected, placement: .active, preferredOrderingHost: macId)
                .flatMap(\.rows).map(\.thread.id)
        }
        try serve(desktop)
        store.start()
        try #require(await eventually { store.connection == .open })
        socket.deliver(hosts(online: true))
        try #require(await eventually { store.host(macId)?.syncGeneration == 1 && store.host(vmId)?.syncGeneration == 1 })
        #expect(store.isSynced(host: macId) && store.isSynced(host: vmId))
        #expect(order(store.hosts) == ["second", "remote", "first", "gone", "new"])

        try serve(proxy)
        socket.deliver(hosts(online: false))
        try #require(await eventually { store.host(macId)?.hubCopy == true })
        let expected = ["second", "remote", "first", "new"]
        #expect(order(store.hosts) == expected)
        #expect(order(store.hosts, selected: macId) == ["second", "first"])
        #expect(store.host(macId)?.thread("second")?.title == "Renamed")
        await SavedSidebar.drain()
        let restored = SavedSidebar.hosts(in: dir)
        #expect(order(restored) == expected)
        #expect(restored.first { $0.id == macId }?.hasSidebarOrder == true)
        #expect(restored.first { $0.id == vmId }?.hasSidebarOrder == false)

        socket.deliver(hosts(online: true))
        try #require(await eventually { store.host(macId)?.syncGeneration == 3 })
        #expect(store.host(macId)?.hubCopy == false)
        let ownerOrder = ["first", "remote", "second", "new"]
        #expect(order(store.hosts) == ownerOrder)
        // A title update through the VM carries its local order, not the desktop's.
        var renamed = proxy.threads[1]
        renamed.title = "Updated"
        renamed.position = 7
        func snapshots() -> Int { socket.sentFrames.filter { $0["call"] == "snapshot" }.count }
        let count = snapshots()
        let event = RuntimeEvent(kind: "thread", threadId: renamed.id, thread: renamed)
        let update = try JSONValue(encoding: event)
        store.apply(.event(host: macId, event: "river-pilot-event", payload: update))
        store.apply(.event(host: macId, event: "river-pilot-event", payload: update))
        #expect(store.host(macId)?.thread("second")?.title == "Updated")
        #expect(store.host(macId)?.thread("second")?.position == 1)
        #expect(order(store.hosts) == ownerOrder)

        // A legacy direct connection also omits sidebarThreads. Its event can
        // announce a genuine reorder; verify the positions without replacing metadata.
        var legacy = proxy
        legacy.threads[0].position = 2
        legacy.threads[1].position = 0
        try serve(legacy)
        renamed.position = 0
        let reorder = RuntimeEvent(kind: "thread", threadId: renamed.id, thread: renamed)
        store.apply(.event(host: macId, event: "river-pilot-event", payload: try JSONValue(encoding: reorder)))
        try #require(await eventually { order(store.hosts) == expected })
        #expect(snapshots() == count + 1)
        #expect(store.host(macId)?.thread("second")?.title == "Updated")

        var replacement = proxy
        replacement.sidebarThreads = sidebar.prefix(3).enumerated().map { i, row in
            var moved = row
            moved.position = i == 1 ? 0 : (i == 0 ? 1 : 2)
            return moved
        }
        try serve(replacement)
        store.resync(host: macId)
        try #require(await eventually { store.host(macId)?.syncGeneration == 4 })
        #expect(order(store.hosts) == ["remote", "second", "first", "new"])

        // A move acknowledged through a live proxy takes precedence over saved positions.
        try serve(proxy, refuse: true)
        store.resync(host: macId)
        try #require(await eventually { store.host(macId)?.syncGeneration == 5 })
        let move = Action.moveWarp(warp: "w", placement: .active, before: nil)
        #expect(await store.act(host: macId, move) == false)
        #expect(order(store.hosts) == ["remote", "first", "second", "new"])
        try serve(proxy)
        #expect(await store.act(host: macId, move))
        #expect(store.host(macId)?.hasSidebarOrder == true)
        #expect(order(store.hosts, selected: macId) == ["second", "first"])
        await SavedSidebar.drain()
        #expect(order(SavedSidebar.hosts(in: dir)) == ["remote", "second", "first", "new"])
        #expect(await store.act(host: macId, .moveWarp(warp: "w", placement: .active, before: "second")))
        #expect(order(store.hosts) == ["remote", "first", "second", "new"])
        func forward(_ change: RiverPilotThread, owner: Snapshot) async throws {
            try serve(owner)
            var row = change
            row.position = 9 // The VM's slot is not the owner's slot.
            let event = RuntimeEvent(kind: "thread", threadId: row.id, thread: row)
            let previous = try #require(store.host(macId)?.syncGeneration)
            store.apply(.event(host: macId, event: "river-pilot-event", payload: try JSONValue(encoding: event)))
            let slot = owner.threads.first { $0.id == change.id }?.position
            try #require(await eventually { store.host(macId)?.thread(change.id)?.position == slot })
            #expect(store.host(macId)?.syncGeneration == previous)
        }
        func place(_ placement: Placement, at position: Int) async throws {
            var owner = proxy
            owner.threads[0].placement = placement
            owner.threads[0].position = position
            try await forward(owner.threads[0], owner: owner)
        }
        try await place(.backlog, at: 0)
        try await place(.active, at: 1) // Undo restores the previous slot.
        #expect(order(store.hosts) == ["remote", "first", "second", "new"])
        try await place(.backlog, at: 0)
        try await place(.active, at: 2) // A separate move back appends.
        #expect(order(store.hosts) == ["remote", "second", "first", "new"])

        // A placement change that arrives in the snapshot follows the same rule as an event.
        try await place(.backlog, at: 0)
        func refresh(_ snapshot: Snapshot) async throws {
            let previous = try #require(store.host(macId)?.syncGeneration)
            try serve(snapshot)
            store.resync(host: macId)
            try #require(await eventually { store.host(macId)?.syncGeneration == previous + 1 })
        }
        try await refresh(proxy)
        #expect(order(store.hosts) == ["first", "remote", "second", "new"])

        // Another move while first is retired drops its saved key. Undo still restores its slot.
        var retired = Snapshot(threads: [proxy.threads[1]])
        retired.retiredTitles = ["first": "First"]
        var change = proxy.threads[0]
        change.placement = .retired
        try await forward(change, owner: retired)
        try await refresh(retired)
        retired.threads[0].placement = .backlog
        retired.threads[0].position = 0
        try await forward(retired.threads[0], owner: retired)
        retired.threads[0] = proxy.threads[1]
        try await forward(retired.threads[0], owner: retired)
        try await forward(proxy.threads[0], owner: proxy)
        #expect(order(store.hosts) == ["first", "remote", "second", "new"])

        // The VM's arrival positions and alphabetical order both disagree with the owner.
        var arrivals = proxy
        let added = [RiverPilotThread(id: "z", title: "Z", position: 3), RiverPilotThread(id: "x", title: "X", position: 4)]
        arrivals.threads += added
        try serve(arrivals)
        for var row in added {
            row.position = row.id == "z" ? 1 : 0
            let event = RuntimeEvent(kind: "thread", threadId: row.id, thread: row)
            store.apply(.event(host: macId, event: "river-pilot-event", payload: try JSONValue(encoding: event)))
        }
        try #require(await eventually { store.host(macId)?.thread("x")?.position == 4 })
        #expect(order(store.hosts) == ["first", "remote", "second", "z", "x", "new"])

        // In Backlog a warp can span sections. Target its first root, not just the named member.
        let backlog = ["a", "b", "c"].enumerated().map { i, id in
            RiverPilotThread(id: id, title: id, placement: .backlog, position: i, warp: i == 2 ? "w" : "other")
        }
        var split = proxy
        split.threads = backlog
        split.warps?.append(Warp(id: "other", name: "Other", color: 2))
        try await refresh(split)
        func backlogOrder() -> [String] {
            ThreadGrouping.byWarp(hosts: store.hosts, orderingHost: macId, placement: .backlog).flatMap(\.rows).map(\.thread.id)
        }
        #expect(backlogOrder() == ["a", "b", "c"])
        #expect(await store.act(host: macId, .moveWarp(warp: "w", placement: .backlog, before: "b")))
        #expect(backlogOrder() == ["c", "a", "b"])

        // An arrival can be visible while its position read fails. Moving a warp
        // to the end must put it after that arrival, even before the next sync.
        socket.responder = { frame in
            guard let host = frame["host"], let id = frame["id"] else { return nil }
            if frame["call"] == "snapshot" { return ["type": "error", "host": host, "id": id, "error": "Unavailable"] }
            return ["type": "result", "host": host, "id": id, "result": [:]]
        }
        let d = RiverPilotThread(id: "d", title: "D", placement: .backlog, position: 2)
        let arrival = RuntimeEvent(kind: "thread", threadId: d.id, thread: d)
        let beforeArrival = snapshots()
        store.apply(.event(host: macId, event: "river-pilot-event", payload: try JSONValue(encoding: arrival)))
        try #require(await eventually { snapshots() > beforeArrival })
        #expect(backlogOrder() == ["c", "a", "b", "d"])
        #expect(await store.act(host: macId, .moveWarp(warp: "w", placement: .backlog, before: nil)))
        #expect(backlogOrder() == ["a", "b", "d", "c"])
        split.threads[2].position = 3
        split.threads.append(d)
        try await refresh(split)
        #expect(backlogOrder() == ["a", "b", "d", "c"])

        // A peer can be absent when its warp moves. Its return must not pull
        // the whole warp back to the front, or reverse the members in it.
        let hidden = RiverPilotThread(id: "hidden", title: "Hidden", position: 0, warp: "w")
        var withPeer = proxy
        withPeer.sidebarThreads = [SidebarThread(thread: hidden, host: "peer")] + proxy.threads.enumerated().map { i, row in
            var row = row
            row.position = i + 1
            return SidebarThread(thread: row, host: macId)
        }
        try await refresh(withPeer)
        try await refresh(proxy)
        #expect(await store.act(host: macId, move))
        var moved = proxy
        moved.threads[0].position = 2
        moved.threads[1].position = 0
        try await refresh(moved)
        let peer = HostState(id: "peer", name: "Peer", online: true, lastSeen: Date(),
                             snapshot: Snapshot(threads: [hidden]), syncGeneration: 1)
        #expect(order(store.hosts + [peer]) == ["second", "hidden", "first", "new", "remote"])

        // An empty desktop replaces its last order. An owner-only snapshot omits the field.
        try await refresh(Snapshot(sidebarThreads: []))
        try serve(proxy)
        socket.deliver(hosts(online: false))
        try #require(await eventually { store.host(macId)?.hubCopy == true })
        #expect(order(store.hosts) == ["first", "second", "new", "remote"])
        await SavedSidebar.drain()
    }

    @Test func savePersistsSidebarWithoutTurnCacheCapsAndDeletesThreadsOnlyDaemons() async throws {
        let dir = try tempDir("save-nocaps")
        defer { try? FileManager.default.removeItem(at: dir) }

        let sidebarRow = SidebarThread(
            thread: RiverPilotThread(id: "t-no-sync", title: "No TurnCache daemon", position: 0, warp: "w-1"),
            host: macId)
        let noSyncHost = hostState(
            id: macId,
            name: "Studio Mac",
            sidebarThreads: [sidebarRow],
            warps: [Warp(id: "w-1", name: "Core", color: 1)],
            capabilities: Capabilities(sidebarOrder: true, sync: false, turns: false))

        let threadsOnlyHost = hostState(
            id: vmId,
            name: "Legacy VM",
            threads: [
                RiverPilotThread(id: "t-legacy-active", title: "Active legacy", placement: .active, position: 0),
                RiverPilotThread(id: "t-legacy-retired", title: "Retired legacy", placement: .retired, position: 1),
            ],
            sidebarThreads: nil,
            capabilities: nil)

        SavedSidebar.save(noSyncHost, in: dir, at: Date(timeIntervalSince1970: 500))
        SavedSidebar.save(threadsOnlyHost, in: dir, at: Date(timeIntervalSince1970: 600))
        await SavedSidebar.drain()

        let restored = Dictionary(uniqueKeysWithValues: SavedSidebar.hosts(in: dir).map { ($0.id, $0) })
        #expect(restored[macId]?.thread("t-no-sync")?.title == "No TurnCache daemon")
        #expect(restored[macId]?.warps.map(\.name) == ["Core"])
        #expect(restored[vmId]?.thread("t-legacy-active")?.title == "Active legacy")
        #expect(restored[vmId]?.thread("t-legacy-retired") == nil)

        // End-to-end deletion persistence on a threads-only daemon (no sidebarThreads, no sync/turns).
        let opener = ScriptedOpener()
        let socket = ScriptedSocket()
        socket.responder = { frame in
            guard frame["call"]?.stringValue == "snapshot", let id = frame["id"] else { return nil }
            return [
                "type": "result",
                "host": .string(self.vmId),
                "id": id,
                "result": [
                    "threads": [
                        ["id": "t-keep", "title": "Keep me", "cwd": "/w", "model": "m", "placement": "active", "position": 0, "status": "idle", "unread": false],
                        ["id": "t-drop", "title": "Delete me", "cwd": "/w", "model": "m", "placement": "active", "position": 1, "status": "idle", "unread": false],
                    ],
                    "items": [],
                    "queued": [],
                    "alerts": [:],
                ],
            ]
        }
        opener.enqueue(socket)
        let store = ThreadStore(relay: RelayClient(connector: opener, timing: storeTiming), cacheDirectory: dir)
        store.start()
        #expect(await eventually { store.connection == .open })
        socket.deliver(["type": "hosts", "hosts": [["id": .string(vmId), "name": "Legacy VM", "protocol": 1, "version": "0.40.0"]]])
        try #require(await eventually { store.host(vmId)?.syncGeneration == 1 })
        await SavedSidebar.drain()

        // Delete one thread; saved sidebar updates without t-drop while keeping t-keep.
        socket.deliver([
            "type": "event", "host": .string(vmId), "event": "river-pilot-event",
            "payload": ["kind": "threadDeleted", "threadId": "t-drop", "deleted": true],
        ])
        #expect(await eventually { store.host(vmId)?.thread("t-drop") == nil })
        await SavedSidebar.drain()
        let afterFirstDelete = try #require(SavedSidebar.hosts(in: dir).first { $0.id == vmId })
        #expect(afterFirstDelete.thread("t-keep") != nil)
        #expect(afterFirstDelete.thread("t-drop") == nil)

        // Delete the final non-retired thread; stale saved sidebar file is removed.
        socket.deliver([
            "type": "event", "host": .string(vmId), "event": "river-pilot-event",
            "payload": ["kind": "threadDeleted", "threadId": "t-keep", "deleted": true],
        ])
        #expect(await eventually { store.host(vmId)?.thread("t-keep") == nil })
        await SavedSidebar.drain()
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(vmId).sidebar.json").path))
        store.stop()
    }
}
