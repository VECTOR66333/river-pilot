package ai.river.pilot.ui

import ai.river.pilot.R
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowLeft
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource

/** Keep the filter's order even when opening an unread brief removes it from the grid. */
@Composable
internal fun BriefNavigation(index: Int, count: Int, onPage: (Int) -> Unit) {
    IconButton(
        onClick = { onPage(index - 1) },
        enabled = index > 0,
        modifier = Modifier.testTag("brief-previous"),
    ) {
        Icon(Icons.AutoMirrored.Filled.KeyboardArrowLeft, stringResource(R.string.brief_previous))
    }
    IconButton(
        onClick = { onPage(index + 1) },
        enabled = index < count - 1,
        modifier = Modifier.testTag("brief-next"),
    ) {
        Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, stringResource(R.string.brief_next))
    }
}
