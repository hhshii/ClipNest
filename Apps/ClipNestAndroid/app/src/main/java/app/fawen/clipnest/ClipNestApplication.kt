package app.fawen.clipnest

import android.app.Application
import app.fawen.clipnest.crypto.AndroidKeystoreKeyProvider
import app.fawen.clipnest.crypto.E2EECrypto
import app.fawen.clipnest.storage.*
import app.fawen.clipnest.sync.*
import app.fawen.clipnest.system.ClipboardHelper
import kotlinx.coroutines.*
import java.io.File

class ClipNestApplication : Application() {
    val appScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    lateinit var settingsStore: SettingsStore private set
    lateinit var crypto: E2EECrypto private set
    lateinit var clipStore: FileClipStore private set
    lateinit var mediaFileStore: MediaFileStore private set
    lateinit var lanDiscoveryManager: LanDiscoveryManager private set
    lateinit var syncCoordinator: SyncCoordinator private set
    lateinit var clipboardHelper: ClipboardHelper private set

    override fun onCreate() {
        super.onCreate()
        settingsStore = SettingsStore(this)
        val initialSettings = settingsStore.loadSettings()
        crypto = E2EECrypto(AndroidKeystoreKeyProvider(this))

        val dataDir = File(filesDir, "clipnest")
        val sharedEchoCache = EchoSuppressionCache()
        clipStore = FileClipStore(File(dataDir, "clips-v1.json")) { syncCoordinator.settings.value.maxHistoryCount }
        mediaFileStore = MediaFileStore(File(dataDir, "media"))
        lanDiscoveryManager = LanDiscoveryManager(this)
        clipboardHelper = ClipboardHelper(this, sharedEchoCache)
        syncCoordinator = SyncCoordinator(
            deviceID = settingsStore.getOrCreateDeviceId(),
            deviceName = settingsStore.defaultDeviceName(),
            store = clipStore,
            mediaStore = mediaFileStore,
            crypto = crypto,
            lanDiscovery = lanDiscoveryManager,
            onSettingsPersisted = settingsStore::saveSettings,
            echoCache = sharedEchoCache
        )

        appScope.launch {
            syncCoordinator.start(initialSettings)
            if (initialSettings.isRelayEnabled) syncCoordinator.pullFromEnabledChannels()
        }
    }
}
