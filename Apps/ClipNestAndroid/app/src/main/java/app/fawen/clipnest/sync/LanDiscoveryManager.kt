package app.fawen.clipnest.sync

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import androidx.annotation.RequiresApi
import app.fawen.clipnest.model.SyncSettings
import kotlinx.coroutines.flow.*
import java.net.Inet4Address
import java.net.InetAddress
import java.util.ArrayDeque
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

data class DiscoveredLanPeer(val serviceName: String, val host: String?, val port: Int, val v2Port: Int?, val roomTag: String)

data class LanDiscoveryStatus(
    val isEnabled: Boolean = false,
    val isAdvertising: Boolean = false,
    val isDiscovering: Boolean = false,
    val localRoomTag: String = "",
    val peers: List<DiscoveredLanPeer> = emptyList(),
    val otherRoomPeerCount: Int = 0,
    val connectedPeerCount: Int = 0,
    val statusNote: String = "局域网直连未开启"
) {
    val hasPeers: Boolean get() = connectedPeerCount > 0 || peers.isNotEmpty()
    val isConnected: Boolean get() = connectedPeerCount > 0
}

/** Android NSD (`NsdManager`) LAN discovery & advertisement for `_clipnest._tcp` (CNL2). */
class LanDiscoveryManager(context: Context) {
    private val nsdManager = context.applicationContext.getSystemService(Context.NSD_SERVICE) as? NsdManager
    private val running = AtomicBoolean(false)
    private val peersByName = ConcurrentHashMap<String, DiscoveredLanPeer>()
    private val otherRoomPeersByName = ConcurrentHashMap<String, String>()
    private val serviceInfoCallbacks = ConcurrentHashMap<String, Any>()
    private val callbackExecutor = Executors.newSingleThreadExecutor { Thread(it, "clipnest-nsd").apply { isDaemon = true } }
    private val legacyLock = Any()
    private val legacyQueue = ArrayDeque<NsdServiceInfo>()
    private var legacyResolving = false
    private var regListener: NsdManager.RegistrationListener? = null
    private var discListener: NsdManager.DiscoveryListener? = null
    private var localServiceName = ""
    private var currentRoomTag = ""
    @Volatile private var connectedCount = 0
    @Volatile private var onPeerTargetResolved: ((String, Int, String) -> Unit)? = null

    private val _status = MutableStateFlow(LanDiscoveryStatus())
    val status: StateFlow<LanDiscoveryStatus> = _status

    fun updateConnectedPeerCount(count: Int) {
        connectedCount = count.coerceAtLeast(0)
        if (running.get()) refreshStatus()
    }

    fun redialKnownPeers() {
        val cb = onPeerTargetResolved.takeIf { running.get() } ?: return
        peersByName.values.forEach { p ->
            val host = p.host ?: return@forEach
            val port = p.v2Port ?: return@forEach
            cb(host, port, "${p.serviceName}:$host:$port")
        }
    }

    fun start(deviceID: String, lanRoomTag: String, listenPort: Int, onPeerTarget: ((String, Int, String) -> Unit)? = null) {
        stop()
        onPeerTargetResolved = onPeerTarget
        val manager = nsdManager ?: run {
            _status.value = LanDiscoveryStatus(true, localRoomTag = lanRoomTag, connectedPeerCount = connectedCount, statusNote = "此设备不支持 NSD 局域网发现")
            return
        }
        if (!running.compareAndSet(false, true)) return
        currentRoomTag = lanRoomTag.lowercase(Locale.US)
        localServiceName = buildServiceName(deviceID)
        peersByName.clear()
        otherRoomPeersByName.clear()
        _status.value = LanDiscoveryStatus(true, localRoomTag = currentRoomTag, connectedPeerCount = connectedCount, statusNote = "正在局域网搜索同房间设备…")
        if (listenPort > 0) registerService(manager, localServiceName, currentRoomTag, listenPort)
        startDiscovery(manager)
    }

