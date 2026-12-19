package ai.river.pilot.ui

import ai.river.pilot.AppModel
import ai.river.pilot.AppRoute
import ai.river.pilot.R
import ai.river.pilot.kit.DocRef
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
internal fun BriefNavigation(model: AppModel, current: DocRef) {
    val route = model.currentRoute as? AppRoute.Brief ?: return
    val pages = route.pages
    val index = pages.indexOf(current)
    if (index < 0 || pages.size < 2) return
    Caption(stringResource(R.string.brief_position, index + 1, pages.size))
    IconButton(
        onClick = { model.pageBrief(route, index - 1) },
        enabled = index > 0,
        modifier = Modifier.testTag("brief-previous"),
    ) {
        Icon(Icons.AutoMirrored.Filled.KeyboardArrowLeft, stringResource(R.string.brief_previous))
    }
    IconButton(
        onClick = { model.pageBrief(route, index + 1) },
        enabled = index < pages.lastIndex,
        modifier = Modifier.testTag("brief-next"),
    ) {
        Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, stringResource(R.string.brief_next))
    }
}
