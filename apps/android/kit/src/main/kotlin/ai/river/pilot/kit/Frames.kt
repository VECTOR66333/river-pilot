package ai.river.pilot.kit

import kotlinx.serialization.KSerializer
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.builtins.MapSerializer
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.descriptors.SerialDescriptor
import kotlinx.serialization.descriptors.buildClassSerialDescriptor
import kotlinx.serialization.descriptors.element
import kotlinx.serialization.encoding.CompositeDecoder
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import kotlinx.serialization.json.put

// Mirrors `crates/relay-protocol/src/frames.rs`. Fields the phone never
// reads are not declared; unknown JSON keys are ignored on decode.

@Serializable
data class HostInfo(
    val id: String,
    val name: String,
    @SerialName("protocol") val protocolVersion: Int,
    val version: String,
    val online: Boolean? = null,
    val synced: Boolean? = null,
    val directPair: Boolean? = null,
    val silentSince: String? = null,
) {
    /** Older daemons list only reachable hosts. A connected peer can still be syncing. */
    val isAway: Boolean get() = online == false
}

/** Only these reads have a copy path in the phone store. Never forward a mutation there. */
internal fun readsHubCopy(call: String) = call == "snapshot" || call == "transcript_page"

/** River Pilot to phone, after the handshake (`Direct.kt`). */
sealed interface RelayToClient {
    data class Hosts(val hosts: List<HostInfo>) : RelayToClient

    data class Result(val host: String, val id: Long, val result: JsonElement) : RelayToClient

    data class Error(val host: String, val id: Long, val error: String) : RelayToClient

    class Event private constructor(
        val host: String,
        val event: String,
        private val eagerPayload: JsonElement?,
        internal val decoded: DecodedPayload?,
    ) : RelayToClient {
        constructor(host: String, event: String, payload: JsonElement) : this(
            host = host,
            event = event,
            eagerPayload = payload,
            decoded = null,
        )

        /** Original wire frame text retained only for on-demand lazy `.payload` access when pre-decoded. */
        @Volatile private var rawFrame: String? = null

        internal val needsRawFrame: Boolean get() = eagerPayload == null

        internal fun attachRawFrame(frameText: String) {
            rawFrame = frameText
        }

        private val lazyPayload: Lazy<JsonElement> =
            if (eagerPayload != null) {
                lazyOf(eagerPayload)
            } else {
                lazy(LazyThreadSafetyMode.PUBLICATION) {
                    val frameText = rawFrame ?: return@lazy JsonNull
                    RiverPilotJson.parseToJsonElement(frameText).jsonObject["payload"] ?: JsonNull
                }
            }

        val payload: JsonElement get() = lazyPayload.value

        internal val hasMaterializedPayload: Boolean get() = lazyPayload.isInitialized()

        internal fun toUpdate(): RelayUpdate.Event =
            if (eagerPayload != null) {
                RelayUpdate.Event(host, event, eagerPayload).also { it.decoded = decoded }
            } else {
                RelayUpdate.Event.predecodedFromFrame(host, event, rawFrame, decoded)
            }

        fun copy(
            host: String = this.host,
            event: String = this.event,
            payload: JsonElement = this.payload,
        ): Event = Event(host, event, payload)

        override fun equals(other: Any?): Boolean {
            if (this === other) return true
            if (other !is Event) return false
            return host == other.host && event == other.event && payload == other.payload
        }

        override fun hashCode(): Int {
            var result = host.hashCode()
            result = 31 * result + event.hashCode()
            result = 31 * result + payload.hashCode()
            return result
        }

        override fun toString(): String = "Event(host=$host, event=$event, payload=$payload)"

        internal companion object {
            fun predecoded(
                host: String,
                event: String,
                decoded: DecodedPayload,
            ): Event = Event(host, event, eagerPayload = null, decoded = decoded)
        }
    }

