package ai.river.pilot.kit

/** One placement move offered in a thread's actions menu. */
data class PlacementMenuAction(val placement: Placement, val enabled: Boolean)

/**
 * Confirmation details for a placement move on Android.
 *
 * Every Retire asks for confirmation because retired threads are not listed on the phone and are
 * restored from the desktop. Moving to Backlog asks only when the thread or any non-retired
 * descendant (including cross-computer descendants or descendants whose persistence metadata is
 * unavailable or unverified) is affected, mirroring desktop `PlacementConfirm.tsx`.
 */
data class PlacementConfirmation(
    val thread: RiverPilotThread,
    val target: Placement,
    val subthreads: List<String>,
    val unknownSubthreads: List<String> = emptyList(),
    val familyKeys: Set<ThreadKey> = emptySet(),
)

/** Persistent and unverified live descendants of a thread across all paired hosts. */
data class FamilyPersistence(
    val familyKeys: Set<ThreadKey>,
    val persistentSubthreads: List<String>,
    val unknownSubthreads: List<String>,
)

/**
 * Placement actions offered for [thread] when its owning host advertises `placementEdits`.
 *
 * Mirrors desktop `threadMenu.tsx` for the placements Android lists (Active and Backlog):
 * - Subthreads (`parent != null`) and retired threads are omitted (Android has no Retired list).
 * - Pinned threads (`delegate == true`) may return to Active, never move to Backlog or Retired
 *   (Android omits Retire rather than showing a disabled item without desktop's hover tooltip).
 * - Active top-level threads offer Backlog and Retire (Retire disabled while running/delegating).
 * - Backlog top-level threads offer Active and Retire (Retire disabled while running/delegating).
 */
fun placementActions(
    thread: RiverPilotThread,
    canEditPlacement: Boolean,
): List<PlacementMenuAction> {
    if (!canEditPlacement || thread.parent != null || thread.placement == Placement.Retired) {
        return emptyList()
    }
    return buildList {
        when (thread.placement) {
            Placement.Active -> {
                if (thread.delegate != true) {
                    add(PlacementMenuAction(Placement.Backlog, enabled = true))
                    add(PlacementMenuAction(Placement.Retired, enabled = !thread.isRunning))
                }
            }
            Placement.Backlog -> {
                add(PlacementMenuAction(Placement.Active, enabled = true))
                if (thread.delegate != true) {
                    add(PlacementMenuAction(Placement.Retired, enabled = !thread.isRunning))
                }
            }
            Placement.Retired -> Unit
        }
    }
}

private fun hasAuthoritativePersistence(host: HostState?): Boolean =
    host != null && host.hasCurrentSnapshot && host.snapshot?.capabilities?.placementEdits == true

/**
 * Resolves the descendant family of [rootId] on [rootHostId] across all known [hosts] using
 * host-qualified [ParentLookup] keys so duplicate thread IDs across computers never cross-wire.
 *
 * A non-retired descendant is treated as known non-persistent only when its owning host has a
 * current snapshot advertising `placementEdits` (so `persistent` is present on phone rows). Older
 * daemons, stale/cached snapshots, and sidebar-only stubs are classified conservatively in
 * [FamilyPersistence.unknownSubthreads].
 */
fun familyPersistence(
    rootHostId: String,
    rootId: String,
    hosts: List<HostState>,
): FamilyPersistence {
    val rootKey = ThreadKey(rootHostId, rootId)
    val hostsById = hosts.associateBy { it.id }
    val fullByKey = LinkedHashMap<ThreadKey, RiverPilotThread>()
    val stubsByKey = LinkedHashMap<ThreadKey, SidebarThread>()
    for (host in hosts) {
        val snapshot = host.snapshot ?: continue
        for (thread in snapshot.threads) {
            fullByKey.putIfAbsent(ThreadKey(host.id, thread.id), thread)
        }
        for (stub in snapshot.sidebarThreads.orEmpty()) {
            stubsByKey.putIfAbsent(ThreadKey(stub.host, stub.id), stub)
        }
    }
    val nodes = LinkedHashMap<ThreadKey, String?>()
    for ((key, thread) in fullByKey) {
        nodes[key] = thread.parent
    }
    for ((key, stub) in stubsByKey) {
        if (key !in nodes) {
            nodes[key] = stub.parent
        }
    }
    if (rootKey !in nodes) {
        nodes[rootKey] = null
    }

    val lookup = ParentLookup(nodes.keys)
    val familyKeys = linkedSetOf(rootKey)
    var previous = 0
    while (familyKeys.size != previous) {
        previous = familyKeys.size
        for ((key, parentId) in nodes) {
            if (parentId == null) continue
            val parentKey = lookup.resolveParentKey(key.host, parentId)
            if (parentKey != null && parentKey in familyKeys) {
                familyKeys.add(key)
            }
        }
    }

    val liveFamilyKeys = linkedSetOf(rootKey)
    val persistent = mutableListOf<String>()
    val unknown = mutableListOf<String>()
    for (key in familyKeys) {
        if (key == rootKey) continue
        val full = fullByKey[key]
        if (full != null) {
            if (full.placement == Placement.Retired) continue
            liveFamilyKeys.add(key)
            val title = full.title.ifEmpty { "Untitled" }
            if (full.isPersistent) {
                persistent.add(title)
            } else if (!hasAuthoritativePersistence(hostsById[key.host])) {
                unknown.add(title)
            }
        } else {
            val stub = stubsByKey[key]
            val retiredOnOwner =
                hostsById[key.host]?.snapshot?.retiredTitles?.containsKey(key.thread) == true
            if (stub != null && stub.placement != Placement.Retired && !retiredOnOwner) {
                liveFamilyKeys.add(key)
                unknown.add(stub.title.ifEmpty { "Untitled" })
            }
        }
    }
    return FamilyPersistence(
        familyKeys = liveFamilyKeys,
        persistentSubthreads = persistent,
        unknownSubthreads = unknown,
    )
}

/**
 * Returns confirmation details when moving [thread] to [target] should ask first, or `null` when
 * the move can proceed immediately. Every Retire confirms on Android (with desktop-restore
 * guidance); Backlog confirms when persistence is affected or descendant metadata on another
 * computer is unavailable or unverified.
 */
fun placementConfirmation(
    thread: RiverPilotThread,
    target: Placement,
    hosts: List<HostState>,
    hostId: String,
): PlacementConfirmation? {
    if (thread.placement == Placement.Retired || target == Placement.Active) return null
    if (target == Placement.Backlog && thread.placement == Placement.Backlog) return null
    val family = familyPersistence(hostId, thread.id, hosts)
    if (
        target != Placement.Retired &&
            !thread.isPersistent &&
            family.persistentSubthreads.isEmpty() &&
            family.unknownSubthreads.isEmpty()
    ) {
        return null
    }
    return PlacementConfirmation(
        thread = thread,
        target = target,
        subthreads = family.persistentSubthreads,
        unknownSubthreads = family.unknownSubthreads,
        familyKeys = family.familyKeys,
    )
}
