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
    val roomTag: String
)

data class LanDiscoveryStatus(
    val isEnabled: Boolean = false,
    val isAdvertising: Boolean = false,
    val isDiscovering: Boolean = false,
    val localRoomTag: String = "",
    val peers: List<DiscoveredLanPeer> = emptyList(),
    val statusNote: String = "局域网发现未开启"
) {
    val hasPeers: Boolean get() = peers.isNotEmpty()
}

/**
 * Android NSD (`NsdManager`) LAN discovery & advertisement for `_clipnest._tcp`.
 *
 * Advertises TXT record `r=<lanRoomTag>` (matching Swift `LANTransport.swift`) and
 * `roomTag=<lanRoomTag>` for cross-platform discoverability, while filtering discovered
 * peers strictly by matching `lanRoomTag`.
 *
 * Security note: Apple `LANTransport` requires TLS 1.2 `TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256`
 * (`LANTLS.swift`), which Android's standard Conscrypt TLS provider does not expose as a PSK cipher suite.
 * In accordance with ClipNest's fail-closed security policy, Android NEVER falls back to plaintext TCP
 * sockets; LAN NSD honestly tracks & surfaces same-room peers while encrypted payload sync routes
 * securely over E2EE Relay.
 */
class LanDiscoveryManager(context: Context) {
    private val nsdManager: NsdManager? =
        context.applicationContext.getSystemService(Context.NSD_SERVICE) as? NsdManager

    private val running = AtomicBoolean(false)
    private val peersByName = ConcurrentHashMap<String, DiscoveredLanPeer>()

    private var registrationListener: NsdManager.RegistrationListener? = null
    private var discoveryListener: NsdManager.DiscoveryListener? = null
    private var placeholderSocket: ServerSocket? = null
    private var localServiceName: String = ""
    private var currentRoomTag: String = ""

    private val _status = MutableStateFlow(LanDiscoveryStatus())
    val status: StateFlow<LanDiscoveryStatus> = _status.asStateFlow()

    fun start(deviceID: String, lanRoomTag: String) {
        stop()
        val manager = nsdManager ?: run {
            _status.value = LanDiscoveryStatus(
                isEnabled = true,
                localRoomTag = lanRoomTag,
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
            statusNote = "正在扫描局域网同房间设备…"
        )

        registerService(manager, localServiceName, currentRoomTag)
        startDiscovery(manager)
    }

    fun stop() {
        running.set(false)
        val manager = nsdManager
        registrationListener?.let { listener ->
            runCatching { manager?.unregisterService(listener) }
        }
        registrationListener = null

        discoveryListener?.let { listener ->
            runCatching { manager?.stopServiceDiscovery(listener) }
        }
        discoveryListener = null

        runCatching { placeholderSocket?.close() }
        placeholderSocket = null

        peersByName.clear()
        _status.value = LanDiscoveryStatus(
            isEnabled = false,
            statusNote = "局域网发现已关闭"
        )
    }

    private fun registerService(manager: NsdManager, serviceName: String, roomTag: String) {
        val port = runCatching {
            ServerSocket(0).also { placeholderSocket = it }.localPort
        }.getOrDefault(0)
        if (port <= 0) return

        val info = NsdServiceInfo().apply {
            this.serviceName = serviceName
            this.serviceType = SyncSettings.BONJOUR_SERVICE_TYPE
            this.port = port
            setAttribute("r", roomTag)
            setAttribute("roomTag", roomTag)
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
                        val peer = DiscoveredLanPeer(
                            serviceName = resolved.serviceName,
                            host = resolved.host?.hostAddress,
                            port = resolved.port,
                            roomTag = peerTag
                        )
                        peersByName[resolved.serviceName] = peer
                        refreshStatus()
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
        val note = when {
            peerList.isNotEmpty() ->
                "发现 ${peerList.size} 台同房间局域网设备（TLS-PSK 仅 Apple 端可用，数据走加密中继）"
            isDiscovering ->
                "正在局域网广播与发现 _clipnest._tcp（房间标签 ${currentRoomTag.take(6)}）"
            else ->
                "局域网发现待命"
        }
        _status.value = LanDiscoveryStatus(
            isEnabled = true,
            isAdvertising = isAdvertising,
            isDiscovering = isDiscovering,
            localRoomTag = currentRoomTag,
            peers = peerList,
            statusNote = note
        )
    }
}
