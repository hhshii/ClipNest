package app.fawen.clipnest.sync

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import app.fawen.clipnest.model.SyncSettings
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.net.ServerSocket
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean

data class DiscoveredLanPeer(
    val serviceName: String,
    val host: String?,
    val port: Int,
    val v2Port: Int?,
    val roomTag: String
)

data class LanDiscoveryStatus(
    val isEnabled: Boolean = false,
    val isAdvertising: Boolean = false,
    val isDiscovering: Boolean = false,
    val localRoomTag: String = "",
    val peers: List<DiscoveredLanPeer> = emptyList(),
    val connectedPeerCount: Int = 0,
    val statusNote: String = "局域网直连未开启"
) {
    val hasPeers: Boolean get() = connectedPeerCount > 0 || peers.isNotEmpty()
    val isConnected: Boolean get() = connectedPeerCount > 0
}

/**
 * Android NSD (`NsdManager`) LAN discovery & advertisement for `_clipnest._tcp`.
 *
 * - Advertises the live `LanV2Transport` port with TXT records `r=<lanRoomTag>`, `roomTag=<lanRoomTag>`,
 *   and `v=2` so Apple (macOS/iOS), Windows (Go), HarmonyOS, and Android peers can dial directly
 *   using the cross-platform `CNL2` authenticated forward-secret transport protocol.
 * - Resolves discovered peers matching `lanRoomTag` and connects to either their primary port (`v=2`)
 *   or their advertised cross-platform port (`x=<v2Port>` from Apple peers).
 */
class LanDiscoveryManager(context: Context) {
    private val nsdManager: NsdManager? =
        context.applicationContext.getSystemService(Context.NSD_SERVICE) as? NsdManager

    private val running = AtomicBoolean(false)
    private val peersByName = ConcurrentHashMap<String, DiscoveredLanPeer>()

    private var registrationListener: NsdManager.RegistrationListener? = null
    private var discoveryListener: NsdManager.DiscoveryListener? = null
    private var localServiceName: String = ""
    private var currentRoomTag: String = ""
    @Volatile
    private var connectedCount: Int = 0
    @Volatile
    private var onPeerTargetResolved: ((host: String, port: Int, peerKey: String) -> Unit)? = null

    private val _status = MutableStateFlow(LanDiscoveryStatus())
    val status: StateFlow<LanDiscoveryStatus> = _status.asStateFlow()

    fun updateConnectedPeerCount(count: Int) {
        connectedCount = count.coerceAtLeast(0)
        if (running.get()) {
            refreshStatus()
        }
    }

    fun start(
        deviceID: String,
        lanRoomTag: String,
        listenPort: Int,
        onPeerTarget: ((host: String, port: Int, peerKey: String) -> Unit)? = null
    ) {
        stop()
        onPeerTargetResolved = onPeerTarget
        val manager = nsdManager ?: run {
            _status.value = LanDiscoveryStatus(
                isEnabled = true,
                localRoomTag = lanRoomTag,
                connectedPeerCount = connectedCount,
                statusNote = "此设备不支持 NSD 局域网发现"
            )
            return
        }
        if (!running.compareAndSet(false, true)) return

        currentRoomTag = lanRoomTag.lowercase(Locale.US)
        localServiceName = "clipnest-${deviceID.take(8)}"
        peersByName.clear()

        _status.value = LanDiscoveryStatus(
            isEnabled = true,
            localRoomTag = currentRoomTag,
            connectedPeerCount = connectedCount,
            statusNote = "正在扫描局域网同房间设备…"
        )

        if (listenPort > 0) {
            registerService(manager, localServiceName, currentRoomTag, listenPort)
        }
        startDiscovery(manager)
    }

    fun stop() {
        running.set(false)
        onPeerTargetResolved = null
        val manager = nsdManager
        registrationListener?.let { listener ->
            runCatching { manager?.unregisterService(listener) }
        }
        registrationListener = null

        discoveryListener?.let { listener ->
            runCatching { manager?.stopServiceDiscovery(listener) }
        }
        discoveryListener = null

        peersByName.clear()
        connectedCount = 0
        _status.value = LanDiscoveryStatus(
            isEnabled = false,
            statusNote = "局域网直连已关闭"
        )
    }

