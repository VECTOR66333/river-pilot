import Foundation
import RiverPilotFixtureHost
import Testing

@testable import RiverPilotKit

@Suite(.timeLimit(.minutes(1)))
@MainActor
struct ModelSettingsTests {
    private func connectedStore(
        responder: @escaping @Sendable (JSONValue) -> JSONValue? = FakeHost.responder()
    ) async throws -> (ThreadStore, ScriptedSocket, ScriptedOpener) {
        let opener = ScriptedOpener()
        let socket = ScriptedSocket()
        socket.responder = responder
        opener.enqueue(socket)
        let relay = RelayClient(connector: opener, timing: storeTiming)
        let store = ThreadStore(relay: relay)
        store.start()
        #expect(await eventually { store.connection == .open })
        socket.deliver(FakeHost.hostsFrame)
        #expect(await eventually { store.host(Fixtures.mac)?.syncGeneration == 1 })
        return (store, socket, opener)
    }

    // MARK: - Wire encoding & decoding

    @Test func setModelActionEncodingMatchesAndroidWireFormatExactly() throws {
        let withWindow = Action.setModel(
            threadId: "t", model: "gpt-6-astra", effort: "xhigh", contextWindow: 1_000_000
        ).json
        let expectedWithWindow: JSONValue = [
            "action": "set_model",
            "id": "t",
            "model": "gpt-6-astra",
            "effort": "xhigh",
            "contextWindow": 1_000_000,
        ]
        #expect(withWindow == expectedWithWindow)
        let encodedWithWindow = String(decoding: try JSONCoding.encoder.encode(withWindow), as: UTF8.self)
        #expect(
            encodedWithWindow
                == #"{"action":"set_model","contextWindow":1000000,"effort":"xhigh","id":"t","model":"gpt-6-astra"}"#
        )