    fun stop() {
        running.set(false)
        onPeerTargetResolved = null
        val manager = nsdManager
        regListener?.let { runCatching { manager?.unregisterService(it) } }; regListener = null
        discListener?.let { runCatching { manager?.stopServiceDiscovery(it) } }; discListener = null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE && manager != null) {
            serviceInfoCallbacks.keys.toList().forEach { unregisterCallbackApi34(manager, it) }
        } else serviceInfoCallbacks.clear()
        synchronized(legacyLock) { legacyQueue.clear(); legacyResolving = false }
        peersByName.clear(); otherRoomPeersByName.clear(); connectedCount = 0
        _status.value = LanDiscoveryStatus(isEnabled = false, statusNote = "局域网直连已关闭")
    }

    private fun registerService(manager: NsdManager, name: String, tag: String, port: Int) {
        val info = NsdServiceInfo().apply {
            serviceName = name; serviceType = SyncSettings.BONJOUR_SERVICE_TYPE; this.port = port
            setAttribute("r", tag); setAttribute("roomTag", tag); setAttribute("v", "2")
        }
        regListener = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(s: NsdServiceInfo) { localServiceName = s.serviceName; refreshStatus(isAdvertising = true) }
            override fun onRegistrationFailed(s: NsdServiceInfo, err: Int) = refreshStatus(isAdvertising = false)
            override fun onServiceUnregistered(s: NsdServiceInfo) = refreshStatus(isAdvertising = false)
            override fun onUnregistrationFailed(s: NsdServiceInfo, err: Int) = Unit
        }.also { runCatching { manager.registerService(info, NsdManager.PROTOCOL_DNS_SD, it) } }
    }

    private fun startDiscovery(manager: NsdManager) {
        discListener = object : NsdManager.DiscoveryListener {
            override fun onStartDiscoveryFailed(t: String, err: Int) = refreshStatus(isDiscovering = false)
            override fun onStopDiscoveryFailed(t: String, err: Int) = refreshStatus(isDiscovering = false)
            override fun onDiscoveryStarted(t: String) = refreshStatus(isDiscovering = true)
            override fun onDiscoveryStopped(t: String) = refreshStatus(isDiscovering = false)
            override fun onServiceFound(s: NsdServiceInfo) {
                if (!running.get() || s.serviceName == localServiceName) return
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) registerCallbackApi34(manager, s)
                else enqueueLegacyResolve(manager, s)
            }
            override fun onServiceLost(s: NsdServiceInfo) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) unregisterCallbackApi34(manager, s.serviceName)
                removePeer(s.serviceName)
            }
        }.also { runCatching { manager.discoverServices(SyncSettings.BONJOUR_SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, it) } }
    }

    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    private fun registerCallbackApi34(manager: NsdManager, info: NsdServiceInfo) {
        val name = info.serviceName
        unregisterCallbackApi34(manager, name)
        val cb = object : NsdManager.ServiceInfoCallback {
            override fun onServiceInfoCallbackRegistrationFailed(err: Int) { serviceInfoCallbacks.remove(name, this) }
            override fun onServiceUpdated(r: NsdServiceInfo) { if (running.get()) handleResolvedService(r, selectPreferredHostAddress(r.hostAddresses)) }
            override fun onServiceLost() = removePeer(name)
            override fun onServiceInfoCallbackUnregistered() { serviceInfoCallbacks.remove(name, this) }
        }
        serviceInfoCallbacks[name] = cb
        runCatching { manager.registerServiceInfoCallback(info, callbackExecutor, cb) }.onFailure { serviceInfoCallbacks.remove(name, cb) }
    }

    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    private fun unregisterCallbackApi34(manager: NsdManager, name: String) {
        (serviceInfoCallbacks.remove(name) as? NsdManager.ServiceInfoCallback)?.let { runCatching { manager.unregisterServiceInfoCallback(it) } }
    }

    @Suppress("DEPRECATION")
    private fun enqueueLegacyResolve(manager: NsdManager, info: NsdServiceInfo) {
        synchronized(legacyLock) { legacyQueue.addLast(info); if (legacyResolving) return; legacyResolving = true }
        drainLegacyResolve(manager)
    }

    @Suppress("DEPRECATION")
    private fun drainLegacyResolve(manager: NsdManager) {
        val next = synchronized(legacyLock) {
            if (!running.get() || legacyQueue.isEmpty()) { legacyQueue.clear(); legacyResolving = false; return }
            legacyQueue.removeFirst()
        }
        val started = runCatching {
            manager.resolveService(next, object : NsdManager.ResolveListener {
                override fun onResolveFailed(i: NsdServiceInfo, err: Int) = drainLegacyResolve(manager)
                override fun onServiceResolved(r: NsdServiceInfo) {
                    try { if (running.get()) handleResolvedService(r, r.host?.let { selectPreferredHostAddress(listOf(it)) }) }
                    finally { drainLegacyResolve(manager) }
                }
            })
        }.isSuccess
        if (!started) drainLegacyResolve(manager)
    }

    private fun removePeer(name: String) {
        if (peersByName.remove(name) != null || otherRoomPeersByName.remove(name) != null) refreshStatus()
    }

    private fun handleResolvedService(resolved: NsdServiceInfo, hostAddress: String?) {
        if (!running.get() || resolved.serviceName == localServiceName) return
        val attrs = resolved.attributes
        val peerTag = (attrs["r"] ?: attrs["roomTag"])?.toString(Charsets.UTF_8)?.trim()?.lowercase(Locale.US)?.takeIf { it.isNotEmpty() } ?: return
        if (peerTag != currentRoomTag) {
            peersByName.remove(resolved.serviceName); otherRoomPeersByName[resolved.serviceName] = peerTag
            refreshStatus(); return
        }
        otherRoomPeersByName.remove(resolved.serviceName)
        val protoVersion = attrs["v"]?.toString(Charsets.UTF_8)?.trim()
        val altPort = attrs["x"]?.toString(Charsets.UTF_8)?.trim()?.toIntOrNull()
        val v2Port = when { protoVersion == "2" && resolved.port > 0 -> resolved.port; altPort in 1..65535 -> altPort; else -> null }
        peersByName[resolved.serviceName] = DiscoveredLanPeer(resolved.serviceName, hostAddress, resolved.port, v2Port, peerTag)
        refreshStatus()
        if (hostAddress != null && v2Port != null) onPeerTargetResolved?.invoke(hostAddress, v2Port, "${resolved.serviceName}:$hostAddress:$v2Port")
    }

    private fun refreshStatus(isAdvertising: Boolean = _status.value.isAdvertising, isDiscovering: Boolean = _status.value.isDiscovering) {
        if (!running.get()) return
        val peerList = peersByName.values.sortedBy { it.serviceName }
        val otherCount = otherRoomPeersByName.size
        val note = statusNoteFor(connectedCount, peerList.size, otherCount, isDiscovering)
        _status.value = LanDiscoveryStatus(true, isAdvertising, isDiscovering, currentRoomTag, peerList, otherCount, connectedCount, note)
    }

    companion object {
        internal fun statusNoteFor(connected: Int, peers: Int = 0, otherRoom: Int = 0, discovering: Boolean = false) = when {
            connected > 0 -> "局域网加密直连已就绪（$connected 台设备）"
            peers > 0 -> "发现 $peers 台同房间设备，正在建立局域网加密直连…"
            otherRoom > 0 -> "局域网发现 $otherRoom 台未配对设备（密钥不同，请先统一同步密钥或口令）"
            discovering -> "正在局域网搜索同房间设备…"
            else -> "局域网直连待命"
        }

        internal fun buildServiceName(deviceID: String): String {
            val trimmed = deviceID.trim()
            val stripped = trimmed.removePrefix("android-").removePrefix("ANDROID-")
            val shortId = stripped.filter(Char::isLetterOrDigit).take(8).uppercase(Locale.US)
                .ifEmpty { trimmed.filter(Char::isLetterOrDigit).take(8).uppercase(Locale.US) }.ifEmpty { "ANDROID" }
            return "clipnest-$shortId"
        }

        internal fun selectPreferredHostAddress(addresses: List<InetAddress>): String? {
            val candidates = addresses.filterNot(InetAddress::isLoopbackAddress).ifEmpty { addresses }
            return (candidates.firstOrNull { it is Inet4Address && it.isSiteLocalAddress }
                ?: candidates.firstOrNull { it is Inet4Address }
                ?: candidates.firstOrNull { !it.isLinkLocalAddress }
                ?: candidates.firstOrNull())?.hostAddress
        }
    }
}