    private fun registerService(manager: NsdManager, serviceName: String, roomTag: String, port: Int) {
        if (port <= 0) return

        val info = NsdServiceInfo().apply {
            this.serviceName = serviceName
            this.serviceType = SyncSettings.BONJOUR_SERVICE_TYPE
            this.port = port
            setAttribute("r", roomTag)
            setAttribute("roomTag", roomTag)
            setAttribute("v", "2")
        }

        val listener = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(serviceInfo: NsdServiceInfo) {
                localServiceName = serviceInfo.serviceName
                refreshStatus(isAdvertising = true)
            }

            override fun onRegistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {
                refreshStatus(isAdvertising = false)
            }

            override fun onServiceUnregistered(serviceInfo: NsdServiceInfo) {
                refreshStatus(isAdvertising = false)
            }

            override fun onUnregistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) = Unit
        }
        registrationListener = listener
        runCatching {
            manager.registerService(info, NsdManager.PROTOCOL_DNS_SD, listener)
        }
    }

    private fun startDiscovery(manager: NsdManager) {
        val listener = object : NsdManager.DiscoveryListener {
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                refreshStatus(isDiscovering = false)
            }

            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {
                refreshStatus(isDiscovering = false)
            }

            override fun onDiscoveryStarted(serviceType: String) {
                refreshStatus(isDiscovering = true)
            }

            override fun onDiscoveryStopped(serviceType: String) {
                refreshStatus(isDiscovering = false)
            }

            override fun onServiceFound(serviceInfo: NsdServiceInfo) {
                if (!running.get()) return
                if (serviceInfo.serviceName == localServiceName) return
                resolvePeer(manager, serviceInfo)
            }

            override fun onServiceLost(serviceInfo: NsdServiceInfo) {
                if (peersByName.remove(serviceInfo.serviceName) != null) {
                    refreshStatus()
                }
            }
        }
        discoveryListener = listener
        runCatching {
            manager.discoverServices(
                SyncSettings.BONJOUR_SERVICE_TYPE,
                NsdManager.PROTOCOL_DNS_SD,
                listener
            )
        }
    }

    @Suppress("DEPRECATION")
    private fun resolvePeer(manager: NsdManager, serviceInfo: NsdServiceInfo) {
        runCatching {
            manager.resolveService(
                serviceInfo,
                object : NsdManager.ResolveListener {
                    override fun onResolveFailed(serviceInfo: NsdServiceInfo, errorCode: Int) = Unit

                    override fun onServiceResolved(resolved: NsdServiceInfo) {
                        if (!running.get()) return
                        if (resolved.serviceName == localServiceName) return
                        val attrs = resolved.attributes
                        val tagBytes = attrs["r"] ?: attrs["roomTag"] ?: return
                        val peerTag = tagBytes.toString(Charsets.UTF_8).trim().lowercase(Locale.US)
                        if (peerTag != currentRoomTag) return

                        val protoVersion = attrs["v"]?.toString(Charsets.UTF_8)?.trim()
                        val altPort = attrs["x"]?.toString(Charsets.UTF_8)?.trim()?.toIntOrNull()
                        val targetV2Port: Int? = when {
                            protoVersion == "2" && resolved.port > 0 -> resolved.port
                            altPort != null && altPort in 1..65535 -> altPort
                            else -> null
                        }
                        val hostAddress = resolved.host?.hostAddress
                        val peer = DiscoveredLanPeer(
                            serviceName = resolved.serviceName,
                            host = hostAddress,
                            port = resolved.port,
                            v2Port = targetV2Port,
                            roomTag = peerTag
                        )
                        peersByName[resolved.serviceName] = peer
                        refreshStatus()

                        if (hostAddress != null && targetV2Port != null) {
                            onPeerTargetResolved?.invoke(hostAddress, targetV2Port, "${resolved.serviceName}:$hostAddress:$targetV2Port")
                        }
                    }
                }
            )
        }
    }

    private fun refreshStatus(
        isAdvertising: Boolean = _status.value.isAdvertising,
        isDiscovering: Boolean = _status.value.isDiscovering
    ) {
        if (!running.get()) return
        val peerList = peersByName.values.sortedBy { it.serviceName }
        val connected = connectedCount
        val note = when {
            connected > 0 ->
                "局域网加密直连已就绪（$connected 台设备，CNL2 端到端加密）"
            peerList.isNotEmpty() ->
                "发现 ${peerList.size} 台同房间设备，正在建立局域网加密直连…"
            isDiscovering ->
                "正在局域网广播与发现 _clipnest._tcp（房间标签 ${currentRoomTag.take(6)}）"
            else ->
                "局域网直连待命"
        }
        _status.value = LanDiscoveryStatus(
            isEnabled = true,
            isAdvertising = isAdvertising,
            isDiscovering = isDiscovering,
            localRoomTag = currentRoomTag,
            peers = peerList,
            connectedPeerCount = connected,
            statusNote = note
        )
    }
}
