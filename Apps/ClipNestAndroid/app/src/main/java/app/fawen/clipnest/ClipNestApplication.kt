package app.fawen.clipnest

import android.app.Application
import app.fawen.clipnest.crypto.AndroidKeystoreKeyProvider
import app.fawen.clipnest.crypto.E2EECrypto
import app.fawen.clipnest.storage.FileClipStore
import app.fawen.clipnest.storage.MediaFileStore
import app.fawen.clipnest.storage.SettingsStore
import app.fawen.clipnest.sync.LanDiscoveryManager
import app.fawen.clipnest.sync.SyncCoordinator
import app.fawen.clipnest.system.ClipboardHelper
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import java.io.File

class ClipNestApplication : Application() {

    val appScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    lateinit var settingsStore: SettingsStore
        private set

    lateinit var crypto: E2EECrypto
        private set

    lateinit var clipStore: FileClipStore
        private set

    lateinit var mediaFileStore: MediaFileStore
        private set

    lateinit var lanDiscoveryManager: LanDiscoveryManager
        private set

    lateinit var syncCoordinator: SyncCoordinator
        private set

    lateinit var clipboardHelper: ClipboardHelper
        private set

    override fun onCreate() {
        super.onCreate()
        settingsStore = SettingsStore(this)
        val initialSettings = settingsStore.loadSettings()

        val keyProvider = AndroidKeystoreKeyProvider(this)
        crypto = E2EECrypto(keyProvider)

        val dataDir = File(filesDir, "clipnest")
        clipStore = FileClipStore(
            file = File(dataDir, "clips-v1.json"),
            maxHistoryCount = { syncCoordinator.settings.value.maxHistoryCount }
        )
        mediaFileStore = MediaFileStore(File(dataDir, "media"))
        lanDiscoveryManager = LanDiscoveryManager(this)
        clipboardHelper = ClipboardHelper(this)

        syncCoordinator = SyncCoordinator(
            deviceID = settingsStore.getOrCreateDeviceId(),
            deviceName = settingsStore.defaultDeviceName(),
            store = clipStore,
            mediaStore = mediaFileStore,
            crypto = crypto,
            lanDiscovery = lanDiscoveryManager,
            onSettingsPersisted = { updated ->
                settingsStore.saveSettings(updated)
            }
        )

        appScope.launch {
            syncCoordinator.start(initialSettings)
            if (initialSettings.isRelayEnabled) {
                syncCoordinator.pullFromEnabledChannels()
            }
        }
    }
}
