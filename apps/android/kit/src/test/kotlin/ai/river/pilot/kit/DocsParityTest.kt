package ai.river.pilot.kit

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.async
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

class DocsParityTest {
    private val hub = Fixtures.MAC
    private val owner = Fixtures.MINI
    private val brief = BriefSummary("b", "Report", revision = 1.0, at = "2026-01-01", host = owner)
    private val doc = ListedDoc(DocRef(hub, brief.id), DocCard.fromBrief(brief))

    @Test
    fun mergesByOwnerPrefersDirectRouteAndDoesNotConfuseIdenticalIds() {
        val proxy = DocumentsDecoder.decodeBriefs(listOf(brief).toJson())
        val direct = brief.copy(host = null, at = "2026-01-03", title = "Fresh report")
        val local = direct.copy(at = "2026-01-02", title = "Another report")
        val plans =
            DocumentsDecoder.decodePlans(
                    listOf(PlanSummary("p", "Peer plan", host = owner)).toJson()
                )
                .plans
        val hosts =
            mapOf(
                hub to HostDocsState(plans, proxy + local),
                owner to HostDocsState(briefs = listOf(direct)),
            )
        val merged = hosts.listedDocs(listOf(hub, owner), DocSegment.Briefs)
        assertEquals(listOf(DocRef(owner, "b"), DocRef(hub, "b")), merged.map { it.ref })
        assertEquals(listOf("Fresh report", "Another report"), merged.map { it.card.title })
        assertEquals(doc.key, merged.first().key)
        val plan = hosts.listedDocs(listOf(hub), DocSegment.Plans).single()
        assertEquals(owner, plan.owner)
        assertEquals(DocRef(hub, "p", owner), plan.ref)
    }

    @Test
    fun liveReplicaBeatsAStaleDirectListingInDocsAndSearch() {
        val proxy = brief.copy(revision = 2.0)
        val fresh = HostDocsState(briefs = listOf(proxy), loaded = true)
        val old = HostDocsState(briefs = listOf(brief.copy(host = null)))
        for (stale in listOf(old, old.copy(error = "unavailable", loaded = true))) {
            val hosts = mapOf(hub to fresh, owner to stale)
            val ref = DocRef(hub, brief.id, owner)
            val lists = hosts.listedDocs(hosts.keys.toList(), DocSegment.Briefs, setOf(hub))
            assertEquals(ref, lists.single().ref)
            val match = hosts.searchDocuments(DocSegment.Briefs, emptyMap()).single()
            assertEquals(hub, match.hostId)
            assertEquals(owner, match.ownerId)
        }
        val recovered = mapOf(hub to fresh, owner to old.copy(loaded = true))
        val newer = recovered.listedDocs(recovered.keys.toList(), DocSegment.Briefs).single()
        assertEquals(hub, newer.ref.host)
        assertTrue(BriefMarks().setRead(doc, true).unread(newer))
    }

    @Test
    fun sameIdLocalReadNeverMarksTheProxyOwner() = runTest {
        val local = brief.copy(host = null, title = "Local")
        val harness =
            Harness(
                this,
                responder = { frame ->
                    when (frame.getValue("call").jsonPrimitive.content) {
                        "snapshot" -> FakeHost.result(frame, snapshot().toJson())
                        "plans" -> FakeHost.result(frame, emptyList<PlanSummary>().toJson())
                        "read_brief" ->
                            if (frame["args"]?.jsonObject?.get("id") == null)
                                FakeHost.result(frame, listOf(brief, local).toJson())
                            else
                                FakeHost.result(
                                    frame,
                                    BriefDetail(brief.id, text = "Body").toJson(),
                                )
                        else -> FakeHost.responder()(frame)
                    }
                },
            )
        harness.connect(this)
        val docs = DocsStore()
        docs.refresh(harness.store, hub)
        val shown = docs.hosts.value.listedDocs(listOf(hub), DocSegment.Briefs).single()
        assertEquals(hub, shown.owner)
        assertFailsWith<IllegalStateException> {
            docs.readBrief(harness.store, hub, brief.id, owner)
        }
        docs.readBrief(harness.store, hub, brief.id, hub)
        assertTrue(docs.marks.value.unread(doc))
        assertFalse(docs.marks.value.unread(shown))
    }

    @Test
    fun localMarksSurviveRestartFollowTheirOwnerAndRespectFilters() {
        var saved: String? = null
        val docs = DocsStore { saved = it }
        val direct = ListedDoc(DocRef(owner, brief.id), doc.card.copy(host = null))
        val other = doc.copy(card = doc.card.copy(host = null))
        docs.toggleRead(doc)
        docs.toggleArchive(doc)
        val restored = DocsStore(saved)
        val marks = restored.marks.value
        assertTrue(marks.shows(BriefFilter.Archived, direct))
        assertFalse(marks.shows(BriefFilter.All, direct))
        assertFalse(marks.unread(direct))
        assertTrue(marks.shows(BriefFilter.Unread, other))
        val updated = doc.copy(card = doc.card.copy(revision = 2.0))
        assertTrue(marks.unread(updated))
        assertFalse(marks.shows(BriefFilter.Unread, updated))
        restored.toggleArchive(updated)
        assertTrue(restored.marks.value.shows(BriefFilter.Unread, updated))
        restored.toggleRead(updated)
        assertFalse(restored.marks.value.unread(updated))
        restored.toggleRead(updated)
        assertTrue(restored.marks.value.unread(updated))
        restored.toggleArchive(older())
        restored.forget(hub)
        assertTrue(restored.marks.value.archived(doc))
        restored.forget(owner)
        assertFalse(restored.marks.value.archived(doc))
    }

