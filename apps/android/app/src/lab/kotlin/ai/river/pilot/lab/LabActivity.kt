package ai.river.pilot.lab

import ai.river.pilot.ui.RiverPilotTheme
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.core.content.edit

class LabActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        val preferences = getSharedPreferences("lab", MODE_PRIVATE)
        val favorites =
            preferences.getStringSet("favorites", null).orEmpty().intersect(SceneCatalog.byId.keys)
        val scene = SceneCatalog.byId[intent.getStringExtra("scene")]
        val display =
            Display.from(intent).let {
                if (scene != null && !intent.hasExtra("palette"))
                    it.copy(palette = scene.initialPalette)
                else it
            }
        setContent {
            RiverPilotTheme {
                LabBrowser(scene, display, favorites) { ids ->
                    preferences.edit { putStringSet("favorites", ids) }
                }
            }
        }
    }
}