        let defaultWindow = Action.setModel(
            threadId: "t", model: "gpt-6-astra", effort: "high", contextWindow: nil
        ).json
        let expectedDefault: JSONValue = [
            "action": "set_model",
            "id": "t",
            "model": "gpt-6-astra",
            "effort": "high",
            "contextWindow": .null,
        ]
        #expect(defaultWindow == expectedDefault)
        let encodedDefault = String(decoding: try JSONCoding.encoder.encode(defaultWindow), as: UTF8.self)
        #expect(
            encodedDefault
                == #"{"action":"set_model","contextWindow":null,"effort":"high","id":"t","model":"gpt-6-astra"}"#
        )
    }

    @Test func threadDecodesMissingAndLegacyModelSettingFieldsTolerantly() throws {
        // Old daemon: omits effort, window, and contextWindow completely.
        let oldDaemon: JSONValue = [
            "id": "t-old", "title": "Old", "cwd": "/tmp", "model": "gpt-6-astra",
            "placement": "active", "position": 0, "status": "running", "unread": false,
        ]
        let decodedOld = try oldDaemon.decode(RiverPilotThread.self)
        #expect(decodedOld.model == "gpt-6-astra")
        #expect(decodedOld.effort == nil)
        #expect(decodedOld.window == nil)
        #expect(decodedOld.contextWindow == nil)
        #expect(decodedOld.chosenWindow == nil)

        // Daemon carrying legacy window and effort with null contextWindow.
        let legacyWindow: JSONValue = [
            "id": "t-legacy", "title": "Legacy", "cwd": "/tmp", "model": "claude-opus-5",
            "effort": "xhigh", "window": 1_000_000, "contextWindow": .null,
            "placement": "active", "position": 0, "status": "running", "unread": false,
        ]
        let decodedLegacy = try legacyWindow.decode(RiverPilotThread.self)
        #expect(decodedLegacy.effort == "xhigh")
        #expect(decodedLegacy.chosenWindow == 1_000_000)

        // Daemon carrying explicit contextWindow and unknown future fields (tolerated by Codable).
        let explicitWindow: JSONValue = [
            "id": "t-new", "title": "New", "cwd": "/tmp", "model": "claude-opus-5",
            "effort": "medium", "window": 0, "contextWindow": 1_000_000,
            "futureField": ["nested": true],
            "placement": "active", "position": 0, "status": "running", "unread": false,
        ]
        let decodedExplicit = try explicitWindow.decode(RiverPilotThread.self)
        #expect(decodedExplicit.chosenWindow == 1_000_000)
        #expect(decodedExplicit.effort == "medium")
    }

    // MARK: - Model catalog & presentation

    @Test func modelListMatchesAndroidAndDesktopValidationAndOrdering() throws {
        let list = try FixtureModelSettings.catalog.decode(ModelList.self)
        let unset = RiverPilotThread(id: "t", title: "T")
        #expect(list.settings(for: unset) == ModelSettings(model: "gpt-6-astra", effort: "medium", contextWindow: nil))

        let tuned = RiverPilotThread(id: "t", title: "T", model: "claude-opus-5", effort: "xhigh", contextWindow: 1_000_000)
        #expect(list.settings(for: tuned) == ModelSettings(model: "claude-opus-5", effort: "xhigh", contextWindow: 1_000_000))

        // Unsupported effort falls back to high (or highest supported when high is absent); empty efforts stays as-is.
        #expect(list.effort(for: "glm-5.3", desired: "xhigh") == "high")
        #expect(list.effort(for: "glm-5.3", desired: "max") == "max")
        let customCatalog = ModelList(models: [
            ModelOption(id: "no-effort", owner: "custom", efforts: [], contextWindows: [128_000]),
            ModelOption(id: "low-med", owner: "custom", efforts: ["low", "medium"], contextWindows: [128_000]),
        ])
        #expect(customCatalog.effort(for: "no-effort", desired: "medium") == "medium")
        #expect(customCatalog.effort(for: "low-med", desired: "xhigh") == "medium")

        // Context window validation keeps supported tiers and clears unsupported ones.
        #expect(list.window(for: "glm-5.3", desired: 1_000_000) == nil)
        #expect(list.window(for: "gpt-6-astra", desired: 1_000_000) == 1_000_000)

        // Listed order: current first, then openai, anthropic, google, then remaining owners alphabetically.
        #expect(list.listed(current: "claude-opus-5").map(\.id) == ["claude-opus-5", "gpt-6-astra", "glm-5.3"])
        #expect(list.listed(current: "custom-model").map(\.id) == ["custom-model", "gpt-6-astra", "claude-opus-5", "glm-5.3"])
        #expect(list.listed(current: "claude-opus-5", query: "ASTRA").map(\.id) == ["gpt-6-astra"])

        #expect([200_000, 262_144, 1_000_000, 1_500_000].map(ModelList.windowLabel) == ["200K", "262K", "1M", "1.5M"])
    }

    @Test func presentationFormatsSavedSelectionAndSavingState() {
        let unset = RiverPilotThread(id: "t", title: "T", status: .running)
        #expect(ModelSelectionPresentation.label(thread: unset) == "Model")

        let saved = RiverPilotThread(
            id: "t", title: "T", model: "anthropic/claude-opus-5", effort: "xhigh",
            contextWindow: 1_000_000, status: .running
        )
        #expect(ModelSelectionPresentation.label(thread: saved) == "claude-opus-5 · xhigh · 1M")

        let saving = ModelChangeState.saving(id: UUID(), requested: ModelSettings(model: "glm-5.3", effort: "max"))
        #expect(ModelSelectionPresentation.label(thread: saved, changeState: saving) == "Saving…")

        let unconfirmed = ModelChangeState.unconfirmed(id: UUID(), requested: ModelSettings(model: "glm-5.3", effort: "max"))
        #expect(ModelSelectionPresentation.label(thread: saved, changeState: unconfirmed) == "Refreshing…")

        let refused = ModelChangeState.refused(id: UUID(), message: "Change refused: privacy-locked")
        #expect(ModelSelectionPresentation.label(thread: saved, changeState: refused) == "claude-opus-5 · xhigh · 1M")
    }

    // MARK: - Capability gating, busy apply, refusal, and Send-as-steer while pending

    @Test func hostWithoutModelSettingsIsNotAskedForModelsAndProxySuppressesPicker() async throws {
        let baseSnapshot = try Fixtures.json("result_snapshot.json")["result"]!
        guard case .object(var stripped) = baseSnapshot,
            case .object(var caps) = stripped["capabilities"]
        else {
            Issue.record("expected capabilities object")
            return
        }
        caps["modelSettings"] = false
        stripped["capabilities"] = .object(caps)
        let proxySnapshot = JSONValue.object(stripped)
        let fallback = FakeHost.responder()

        let (store, socket, _) = try await connectedStore { frame in
            if frame["call"]?.stringValue == "snapshot", let id = frame["id"] {
                return ["type": "result", "host": .string(Fixtures.mac), "id": id, "result": proxySnapshot]
            }
            return fallback(frame)
        }
        defer { store.stop() }

        #expect(store.host(Fixtures.mac)?.snapshot?.capabilities?.modelSettings == false)
        do {
            _ = try await store.models(host: Fixtures.mac)
            Issue.record("models must refuse when modelSettings is false")
        } catch {
            #expect(error as? StoreError == .modelSettingsUnsupported)
        }
        #expect(!socket.sentFrames.contains { $0["call"]?.stringValue == "models" })
    }

    @Test func hasFullRowDistinguishesOwnedRowsFromSidebarStubsAndRetiredTitles() {
        let full = RiverPilotThread(id: "full", title: "Full")
        let stub = SidebarThread(thread: RiverPilotThread(id: "stub", title: "Stub"), host: "other")
        var snapshot = Snapshot(threads: [full], sidebarThreads: [stub])
        snapshot.retiredTitles = ["retired": "Old"]
        let host = HostState(id: "h", name: "Mac", online: true, lastSeen: Date(), snapshot: snapshot)

        #expect(host.hasFullRow("full"))
        #expect(!host.hasFullRow("stub"))
        #expect(!host.hasFullRow("retired"))
        #expect(host.thread("stub") != nil)
        #expect(host.thread("retired") != nil)
    }

    @Test func applyingWhileBusyShowsSavingAllowsConcurrentSteerAndReconcilesOnConfirm() async throws {
        let held = HeldCall()
        let fallback = FakeHost.responder()
        let initialSnapshot = try Fixtures.json("result_snapshot.json")["result"]!

        let (store, socket, _) = try await connectedStore { frame in
            let call = frame["call"]?.stringValue
            if call == "models", let id = frame["id"] {
                return ["type": "result", "host": .string(Fixtures.mac), "id": id, "result": FixtureModelSettings.catalog]
            }
            if call == "act", frame["args"]?["action"]?["action"]?.stringValue == "set_model" {
                held.store(frame)
                return nil
            }
            return fallback(frame)
        }
        defer { store.stop() }

        let key = ThreadKey(host: Fixtures.mac, thread: Fixtures.ship)
        #expect(store.host(Fixtures.mac)?.thread(Fixtures.ship)?.status == .running)

        let list = try await store.models(host: Fixtures.mac)
        #expect(list.defaultModel == "gpt-6-astra")

        // Start set_model while the thread is running; the host holds the reply.
        let requested = ModelSettings(model: "claude-opus-5", effort: "xhigh", contextWindow: 1_000_000)
        let saveTask = Task {
            await store.setModel(host: Fixtures.mac, threadId: Fixtures.ship, settings: requested)
        }
        #expect(await eventually { held.frame != nil })
        guard case .saving(_, let pendingRequested) = store.modelChanges[key] else {
            Issue.record("expected .saving state while set_model is in flight")
            return
        }
        #expect(pendingRequested == requested)
        #expect(ModelSelectionPresentation.label(thread: store.host(Fixtures.mac)!.thread(Fixtures.ship)!, changeState: store.modelChanges[key]) == "Saving…")

        // Send-as-steer MUST proceed immediately while set_model is still pending.
        let sendTask = store.send(host: Fixtures.mac, threadId: Fixtures.ship, prompt: "steer now", request: "steer-1")
        await sendTask.value
        let steerFrames = socket.sentFrames.filter { frame in
            let action = frame["args"]?["action"]
            return action?["action"]?.stringValue == "send" && action?["request"]?.stringValue == "steer-1"
        }
        #expect(steerFrames.count == 1)
        #expect(steerFrames.first?["args"]?["action"]?["delivery"]?.stringValue == "steer")
        // set_model is still pending; Send did not block on it or cancel it.
        if case .saving = store.modelChanges[key] {} else {
            Issue.record("set_model should still be saving while act reply is held")
        }

        // Now confirm set_model from the host (emit thread event then reply, as action::set_model does).
        let setModelFrame = try #require(held.frame)
        let action = try #require(setModelFrame["args"]?["action"])
        #expect(
            action
                == [
                    "action": "set_model",
                    "id": .string(Fixtures.ship),
                    "model": "claude-opus-5",
                    "effort": "xhigh",
                    "contextWindow": 1_000_000,
                ]
        )
        guard case .success(let change) = FixtureModelSettings.apply(action, to: initialSnapshot) else {
            Issue.record("FixtureModelSettings should accept valid set_model")
            return
        }
        for (event, payload) in change.events {
            socket.deliver(["type": "event", "host": .string(Fixtures.mac), "event": .string(event), "payload": payload])
        }
        socket.deliver(["type": "result", "host": .string(Fixtures.mac), "id": setModelFrame["id"]!, "result": change.thread])

        let confirmed = await saveTask.value
        #expect(confirmed)
        #expect(store.modelChanges[key] == nil)
        let updated = try #require(store.host(Fixtures.mac)?.thread(Fixtures.ship))
        #expect(updated.model == "claude-opus-5")
        #expect(updated.effort == "xhigh")
        #expect(updated.chosenWindow == 1_000_000)
        #expect(updated.status == .running, "choosing a model for the next turn never stops the running turn")
    }

    @Test func refusedSetModelReconcilesToAuthoritativeRowAndRecordsError() async throws {
        let fallback = FakeHost.responder()
        let (store, socket, _) = try await connectedStore { frame in
            if frame["call"]?.stringValue == "act",
                frame["args"]?["action"]?["action"]?.stringValue == "set_model",
                let id = frame["id"]
            {
                return [
                    "type": "error",
                    "host": .string(Fixtures.mac),
                    "id": id,
                    "error": "This thread is privacy-locked",
                ]
            }
            return fallback(frame)
        }
        defer { store.stop() }

        let key = ThreadKey(host: Fixtures.mac, thread: Fixtures.ship)
        // Seed a known authoritative model on the thread first.
        let seeded = RiverPilotThread(
            id: Fixtures.ship, title: "Ship", cwd: "/tmp", model: "claude-opus-5", effort: "high",
            status: .running
        )
        socket.deliver([
            "type": "event", "host": .string(Fixtures.mac), "event": "river-pilot-event",
            "payload": ["kind": "thread", "threadId": .string(Fixtures.ship), "thread": try JSONValue(encoding: seeded)],
        ])
        #expect(await eventually { store.host(Fixtures.mac)?.thread(Fixtures.ship)?.model == "claude-opus-5" })

        let ok = await store.setModel(
            host: Fixtures.mac,
            threadId: Fixtures.ship,
            settings: ModelSettings(model: "glm-5.3", effort: "max", contextWindow: nil)
        )
        #expect(!ok)
        guard case .refused(_, let message) = store.modelChanges[key] else {
            Issue.record("expected .refused state on host rejection")
            return
        }
        #expect(message.contains("privacy-locked"))
        // Row stays reconciled to the owner's authoritative model/effort.
        let current = try #require(store.host(Fixtures.mac)?.thread(Fixtures.ship))
        #expect(current.model == "claude-opus-5")
        #expect(current.effort == "high")

        store.clearModelChangeNotice(key)
        #expect(store.modelChanges[key] == nil)
    }

    @Test func lateSetModelReplyNeverOverwritesNewerConcurrentThreadEvent() async throws {
        let held = HeldCall()
        let fallback = FakeHost.responder()
        let initialSnapshot = try Fixtures.json("result_snapshot.json")["result"]!

        let (store, socket, _) = try await connectedStore { frame in
            if frame["call"]?.stringValue == "act",
                frame["args"]?["action"]?["action"]?.stringValue == "set_model"
            {
                held.store(frame)
                return nil
            }
            return fallback(frame)
        }
        defer { store.stop() }

        let saveTask = Task {
            await store.setModel(
                host: Fixtures.mac,
                threadId: Fixtures.ship,
                settings: ModelSettings(model: "claude-opus-5", effort: "medium", contextWindow: nil)
            )
        }
        #expect(await eventually { held.frame != nil })
        let setModelFrame = try #require(held.frame)

        // Meanwhile another client writes glm-5.3 · max on the owner and its event arrives first.
        let newer = RiverPilotThread(
            id: Fixtures.ship, title: "Ship", cwd: "/tmp", model: "glm-5.3", effort: "max",
            status: .running
        )
        socket.deliver([
            "type": "event", "host": .string(Fixtures.mac), "event": "river-pilot-event",
            "payload": ["kind": "thread", "threadId": .string(Fixtures.ship), "thread": try JSONValue(encoding: newer)],
        ])
        #expect(await eventually { store.host(Fixtures.mac)?.thread(Fixtures.ship)?.model == "glm-5.3" })

        // Now the stale act reply carrying claude-opus-5 arrives; it must not regress glm-5.3.
        guard case .success(let stale) = FixtureModelSettings.apply(setModelFrame["args"]!["action"]!, to: initialSnapshot) else {
            Issue.record("expected stale fixture thread")
            return
        }
        socket.deliver(["type": "result", "host": .string(Fixtures.mac), "id": setModelFrame["id"]!, "result": stale.thread])

        #expect(await saveTask.value)
        let finalThread = try #require(store.host(Fixtures.mac)?.thread(Fixtures.ship))
        #expect(finalThread.model == "glm-5.3")
        #expect(finalThread.effort == "max")
    }

    @Test func setModelRevalidatesCapabilityAndFullRowBeforeSending() async throws {
        let baseSnapshot = try Fixtures.json("result_snapshot.json")["result"]!
        let mode = SnapshotMode(base: baseSnapshot)
        let fallback = FakeHost.responder()

        let (store, socket, _) = try await connectedStore { frame in
            if frame["call"]?.stringValue == "snapshot", let id = frame["id"] {
                return ["type": "result", "host": .string(Fixtures.mac), "id": id, "result": mode.current]
            }
            return fallback(frame)
        }
        defer { store.stop() }

        let key = ThreadKey(host: Fixtures.mac, thread: Fixtures.ship)
        #expect(store.canSetModel(host: Fixtures.mac, threadId: Fixtures.ship))

        // Host falls back to a proxy route that suppresses modelSettings.
        mode.useProxy()
        store.resync(host: Fixtures.mac)
        #expect(await eventually { store.host(Fixtures.mac)?.syncGeneration == 2 })
        #expect(!store.canSetModel(host: Fixtures.mac, threadId: Fixtures.ship))

        let proxyResult = await store.setModel(
            host: Fixtures.mac,
            threadId: Fixtures.ship,
            settings: ModelSettings(model: "claude-opus-5", effort: "high", contextWindow: nil)
        )
        #expect(!proxyResult)
        if case .refused = store.modelChanges[key] {} else {
            Issue.record("expected .refused when route lost modelSettings")
        }
        #expect(!socket.sentFrames.contains { $0["call"]?.stringValue == "act" })

        // Host regains modelSettings, but thread is now only a retired title (no full row).
        mode.useRetiredTitleOnly(threadId: Fixtures.ship)
        store.resync(host: Fixtures.mac)
        #expect(await eventually { store.host(Fixtures.mac)?.syncGeneration == 3 })
        #expect(!store.canSetModel(host: Fixtures.mac, threadId: Fixtures.ship))

        let stubResult = await store.setModel(
            host: Fixtures.mac,
            threadId: Fixtures.ship,
            settings: ModelSettings(model: "claude-opus-5", effort: "high", contextWindow: nil)
        )
        #expect(!stubResult)
        #expect(!socket.sentFrames.contains { $0["call"]?.stringValue == "act" })
    }

    @Test(arguments: [false, true])
    func disconnectDuringSetModelSettlesAgainstAuthoritativeSnapshotOnReconnect(appliedOnHost: Bool) async throws {
        let held = HeldCall()
        let fallback = FakeHost.responder()
        let baseSnapshot = try Fixtures.json("result_snapshot.json")["result"]!
        let requested = ModelSettings(model: "claude-opus-5", effort: "xhigh", contextWindow: 1_000_000)

        let (store, first, opener) = try await connectedStore { frame in
            if frame["call"]?.stringValue == "act",
                frame["args"]?["action"]?["action"]?.stringValue == "set_model"
            {
                held.store(frame)
                return nil
            }
            return fallback(frame)
        }
        defer { store.stop() }

        let key = ThreadKey(host: Fixtures.mac, thread: Fixtures.ship)
        let saveTask = Task {
            await store.setModel(host: Fixtures.mac, threadId: Fixtures.ship, settings: requested)
        }
        #expect(await eventually { held.frame != nil })

        // Prepare the reconnecting host's authoritative snapshot: either the host committed
        // the change before the socket dropped, or it never ran.
        let reconnectSnapshot: JSONValue
        if appliedOnHost,
            let action = held.frame?["args"]?["action"],
            case .success(let change) = FixtureModelSettings.apply(action, to: baseSnapshot)
        {
            reconnectSnapshot = change.snapshot
        } else {
            reconnectSnapshot = baseSnapshot
        }

        let second = ScriptedSocket()
        second.responder = { frame in
            if frame["call"]?.stringValue == "snapshot", let id = frame["id"] {
                return ["type": "result", "host": .string(Fixtures.mac), "id": id, "result": reconnectSnapshot]
            }
            return fallback(frame)
        }
        opener.enqueue(second)
        first.drop()

        let disconnectedResult = await saveTask.value
        #expect(!disconnectedResult)
        // Before the replacement snapshot arrives, the change is marked .unconfirmed ("Refreshing…").
        #expect(await eventually {
            if case .unconfirmed(_, let req) = store.modelChanges[key] { return req == requested }
            return false
        })

        // Reconnect and deliver the authoritative snapshot.
        #expect(await eventually { store.connection == .open })
        second.deliver(FakeHost.hostsFrame)
        #expect(await eventually { store.host(Fixtures.mac)?.syncGeneration == 2 })

        if appliedOnHost {
            #expect(store.modelChanges[key] == nil, "confirmed change clears unconfirmed state on reconnect")
            let thread = try #require(store.host(Fixtures.mac)?.thread(Fixtures.ship))
            #expect(thread.model == "claude-opus-5")
            #expect(thread.effort == "xhigh")
            #expect(thread.chosenWindow == 1_000_000)
        } else {
            guard case .refused(_, let message) = store.modelChanges[key] else {
                Issue.record("expected unapplied change to settle to .refused on reconnect")
                return
            }
            #expect(message.contains("Connection was lost"))
            let thread = try #require(store.host(Fixtures.mac)?.thread(Fixtures.ship))
            #expect(thread.model == "")
        }
    }

    @Test(arguments: [false, true])
    func backgroundPauseDuringSetModelMarksUnconfirmedAndReconcilesOnResume(appliedOnHost: Bool) async throws {
        let held = HeldCall()
        let fallback = FakeHost.responder()
        let baseSnapshot = try Fixtures.json("result_snapshot.json")["result"]!
        let requested = ModelSettings(model: "claude-opus-5", effort: "xhigh", contextWindow: 1_000_000)

        let opener = ScriptedOpener()
        let first = ScriptedSocket()
        first.responder = { frame in
            if frame["call"]?.stringValue == "act",
                frame["args"]?["action"]?["action"]?.stringValue == "set_model"
            {
                held.store(frame)
                return nil
            }
            return fallback(frame)
        }
        opener.enqueue(first)

        let allocator = SlotTokenAllocator()
        let multi = MultiRelay(
            timing: storeTiming,
            allocator: allocator,
            initialSlots: [
                InitialSlotSpec(
                    token: allocator.allocate(hostId: Fixtures.mac, endpointId: nil),
                    hostId: Fixtures.mac,
                    endpointId: nil,
                    connector: opener
                )
            ]
        )
        let store = ThreadStore(relay: multi)
        store.start()
        defer { store.stop() }

        #expect(await eventually { store.connection == .open })
        first.deliver(FakeHost.hostsFrame)
        #expect(await eventually { store.host(Fixtures.mac)?.syncGeneration == 1 })

        let key = ThreadKey(host: Fixtures.mac, thread: Fixtures.ship)
        let saveTask = Task {
            await store.setModel(host: Fixtures.mac, threadId: Fixtures.ship, settings: requested)
        }
        #expect(await eventually { held.frame != nil })

        // Background pause drains and closes the slot, rejecting in-flight calls with RelayError.closed.
        let resumeSnapshot: JSONValue
        if appliedOnHost,
            let action = held.frame?["args"]?["action"],
            case .success(let change) = FixtureModelSettings.apply(action, to: baseSnapshot)
        {
            resumeSnapshot = change.snapshot
        } else {
            resumeSnapshot = baseSnapshot
        }

        let second = ScriptedSocket()
        second.responder = { frame in
            if frame["call"]?.stringValue == "snapshot", let id = frame["id"] {
                return ["type": "result", "host": .string(Fixtures.mac), "id": id, "result": resumeSnapshot]
            }
            return fallback(frame)
        }
        opener.enqueue(second)

        _ = await multi.pause()
        let pauseResult = await saveTask.value
        #expect(!pauseResult)
        #expect(await eventually {
            if case .unconfirmed(_, let req) = store.modelChanges[key] { return req == requested }
            return false
        })

        // Returning to foreground resumes the slot and delivers the authoritative snapshot.
        await multi.resume()
        second.deliver(FakeHost.hostsFrame)
        #expect(await eventually { store.host(Fixtures.mac)?.syncGeneration == 2 })

        if appliedOnHost {
            #expect(store.modelChanges[key] == nil, "change committed before background pause clears on resume without false refusal")
            let thread = try #require(store.host(Fixtures.mac)?.thread(Fixtures.ship))
            #expect(thread.model == "claude-opus-5")
            #expect(thread.effort == "xhigh")
            #expect(thread.chosenWindow == 1_000_000)
        } else {
            guard case .refused(_, let message) = store.modelChanges[key] else {
                Issue.record("unapplied change interrupted by pause must settle to .refused on resume")
                return
            }
            #expect(message.contains("Connection was lost"))
            let thread = try #require(store.host(Fixtures.mac)?.thread(Fixtures.ship))
            #expect(thread.model == "")
        }
    }

    @Test func overlappingSetModelKeepsLatestRequestAndIgnoresStaleFailure() async throws {
        let held = HeldCalls()
        let fallback = FakeHost.responder()
        let baseSnapshot = try Fixtures.json("result_snapshot.json")["result"]!

        let (store, socket, _) = try await connectedStore { frame in
            if frame["call"]?.stringValue == "act",
                frame["args"]?["action"]?["action"]?.stringValue == "set_model"
            {
                held.append(frame)
                return nil
            }
            return fallback(frame)
        }
        defer { store.stop() }

        let key = ThreadKey(host: Fixtures.mac, thread: Fixtures.ship)
        let first = ModelSettings(model: "claude-opus-5", effort: "high", contextWindow: nil)
        let second = ModelSettings(model: "glm-5.3", effort: "max", contextWindow: nil)

        let firstTask = Task { await store.setModel(host: Fixtures.mac, threadId: Fixtures.ship, settings: first) }
        #expect(await eventually { held.frames.count == 1 })
        let secondTask = Task { await store.setModel(host: Fixtures.mac, threadId: Fixtures.ship, settings: second) }
        #expect(await eventually { held.frames.count == 2 })

        // First request fails after second request already superseded it: state must remain .saving(second).
        socket.deliver([
            "type": "error", "host": .string(Fixtures.mac), "id": held.frames[0]["id"]!,
            "error": "stale refusal",
        ])
        let firstResult = await firstTask.value
        #expect(!firstResult)
        guard case .saving(_, let pending) = store.modelChanges[key] else {
            Issue.record("stale first failure must not clear newer saving state")
            return
        }
        #expect(pending == second)

        // Second request succeeds and reconciles cleanly.
        let secondAction = try #require(held.frames[1]["args"]?["action"])
        guard case .success(let change) = FixtureModelSettings.apply(secondAction, to: baseSnapshot) else {
            Issue.record("expected second set_model to apply")
            return
        }
        for (event, payload) in change.events {
            socket.deliver(["type": "event", "host": .string(Fixtures.mac), "event": .string(event), "payload": payload])
        }
        socket.deliver(["type": "result", "host": .string(Fixtures.mac), "id": held.frames[1]["id"]!, "result": change.thread])

        #expect(await secondTask.value)
        #expect(store.modelChanges[key] == nil)
        #expect(store.host(Fixtures.mac)?.thread(Fixtures.ship)?.model == "glm-5.3")
    }
}

