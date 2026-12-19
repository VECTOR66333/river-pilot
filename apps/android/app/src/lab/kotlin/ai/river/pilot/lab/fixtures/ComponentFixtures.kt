package ai.river.pilot.lab.fixtures

import ai.river.pilot.kit.Answer
import ai.river.pilot.kit.Attachment
import ai.river.pilot.kit.Attention
import ai.river.pilot.kit.DashboardPR
import ai.river.pilot.kit.Item
import ai.river.pilot.kit.ItemKind
import ai.river.pilot.kit.ItemState
import ai.river.pilot.kit.Placement
import ai.river.pilot.kit.Question
import ai.river.pilot.kit.RiverPilotThread
import ai.river.pilot.kit.ThreadRow
import ai.river.pilot.kit.ThreadStatus
import ai.river.pilot.ui.ShownFilePreview
import android.graphics.Canvas
import android.graphics.Paint
import androidx.core.graphics.createBitmap

internal fun componentRow(longText: Boolean) =
    ThreadRow(
        hostId = "studio",
        hostName = if (longText) "Arbeitsstation im Designstudio" else "Studio",
        hostOnline = true,
        thread =
            RiverPilotThread(
                id = "lab-row",
                title =
                    if (longText)
                        "Barrierefreiheit und Schriftgrößen in der mobilen Navigation überprüfen"
                    else "Review navigation labels",
                cwd = "/workspace/mobile",
                model = "standard",
                placement = Placement.Active,
                status = ThreadStatus.Waiting,
                unread = true,
            ),
        attention = Attention.Waiting,
        warpName = "Mobile",
        activity = "Choose a label",
    )

internal val componentPR =
    DashboardPR(
        id = "lab-pr",
        url = "https://example.invalid/mobile/pull/42",
        number = 42,
        threadId = "lab-row",
        threadTitle = "Review navigation labels",
        title = "Clarify tab names",
        state = "OPEN",
        checks = "passed",
        autoMerge = false,
    )

internal val componentAlert =
    Item(
        id = "lab-alert",
        threadId = "lab-row",
        kind = ItemKind.System,
        state = ItemState.Complete,
        text = "**Ready for review.** Compare the new navigation labels before publishing.",
    )

internal val componentReply =
    listOf(
        Question(
            "label",
            "Which label should we use for the tab that contains plans and briefs on both phones and tablets?",
            answer = Answer(selected = listOf("Docs")),
        )
    )

internal val notesFile = Attachment("notes.md", "notes.md", "text/markdown")

internal fun componentFiles(longText: Boolean): Map<Attachment, ShownFilePreview> {
    val chart = createBitmap(256, 180)
    val canvas = Canvas(chart)
    canvas.drawColor(0xFFF6F4FB.toInt())
    val paint = Paint(Paint.ANTI_ALIAS_FLAG)
    listOf(48f, 85f, 115f, 78f, 140f).forEachIndexed { index, height ->
        paint.color = if (index == 4) 0xFF00702F.toInt() else 0xFF4675A4.toInt()
        val x = 24f + index * 44f
        canvas.drawRoundRect(x, 160f - height, x + 32f, 160f, 4f, 4f, paint)
    }
    val tableName = if (longText) "Navigationsbeschriftungen-Messergebnisse.csv" else "data.csv"
    return mapOf(
        Attachment("report.pdf", "report.pdf", "application/pdf") to
            ShownFilePreview.PageBitmap(chart, null),
        notesFile to
            ShownFilePreview.Text(
                "# Navigation\n\n- Review tab labels\n- Check focus order\n- Test large type",
                null,
            ),
        Attachment("data.csv", tableName, "text/csv") to
            ShownFilePreview.Text("Tab,Before,After\nThreads,8,10\nDocs,4,9\nSearch,6,7", null),
        Attachment("files.zip", "files.zip", "application/zip") to ShownFilePreview.Binary(845_210),
    )
}

internal val componentMarkdown =
    """
    ### Tab visibility

    ```kotlin
    fun visibleTabs(tabs: List<Tab>, width: Int) =
        tabs.filter { tab -> tab.enabled && tab.minimumWidth <= width }
    ```

    | Tab | Minimum width | Narrow | Wide |
    | --- | ---: | --- | --- |
    | Threads | 320 | Visible | Visible |
    | Docs | 320 | Visible | Visible |
    | Inspector | 840 | Hidden | Visible |
    """
        .trimIndent()