    companion object {
        /**
         * Single-pass streaming decoder that deserializes `"hosts"`, `"error"`, and known `"event"`
         * payloads directly from raw JSON without building an intermediate `JsonElement` DOM.
         */
        private object FrameSerializer : KSerializer<RelayToClient> {
            private val HOST_LIST_SERIALIZER = ListSerializer(HostInfo.serializer())
            private val WARP_LIST_SERIALIZER = ListSerializer(Warp.serializer())
            private val REPO_URLS_SERIALIZER = MapSerializer(String.serializer(), String.serializer())
            private val JSON_ELEMENT_SERIALIZER = JsonElement.serializer()

            override val descriptor: SerialDescriptor =
                buildClassSerialDescriptor("ai.river.pilot.kit.RelayToClient") {
                    element<String>("type")
                    element<String>("host")
                    element<Long>("id")
                    element<String>("error")
                    element("hosts", HOST_LIST_SERIALIZER.descriptor)
                    element("result", JSON_ELEMENT_SERIALIZER.descriptor)
                    element<String>("event")
                    element("payload", JSON_ELEMENT_SERIALIZER.descriptor)
                }

            override fun serialize(encoder: Encoder, value: RelayToClient) {
                throw UnsupportedOperationException("RelayToClient is decode-only")
            }

            override fun deserialize(decoder: Decoder): RelayToClient {
                val composite = decoder.beginStructure(descriptor)
                var type: String? = null
                var host: String? = null
                var hasId = false
                var id = 0L
                var error: String? = null
                var hosts: List<HostInfo>? = null
                var result: JsonElement? = null
                var event: String? = null
                var payloadElement: JsonElement? = null
                var decodedPayload: DecodedPayload? = null
                while (true) {
                    when (val index = composite.decodeElementIndex(descriptor)) {
                        CompositeDecoder.DECODE_DONE -> break
                        0 -> type = composite.decodeStringElement(descriptor, 0)
                        1 -> host = composite.decodeStringElement(descriptor, 1)
                        2 -> {
                            id = composite.decodeLongElement(descriptor, 2)
                            hasId = true
                        }
                        3 -> error = composite.decodeStringElement(descriptor, 3)
                        4 -> hosts = composite.decodeSerializableElement(descriptor, 4, HOST_LIST_SERIALIZER)
                        5 -> result = composite.decodeSerializableElement(descriptor, 5, JSON_ELEMENT_SERIALIZER)
                        6 -> event = composite.decodeStringElement(descriptor, 6)
                        7 -> {
                            when (event) {
                                "river-pilot-event" -> {
                                    decodedPayload =
                                        DecodedPayload.Event(
                                            composite.decodeSerializableElement(descriptor, 7, RuntimeEvent.serializer()),
                                        )
                                    payloadElement = null
                                }
                                "river-pilot-warps" -> {
                                    decodedPayload =
                                        DecodedPayload.Warps(
                                            composite.decodeSerializableElement(descriptor, 7, WARP_LIST_SERIALIZER),
                                        )
                                    payloadElement = null
                                }
                                "river-pilot-repo-urls" -> {
                                    decodedPayload =
                                        DecodedPayload.RepoUrls(
                                            composite.decodeSerializableElement(descriptor, 7, REPO_URLS_SERIALIZER),
                                        )
                                    payloadElement = null
                                }
                                else -> {
                                    payloadElement =
                                        composite.decodeSerializableElement(descriptor, 7, JSON_ELEMENT_SERIALIZER)
                                    decodedPayload = null
                                }
                            }
                        }
                        else -> throw SerializationException("unexpected field index $index")
                    }
                }
                composite.endStructure(descriptor)
                val frameType = type ?: throw IllegalArgumentException("frame has no type")
                return when (frameType) {
                    "hosts" -> Hosts(hosts ?: throw IllegalArgumentException("frame has no hosts"))
                    "result" -> {
                        val h = host ?: throw IllegalArgumentException("frame has no host")
                        if (!hasId) throw IllegalArgumentException("frame has no id")
                        val r = result ?: throw IllegalArgumentException("frame has no result")
                        Result(h, id, r)
                    }
                    "error" -> {
                        val h = host ?: throw IllegalArgumentException("frame has no host")
                        if (!hasId) throw IllegalArgumentException("frame has no id")
                        val e = error ?: throw IllegalArgumentException("frame has no error")
                        Error(h, id, e)
                    }
                    "event" -> {
                        val h = host ?: throw IllegalArgumentException("frame has no host")
                        val ev = event ?: throw IllegalArgumentException("frame has no event")
                        val decoded = decodedPayload
                        if (decoded != null) {
                            Event.predecoded(h, ev, decoded)
                        } else {
                            val el = payloadElement ?: throw IllegalArgumentException("frame has no payload")
                            Event(h, ev, el)
                        }
                    }
                    else -> throw IllegalArgumentException("unknown frame type $frameType")
                }
            }
        }

        /** Throws on a frame that is not one of the four types, as the iOS decoder does. */
        fun parse(text: String): RelayToClient =
            try {
                val frame = RiverPilotJson.decodeFromString(FrameSerializer, text)
                if (frame is Event && frame.needsRawFrame) frame.attachRawFrame(text)
                frame
            } catch (_: SerializationException) {
                // Fall back to JsonElement parsing on unusual field order/types or unknown event schemas,
                // preserving exact error semantics for invalid JSON frames.
                from(RiverPilotJson.parseToJsonElement(text))
            }

        fun from(element: JsonElement): RelayToClient {
            val frame = element.jsonObject
            fun field(name: String): JsonElement = frame[name] ?: throw IllegalArgumentException("frame has no $name")

            fun string(name: String): String = field(name).jsonPrimitive.also { require(it.isString) { "$name is not a string" } }.content
            return when (val type = string("type")) {
                "hosts" -> Hosts(field("hosts").decode())
                "result" -> Result(string("host"), field("id").jsonPrimitive.long, field("result"))
                "error" -> Error(string("host"), field("id").jsonPrimitive.long, string("error"))
                "event" -> Event(string("host"), string("event"), field("payload"))
                else -> throw IllegalArgumentException("unknown frame type $type")
            }
        }
    }
}

/** Phone to River Pilot. */
data class ClientCall(
    val host: String,
    val id: Long,
    val call: String,
    val args: JsonElement,
) {
    val json: JsonObject
        get() =
            buildJsonObject {
                put("type", "call")
                put("host", host)
                put("id", id)
                put("call", call)
                put("args", args)
            }

    /** Encodes the call directly to JSON without allocating an intermediate outer `JsonObject`. */
    internal fun encodeToJsonString(): String {
        val argsJson = args.toString()
        val hostJson = JsonPrimitive(host).toString()
        val callJson = JsonPrimitive(call).toString()
        return StringBuilder(48 + hostJson.length + callJson.length + argsJson.length)
            .append("""{"type":"call","host":""")
            .append(hostJson)
            .append(""","id":""")
            .append(id)
            .append(""","call":""")
            .append(callJson)
            .append(""","args":""")
            .append(argsJson)
            .append('}')
            .toString()
    }
}