private final class HeldCall: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: JSONValue?
    var frame: JSONValue? { lock.withLock { stored } }
    func store(_ frame: JSONValue) {
        lock.withLock { stored = frame }
        Changes.shared.record()
    }
}

private final class HeldCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [JSONValue] = []
    var frames: [JSONValue] { lock.withLock { stored } }
    func append(_ frame: JSONValue) {
        lock.withLock { stored.append(frame) }
        Changes.shared.record()
    }
}

private final class SnapshotMode: @unchecked Sendable {
    private let lock = NSLock()
    private let base: JSONValue
    private var active: JSONValue

    init(base: JSONValue) {
        self.base = base
        self.active = base
    }

    var current: JSONValue { lock.withLock { active } }

    func useProxy() {
        lock.withLock {
            guard case .object(var snap) = base, case .object(var caps) = snap["capabilities"] else { return }
            caps["modelSettings"] = false
            snap["capabilities"] = .object(caps)
            active = .object(snap)
        }
    }

    func useRetiredTitleOnly(threadId: String) {
        lock.withLock {
            guard case .object(var snap) = base else { return }
            let remaining = (snap["threads"]?.arrayValue ?? []).filter { $0["id"]?.stringValue != threadId }
            snap["threads"] = .array(remaining)
            snap["retired"] = false
            snap["retiredTitles"] = [threadId: "Retired thread"]
            active = .object(snap)
        }
    }
}
