package app.fawen.clipnest

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import androidx.activity.*
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.ContextCompat
import app.fawen.clipnest.ui.ClipNestScreen
import app.fawen.clipnest.ui.ClipNestViewModel
import app.fawen.clipnest.ui.theme.ClipNestTheme

class MainActivity : ComponentActivity() {
    private val viewModel: ClipNestViewModel by viewModels()
    private val notifPerm = registerForActivityResult(ActivityResultContracts.RequestPermission()) {}

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) notifPerm.launch(Manifest.permission.POST_NOTIFICATIONS)

        val openSettings = intent?.getBooleanExtra(EXTRA_OPEN_SETTINGS, false) == true
        setContent { ClipNestTheme { ClipNestScreen(viewModel, openSettings) } }
    }

    override fun onResume() { super.onResume(); viewModel.refreshLanDiscoveryIfNeeded() }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) { viewModel.refreshLanDiscoveryIfNeeded(); viewModel.captureClipboardOnFocusIfEnabled() }
    }

    companion object { const val EXTRA_OPEN_SETTINGS = "open_settings" }
}
