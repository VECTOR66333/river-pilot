package ai.river.pilot.ui

import ai.river.pilot.R
import android.app.Application
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.graphics.Bitmap
import android.net.Uri
import android.os.ParcelFileDescriptor
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextReplacement
import java.io.File
import java.util.Base64
import java.util.concurrent.LinkedBlockingQueue
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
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

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class ChatImagePasteTest : RiverPilotJourneyBase() {
    @get:Rule val temp = TemporaryFolder()

    internal class ImageProvider : ContentProvider() {
        lateinit var image: File
        var mime = "image/png"
        var opens = 0
        var readable = true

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
            if (!readable) throw SecurityException("Test grant revoked")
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
    fun onlyExplicitPasteWithAValidGrantStagesTheImageWithoutSending() {
        val source = provider()
        source.image.outputStream().use {
            Bitmap.createBitmap(20, 20, Bitmap.Config.ARGB_8888)
                .compress(Bitmap.CompressFormat.PNG, 100, it)
        }
        app.getSystemService(ClipboardManager::class.java)
            .setPrimaryClip(ClipData.newUri(app.contentResolver, "example", uri))
        connect()
        val key = open(host.runningThread)
        val uploads = LinkedBlockingQueue<Pair<String, JsonObject>>()
        host.replyToCall = { computer, call, args ->
            if (call != "save_attachment") null
            else {
                uploads.add(computer to args)
                buildJsonObject {
                    put("path", "/saved/image")
                    put("name", "screen.png")
                    put("mediaType", "image/png")
                }
            }
        }
        val prompt = "Keep the draft through a failed paste"
        val composer = compose.onNodeWithTag("composer")
        composer.performTextReplacement(prompt)
        val draft = model.messageDraft(key)
        val attach = compose.onNodeWithTag("attach")
        attach.performClick()
        assertEquals(0, source.opens)
        assertTrue(uploads.isEmpty())
        source.readable = false
        compose.onNodeWithTag("paste-image").performClick()
        val error = app.getString(R.string.attach_paste_unavailable)
        settled { compose.onAllNodesWithText(error).fetchSemanticsNodes().isNotEmpty() }
        assertEquals(1, source.opens)
        assertTrue(uploads.isEmpty() && draft.attachments.isEmpty())
        composer.assertTextContains(prompt)
        source.readable = true
        attach.performClick()
        compose.onNodeWithTag("paste-image").performClick()
        settled { draft.attachments.isNotEmpty() }
        assertEquals("/saved/image", draft.attachments.single().path)
        composer.assertTextContains(prompt)
        assertTrue(host.sends.isEmpty())
        val (computer, args) = uploads.single()
        assertEquals(key.host, computer)
        assertEquals("image/png", args.getValue("mediaType").jsonPrimitive.content)
        assertArrayEquals(
            source.image.readBytes(),
            Base64.getDecoder().decode(args.getValue("bytesBase64").jsonPrimitive.content),
        )
    }
}
