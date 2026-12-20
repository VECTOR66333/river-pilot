package ai.river.pilot.kit

import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.ReceiveChannel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject

/** Live connection status of one directly paired computer. */
data class PairingConnectionStatus(
    val state: ConnectionState = ConnectionState.Connecting,
    val lastFailure: ConnectionFailure? = null,
    val suspended: Boolean = false,
    /**
     * Set after an offline failure; cleared on open, pause, or explicit user/foreground reconnect.
     */
    val retrying: Boolean = false,
)

/**
 * Multiplexes N directly paired River Pilot computers (each with its own [DirectLink] and
 * [RelayClient]) plus an optional in-flight pairing attempt into one [RelayTransport] stream for
 * [ThreadStore].
 *
 * Every paired computer connects independently: one dropping only marks its own hosts offline in
 * the merged [RelayUpdate.Hosts] list without disturbing other open computers. When two paired
 * computers are also host-linked to each other, calls and events for a host route through its
 * direct pairing rather than a peer's proxy.
 */
class MultiRelay(
    override val url: String,
    initialPairings: List<DirectPairing>,
    private val routes: (RiverPilotAddress) -> DirectRoute,
    private val dispatcher: CoroutineDispatcher,
    private val irohIdle: (endpointId: String) -> Unit = {},
    private val timing: RelayTiming = RelayTiming(),
    private val now: () -> Long = System::currentTimeMillis,
    private val onSlotEvent:
        (
            slotToken: Long,
            hostId: String,
            event: DirectLink.Event,
            epoch: Long,
            snapshot: DirectLink.Snapshot,
        ) -> Unit =
        { _, _, _, _, _ ->
        },
    private val onPairingEvent:
        (
            slotToken: Long,
            attemptId: Long,
            event: DirectLink.Event,
            epoch: Long,
            snapshot: DirectLink.Snapshot,
        ) -> Unit =
        { _, _, _, _, _ ->
        },
    private val slotDispatcherFactory: () -> CoroutineDispatcher = { dispatcher },
) : RelayTransport {
    private val scope = CoroutineScope(SupervisorJob() + dispatcher)
    private val channel = Channel<RelayUpdate>(capacity = UPDATE_CAPACITY)
    override val updates: ReceiveChannel<RelayUpdate> = channel

    private val slotStatesFlow = MutableStateFlow<Map<String, PairingConnectionStatus>>(emptyMap())
    val slotStates: StateFlow<Map<String, PairingConnectionStatus>> = slotStatesFlow

    private val hostConnectionsFlow = MutableStateFlow<Map<String, ConnectionState>>(emptyMap())
    override val hostConnections: StateFlow<Map<String, ConnectionState>> = hostConnectionsFlow

    private val pairingConnectionFlow = MutableStateFlow<ConnectionState?>(null)
    val pairingConnection: StateFlow<ConnectionState?> = pairingConnectionFlow

    /**
     * Emits the union of paired and advertised host IDs once every paired computer is open and has
     * delivered its host list, so stale cached hosts from earlier pairings can be pruned safely.
     */
    private val settledHostIdsFlow = MutableStateFlow<Set<String>?>(null)
    val settledHostIds: StateFlow<Set<String>?> = settledHostIdsFlow

    @Volatile private var proxyHubs: Map<String, String> = emptyMap()

    private val nextToken = AtomicLong(0L)
    private val activeSlotTokens = ConcurrentHashMap<String, Long>()
    private val promotingEndpoints = LinkedHashSet<String>()
    @Volatile private var ownedEndpointSnapshot: Set<String> = emptySet()

    private class Slot(
        val token: Long,
        val id: String,
        var pairing: DirectPairing,
        val link: DirectLink,
        val dispatcher: CoroutineDispatcher,
        var client: RelayClient,
    ) {
        var state: ConnectionState = ConnectionState.Connecting
        var openUpdate: RelayUpdate.State? = null
        var lastFailure: ConnectionFailure? = null
        var suspended: Boolean = false
        var retrying: Boolean = false
        var paused: Boolean = false
        /**
         * True once this slot is being replaced by a newer pairing; never restarted by
         * resume/reconnect.
         */
        var retiring: Boolean = false
        /** True only while this slot's socket has been sealed and is draining accepted frames. */
        var draining: Boolean = false
        var hosts: List<HostInfo> = emptyList()
        var reportedHosts: Boolean = false
        var collector: Job? = null
        var queuedEvents: Int = 0
        var capacityAvailable: CompletableDeferred<Unit>? = null

        fun releaseWaiters() {
            capacityAvailable?.complete(Unit)
            capacityAvailable = null
        }
    }

    private class PairingSlot(
        val token: Long,
        val attemptId: Long,
        val endpointId: String?,
        val link: DirectLink,
        val dispatcher: CoroutineDispatcher,
        val client: RelayClient,
    ) {
        @Volatile var paired: DirectPairing? = null
        val promoted = CompletableDeferred<Slot?>()
        var state: ConnectionState = ConnectionState.Connecting
        var openUpdate: RelayUpdate.State? = null
        var collector: Job? = null
    }

    private class ControlSegment(val baselineHostIds: Set<String>) {
        val invalidated = HashSet<String>()
        val states = ArrayList<RelayUpdate.State>(2)
        var hosts: List<HostInfo>? = null
        var routes: Map<String, RelayUpdate.State> = emptyMap()

        fun toUpdates(): List<RelayUpdate> {
            val out = ArrayList<RelayUpdate>(4)
            for (state in states) out.add(state)
            val merged = hosts
            if (merged != null) {
                val needBoundary = invalidated.isNotEmpty() && merged.any { it.id in invalidated }
                if (needBoundary) {
                    out.add(
                        RelayUpdate.Hosts(
                            merged.filterNot { it.id in invalidated },
                            routes = routes - invalidated,
                        )
                    )
                }
                out.add(RelayUpdate.Hosts(merged, routes = routes))
            }
            return out
        }
    }

    private class QueuedUpdate(
        val update: RelayUpdate? = null,
        val owner: Slot? = null,
        val control: ControlSegment? = null,
        val barrier: CompletableDeferred<Unit>? = null,
    )

    private val slots = LinkedHashMap<String, Slot>()
    private var pairingSlot: PairingSlot? = null
    private var hostRoute = LinkedHashMap<String, Slot>()
    private var hostRouteOpen = LinkedHashMap<String, RelayUpdate.State?>()
    @Volatile private var routeTokens: Map<String, RelayUpdate.State> = emptyMap()

    override fun openFor(host: String): RelayUpdate.State? = routeTokens[host]

    private var advertisedHosts: List<HostInfo> = emptyList()
    private var awayHosts: Set<String> = emptySet()
    private val pendingUpdates = ArrayDeque<QueuedUpdate>()
    /**
     * Currently editable trailing [ControlSegment]; sealed as soon as an Event/barrier follows or
     * the forwarder pops it.
     */
    private var editableControl: ControlSegment? = null
    private val outSignal = Channel<Unit>(Channel.CONFLATED)
    private var forwarder: Job? = null
    private var aggregateState: ConnectionState = ConnectionState.Connecting
    @Volatile private var aggregateOpenUpdate: RelayUpdate.State? = null
    override val openUpdate: RelayUpdate.State?
        get() = aggregateOpenUpdate

    private var started = false
    private var stopped = false
    private var pauseDrain: Job? = null
    private var lifecycleGeneration = 0L
    private var pairingGeneration = 0L

    init {
        for (pairing in initialPairings.distinctBy { it.hostId }) {
            val slot = createSlot(pairing)
            slots[pairing.hostId] = slot
            activeSlotTokens[pairing.hostId] = slot.token
        }
        refreshOwnedEndpoints()
        publishSlotMaps()
    }

    /** Returns the monotonic token of the slot currently owning `hostId`, or null if absent. */
    fun currentSlotToken(hostId: String): Long? = activeSlotTokens[hostId]

    /** Returns the directly paired hub ID currently proxying `hostId`, or null if not proxied. */
    fun proxyHubFor(hostId: String): String? = proxyHubs[hostId]?.takeIf { it != hostId }

    /**
     * Returns true if `endpointId` is currently owned by any settled slot, in-flight pairing
     * attempt, or promotion in progress (including while draining a replaced slot).
     */
    fun ownsEndpoint(endpointId: String): Boolean = endpointId in ownedEndpointSnapshot

    private fun refreshOwnedEndpoints() {
        ownedEndpointSnapshot = buildSet {
            for (slot in slots.values) slot.pairing.iroh?.endpointId?.let(::add)
            pairingSlot?.endpointId?.let(::add)
            addAll(promotingEndpoints)
        }
    }

    private fun createSlot(pairing: DirectPairing): Slot {
        val token = nextToken.incrementAndGet()
        val hostId = pairing.hostId
        lateinit var link: DirectLink
        link =
            DirectLink(
                saved = pairing,
                routes = routes,
                irohIdle = irohIdle,
                events = { event ->
                    val at = link.epoch
                    val snap = link.snapshot()
                    if (event is DirectLink.Event.Updated) {
                        scope.launch {
                            slots[hostId]
                                ?.takeIf { it.token == token }
                                ?.let { it.pairing = event.pairing }
                        }
                    } else if (event is DirectLink.Event.Suspended) {
                        scope.launch {
                            slots[hostId]
                                ?.takeIf { it.token == token }
                                ?.let {
                                    it.suspended = true
                                    publishSlotMaps()
                                }
                        }
                    }
                    onSlotEvent(token, hostId, event, at, snap)
                },
            )
        val slotDispatcher = slotDispatcherFactory()
        val client = RelayClient(url, link, slotDispatcher, timing)
        return Slot(token, hostId, pairing, link, slotDispatcher, client)
    }

    internal suspend fun pendingControlSegmentCount(): Int =
        withContext(dispatcher) { pendingUpdates.count { it.control != null } }

    /**
     * Appends an event to the ordered outbound queue, sealing any preceding trailing
     * [ControlSegment] so control frames can never be reordered across events.
     */
    private fun enqueueEvent(update: RelayUpdate.Event, owner: Slot) {
        if (stopped) return
        editableControl = null
        owner.queuedEvents++
        pendingUpdates.addLast(QueuedUpdate(update = update, owner = owner))
        ensureForwarder()
        outSignal.trySend(Unit)
    }

    private fun ensureEditableControl(baselineHosts: List<HostInfo>): ControlSegment {
        editableControl?.let {
            return it
        }
        val segment = ControlSegment(baselineHosts.mapTo(HashSet()) { it.id })
        editableControl = segment
        pendingUpdates.addLast(QueuedUpdate(control = segment))
        return segment
    }

    /**
     * Records a host-list transition into the O(1)-bounded trailing [ControlSegment]. Only hosts
     * present in [ControlSegment.baselineHostIds] are recorded in [ControlSegment.invalidated], so
     * transient hosts added and removed within one unobserved segment cannot grow memory while any
     * disconnect/reconnect or reroute of an observed host preserves its removal+re-add boundary.
     */
    private fun enqueueHostsTransition(
        previousAdvertised: List<HostInfo>,
        merged: List<HostInfo>,
        rerouted: Set<String>,
    ) {
        if (stopped) return
        val segment = ensureEditableControl(previousAdvertised)
        val mergedIds = merged.mapTo(HashSet()) { it.id }
        for (old in previousAdvertised) {
            if (old.id !in mergedIds && old.id in segment.baselineHostIds) {
                segment.invalidated.add(old.id)
            }
        }
        for (id in rerouted) {
            if (id in segment.baselineHostIds) segment.invalidated.add(id)
        }
        segment.hosts = merged
        segment.routes = routeTokens
        ensureForwarder()
        outSignal.trySend(Unit)
    }

    /**
     * Records an aggregate state transition into the O(1)-bounded trailing [ControlSegment]
     * (keeping at most 2 states: a non-Open boundary when needed + the latest state).
     */
    private fun enqueueStateTransition(update: RelayUpdate.State) {
        if (stopped) return
        val segment = ensureEditableControl(advertisedHosts)
        val states = segment.states
        if (states.isEmpty()) {
            states.add(update)
        } else if (states.last().state == update.state) {
            // Duplicate state: no-op.
        } else if (
            states.last().state != ConnectionState.Open && update.state != ConnectionState.Open
        ) {
            // Replace non-Open with newer non-Open (keeps the disconnect boundary).
            states[states.lastIndex] = update
        } else if (states.size == 1) {
            states.add(update)
        } else {
            // Already have 2 alternating states (e.g. [Open, Offline] or [Connecting, Open]).
            if (update.state == ConnectionState.Open) {
                states.clear()
                states.add(RelayUpdate.State(ConnectionState.Connecting))
                states.add(update)
            } else {
                states.clear()
                states.add(update)
            }
        }
        ensureForwarder()
        outSignal.trySend(Unit)
    }

    /** Waits until every update currently in [pendingUpdates] has been delivered into [channel]. */
    private suspend fun awaitForwarderDrain() {
        if (stopped) return
        editableControl = null
        val barrier = CompletableDeferred<Unit>()
        pendingUpdates.addLast(QueuedUpdate(barrier = barrier))
        ensureForwarder()
        outSignal.trySend(Unit)
        withTimeoutOrNull(PAUSE_DRAIN_BARRIER_MS) { barrier.await() }
    }

    private fun ensureForwarder() {
        if (forwarder != null || stopped) return
        forwarder =
            scope.launch {
                while (true) {
                    val next = pendingUpdates.removeFirstOrNull()
                    if (next == null) {
                        outSignal.receiveCatching().getOrNull() ?: break
                        continue
                    }
                    val barrier = next.barrier
                    if (barrier != null) {
                        barrier.complete(Unit)
                        continue
                    }
                    val control = next.control
                    if (control != null) {
                        // Seal before sending so any new control transition arriving mid-send
                        // starts
                        // a fresh segment rather than mutating or deleting frames already popped.
                        if (editableControl === control) editableControl = null
                        val frames = control.toUpdates()
                        for (frame in frames) channel.send(frame)
                        continue
                    }
                    val update = next.update ?: continue
                    try {
                        channel.send(update)
                    } finally {
                        next.owner?.let { slot ->
                            slot.queuedEvents = (slot.queuedEvents - 1).coerceAtLeast(0)
                            if (slot.queuedEvents < MAX_SLOT_QUEUED_EVENTS) slot.releaseWaiters()
                        }
                    }
                }
            }
    }

    private fun attachCollector(slot: Slot) {
        slot.collector?.cancel()
        val client = slot.client
        slot.collector =
            scope.launch {
                for (update in client.updates) {
                    if (slots[slot.id] !== slot || slot.client !== client) break
                    handleSlotUpdate(slot, update)
                }
            }
    }

    private suspend fun handleSlotUpdate(slot: Slot, update: RelayUpdate) {
        when (update) {
            is RelayUpdate.State -> {
                slot.state = update.state
                when (update.state) {
                    ConnectionState.Open -> {
                        slot.openUpdate = update
                        slot.suspended = false
                        slot.retrying = false
                    }
                    ConnectionState.Connecting -> {
                        slot.openUpdate = null
                        if (slot.hosts.isNotEmpty() || slot.reportedHosts) {
                            slot.hosts = emptyList()
                            slot.reportedHosts = false
                            recomputeAndPublishHosts()
                        }
                    }
                    is ConnectionState.Offline -> {
                        slot.openUpdate = null
                        slot.lastFailure = ConnectionFailure(update.state.reason, now())
                        slot.retrying = true
                        if (slot.hosts.isNotEmpty() || slot.reportedHosts) {
                            slot.hosts = emptyList()
                            slot.reportedHosts = false
                            recomputeAndPublishHosts()
                        }
                    }
                }
                publishSlotMaps()
                recomputeAndPublishAggregateState()
            }
            is RelayUpdate.Hosts -> {
                slot.hosts = update.hosts
                slot.reportedHosts = update.settled
                recomputeAndPublishHosts()
                publishSlotMaps()
            }
            is RelayUpdate.Event -> {
                while (!stopped && !slot.draining && slot.queuedEvents >= MAX_SLOT_QUEUED_EVENTS) {
                    val waiter =
                        slot.capacityAvailable
                            ?: CompletableDeferred<Unit>().also { slot.capacityAvailable = it }
                    waiter.await()
                }
                if (!stopped && update.host !in awayHosts && hostRoute[update.host] === slot) {
                    enqueueEvent(update, owner = slot)
                }
            }
        }
    }

    private fun publishSlotMaps() {
        slotStatesFlow.value =
            slots.mapValues { (_, slot) ->
                PairingConnectionStatus(
                    state = slot.state,
                    lastFailure = slot.lastFailure,
                    suspended = slot.suspended,
                    retrying = slot.retrying,
                )
            }
        val connections = LinkedHashMap<String, ConnectionState>()
        for ((hostId, slot) in hostRoute) {
            connections[hostId] =
                if (hostId in awayHosts) ConnectionState.Offline("Computer is away") else slot.state
        }
        for ((id, slot) in slots) {
            connections.putIfAbsent(id, slot.state)
        }
        hostConnectionsFlow.value = connections

        proxyHubs =
            hostRoute.entries
                .filter { (id, s) ->
                    id !in awayHosts &&
                        id !in slots &&
                        s.id != id &&
                        s.state == ConnectionState.Open
                }
                .associate { (id, s) -> id to s.id }

        settledHostIdsFlow.value =
            if (
                slots.isNotEmpty() &&
                    slots.values.all { it.state == ConnectionState.Open && it.reportedHosts }
            ) {
                buildSet {
                    addAll(slots.keys)
                    addAll(hostRoute.keys)
                }
            } else {
                null
            }
    }

    private fun recomputeAndPublishHosts() {
        val nextRoute = LinkedHashMap<String, Slot>()
        val nextOpen = LinkedHashMap<String, RelayUpdate.State?>()
        val byId = LinkedHashMap<String, HostInfo>()
        // Direct pairings take priority over linked/proxied copies of the same host.
        for (slot in slots.values) {
            if (slot.state != ConnectionState.Open) continue
            for (info in slot.hosts) {
                if (info.id == slot.id && !info.isAway) {
                    nextRoute[info.id] = slot
                    nextOpen[info.id] = slot.openUpdate
                    byId[info.id] = info
                }
            }
        }
        // A reachable proxy (even one still syncing) beats any earlier hub's copy.
        val nextAway = HashSet<String>()
        for (away in listOf(false, true)) {
            for (slot in slots.values) {
                if (slot.state != ConnectionState.Open) continue
                for (info in slot.hosts) {
                    if (info.isAway != away || info.id in nextRoute) continue
                    nextRoute[info.id] = slot
                    nextOpen[info.id] = slot.openUpdate
                    byId[info.id] = info
                    if (away) nextAway.add(info.id)
                }
            }
        }
        // Detect hosts that remained advertised across a direct/proxy or session switch so
        // ThreadStore drops their old Sync and fetches a fresh snapshot on the replacement
        // route. Enqueueing synchronously onto pendingUpdates guarantees the removal boundary
        // and re-add list stay strictly adjacent without blocking unrelated hosts on channel.send.
        val rerouted =
            nextRoute.keys.filterTo(HashSet()) { id ->
                val previousSlot = hostRoute[id]
                previousSlot != null &&
                    (previousSlot !== nextRoute[id] ||
                        hostRouteOpen[id] !== nextOpen[id] ||
                        (id in awayHosts) != (id in nextAway))
            }
        // A token represents one uninterrupted (slot, socket generation, live/away) route.
        // Never reuse it after removal, even if the same slot becomes preferred again.
        val previousTokens = routeTokens
        routeTokens =
            nextRoute.keys.associateWith { id ->
                previousTokens[id]?.takeUnless { id in rerouted }
                    ?: RelayUpdate.State(
                        ConnectionState.Open,
                        directHost = id.takeIf { nextRoute[id]?.id == id && id !in nextAway },
                    )
            }
        awayHosts = nextAway
        hostRoute = nextRoute
        hostRouteOpen = nextOpen
        val previousAdvertised = advertisedHosts
        val merged = byId.values.toList()
        if (rerouted.isNotEmpty() || merged != previousAdvertised) {
            advertisedHosts = merged
            enqueueHostsTransition(previousAdvertised, merged, rerouted)
        }
    }

    private fun recomputeAndPublishAggregateState() {
        val next =
            when {
                slots.values.any { it.state == ConnectionState.Open } -> ConnectionState.Open
                slots.values.any { it.state == ConnectionState.Connecting } ->
                    ConnectionState.Connecting
                slots.isNotEmpty() -> {
                    val reason =
                        slots.values
                            .mapNotNull { (it.state as? ConnectionState.Offline)?.reason }
                            .firstOrNull()
                            .orEmpty()
                    ConnectionState.Offline(reason)
                }
                pairingSlot != null -> pairingSlot!!.state
                else -> ConnectionState.Connecting
            }
        if (next != aggregateState) {
            aggregateState = next
            val update = RelayUpdate.State(next)
            aggregateOpenUpdate = if (next == ConnectionState.Open) update else null
            enqueueStateTransition(update)
        }
    }

    override suspend fun start() =
        withContext(dispatcher) {
            if (started || stopped) return@withContext
            started = true
            for (slot in slots.values.toList()) {
                if (stopped || slots[slot.id] !== slot || slot.paused || slot.retiring) continue
                attachCollector(slot)
                slot.client.start()
            }
        }

    override suspend fun close() =
        withContext(dispatcher) {
            stopped = true
            lifecycleGeneration++
            pairingGeneration++
            aggregateOpenUpdate = null
            cancelPairingLocked()
            val closing = slots.values.toList()
            slots.clear()
            activeSlotTokens.clear()
            promotingEndpoints.clear()
            refreshOwnedEndpoints()
            hostRoute.clear()
            hostRouteOpen.clear()
            routeTokens = emptyMap()
            awayHosts = emptySet()
            advertisedHosts = emptyList()
            publishSlotMaps()
            for (slot in closing) {
                slot.releaseWaiters()
                slot.collector?.cancel()
                slot.client.close()
            }
            forwarder?.cancel()
            forwarder = null
            editableControl = null
            for (queued in pendingUpdates) queued.barrier?.complete(Unit)
            pendingUpdates.clear()
            outSignal.close()
            channel.close()
            scope.cancel()
        }

    /**
     * Notifies every active (non-suspended, non-paused) pairing and any active pairing attempt of a
     * network change.
     */
    override suspend fun networkSwitched(): Boolean =
        withContext(dispatcher) {
            if (stopped) return@withContext false
            var retired = false
            for (slot in slots.values.toList()) {
                if (stopped || slots[slot.id] !== slot || slot.paused || slot.retiring) continue
                slot.link.networkChanged()
                if (!slot.suspended && slot.client.networkSwitched()) retired = true
            }
            if (!stopped) {
                pairingSlot?.let {
                    it.link.networkChanged()
                    it.client.networkSwitched()
                }
            }
            retired
        }

    /**
     * Reconnects every paired computer (clearing suspension/pause) and any active pairing attempt.
     */
    override suspend fun reconnectNow(fresh: Boolean): Boolean =
        withContext(dispatcher) {
            pauseDrain?.join()
            if (stopped) return@withContext false
            val gen = lifecycleGeneration
            var retired = false
            for (slot in slots.values.toList()) {
                if (
                    stopped ||
                        lifecycleGeneration != gen ||
                        slots[slot.id] !== slot ||
                        slot.retiring
                ) {
                    if (stopped || lifecycleGeneration != gen) return@withContext retired
                    continue
                }
                slot.suspended = false
                slot.retrying = false
                if (slot.paused) {
                    restartPausedSlot(slot)
                    retired = true
                } else if (slot.client.reconnectNow(fresh)) {
                    retired = true
                }
            }
            if (!stopped && lifecycleGeneration == gen) {
                pairingSlot?.client?.reconnectNow(fresh)
                if (!stopped && lifecycleGeneration == gen) {
                    publishSlotMaps()
                    recomputeAndPublishAggregateState()
                }
            }
            retired
        }

    /** Unsuspends and reconnects one paired computer (or all if `hostId` is not a direct slot). */
    suspend fun reconnectHost(hostId: String, fresh: Boolean = true): Boolean =
        withContext(dispatcher) {
            pauseDrain?.join()
            if (stopped) return@withContext false
            val gen = lifecycleGeneration
            val slot = slots[hostId]
            if (slot != null) {
                if (slot.retiring || slot.draining) return@withContext false
                slot.suspended = false
                slot.retrying = false
                val result =
                    if (slot.paused) {
                        restartPausedSlot(slot)
                        true
                    } else {
                        slot.client.reconnectNow(fresh)
                    }
                if (!stopped && lifecycleGeneration == gen) {
                    publishSlotMaps()
                    recomputeAndPublishAggregateState()
                }
                result
            } else {
                reconnectNow(fresh)
            }
        }

    /**
     * Pauses settled computer connections while the app is backgrounded: seals each open or
     * retiring socket and drains already-accepted frames (such as deletion events) to [ThreadStore]
     * before closing the client and releasing Iroh endpoints. Runs on [MultiRelay]'s own scope so
     * cancelling the caller (e.g. foregrounding mid-drain) cannot abandon a reader or drop buffered
     * frames; [resume] awaits the drain before replacing clients and collectors.
     */
    suspend fun pause(): Boolean {
        val job: Job =
            withContext(dispatcher) {
                if (stopped || pairingSlot != null) return@withContext null
                pauseDrain?.let { existing -> if (existing.isActive) return@withContext existing }
                val targets = slots.values.filter { !it.paused && !it.retiring }
                if (targets.isEmpty()) return@withContext null
                // Advance lifecycleGeneration so any concurrent resume()/reconnectNow() suspended
                // on
                // another slot's dispatcher abandons rather than restarting a slot mid-pause.
                lifecycleGeneration++
                for (slot in targets) {
                    slot.paused = true
                }
                scope
                    .launch {
                        try {
                            for (slot in targets) {
                                if (stopped || slots[slot.id] !== slot) continue
                                val collector = slot.collector
                                // Lift backpressure only for the slot being sealed so other
                                // unsealed
                                // slots remain bounded while this one drains accepted frames.
                                slot.draining = true
                                slot.releaseWaiters()
                                slot.client.drainAndClose()
                                collector?.join()
                                slot.draining = false
                                slot.collector = null
                                slot.openUpdate = null
                                slot.state = ConnectionState.Connecting
                                slot.retrying = false
                                slot.hosts = emptyList()
                                slot.reportedHosts = false
                                slot.pairing.iroh?.endpointId?.let(irohIdle)
                            }
                            if (!stopped) {
                                recomputeAndPublishHosts()
                                publishSlotMaps()
                                recomputeAndPublishAggregateState()
                                awaitForwarderDrain()
                            }
                        } finally {
                            if (pauseDrain === coroutineContext[Job]) pauseDrain = null
                        }
                    }
                    .also { pauseDrain = it }
            } ?: return false
        job.join()
        return true
    }

    /** Resumes paused or suspended connections when returning to the foreground. */
    suspend fun resume(fresh: Boolean = true) =
        withContext(dispatcher) {
            pauseDrain?.join()
            if (stopped) return@withContext
            val gen = lifecycleGeneration
            var restartedAny = false
            for (slot in slots.values.toList()) {
                if (stopped || lifecycleGeneration != gen) return@withContext
                if (slots[slot.id] !== slot || slot.retiring) continue
                slot.suspended = false
                slot.retrying = false
                if (slot.paused) {
                    restartPausedSlot(slot)
                    restartedAny = true
                } else {
                    slot.client.reconnectNow(fresh)
                }
            }
            if (!stopped && lifecycleGeneration == gen) {
                if (fresh) pairingSlot?.client?.reconnectNow(fresh = true)
                if (
                    !stopped && lifecycleGeneration == gen && (restartedAny || slots.isNotEmpty())
                ) {
                    publishSlotMaps()
                    recomputeAndPublishAggregateState()
                }
            }
        }

    private suspend fun restartPausedSlot(slot: Slot) {
        if (
            slot.retiring ||
                slot.draining ||
                pauseDrain?.isActive == true ||
                stopped ||
                slots[slot.id] !== slot
        ) {
            return
        }
        slot.paused = false
        slot.draining = false
        slot.retrying = false
        val client = RelayClient(url, slot.link, slot.dispatcher, timing)
        slot.client = client
        slot.state = ConnectionState.Connecting
        slot.openUpdate = null
        slot.hosts = emptyList()
        slot.reportedHosts = false
        attachCollector(slot)
        client.start()
    }

    /**
     * Starts a non-disruptive pairing attempt on its own temporary [DirectLink] and [RelayClient].
     * When `expectedHostId` is set, runs a single-attempt approval-free direct pairing that rejects
     * any welcome whose host ID differs.
     */
    suspend fun startPairing(
        attemptId: Long,
        link: PairingLink,
        deviceName: String,
        expectedHostId: String? = null,
    ) =
        withContext(dispatcher) {
            if (stopped) return@withContext
            val myPairingGen = ++pairingGeneration
            cancelPairingLocked()
            if (stopped || pairingGeneration != myPairingGen) return@withContext
            val token = nextToken.incrementAndGet()
            lateinit var directLink: DirectLink
            var holder: PairingSlot? = null
            directLink =
                DirectLink(
                    saved = null,
                    routes = routes,
                    irohIdle = irohIdle,
                    events = { event ->
                        val at = directLink.epoch
                        val snap = directLink.snapshot()
                        val alreadyPaired = holder?.paired
                        if (event is DirectLink.Event.Paired) {
                            holder?.paired = event.pairing
                            scope.launch {
                                val current = holder ?: return@launch
                                if (pairingSlot === current) {
                                    if (promotePairingLocked(current, event.pairing) != null) {
                                        onPairingEvent(token, attemptId, event, at, snap)
                                    }
                                }
                            }
                        } else if (alreadyPaired != null) {
                            val hostId = alreadyPaired.hostId
                            if (event is DirectLink.Event.Updated) {
                                scope.launch {
                                    slots[hostId]
                                        ?.takeIf { it.token == token }
                                        ?.let { it.pairing = event.pairing }
                                }
                            } else if (event is DirectLink.Event.Suspended) {
                                scope.launch {
                                    slots[hostId]
                                        ?.takeIf { it.token == token }
                                        ?.let {
                                            it.suspended = true
                                            publishSlotMaps()
                                        }
                                }
                            }
                            onSlotEvent(token, hostId, event, at, snap)
                        } else {
                            if (event is DirectLink.Event.PairingFailed) {
                                scope.launch {
                                    holder?.let { current ->
                                        if (pairingSlot === current) {
                                            cancelPairingLocked()
                                            if (slots.isEmpty()) recomputeAndPublishAggregateState()
                                        }
                                    }
                                }
                            }
                            onPairingEvent(token, attemptId, event, at, snap)
                        }
                    },
                )
            directLink.pair(link, deviceName, expectedHostId)
            val slotDispatcher = slotDispatcherFactory()
            val client = RelayClient(url, directLink, slotDispatcher, timing)
            val endpointId = (link.address as? RiverPilotAddress.Iroh)?.endpointId
            val attempt =
                PairingSlot(token, attemptId, endpointId, directLink, slotDispatcher, client)
            holder = attempt
            pairingSlot = attempt
            refreshOwnedEndpoints()
            pairingConnectionFlow.value = ConnectionState.Connecting
            attempt.collector =
                scope.launch {
                    var promoted: Slot? = null
                    for (update in client.updates) {
                        val active = promoted
                        if (active != null) {
                            if (slots[active.id] !== active || active.client !== client) break
                            handleSlotUpdate(active, update)
                            continue
                        }
                        val welcomed = attempt.paired
                        if (welcomed != null) {
                            val slot =
                                if (pairingSlot === attempt) {
                                    val promotedSlot = promotePairingLocked(attempt, welcomed)
                                    if (promotedSlot != null) {
                                        onPairingEvent(
                                            attempt.token,
                                            attempt.attemptId,
                                            DirectLink.Event.Paired(welcomed),
                                            attempt.link.epoch,
                                            attempt.link.snapshot(),
                                        )
                                    }
                                    promotedSlot
                                } else {
                                    attempt.promoted.await()
                                }
                            if (slot == null) break
                            promoted = slot
                            handleSlotUpdate(slot, update)
                            continue
                        }
                        if (pairingSlot !== attempt) break
                        if (update is RelayUpdate.State) {
                            attempt.state = update.state
                            if (update.state == ConnectionState.Open) attempt.openUpdate = update
                            pairingConnectionFlow.value = update.state
                            if (slots.isEmpty()) recomputeAndPublishAggregateState()
                        }
                    }
                }
            client.start()
            if (slots.isEmpty()) recomputeAndPublishAggregateState()
        }

    /** Cancels any pairing attempt in flight without affecting already-paired computers. */
    suspend fun cancelPairing() =
        withContext(dispatcher) {
            pairingGeneration++
            cancelPairingLocked()
            if (slots.isEmpty()) recomputeAndPublishAggregateState()
        }

    private suspend fun cancelPairingLocked() {
        val current = pairingSlot ?: return
        pairingSlot = null
        refreshOwnedEndpoints()
        pairingConnectionFlow.value = null
        current.promoted.complete(null)
        current.collector?.cancel()
        current.link.cancelPairing()
        current.client.close()
    }

    /**
     * Promotes a newly welcomed [PairingSlot] into [slots] without tearing down its open socket or
     * interrupting its update collector. If an existing slot for the same `hostId` is being
     * replaced (re-pairing), its active slot token advances immediately so late revocations from
     * the old slot are ignored, while the old slot remains eligible to forward buffered frames
     * until its connection and collector finish draining. Endpoint ownership is preserved across
     * promotion so concurrent cancellation/cleanup can never tear down the replacement endpoint.
     */
    private suspend fun promotePairingLocked(attempt: PairingSlot, welcomed: DirectPairing): Slot? {
        val promotedEndpoint = welcomed.iroh?.endpointId ?: attempt.endpointId
        if (promotedEndpoint != null) promotingEndpoints.add(promotedEndpoint)
        pairingSlot = null
        refreshOwnedEndpoints()
        pairingConnectionFlow.value = null

        val hostId = welcomed.hostId
        activeSlotTokens[hostId] = attempt.token
        try {
            pauseDrain?.join()
            if (stopped) {
                attempt.promoted.complete(null)
                return null
            }

            val previous = slots[hostId]
            if (previous != null) {
                previous.retiring = true
                previous.draining = true
                previous.releaseWaiters()
                val prevCollector = previous.collector
                previous.client.drainAndClose()
                prevCollector?.join()
                previous.draining = false
                previous.collector = null
                if (stopped) {
                    attempt.promoted.complete(null)
                    return null
                }
                if (slots[hostId] === previous) slots.remove(hostId)
            }

            val promoted =
                Slot(
                        attempt.token,
                        hostId,
                        welcomed,
                        attempt.link,
                        attempt.dispatcher,
                        attempt.client,
                    )
                    .apply {
                        state = attempt.state
                        openUpdate = attempt.openUpdate
                        collector = attempt.collector
                    }
            slots[hostId] = promoted
            activeSlotTokens[hostId] = promoted.token
            if (promotedEndpoint != null) promotingEndpoints.remove(promotedEndpoint)
            refreshOwnedEndpoints()
            attempt.promoted.complete(promoted)
            recomputeAndPublishHosts()
            publishSlotMaps()
            recomputeAndPublishAggregateState()
            return promoted
        } finally {
            if (promotedEndpoint != null && promotingEndpoints.remove(promotedEndpoint)) {
                refreshOwnedEndpoints()
            }
        }
    }

    /**
     * Removes one paired computer, closing its connection and removing its advertised hosts. When
     * `expectedToken` is supplied, only removes the slot if it still matches that token so a late
     * callback from an old slot can never tear down a replacement pairing.
     */
    suspend fun removePairing(hostId: String, expectedToken: Long? = null) =
        withContext(dispatcher) {
            pauseDrain?.join()
            val current = slots[hostId] ?: return@withContext
            if (expectedToken != null && current.token != expectedToken) return@withContext
            slots.remove(hostId)
            activeSlotTokens.remove(hostId, current.token)
            refreshOwnedEndpoints()
            current.releaseWaiters()
            current.collector?.cancel()
            current.link.forget()
            current.client.close()
            recomputeAndPublishHosts()
            publishSlotMaps()
            recomputeAndPublishAggregateState()
        }

    /**
     * Endpoint IDs currently active in any pairing attempt or non-paused slot (must not be released
     * during background pause).
     */
    fun activePairingEndpoints(): Set<String> = pairingSlot?.endpointId?.let(::setOf).orEmpty()

    override suspend fun call(host: String, name: String, args: JsonElement): JsonElement =
        callOn(host, name, args, on = null)

    /** Invokes `name` for `host` strictly on the open hub slot `hubId` currently proxying it. */
    suspend fun callVia(
        hubId: String,
        host: String,
        name: String,
        args: JsonElement = JsonObject(emptyMap()),
    ): JsonElement {
        if (hubId == host) throw RelayError.NotConnected(name, host)
        val hubSlot =
            withContext(dispatcher) {
                slots[hubId]?.takeIf {
                    !stopped &&
                        it.state == ConnectionState.Open &&
                        hubId != host &&
                        host !in slots &&
                        host !in awayHosts &&
                        hostRoute[host] === it
                } ?: throw RelayError.NotConnected(name, host)
            }
        return hubSlot.client.callOn(host, name, args, on = null)
    }

    override suspend fun callOn(
        host: String,
        name: String,
        args: JsonElement,
        on: RelayUpdate.State?,
    ): JsonElement {
        val target =
            withContext(dispatcher) {
                if (stopped || (host in awayHosts && !readsHubCopy(name)))
                    throw RelayError.NotConnected(name, host)
                if (on != null && on !== routeTokens[host]) {
                    throw RelayError.NotConnected(name, host)
                }
                val slot =
                    hostRoute[host] ?: slots[host]?.takeIf { it.state == ConnectionState.Open }
                if (slot == null || slot.state != ConnectionState.Open) {
                    throw RelayError.NotConnected(name, host)
                }
                val opened = slot.openUpdate ?: throw RelayError.NotConnected(name, host)
                slot.client to opened
            }
        // A proxied host can move while a file waits behind another on this still-open socket.
        return target.first.call(host, name, args, on = if (on != null) target.second else null) {
            on == null || routeTokens[host] === on
        }
    }

    private companion object {
        const val UPDATE_CAPACITY = 24
        const val MAX_SLOT_QUEUED_EVENTS = 8
        const val PAUSE_DRAIN_BARRIER_MS = 2_000L
    }
}