    private fun older() = doc.copy(card = doc.card.copy(revision = null))

    @Test
    fun olderHostsUseTheListedUpdateTimeWhenRevisionsAreAbsent() {
        val docs = DocsStore()
        docs.toggleRead(older())
        assertFalse(docs.marks.value.unread(older()))
        assertTrue(docs.marks.value.unread(doc.copy(card = older().card.copy(at = "2026-01-02"))))
    }

    private fun snapshot() =
        Snapshot(
            emptyList(),
            emptyList(),
            emptyList(),
            emptyMap(),
            capabilities = Capabilities(documents = true, buildPlan = true),
        )

    @Test
    fun lateReadThroughHubMarksOnlyTheOpenedVersionAndNotPreviewsOrFailedReads() = runTest {
        var version = 1.0
        var held: JsonObject? = null
        var result = BriefDetail("b", host = owner, html = "<p>Brief</p>", at = brief.at)
        var delayRead = false
        val harness =
            Harness(
                this,
                responder = { frame ->
                    when (frame.getValue("call").jsonPrimitive.content) {
                        "snapshot" -> FakeHost.result(frame, snapshot().toJson())
                        "plans" -> FakeHost.result(frame, emptyList<PlanSummary>().toJson())
                        "read_brief" -> {
                            assertEquals(hub, frame.getValue("host").jsonPrimitive.content)
                            if (frame["args"]?.jsonObject?.get("id") == null)
                                FakeHost.result(
                                    frame,
                                    listOf(brief.copy(revision = version)).toJson(),
                                )
                            else if (delayRead) {
                                held = frame
                                null
                            } else FakeHost.result(frame, result.toJson())
                        }
                        else -> FakeHost.responder()(frame)
                    }
                },
            )
        harness.connect(this)
        val docs = DocsStore()
        docs.refresh(harness.store, hub)
        docs.loadPreview(harness.store, hub, DocSegment.Briefs, doc.card)
        assertTrue(docs.marks.value.unread(doc))
        result = result.copy(id = "different")
        assertFailsWith<IllegalStateException> { docs.readBrief(harness.store, hub, brief.id) }
        result = result.copy(id = brief.id, host = hub)
        assertFailsWith<IllegalStateException> { docs.readBrief(harness.store, hub, brief.id) }
        // A local response omits host, even when our cached listing still names a peer.
        result = result.copy(host = null)
        assertFailsWith<IllegalStateException> {
            docs.readBrief(harness.store, hub, brief.id, owner)
        }
        assertTrue(docs.marks.value.unread(doc))
        delayRead = true
        val pending = async { docs.readBrief(harness.store, hub, brief.id) }
        runCurrent()
        version = 2.0
        docs.refresh(harness.store, hub)
        val reply = result.copy(host = owner)
        harness.socket.deliver(
            FakeHost.result(checkNotNull(held), mapOf("brief" to reply).toJson())
        )
        assertEquals(reply, pending.await())
        assertFalse(docs.marks.value.unread(doc))
        assertTrue(
            docs.marks.value.unread(
                docs.hosts.value.listedDocs(listOf(hub), DocSegment.Briefs).single()
            )
        )
        assertTrue(harness.socket.calls("set_brief_state").isEmpty())
    }

    @Test
    fun onlyTheIdleOwnersPlanIsBuildable() = runTest {
        val rows =
            listOf(
                thread("waiting", status = ThreadStatus.Waiting),
                thread("busy", status = ThreadStatus.Delegating),
                thread("queued"),
                thread("idle"),
            )
        val snapshot =
            snapshot()
                .copy(
                    threads = rows,
                    queued = listOf(QueuedMessage("q", "queued", "later", "queued")),
                )
        val harness =
            Harness(
                this,
                responder = { frame ->
                    if (frame.getValue("call").jsonPrimitive.content == "snapshot")
                        FakeHost.result(frame, snapshot.toJson())
                    else FakeHost.responder()(frame)
                },
            )
        harness.connect(this)
        val docs = DocsStore()
        val host = assertNotNull(harness.store.host(owner))
        val plan = PlanDetail("p", state = "active", revision = 2, threadId = "idle")
        assertNotNull(docs.buildTarget(harness.store, owner, host.syncGeneration, plan))
        for ((thread, block) in
            mapOf(
                "waiting" to BuildBlock.Waiting,
                "busy" to BuildBlock.Busy,
                "queued" to BuildBlock.Queued,
            )) {
            val blocked = plan.copy(threadId = thread)
            assertEquals(block, blocked.buildBlock(host))
            assertNull(docs.buildTarget(harness.store, owner, host.syncGeneration, blocked))
            docs.build(
                harness.store,
                blocked,
                PlanBuild(ThreadKey(owner, thread), "p", 2, host.syncGeneration),
            )
        }
        assertTrue(harness.socket.calls("build_plan").isEmpty())
    }
}
