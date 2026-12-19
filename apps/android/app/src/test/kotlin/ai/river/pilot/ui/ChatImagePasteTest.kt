package ai.river.pilot.ui

import ai.river.pilot.kit.Attachment
import ai.river.pilot.kit.RelayClient
import ai.river.pilot.kit.RiverPilotJson
import ai.river.pilot.kit.ThreadStore
import ai.river.pilot.kit.WebSocketConnection
import android.app.Application
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.graphics.Bitmap
import android.net.Uri
import android.os.ParcelFileDescriptor
import androidx.compose.material3.TextButton
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import java.io.File
import java.util.Base64
import java.util.concurrent.LinkedBlockingQueue
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadows.ShadowLooper

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class ChatImagePasteTest {
    @get:Rule val compose = createComposeRule()
    @get:Rule val temp = TemporaryFolder()

    private class ImageProvider : ContentProvider() {
        lateinit var image: File
        var mime = "image/png"
        var opens = 0

        override fun onCreate() = true

        override fun getType(uri: Uri) = mime

        override fun query(
            uri: Uri,
            projection: Array<out String>?,
            selection: String?,
            selectionArgs: Array<out String>?,
            sortOrder: String?,
        ): Cursor? = null

        override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
            opens++
            return ParcelFileDescriptor.open(image, ParcelFileDescriptor.MODE_READ_ONLY)
        }

        override fun insert(uri: Uri, values: ContentValues?): Uri? = null

        override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?) = 0

        override fun update(
            uri: Uri,
            values: ContentValues?,
            selection: String?,
            selectionArgs: Array<out String>?,
        ) = 0
    }

    private val app
        get() = RuntimeEnvironment.getApplication()

    private val uri = Uri.parse("content://test.clip/screen.png")

    private fun provider() =
        Robolectric.setupContentProvider(ImageProvider::class.java, "test.clip").apply {
            image = temp.newFile()
        }

    @Test
    fun refusesNonImagesEvenWhenAdvertisedAsPictures() {
        val source = provider()
        source.image.writeText("not an image")
        source.mime = "text/plain"
        assertNull(readPastedImage(app.contentResolver, uri))
        assertNull(readPastedImage(app.contentResolver, Uri.fromFile(source.image)))
        assertEquals(0, source.opens)
        source.mime = "image/png"
        assertNull(readPastedImage(app.contentResolver, uri))
    }

    @Test
    fun onlyExplicitPasteReadsTheImageAndStagesItWithoutSending() {
        val source = provider()
        source.image.outputStream().use {
            Bitmap.createBitmap(20, 20, Bitmap.Config.ARGB_8888)
                .compress(Bitmap.CompressFormat.PNG, 100, it)
        }
        app.getSystemService(ClipboardManager::class.java)
            .setPrimaryClip(ClipData.newUri(app.contentResolver, "example", uri))
        val calls = LinkedBlockingQueue<JsonObject>()
        val frames = Channel<String>(Channel.UNLIMITED)
        val socket =
            object : WebSocketConnection {
                override suspend fun send(text: String) {
                    val request = RiverPilotJson.parseToJsonElement(text).jsonObject
                    val id = request["id"] ?: return
                    val reply =
                        when (request["call"]?.jsonPrimitive?.content) {
                            "snapshot" ->
                                """{"threads":[],"items":[],"queued":[],"alerts":{},"capabilities":{"attachments":true}}"""
                            else -> {
                                calls.add(request)
                                """{"path":"/saved/image","name":"screen.png","mediaType":"image/png"}"""
                            }
                        }
                    frames.send("""{"type":"result","id":$id,"host":"mac","result":$reply}""")
                }

                override suspend fun receive() = frames.receive()

                override suspend fun ping() = Unit

                override fun close() {
                    frames.close()
                }
            }
        val scope = CoroutineScope(Dispatchers.Main.immediate)
        val relay =
            RelayClient(
                "wss://fixture.invalid/client",
                { socket },
                Dispatchers.Default.limitedParallelism(1),
            )
        val store = ThreadStore(relay, scope, Dispatchers.Default)
        val attached = LinkedBlockingQueue<Attachment>()
        try {
            compose.runOnUiThread { store.start() }
            frames.trySend(
                """{"type":"hosts","hosts":[{"id":"mac","name":"Mac","protocol":1,"version":"1.0"}]}"""
            )
            compose.waitUntil(5000) {
                ShadowLooper.idleMainLooper()
                store.host("mac")?.hasCurrentSnapshot == true
            }
            compose.setContent {
                RiverPilotTheme {
                    val attacher =
                        rememberAttacher(store, "mac", enabled = true, room = 1) {
                            attached.add(it)
                        }
                    TextButton(onClick = attacher.attach, modifier = Modifier.testTag("choose")) {}
                }
            }
            compose.onNodeWithTag("choose").performClick()
            assertEquals(0, source.opens)
            assertTrue(calls.isEmpty())
            compose.onNodeWithTag("paste-image").performClick()
            compose.waitUntil(5000) {
                ShadowLooper.idleMainLooper()
                attached.isNotEmpty()
            }
            assertEquals("/saved/image", attached.single().path)
            val upload = calls.single()
            assertEquals("save_attachment", upload.getValue("call").jsonPrimitive.content)
            val args = upload.getValue("args").jsonObject
            assertEquals("image/png", args.getValue("mediaType").jsonPrimitive.content)
            assertArrayEquals(
                source.image.readBytes(),
                Base64.getDecoder().decode(args.getValue("bytesBase64").jsonPrimitive.content),
            )
        } finally {
            scope.cancel()
            runBlocking { relay.close() }
        }
    }
}
